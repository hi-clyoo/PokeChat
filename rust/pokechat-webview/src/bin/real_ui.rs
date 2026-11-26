//! P1 demo: the **real** `pokechat.js` UI (served by the running `pokechat.py`) inside a `wry`
//! (WebView2) child webview floating over an `eframe`/`egui` (wgpu) tall host window.
//!
//! This is the "UI 单源" PoC taken one step further than `egui_host.rs`:
//!
//! * the page is `http://127.0.0.1:8123/embed.html` (add script only, no auto-init);
//! * the host injects `window.PokeChat.attachHost({send})` after the page loads, then sends
//!   `config` with `viewport` + `devicePixelRatio`, which puts the JS into **surface mode**
//!   (single-container WebView: only the active surface is rendered, `ui.rect` uses host-window
//!   logical coordinates);
//! * `ui.rect` moves/hides the WebView to the launcher/note/panel surface rectangle;
//! * `pick.start` hides the WebView and lets the native host pick one of its own egui controls via
//!   the repo's `pokechat::Registry` (registered every frame), then sends `pick.selected` back so
//!   the original JS note dialog opens;
//! * `submit` is written by the host (to `target/real-ui-demo/submissions/`) and answered with
//!   `reply.sync` carrying `conclusion`, so the original 💬 conversation panel shows the reply.
//!
//! Modes:
//! * `--self-test` — fully automated assertions, exit code 0/1 (no human input needed; DOM clicks
//!   are programmatic, see README).
//! * no flag — interactive demo (click 🎯 in the JS launcher, then click a native egui control).
//! * `--demo-pick-after N --demo-submit-after N --demo-panel-after N` — scripted screenshots:
//!   after the launcher is up, wait N seconds then programmatically send `pick.selected`, later
//!   fill + submit the note, later open the 💬 panel. Used by the screenshot script only.
//!
//! Build/run:
//! ```text
//! cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host \
//!     --bin pokechat-webview-real-ui -- --self-test
//! ```

use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use eframe::egui;
use serde_json::{json, Value};
use wry::{WebView, WebViewBuilder};

use pokechat::{Bounds, Registry, Target};
use pokechat_webview::probe;
use pokechat_webview::{ChildRect, Report};

const EMBED_URL: &str = "http://127.0.0.1:8123/embed.html?autodetect=0";

/// 控制面地址：优先 `POKECHAT_EMBED_URL`（完整 URL），其次 `POKECHAT_PORT`
/// （`http://127.0.0.1:<port>/embed.html?autodetect=0`），默认 8123。
///
/// 同一台机器可能已经跑着别的 PokeChat 实例占着 8123（例如其它项目自己的
/// `devtools/pokechat`），所以 demo 支持用环境变量换端口，互相不干扰。
fn embed_url() -> String {
    if let Ok(value) = std::env::var("POKECHAT_EMBED_URL") {
        if !value.trim().is_empty() {
            return value;
        }
    }
    if let Ok(port) = std::env::var("POKECHAT_PORT") {
        if let Ok(port) = port.trim().parse::<u16>() {
            return format!("http://127.0.0.1:{port}/embed.html?autodetect=0");
        }
    }
    EMBED_URL.to_string()
}
const PHASE_TIMEOUT: Duration = Duration::from_secs(20);

const JS_BRIDGE_PROBE: &str =
    "!!(window.PokeChat && typeof window.PokeChat.attachHost === 'function')";
// `autodetect=0` keeps `doInit()` from probing the HTTP backend (the flag is documented inside
// pokechat.js as a debug/test switch). We first initialize the original UI in "pure local" mode,
// then attach the native bridge. Without this, `attachHost()` re-runs
// `doInit(Object.assign({}, cfg, ...))` where the internal cfg carries the default `apiPrefix`,
// which marks the HTTP backend as configured and makes `isHostSubmit()` route submits to HTTP
// instead of emitting `{type:"submit"}` to the host.
const JS_PRE_INIT: &str = r#"(function () {
  if (window.__pcHostPreInit) return "already-preinit";
  if (!window.PokeChat || typeof window.PokeChat.init !== "function") return "no-pokechat";
  window.__pcHostPreInit = true;
  window.PokeChat.init({ enabled: true });
  return "preinit";
})()"#;
const JS_ATTACH: &str = r#"(function () {
  if (window.__pcHostAttached) return "already-attached";
  if (!window.PokeChat || typeof window.PokeChat.attachHost !== "function") return "no-pokechat";
  window.__pcHostAttached = true;
  window.PokeChat.attachHost({
    send: function (msg) { window.ipc.postMessage(JSON.stringify(msg)); }
  });
  return "attached";
})()"#;
const JS_READ_POKECHAT_STATE: &str = "JSON.stringify(window.PokeChat.state())";
const JS_SURFACE_MODE_PROBE: &str =
    "document.documentElement.classList.contains('pc-surface-mode')";
const JS_PICK_BUTTON_CLICK: &str =
    "var b = document.querySelector('[data-pc-pickbtn]'); if (b) { b.click(); 'pick-click-dispatched' } else { 'no-pick-button' }";
const JS_FILL_AND_SUBMIT: &str = r#"(function () {
  var ta = document.querySelector("[data-pokechat='note'] [data-pc-note]");
  if (!ta) return "no-textarea";
  ta.value = "Rust demo：把这里改成绿色，并加一个图标按钮";
  ta.dispatchEvent(new Event("input", { bubbles: true }));
  var btn = document.querySelector("[data-pc-sendnow]") || document.querySelector("[data-pc-sendd]");
  if (!btn) return "no-send-button";
  if (btn.disabled) return "send-button-disabled";
  btn.click();
  return "submit-dispatched";
})()"#;
const JS_OPEN_PANEL: &str =
    "var b = document.querySelector('[data-pokechat] .pc-btn-primary'); if (b) { b.click(); 'panel-click-dispatched' } else { 'no-panel-button' }";
const JS_READ_PANEL_TEXT: &str =
    r#"var d = document.querySelector("[data-pokechat='queue']"); d ? d.innerText : ''"#;

/* ============================ Shared state (IPC handler <-> app) ============================ */

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Surface {
    Launcher,
    Note,
    Panel,
}

impl Surface {
    fn index(self) -> usize {
        match self {
            Self::Launcher => 0,
            Self::Note => 1,
            Self::Panel => 2,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Launcher => "launcher",
            Self::Note => "note",
            Self::Panel => "panel",
        }
    }

    fn from_name(name: &str) -> Option<Self> {
        match name {
            "launcher" => Some(Self::Launcher),
            "note" => Some(Self::Note),
            "panel" => Some(Self::Panel),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct SurfaceRect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    visible: bool,
}

#[derive(Debug, Default)]
struct HostState {
    bridge_available: bool,
    preinit: bool,
    attached: bool,
    js_state: Option<Value>,
    ready: bool,
    config_sent: bool,
    surface_mode: bool,
    resend_done: bool,
    rect_seq: u64,
    rects: [Option<SurfaceRect>; 3],
    last_rect_message: Option<String>,
    picking: bool,
    focus_count: u32,
    last_focus_surface: Option<String>,
    pending_submit: Option<Vec<Value>>,
    submissions: Vec<Value>,
    reply_sent: bool,
    panel_text: Option<String>,
    submit_script_result: Option<String>,
    ipc_log: Vec<String>,
}

impl HostState {
    fn push_ipc(&mut self, body: &str) {
        if self.ipc_log.len() >= 64 {
            self.ipc_log.remove(0);
        }
        self.ipc_log.push(body.to_owned());
    }

    fn handle_message(&mut self, value: &Value) {
        let kind = value.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "ui.ready" => {
                self.ready = true;
            }
            "ui.rect" => {
                let surface = value
                    .get("surface")
                    .and_then(Value::as_str)
                    .and_then(Surface::from_name);
                let Some(surface) = surface else { return };
                let rect = value.get("rect").and_then(Value::as_array);
                let visible = value.get("visible").and_then(Value::as_bool).unwrap_or(false);
                let Some(rect) = rect.filter(|rect| rect.len() >= 4) else { return };
                let num = |index: usize| rect[index].as_f64().unwrap_or(0.0);
                let parsed = SurfaceRect {
                    x: num(0),
                    y: num(1),
                    w: num(2),
                    h: num(3),
                    visible,
                };
                self.rects[surface.index()] = Some(parsed);
                self.rect_seq += 1;
                self.last_rect_message = Some(format!(
                    "ui.rect surface={} rect=[{:.0},{:.0},{:.0},{:.0}] visible={}",
                    surface.name(),
                    parsed.x,
                    parsed.y,
                    parsed.w,
                    parsed.h,
                    parsed.visible
                ));
            }
            "pick.start" => {
                self.picking = true;
            }
            "pick.cancel" => {
                self.picking = false;
            }
            "ui.focus" => {
                self.focus_count += 1;
                self.last_focus_surface = value
                    .get("surface")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
            }
            "submit" => {
                let items = value
                    .get("items")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                self.pending_submit = Some(items);
            }
            _ => {}
        }
    }

    fn rect(&self, surface: Surface) -> Option<SurfaceRect> {
        self.rects[surface.index()]
    }

    /// The rect of the currently visible surface (single-container mode: exactly one).
    fn visible_rect(&self) -> Option<(Surface, SurfaceRect)> {
        [
            (Surface::Launcher, self.rects[0]),
            (Surface::Note, self.rects[1]),
            (Surface::Panel, self.rects[2]),
        ]
        .into_iter()
        .find_map(|(surface, rect)| match rect {
            Some(rect) if rect.visible && rect.w > 0.0 && rect.h > 0.0 => Some((surface, rect)),
            _ => None,
        })
    }
}

#[derive(Debug, Clone, Default)]
struct Snapshot {
    bridge_available: bool,
    preinit: bool,
    attached: bool,
    js_state: Option<Value>,
    ready: bool,
    config_sent: bool,
    surface_mode: bool,
    resend_done: bool,
    rect_seq: u64,
    picking: bool,
    focus_count: u32,
    submissions: usize,
    reply_sent: bool,
    submit_script_result: Option<String>,
    launcher: Option<SurfaceRect>,
    note: Option<SurfaceRect>,
    panel: Option<SurfaceRect>,
    visible: Option<Surface>,
}

fn snapshot(state: &Arc<Mutex<HostState>>) -> Snapshot {
    let state = state.lock().expect("state lock");
    Snapshot {
        bridge_available: state.bridge_available,
        preinit: state.preinit,
        attached: state.attached,
        js_state: state.js_state.clone(),
        ready: state.ready,
        config_sent: state.config_sent,
        surface_mode: state.surface_mode,
        resend_done: state.resend_done,
        rect_seq: state.rect_seq,
        picking: state.picking,
        focus_count: state.focus_count,
        submissions: state.submissions.len(),
        reply_sent: state.reply_sent,
        submit_script_result: state.submit_script_result.clone(),
        launcher: state.rect(Surface::Launcher),
        note: state.rect(Surface::Note),
        panel: state.rect(Surface::Panel),
        visible: state.visible_rect().map(|(surface, _)| surface),
    }
}

/* ============================ CLI / modes ============================ */

#[derive(Debug, Clone, Default)]
struct Args {
    self_test: bool,
    demo_pick_after: Option<u64>,
    demo_submit_after: Option<u64>,
    demo_panel_after: Option<u64>,
}

fn parse_args() -> Args {
    let mut args = Args::default();
    let mut iter = std::env::args().skip(1);
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--self-test" => args.self_test = true,
            "--demo-pick-after" => {
                args.demo_pick_after = iter.next().and_then(|value| value.parse().ok());
            }
            "--demo-submit-after" => {
                args.demo_submit_after = iter.next().and_then(|value| value.parse().ok());
            }
            "--demo-panel-after" => {
                args.demo_panel_after = iter.next().and_then(|value| value.parse().ok());
            }
            other => eprintln!("[real-ui] ignoring unknown argument {other:?}"),
        }
    }
    args
}

/* ============================ Self-test state machine ============================ */

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TestPhase {
    WaitBridge,
    WaitReady,
    WaitSurfaceMode,
    WaitPickStart,
    VerifyHidden,
    WaitNote,
    WaitSubmit,
    WaitLauncherAfterSubmit,
    WaitPanel,
    ReadPanelDom,
    Done,
}

impl TestPhase {
    fn label(self) -> &'static str {
        match self {
            Self::WaitBridge => "wait bridge",
            Self::WaitReady => "wait ui.ready",
            Self::WaitSurfaceMode => "wait surface mode + launcher rect",
            Self::WaitPickStart => "wait pick.start",
            Self::VerifyHidden => "verify hidden + native pick",
            Self::WaitNote => "wait note surface",
            Self::WaitSubmit => "wait submit + reply.sync",
            Self::WaitLauncherAfterSubmit => "wait launcher after submit",
            Self::WaitPanel => "wait panel surface",
            Self::ReadPanelDom => "read panel DOM text",
            Self::Done => "done",
        }
    }
}

struct SelfTest {
    active: bool,
    phase: TestPhase,
    since: Instant,
    report: Report,
    checks: usize,
    submitted_file: Option<std::path::PathBuf>,
    pick_target_id: Option<String>,
    pick_hit_ok: bool,
}

impl SelfTest {
    fn new() -> Self {
        Self {
            active: false,
            phase: TestPhase::WaitBridge,
            since: Instant::now(),
            report: Report::default(),
            checks: 0,
            submitted_file: None,
            pick_target_id: None,
            pick_hit_ok: false,
        }
    }

    fn start(&mut self) {
        self.active = true;
        self.phase = TestPhase::WaitBridge;
        self.since = Instant::now();
        self.report = Report::default();
    }

    fn set_phase(&mut self, phase: TestPhase) {
        if self.phase != phase {
            println!("[real-ui][self-test] phase -> {} ({:?})", phase.label(), phase);
        }
        self.phase = phase;
        self.since = Instant::now();
    }

    fn timed_out(&self) -> bool {
        self.phase != TestPhase::Done && self.since.elapsed() > PHASE_TIMEOUT
    }

    fn check(&mut self, name: &str, ok: bool, detail: impl Into<String>) {
        self.checks += 1;
        self.report.check(name, ok, detail);
    }
}

/* ============================ App ============================ */

struct RealUiDemo {
    webview: Option<WebView>,
    state: Arc<Mutex<HostState>>,
    egui_ctx: egui::Context,
    exit_code: Arc<AtomicI32>,
    host: Option<isize>,
    scale: f64,
    out_dir: std::path::PathBuf,
    args: Args,
    registry: Registry,

    // native demo UI state
    run_clicks: u32,
    save_clicks: u32,
    undo_clicks: u32,
    show_grid: bool,
    opacity: f32,
    selected_layer: usize,
    log: Vec<String>,

    // webview placement
    applied: Option<(Surface, ChildRect)>,
    webview_visible: bool,
    suppress_show: bool,
    suppress_seq: u64,
    sent_viewport: Option<(f64, f64)>,

    // lifecycle / probing
    last_bridge_probe: Instant,
    last_surface_probe: Instant,
    state_probe_sent: bool,
    frames: u64,
    last_heartbeat: Instant,
    printed_ipc: usize,
    submit_seq: u64,
    focus_applied: u32,

    // native picking
    picking: bool,
    pick_hover: Option<String>,
    last_pick: Option<Value>,

    // automation
    selftest: SelfTest,
    demo_pick_at: Option<Instant>,
    demo_submit_at: Option<Instant>,
    demo_panel_at: Option<Instant>,
    demo_pick_done: bool,
    demo_submit_done: bool,
    demo_panel_done: bool,

    finished: bool,
}

impl RealUiDemo {
    fn new(
        cc: &eframe::CreationContext<'_>,
        args: Args,
        exit_code: Arc<AtomicI32>,
    ) -> Self {
        install_cjk_font(&cc.egui_ctx);

        let window = match cc.winit_window() {
            Some(window) => window.clone(),
            None => {
                eprintln!("[real-ui] eframe CreationContext did not expose a winit window");
                std::process::exit(1);
            }
        };
        let inner = window.inner_size();
        let scale = window.scale_factor();
        let host = probe_hwnd(window.as_ref());

        let state = Arc::new(Mutex::new(HostState::default()));
        let ipc_state = state.clone();
        let repaint_ctx = cc.egui_ctx.clone();

        // Initial bounds: the launcher-sized capsule in the bottom-left corner (logical 16,
        // H-120, 164x40). It stays invisible until the JS config + first `ui.rect` arrive.
        let logical_h = inner.height as f64 / scale;
        let initial = physical_rect(
            &SurfaceRect {
                x: 16.0,
                y: logical_h - 120.0,
                w: 164.0,
                h: 40.0,
                visible: true,
            },
            scale,
        );

        // Transparency note: `.with_transparent(true)` was tried first (the original Flutter
        // demo uses a transparent container), but on this Windows 11 + WebView2 158 setup the
        // windowed controller still painted an opaque white rectangle behind the page (the
        // screenshot showed a white 164x40 box around the launcher pill). So the demo falls back
        // to a solid background colour matching the egui clear colour instead of transparency.
        // See README "已知限制" for the exact observation.
        let embed = embed_url();
        let builder = WebViewBuilder::new()
            .with_url(embed.clone())
            .with_background_color((13, 17, 23, 255))
            .with_focused(false)
            .with_bounds(initial.to_wry())
            .with_ipc_handler(move |request| {
                let body = request.body().to_owned();
                if let Ok(mut state) = ipc_state.lock() {
                    state.push_ipc(&body);
                    if let Ok(value) = serde_json::from_str::<Value>(&body) {
                        state.handle_message(&value);
                    }
                }
                repaint_ctx.request_repaint();
            });

        println!(
            "[real-ui] creating wry WebView for {} over eframe/egui(wgpu) host: inner={}x{} scale={:.3}",
            embed, inner.width, inner.height, scale
        );
        let build_start = Instant::now();
        let webview = match builder.build_as_child(&window) {
            Ok(webview) => webview,
            Err(error) => {
                eprintln!(
                    "[real-ui] FAILED to create wry WebView after {:?}: {error}",
                    build_start.elapsed()
                );
                eprintln!(
                    "[real-ui] is the control plane running? expected GET {} (run `python pokechat.py up --port 8127`)",
                    embed
                );
                std::process::exit(1);
            }
        };
        println!(
            "[real-ui] wry WebView created in {:?}; loading real pokechat.js from the control plane",
            build_start.elapsed()
        );

        let out_dir = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("real-ui-demo");

        let mut selftest = SelfTest::new();
        if args.self_test {
            selftest.start();
            selftest.report.info(format!(
                "page: {embed}; host: eframe/egui {} + wgpu; webview: wry/WebView2",
                env!("CARGO_PKG_VERSION")
            ));
        }

        Self {
            webview: Some(webview),
            state,
            egui_ctx: cc.egui_ctx.clone(),
            exit_code,
            host,
            scale,
            out_dir,
            args,
            registry: Registry::new(),
            run_clicks: 0,
            save_clicks: 0,
            undo_clicks: 0,
            show_grid: true,
            opacity: 0.8,
            selected_layer: 1,
            log: Vec::new(),
            applied: None,
            webview_visible: true,
            suppress_show: false,
            suppress_seq: 0,
            sent_viewport: None,
            last_bridge_probe: Instant::now(),
            last_surface_probe: Instant::now(),
            state_probe_sent: false,
            frames: 0,
            last_heartbeat: Instant::now(),
            printed_ipc: 0,
            submit_seq: 0,
            focus_applied: 0,
            picking: false,
            pick_hover: None,
            last_pick: None,
            selftest,
            demo_pick_at: None,
            demo_submit_at: None,
            demo_panel_at: None,
            demo_pick_done: false,
            demo_submit_done: false,
            demo_panel_done: false,
            finished: false,
        }
    }

    fn log(&mut self, message: impl Into<String>) {
        let message = message.into();
        println!("[real-ui] {message}");
        self.log.push(message);
        if self.log.len() > 80 {
            self.log.remove(0);
        }
    }

    fn send_msg(&self, message: &Value) -> Result<(), String> {
        let Some(webview) = &self.webview else {
            return Err("webview missing".to_owned());
        };
        let payload = serde_json::to_string(message)
            .map_err(|error| format!("serialize host->JS message failed: {error}"))?;
        let script = format!("window.PokeChat.receive({payload});");
        webview
            .evaluate_script(&script)
            .map_err(|error| format!("evaluate_script(PokeChat.receive) failed: {error}"))
    }

    fn eval_js(&self, script: &str) -> Result<(), String> {
        let Some(webview) = &self.webview else {
            return Err("webview missing".to_owned());
        };
        webview
            .evaluate_script(script)
            .map_err(|error| format!("evaluate_script failed: {error}"))
    }

    fn eval_js_cb(&self, script: &str, callback: impl Fn(String) + Send + 'static) -> Result<(), String> {
        let Some(webview) = &self.webview else {
            return Err("webview missing".to_owned());
        };
        webview
            .evaluate_script_with_callback(script, callback)
            .map_err(|error| format!("evaluate_script_with_callback failed: {error}"))
    }

    fn logical_viewport(&self, ctx: &egui::Context) -> (f64, f64) {
        let rect = ctx.content_rect();
        (
            (rect.width() as f64).round().max(200.0),
            (rect.height() as f64).round().max(200.0),
        )
    }

    fn send_config(&mut self, ctx: &egui::Context) -> Result<(), String> {
        let (w, h) = self.logical_viewport(ctx);
        let message = json!({
            "v": 1,
            "type": "config",
            "payload": {
                "viewport": [w, h],
                "devicePixelRatio": self.scale,
                "directSend": true
            }
        });
        self.send_msg(&message)?;
        self.sent_viewport = Some((w, h));
        if let Ok(mut state) = self.state.lock() {
            state.config_sent = true;
            // The JS will resend all three surface rects after `enableSurfaceMode()` →
            // `setSurface()` → `scheduleRects()`; drop anything measured before the config so the
            // host never applies a stale "browser layout" rectangle.
            state.rects = [None; 3];
            state.rect_seq = 0;
        }
        self.log(format!(
            "host -> JS config: viewport=[{w},{h}] dpr={:.3} directSend=true (JS enters surface mode)",
            self.scale
        ));
        Ok(())
    }

    /* ======================= lifecycle: page -> attach -> config -> surface ======================= */

    fn lifecycle(&mut self, ctx: &egui::Context) {
        let snap = snapshot(&self.state);

        if !snap.bridge_available && self.last_bridge_probe.elapsed() > Duration::from_millis(150)
        {
            self.last_bridge_probe = Instant::now();
            let state = self.state.clone();
            let _ = self.eval_js_cb(JS_BRIDGE_PROBE, move |value| {
                if value.contains("true") {
                    if let Ok(mut state) = state.lock() {
                        state.bridge_available = true;
                    }
                }
            });
        }

        if snap.bridge_available && !snap.preinit {
            match self.eval_js(JS_PRE_INIT) {
                Ok(()) => {
                    if let Ok(mut state) = self.state.lock() {
                        state.preinit = true;
                    }
                    self.log(
                        "host -> JS PokeChat.init({enabled:true}) before attachHost (keeps host-submit mode, no HTTP backend)",
                    );
                }
                Err(error) => self.log(format!("pre-init injection failed: {error}")),
            }
        }

        if snap.preinit && !snap.attached {
            match self.eval_js(JS_ATTACH) {
                Ok(()) => {
                    if let Ok(mut state) = self.state.lock() {
                        state.attached = true;
                    }
                    self.log("host -> JS attachHost({send: ipc.postMessage}) injected");
                }
                Err(error) => self.log(format!("attachHost injection failed: {error}")),
            }
        }

        if snap.ready && !snap.config_sent {
            if let Err(error) = self.send_config(ctx) {
                self.log(format!("config send failed: {error}"));
            }
        }

        // One-shot read of `PokeChat.state()` so the report can prove the JS is in host-submit
        // mode (hasBackend=false => `{type:"submit"}` goes to the native host).
        if snap.ready && snap.js_state.is_none() && !self.state_probe_sent {
            self.state_probe_sent = true;
            let state = self.state.clone();
            let _ = self.eval_js_cb(JS_READ_POKECHAT_STATE, move |value| {
                let parsed = serde_json::from_str::<String>(&value)
                    .ok()
                    .and_then(|inner| serde_json::from_str::<Value>(&inner).ok())
                    .or_else(|| serde_json::from_str::<Value>(&value).ok());
                if let (Some(parsed), Ok(mut state)) = (parsed, state.lock()) {
                    state.js_state = Some(parsed);
                }
            });
        }

        if snap.config_sent && !snap.surface_mode && self.last_surface_probe.elapsed() > Duration::from_millis(150)
        {
            self.last_surface_probe = Instant::now();
            let state = self.state.clone();
            let _ = self.eval_js_cb(JS_SURFACE_MODE_PROBE, move |value| {
                if value.contains("true") {
                    if let Ok(mut state) = state.lock() {
                        state.surface_mode = true;
                    }
                }
            });
        }

        // Once the JS confirms surface mode, send `config` a second time (same viewport). That
        // forces `enableSurfaceMode() -> setSurface() -> scheduleRects()` and therefore a fresh
        // burst of `ui.rect` messages measured against the host viewport, instead of the
        // pre-config rectangles measured against the small WebView viewport.
        if snap.surface_mode && !snap.resend_done {
            match self.send_config(ctx) {
                Ok(()) => {
                    if let Ok(mut state) = self.state.lock() {
                        state.resend_done = true;
                    }
                    self.log("surface mode confirmed -> config resent once so JS re-measures ui.rect against the host viewport");
                }
                Err(error) => self.log(format!("config resend failed: {error}")),
            }
        }

        // Keep the JS viewport in sync with the host window (launcher/note/panel are centred or
        // bottom-anchored relative to the host window).
        if snap.surface_mode && !self.picking && !self.suppress_show {
            if let (Some(previous), Some(current)) = (self.sent_viewport, Some(self.logical_viewport(ctx))) {
                if previous != current {
                    if let Err(error) = self.send_config(ctx) {
                        self.log(format!("viewport re-sync failed: {error}"));
                    }
                }
            }
        }
    }

    /* ======================= apply ui.rect to the child webview ======================= */

    fn apply_surface(&mut self) {
        let snap = snapshot(&self.state);

        // Before surface mode is confirmed the page is still in "browser layout" mode; its
        // `ui.rect` messages are measured against the small WebView viewport and must be ignored.
        // The child window keeps its initial launcher-sized bounds (and stays visible) so WebView2
        // does not throttle the page while hidden.
        if !snap.surface_mode {
            return;
        }

        // JS started picking: hide the webview, switch to native pick mode.
        if snap.picking && !self.picking {
            self.picking = true;
            self.pick_hover = None;
            let mut log_lines: Vec<String> = Vec::new();
            if let Some(webview) = &self.webview {
                if let Err(error) = webview.set_visible(false) {
                    log_lines.push(format!("hide webview on pick.start failed: {error}"));
                }
            }
            self.webview_visible = false;
            log_lines.push(
                "JS pick.start -> WebView hidden, native pick mode ON (click a native widget)"
                    .to_owned(),
            );
            for line in log_lines {
                self.log(line);
            }
        } else if !snap.picking && self.picking {
            // JS cancelled the pick or the host already completed it.
            self.picking = false;
            self.pick_hover = None;
        }

        let mut desired: Option<(Surface, SurfaceRect)> = None;
        if !self.picking {
            if self.suppress_show {
                if snap.rect_seq > self.suppress_seq {
                    self.suppress_show = false;
                    desired = self.state.lock().ok().and_then(|state| state.visible_rect());
                }
            } else {
                desired = self.state.lock().ok().and_then(|state| state.visible_rect());
            }
        }

        let mut log_lines: Vec<String> = Vec::new();
        match desired {
            Some((surface, rect)) => {
                let physical = physical_rect(&rect, self.scale);
                let changed = self.applied != Some((surface, physical));
                if let Some(webview) = &self.webview {
                    if changed {
                        match webview.set_bounds(physical.to_wry()) {
                            Ok(()) => {
                                self.applied = Some((surface, physical));
                                log_lines.push(format!(
                                    "ui.rect {} logical=({}, {}, {}x{}) -> win32 physical=({}, {}, {}x{})",
                                    surface.name(),
                                    rect.x,
                                    rect.y,
                                    rect.w,
                                    rect.h,
                                    physical.x,
                                    physical.y,
                                    physical.width,
                                    physical.height
                                ));
                            }
                            Err(error) => {
                                log_lines.push(format!("set_bounds({}) failed: {error}", surface.name()));
                            }
                        }
                    }
                    if !self.webview_visible {
                        match webview.set_visible(true) {
                            Ok(()) => {
                                self.webview_visible = true;
                                log_lines.push(format!(
                                    "WebView shown for surface {} at ({}, {}) {}x{}",
                                    surface.name(),
                                    physical.x,
                                    physical.y,
                                    physical.width,
                                    physical.height
                                ));
                            }
                            Err(error) => log_lines.push(format!("show webview failed: {error}")),
                        }
                    }
                }
            }
            None => {
                if self.webview_visible {
                    if let Some(webview) = &self.webview {
                        let _ = webview.set_visible(false);
                    }
                    self.webview_visible = false;
                    log_lines.push("WebView hidden (no visible surface)".to_owned());
                }
            }
        }
        for line in log_lines {
            self.log(line);
        }
    }

    /* ======================= host-side actions: focus / submit reply ======================= */

    fn handle_host_actions(&mut self) {
        let (focus_count, focus_surface, pending_submit) = {
            let mut state = match self.state.lock() {
                Ok(state) => state,
                Err(_) => return,
            };
            (
                state.focus_count,
                state.last_focus_surface.clone(),
                state.pending_submit.take(),
            )
        };

        if focus_count > self.focus_applied {
            self.focus_applied = focus_count;
            if let Some(surface) = focus_surface {
                let mut line: Option<String> = None;
                if let Some(webview) = &self.webview {
                    match webview.focus() {
                        Ok(()) => {
                            line = Some(format!("JS ui.focus surface={surface} -> WebView focused"))
                        }
                        Err(error) => line = Some(format!("WebView focus failed: {error}")),
                    }
                }
                if let Some(line) = line {
                    self.log(line);
                }
            }
        }

        if let Some(items) = pending_submit {
            self.handle_submit(items);
        }
    }

    fn handle_submit(&mut self, items: Vec<Value>) {
        println!("[real-ui] JS -> host submit: {} item(s)", items.len());
        for item in &items {
            println!("[real-ui]   submit item: {item}");
        }

        let ts = format!(
            "{}-rust-{:03}",
            pokechat::timestamp_utc(std::time::SystemTime::now()),
            self.submit_seq
        );
        self.submit_seq += 1;

        let dir = self.out_dir.join("submissions");
        if let Err(error) = std::fs::create_dir_all(&dir) {
            self.log(format!("create demo dir {dir:?} failed: {error}"));
        }

        let normalized: Vec<Value> = items
            .iter()
            .map(|item| {
                let mut item = item.clone();
                if item.get("ts").and_then(Value::as_str).is_none() {
                    item["ts"] = json!(ts);
                }
                item
            })
            .collect();

        let file = dir.join(format!("{ts}.json"));
        let record = json!({
            "protocol": "pokechat-webview/real-ui-demo",
            "ts": ts,
            "items": normalized,
            "note": "written by rust/pokechat-webview demo; NOT the repo data/ directory"
        });
        match serde_json::to_string_pretty(&record)
            .map_err(|error| error.to_string())
            .and_then(|text| std::fs::write(&file, text).map_err(|error| error.to_string()))
        {
            Ok(()) => {
                self.log(format!("submit persisted to {}", file.display()));
                if self.selftest.active {
                    self.selftest.submitted_file = Some(file.clone());
                }
                if let Ok(mut state) = self.state.lock() {
                    state.submissions.extend(normalized.iter().cloned());
                }
            }
            Err(error) => self.log(format!("write {} failed: {error}", file.display())),
        }

        // Reply through the same host->JS channel: `reply.sync` with `conclusion` turns the
        // pending item into a "done" item in the original JS conversation panel.
        let reply_items: Vec<Value> = normalized
            .iter()
            .map(|item| {
                let mut item = item.clone();
                item["conclusion"] = json!("（Rust demo）已收到反馈");
                item
            })
            .collect();
        let reply = json!({
            "v": 1,
            "type": "reply.sync",
            "payload": { "items": reply_items }
        });
        match self.send_msg(&reply) {
            Ok(()) => {
                self.log("host -> JS reply.sync with conclusion=\"（Rust demo）已收到反馈\"");
                if let Ok(mut state) = self.state.lock() {
                    state.reply_sent = true;
                }
            }
            Err(error) => self.log(format!("reply.sync failed: {error}")),
        }
    }

    /* ======================= native UI (egui) + Registry registration ======================= */

    fn register(&mut self, id: &str, path: &str, label: &str, rect: egui::Rect) {
        self.registry.register(Target::new(
            id,
            path,
            label,
            Bounds::new(rect.min.x, rect.min.y, rect.max.x, rect.max.y),
        ));
    }

    fn draw_native_ui(&mut self, ui: &mut egui::Ui) {
        self.registry.clear();
        let ctx = ui.ctx().clone();
        let full = ctx.content_rect();
        let painter = ui.painter().clone();

        painter.rect_filled(full, 0.0, egui::Color32::from_rgb(13, 17, 23));

        let toolbar_h = 46.0;
        let rail_w = 216.0;
        let status_h = 26.0;
        let toolbar = egui::Rect::from_min_max(
            full.min,
            egui::pos2(full.max.x, full.min.y + toolbar_h),
        );
        let rail = egui::Rect::from_min_max(
            egui::pos2(full.min.x, toolbar.min.y + toolbar_h),
            egui::pos2(full.min.x + rail_w, full.max.y - status_h),
        );
        let canvas = egui::Rect::from_min_max(
            egui::pos2(full.min.x + rail_w, full.min.y + toolbar_h),
            egui::pos2(full.max.x, full.max.y - status_h),
        );
        let status = egui::Rect::from_min_max(
            egui::pos2(full.min.x, full.max.y - status_h),
            full.max,
        );

        painter.rect_filled(toolbar, 0.0, egui::Color32::from_rgb(22, 27, 34));
        painter.rect_filled(rail, 0.0, egui::Color32::from_rgb(18, 23, 31));
        painter.rect_filled(canvas, 0.0, egui::Color32::from_rgb(15, 20, 27));
        painter.rect_filled(status, 0.0, egui::Color32::from_rgb(20, 26, 35));

        painter.text(
            egui::pos2(toolbar.min.x + 14.0, toolbar.center().y),
            egui::Align2::LEFT_CENTER,
            "Rust Host · egui/wgpu demo editor",
            egui::FontId::proportional(15.0),
            egui::Color32::from_rgb(226, 232, 240),
        );

        // Toolbar buttons (all of them are pickable native controls).
        let button_size = egui::vec2(86.0, 30.0);
        let mut x = toolbar.min.x + 340.0;
        let y = toolbar.center().y - button_size.y / 2.0;
        let run_rect = egui::Rect::from_min_size(egui::pos2(x, y), button_size);
        let run = ui.put(run_rect, egui::Button::new("▶ Run"));
        if run.clicked() {
            self.run_clicks += 1;
        }
        self.register("toolbar.run", "toolbar > Run", "运行按钮", run_rect);
        x += button_size.x + 8.0;
        let save_rect = egui::Rect::from_min_size(egui::pos2(x, y), button_size);
        let save = ui.put(save_rect, egui::Button::new("💾 Save"));
        if save.clicked() {
            self.save_clicks += 1;
        }
        self.register("toolbar.save", "toolbar > Save", "保存按钮", save_rect);
        x += button_size.x + 8.0;
        let undo_rect = egui::Rect::from_min_size(egui::pos2(x, y), button_size);
        let undo = ui.put(undo_rect, egui::Button::new("↶ Undo"));
        if undo.clicked() {
            self.undo_clicks += 1;
        }
        self.register("toolbar.undo", "toolbar > Undo", "撤销按钮", undo_rect);

        // Left rail: layer list rows + toggle + slider.
        painter.text(
            egui::pos2(rail.min.x + 16.0, rail.min.y + 22.0),
            egui::Align2::LEFT_CENTER,
            "LAYERS",
            egui::FontId::proportional(12.0),
            egui::Color32::from_rgb(148, 163, 184),
        );
        let layers = ["Background", "Hero card", "Export button", "Footer"];
        for (index, name) in layers.iter().enumerate() {
            let row = egui::Rect::from_min_size(
                egui::pos2(rail.min.x + 10.0, rail.min.y + 38.0 + index as f32 * 34.0),
                egui::vec2(rail.width() - 20.0, 30.0),
            );
            let response = ui.put(
                row,
                egui::Button::selectable(self.selected_layer == index, *name),
            );
            if response.clicked() {
                self.selected_layer = index;
            }
            self.register(
                &format!("rail.layer.{index}"),
                &format!("left-rail > {name}"),
                name,
                row,
            );
        }

        let toggle_rect = egui::Rect::from_min_size(
            egui::pos2(rail.min.x + 16.0, rail.max.y - 92.0),
            egui::vec2(180.0, 24.0),
        );
        ui.put(toggle_rect, egui::Checkbox::new(&mut self.show_grid, "Show grid"));
        self.register("rail.grid", "left-rail > Show grid", "网格开关", toggle_rect);

        let slider_rect = egui::Rect::from_min_size(
            egui::pos2(rail.min.x + 16.0, rail.max.y - 54.0),
            egui::vec2(180.0, 24.0),
        );
        ui.put(
            slider_rect,
            egui::Slider::new(&mut self.opacity, 0.0..=1.0).text("Opacity"),
        );
        self.register("rail.opacity", "left-rail > Opacity", "透明度滑块", slider_rect);

        // Canvas: a fake "app viewport" drawn by egui/wgpu; these shapes are pickable too.
        let content = canvas.shrink2(egui::vec2(28.0, 26.0));
        painter.text(
            egui::pos2(content.min.x, content.min.y),
            egui::Align2::LEFT_TOP,
            "Canvas · these controls are painted by egui/wgpu and registered in pokechat::Registry",
            egui::FontId::proportional(13.0),
            egui::Color32::from_rgb(148, 163, 184),
        );
        let hero = egui::Rect::from_min_size(
            egui::pos2(content.min.x, content.min.y + 34.0),
            egui::vec2(content.width(), 190.0),
        );
        painter.rect_filled(hero, 12.0, egui::Color32::from_rgb(30, 41, 59));
        painter.rect_stroke(
            hero,
            12.0,
            egui::Stroke::new(1.0, egui::Color32::from_rgb(51, 65, 85)),
            egui::StrokeKind::Inside,
        );
        painter.text(
            egui::pos2(hero.min.x + 20.0, hero.min.y + 24.0),
            egui::Align2::LEFT_TOP,
            "Hero section",
            egui::FontId::proportional(20.0),
            egui::Color32::from_rgb(226, 232, 240),
        );
        painter.text(
            egui::pos2(hero.min.x + 20.0, hero.min.y + 54.0),
            egui::Align2::LEFT_TOP,
            "A native control that can be picked when the JS launcher enters pick mode.",
            egui::FontId::proportional(13.0),
            egui::Color32::from_rgb(148, 163, 184),
        );
        self.register("canvas.hero", "canvas > Hero section", "Hero 区块", hero);

        let export = egui::Rect::from_min_size(
            egui::pos2(hero.min.x + 20.0, hero.max.y - 58.0),
            egui::vec2(132.0, 36.0),
        );
        painter.rect_filled(export, 8.0, egui::Color32::from_rgb(249, 115, 22));
        painter.text(
            export.center(),
            egui::Align2::CENTER_CENTER,
            "Export",
            egui::FontId::proportional(14.0),
            egui::Color32::from_rgb(17, 24, 39),
        );
        self.register("canvas.export", "canvas > Export button", "导出按钮", export);

        let search = egui::Rect::from_min_size(
            egui::pos2(content.min.x, hero.max.y + 22.0),
            egui::vec2(320.0, 34.0),
        );
        painter.rect_filled(search, 8.0, egui::Color32::from_rgb(30, 41, 59));
        painter.rect_stroke(
            search,
            8.0,
            egui::Stroke::new(1.0, egui::Color32::from_rgb(71, 85, 105)),
            egui::StrokeKind::Inside,
        );
        painter.text(
            egui::pos2(search.min.x + 12.0, search.center().y),
            egui::Align2::LEFT_CENTER,
            "Search components…",
            egui::FontId::proportional(13.0),
            egui::Color32::from_rgb(148, 163, 184),
        );
        self.register("canvas.search", "canvas > Search input", "搜索输入框", search);

        // Pick-mode overlay: banner + hover highlight + crosshair cursor.
        if self.picking {
            let banner = egui::Rect::from_center_size(
                egui::pos2(full.center().x, full.min.y + 76.0),
                egui::vec2(560.0, 40.0),
            );
            painter.rect_filled(banner, 10.0, egui::Color32::from_rgb(249, 115, 22));
            painter.text(
                banner.center(),
                egui::Align2::CENTER_CENTER,
                "PICK MODE · click a native egui control (Esc = cancel)",
                egui::FontId::proportional(14.0),
                egui::Color32::from_rgb(17, 24, 39),
            );
            if let Some(hovered) = &self.pick_hover {
                if let Some(target) = self.registry.get(hovered) {
                    let bounds = target.bounds;
                    let rect = egui::Rect::from_min_max(
                        egui::pos2(bounds.x0, bounds.y0),
                        egui::pos2(bounds.x1, bounds.y1),
                    );
                    painter.rect_stroke(
                        rect,
                        4.0,
                        egui::Stroke::new(2.0, egui::Color32::from_rgb(34, 197, 94)),
                        egui::StrokeKind::Outside,
                    );
                }
            }
            ctx.set_cursor_icon(egui::CursorIcon::Crosshair);
        }

        // Status bar.
        let snap = snapshot(&self.state);
        let surface = snap
            .visible
            .map(Surface::name)
            .unwrap_or("hidden");
        let status_text = format!(
            "bridge={} ready={} surface_mode={} surface={} picking={} ipc={} submit={} reply={} | webview https://pokechat.js via {}",
            snap.bridge_available,
            snap.ready,
            snap.surface_mode,
            surface,
            snap.picking,
            self.state.lock().map(|s| s.ipc_log.len()).unwrap_or(0),
            snap.submissions,
            snap.reply_sent,
            embed_url()
        );
        painter.text(
            egui::pos2(status.min.x + 10.0, status.center().y),
            egui::Align2::LEFT_CENTER,
            status_text,
            egui::FontId::monospace(11.0),
            egui::Color32::from_rgb(148, 163, 184),
        );
    }

    /* ======================= native picking ======================= */

    fn handle_pick_input(&mut self, ctx: &egui::Context) {
        if !self.picking {
            return;
        }
        if ctx.input(|input| input.key_pressed(egui::Key::Escape)) {
            self.cancel_pick();
            return;
        }
        let Some(pointer) = ctx.input(|input| input.pointer.interact_pos()) else {
            return;
        };
        self.pick_hover = self.registry.pick(pointer.x, pointer.y).map(|target| target.id.clone());
        if ctx.input(|input| input.pointer.primary_clicked()) {
            if let Some(target) = self.registry.pick(pointer.x, pointer.y).cloned() {
                self.complete_pick(&target);
            }
        }
    }

    fn complete_pick(&mut self, target: &Target) {
        let bounds = target.bounds;
        let payload = json!({
            "selector": target.path,
            "name": target.label,
            "text": target.id,
            "path": "rust-demo://host-window",
            "route": "rust-demo://host-window",
            "rect": [bounds.x0, bounds.y0, bounds.x1 - bounds.x0, bounds.y1 - bounds.y0],
        });
        let message = json!({ "v": 1, "type": "pick.selected", "payload": payload });
        match self.send_msg(&message) {
            Ok(()) => {
                self.last_pick = Some(payload.clone());
                self.log(format!(
                    "native pick -> host sends pick.selected: selector={} name={}",
                    target.path, target.label
                ));
            }
            Err(error) => self.log(format!("pick.selected failed: {error}")),
        }
        self.selftest.pick_target_id = Some(target.id.clone());
        self.selftest.pick_hit_ok = true;
        self.picking = false;
        self.pick_hover = None;
        if let Ok(mut state) = self.state.lock() {
            state.picking = false;
            self.suppress_seq = state.rect_seq;
        }
        // Wait for the next `ui.rect` (the JS opens the note surface) before showing the webview
        // again, otherwise the old launcher-sized rectangle would flash for one frame.
        self.suppress_show = true;
    }

    fn cancel_pick(&mut self) {
        let _ = self.send_msg(&json!({ "v": 1, "type": "pick.cancel", "payload": {} }));
        self.picking = false;
        self.pick_hover = None;
        if let Ok(mut state) = self.state.lock() {
            state.picking = false;
        }
        self.suppress_show = false;
        if let Some(webview) = &self.webview {
            let _ = webview.set_visible(true);
            self.webview_visible = true;
        }
        self.log("native pick cancelled (Esc)");
    }

    /* ======================= demo automation (for screenshots only) ======================= */

    fn advance_demo(&mut self) {
        if self.args.self_test || self.finished {
            return;
        }
        let snap = snapshot(&self.state);
        let now = Instant::now();

        if !self.demo_pick_done
            && self.args.demo_pick_after.is_some()
            && snap.surface_mode
            && snap.visible == Some(Surface::Launcher)
        {
            if self.demo_pick_at.is_none() {
                let delay = Duration::from_secs(self.args.demo_pick_after.unwrap_or(0));
                self.demo_pick_at = Some(now + delay);
                println!("[real-ui][demo] will send programmatic pick.selected in {delay:?}");
            }
            if self.demo_pick_at.is_some_and(|at| now >= at) {
                self.demo_pick_done = true;
                if let Some(target) = self.registry.get("canvas.export").cloned() {
                    self.complete_pick(&target);
                }
            }
        }

        if !self.demo_submit_done
            && self.args.demo_submit_after.is_some()
            && snap.visible == Some(Surface::Note)
            && self.applied.map(|(surface, _)| surface) == Some(Surface::Note)
        {
            if self.demo_submit_at.is_none() {
                let delay = Duration::from_secs(self.args.demo_submit_after.unwrap_or(0));
                self.demo_submit_at = Some(now + delay);
                println!("[real-ui][demo] will programmatically fill + submit the JS note dialog in {delay:?}");
            }
            if self.demo_submit_at.is_some_and(|at| now >= at) {
                self.demo_submit_done = true;
                match self.eval_js(JS_FILL_AND_SUBMIT) {
                    Ok(()) => println!("[real-ui][demo] note dialog filled + submit button clicked (DOM programmatic)"),
                    Err(error) => println!("[real-ui][demo] fill/submit failed: {error}"),
                }
            }
        }

        if !self.demo_panel_done
            && self.args.demo_panel_after.is_some()
            && snapshot(&self.state).reply_sent
            && self.applied.map(|(surface, _)| surface) == Some(Surface::Launcher)
        {
            if self.demo_panel_at.is_none() {
                let delay = Duration::from_secs(self.args.demo_panel_after.unwrap_or(0));
                self.demo_panel_at = Some(now + delay);
                println!("[real-ui][demo] will open the 💬 panel in {delay:?}");
            }
            if self.demo_panel_at.is_some_and(|at| now >= at) {
                self.demo_panel_done = true;
                match self.eval_js(JS_OPEN_PANEL) {
                    Ok(()) => println!("[real-ui][demo] launcher 💬 clicked (DOM programmatic) -> panel surface"),
                    Err(error) => println!("[real-ui][demo] panel click failed: {error}"),
                }
            }
        }
    }

    /* ======================= self-test ======================= */

    fn probe_state(&self) -> Option<String> {
        let snap = snapshot(&self.state);
        Some(format!(
            "bridge={} attached={} ready={} config={} surface_mode={} rect_seq={} visible={:?} picking={} focus={} submissions={} reply={} phase={}",
            snap.bridge_available,
            snap.attached,
            snap.ready,
            snap.config_sent,
            snap.surface_mode,
            snap.rect_seq,
            snap.visible,
            snap.picking,
            snap.focus_count,
            snap.submissions,
            snap.reply_sent,
            self.selftest.phase.label()
        ))
    }

    fn advance_selftest(&mut self) {
        if !self.selftest.active || self.finished || self.selftest.phase == TestPhase::Done {
            return;
        }
        self.print_new_ipc();
        let snap = snapshot(&self.state);
        let mut next: Option<TestPhase> = None;

        match self.selftest.phase {
            TestPhase::WaitBridge => {
                if snap.bridge_available {
                    self.selftest.check(
                        "embed_page_loaded_and_pokechat_available",
                        true,
                        format!("GET {} loaded and window.PokeChat.attachHost() is available", embed_url()),
                    );
                    next = Some(TestPhase::WaitReady);
                }
            }
            TestPhase::WaitReady => {
                if snap.ready {
                    self.selftest.check(
                        "ui_ready_received",
                        true,
                        "attachHost() -> ui.ready over window.ipc.postMessage",
                    );
                    next = Some(TestPhase::WaitSurfaceMode);
                }
            }
            TestPhase::WaitSurfaceMode => {
                let host_h = self.sent_viewport.map(|(_, h)| h).unwrap_or(0.0);
                let launcher_fresh = snap.launcher.is_some_and(|rect| {
                    rect.visible
                        && (rect.w - 164.0).abs() < 20.0
                        && (rect.h - 40.0).abs() < 12.0
                        && (rect.y - (host_h - 120.0)).abs() < 6.0
                });
                if snap.surface_mode && snap.resend_done && snap.js_state.is_some() && launcher_fresh {
                    self.selftest.check(
                        "config_viewport_sent",
                        snap.config_sent,
                        format!(
                            "host -> JS config viewport={:?} dpr={:.3}",
                            self.sent_viewport, self.scale
                        ),
                    );
                    self.selftest.check(
                        "js_surface_mode_enabled",
                        snap.surface_mode,
                        "config.viewport -> enableSurfaceMode() (html.pc-surface-mode)",
                    );
                    let host_submit_mode = snap
                        .js_state
                        .as_ref()
                        .map(|state| {
                            state.get("mode").and_then(Value::as_str) == Some("host")
                                && state.get("hasBackend").and_then(Value::as_bool) == Some(false)
                        })
                        .unwrap_or(false);
                    self.selftest.check(
                        "js_host_submit_mode",
                        host_submit_mode,
                        format!(
                            "PokeChat.state()={} => mode=host & hasBackend=false, so the JS emits submit to the host (pre-init + autodetect=0 workaround)",
                            snap.js_state
                                .as_ref()
                                .map(|state| state.to_string())
                                .unwrap_or_else(|| "<missing>".to_owned())
                        ),
                    );
                    let launcher = snap.launcher.unwrap_or_default();
                    self.selftest.check(
                        "ui_rect_launcher_received",
                        (launcher.w - 164.0).abs() < 20.0
                            && (launcher.h - 40.0).abs() < 12.0
                            && (launcher.y - (host_h - 120.0)).abs() < 6.0,
                        format!(
                            "ui.rect surface=launcher rect=[{:.0},{:.0},{:.0},{:.0}] visible={} (host viewport {:.0}x{:.0}: x=16, y=H-120, 164x40)",
                            launcher.x, launcher.y, launcher.w, launcher.h, launcher.visible,
                            self.sent_viewport.map(|(w, _)| w).unwrap_or(0.0), host_h
                        ),
                    );
                    self.check_webview_bounds("launcher", launcher, "webview_bounds_launcher");
                    match self.eval_js(JS_PICK_BUTTON_CLICK) {
                        Ok(()) => {
                            self.log("self-test: clicked 🎯 in launcher (programmatic DOM click) -> pick.start expected");
                            next = Some(TestPhase::WaitPickStart);
                        }
                        Err(error) => self.fail_selftest(&format!("click 🎯 failed: {error}")),
                    }
                }
            }
            TestPhase::WaitPickStart => {
                if snap.picking {
                    self.selftest.check(
                        "pick_start_received",
                        true,
                        "JS 🎯 -> pick.start: host hides WebView and takes mouse input",
                    );
                    next = Some(TestPhase::VerifyHidden);
                }
            }
            TestPhase::VerifyHidden => {
                let expected = self.applied.map(|(_, rect)| rect).or_else(|| {
                    snap.launcher
                        .map(|rect| physical_rect(&rect, self.scale))
                });
                if let Some(expected) = expected {
                    if let Some(host) = self.host {
                        let result = probe::probe(host, expected);
                        let hidden = result
                            .matching_child
                            .as_ref()
                            .is_some_and(|child| !child.visible);
                        if hidden {
                            self.selftest.check(
                                "webview_hidden_on_pick",
                                true,
                                "Win32 child window for the panel is hidden while the host is picking",
                            );
                            // Simulate the native click the user would do: the same code path as a
                            // real pointer click, but resolved programmatically from the Registry.
                            let target = self
                                .registry
                                .get("canvas.export")
                                .cloned()
                                .or_else(|| self.registry.targets().first().cloned());
                            match target {
                                Some(target) => {
                                    self.selftest.pick_target_id = Some(target.id.clone());
                                    self.selftest.pick_hit_ok = true;
                                    self.complete_pick(&target);
                                    next = Some(TestPhase::WaitNote);
                                }
                                None => self.fail_selftest("registry has no targets to pick"),
                            }
                        }
                    }
                }
            }
            TestPhase::WaitNote => {
                if snap.visible == Some(Surface::Note)
                    && self.applied.map(|(surface, _)| surface) == Some(Surface::Note)
                {
                    self.selftest.check(
                        "pick_selected_opened_note_surface",
                        true,
                        format!(
                            "host -> JS pick.selected target={:?}; JS opened the original note dialog and sent ui.rect surface=note",
                            self.selftest.pick_target_id
                        ),
                    );
                    let note = snap.note.unwrap_or_default();
                    self.selftest.check(
                        "ui_rect_note_received",
                        note.visible && note.w > 100.0 && note.h > 100.0,
                        format!(
                            "ui.rect surface=note rect=[{:.0},{:.0},{:.0},{:.0}] visible={}",
                            note.x, note.y, note.w, note.h, note.visible
                        ),
                    );
                    self.check_webview_bounds("note", note, "webview_bounds_note");
                    self.selftest.check(
                        "ui_focus_note_received",
                        snap.focus_count > 0,
                        format!("JS ui.focus count={}", snap.focus_count),
                    );
                    let state = self.state.clone();
                    match self.eval_js_cb(JS_FILL_AND_SUBMIT, move |value| {
                        let parsed = serde_json::from_str::<String>(&value)
                            .ok()
                            .unwrap_or(value);
                        println!("[real-ui] fill+submit script result: {parsed}");
                        if let Ok(mut state) = state.lock() {
                            state.submit_script_result = Some(parsed);
                        }
                    }) {
                        Ok(()) => {
                            self.log("self-test: filled note textarea + clicked send (programmatic DOM) -> submit expected");
                            next = Some(TestPhase::WaitSubmit);
                        }
                        Err(error) => self.fail_selftest(&format!("fill+submit failed: {error}")),
                    }
                }
            }
            TestPhase::WaitSubmit => {
                if let Some(result) = snap.submit_script_result.as_deref() {
                    if !result.contains("submit-dispatched") {
                        self.fail_selftest(&format!(
                            "JS fill+submit script did not dispatch a submit: {result}"
                        ));
                        return;
                    }
                }
                if snap.submissions > 0 && snap.reply_sent {
                    self.selftest.check(
                        "submit_received_by_host",
                        true,
                        format!(
                            "JS -> host submit with {} item(s); host wrote {}",
                            snap.submissions,
                            self.selftest
                                .submitted_file
                                .as_ref()
                                .map(|path| path.display().to_string())
                                .unwrap_or_else(|| "<missing>".to_owned())
                        ),
                    );
                    let file_ok = self
                        .selftest
                        .submitted_file
                        .as_ref()
                        .is_some_and(|path| path.is_file());
                    self.selftest.check(
                        "submit_persisted_to_target_dir",
                        file_ok,
                        "JSON written under rust/pokechat-webview/target/real-ui-demo/submissions/ (repo data/ untouched)",
                    );
                    self.selftest.check(
                        "reply_sync_sent",
                        true,
                        "host -> JS reply.sync items[].conclusion=\"（Rust demo）已收到反馈\"",
                    );
                    next = Some(TestPhase::WaitLauncherAfterSubmit);
                }
            }
            TestPhase::WaitLauncherAfterSubmit => {
                if snap.visible == Some(Surface::Launcher)
                    && self.applied.map(|(surface, _)| surface) == Some(Surface::Launcher)
                {
                    match self.eval_js(JS_OPEN_PANEL) {
                        Ok(()) => {
                            self.log("self-test: clicked 💬 launcher button (programmatic DOM click) -> panel expected");
                            next = Some(TestPhase::WaitPanel);
                        }
                        Err(error) => self.fail_selftest(&format!("open panel failed: {error}")),
                    }
                }
            }
            TestPhase::WaitPanel => {
                if snap.visible == Some(Surface::Panel)
                    && self.applied.map(|(surface, _)| surface) == Some(Surface::Panel)
                {
                    let panel = snap.panel.unwrap_or_default();
                    self.check_webview_bounds("panel", panel, "webview_bounds_panel");
                    let state = self.state.clone();
                    match self.eval_js_cb(JS_READ_PANEL_TEXT, move |text| {
                        if let Ok(mut state) = state.lock() {
                            state.panel_text = Some(text);
                        }
                    }) {
                        Ok(()) => next = Some(TestPhase::ReadPanelDom),
                        Err(error) => self.fail_selftest(&format!("read panel DOM failed: {error}")),
                    }
                }
            }
            TestPhase::ReadPanelDom => {
                let panel_text = self
                    .state
                    .lock()
                    .ok()
                    .and_then(|state| state.panel_text.clone());
                if let Some(text) = panel_text {
                    let ok = text.contains("Rust demo");
                    self.selftest.check(
                        "reply_visible_in_original_js_ui",
                        ok,
                        format!(
                            "💬 panel DOM contains host conclusion: {}",
                            if ok {
                                "yes (\"Rust demo\")"
                            } else {
                                "NO — reply.sync not reflected in the JS conversation panel"
                            }
                        ),
                    );
                    self.selftest.report.info(format!("panel DOM snippet: {}", truncate(&text, 320)));
                    self.selftest.set_phase(TestPhase::Done);
                    self.finish_selftest();
                    return;
                }
            }
            TestPhase::Done => {}
        }

        if self.selftest.timed_out() {
            let detail = self.probe_state().unwrap_or_default();
            self.fail_selftest(&format!(
                "self-test timed out in phase {} after {:?}; state: {detail}",
                self.selftest.phase.label(),
                PHASE_TIMEOUT
            ));
            return;
        }

        if let Some(phase) = next {
            self.selftest.set_phase(phase);
        }
    }

    fn check_webview_bounds(&mut self, surface_name: &str, logical: SurfaceRect, check_name: &str) {
        let Some(host) = self.host else {
            self.selftest.check(check_name, false, "host HWND unavailable");
            return;
        };
        let expected = physical_rect(&logical, self.scale);
        let result = probe::probe(host, expected);
        let matched = result
            .matching_child
            .as_ref()
            .is_some_and(|child| child.visible && child.child_style);
        self.selftest.check(
            check_name,
            matched,
            format!(
                "{surface_name}: expected Win32 rect ({}, {}, {}x{}) (logical {}x{} @ scale {:.3}); child={:?}",
                expected.x,
                expected.y,
                expected.width,
                expected.height,
                logical.w,
                logical.h,
                self.scale,
                result
                    .matching_child
                    .as_ref()
                    .map(|child| (child.class.clone(), child.visible, child.child_style))
            ),
        );
    }

    fn print_new_ipc(&mut self) {
        let pending: Vec<String> = {
            let state = match self.state.lock() {
                Ok(state) => state,
                Err(_) => return,
            };
            if state.ipc_log.len() >= self.printed_ipc {
                state.ipc_log[self.printed_ipc..].to_vec()
            } else {
                state.ipc_log.clone()
            }
        };
        self.printed_ipc = self
            .state
            .lock()
            .map(|state| state.ipc_log.len())
            .unwrap_or(self.printed_ipc);
        for body in pending {
            println!("[real-ui] ipc <- JS: {}", truncate(&body, 300));
        }
    }

    fn fail_selftest(&mut self, reason: &str) {
        if self.finished {
            return;
        }
        eprintln!("[real-ui][self-test] FAIL: {reason}");
        self.selftest.check("self_test_completed", false, reason.to_owned());
        let code = self.selftest.report.finish();
        self.request_finish(code.max(1));
    }

    fn finish_selftest(&mut self) {
        if self.finished {
            return;
        }
        if let Some(snap) = self.probe_state() {
            self.selftest.report.info(snap);
        }
        let code = self.selftest.report.finish();
        self.request_finish(code);
    }

    fn request_finish(&mut self, code: i32) {
        if self.finished {
            return;
        }
        self.finished = true;
        self.exit_code.store(code, Ordering::SeqCst);
        self.egui_ctx
            .send_viewport_cmd(egui::ViewportCommand::Close);
        self.egui_ctx.request_repaint();
    }

    fn heartbeat(&mut self) {
        if self.last_heartbeat.elapsed() < Duration::from_secs(2) {
            return;
        }
        self.last_heartbeat = Instant::now();
        let snap = snapshot(&self.state);
        println!(
            "[real-ui] heartbeat frames={} bridge={} ready={} surface_mode={} visible={:?} applied={:?} webview_visible={} picking={} submit={} reply={}",
            self.frames,
            snap.bridge_available,
            snap.ready,
            snap.surface_mode,
            snap.visible,
            self.applied.map(|(surface, rect)| (surface, rect)),
            self.webview_visible,
            snap.picking,
            snap.submissions,
            snap.reply_sent
        );
    }
}

/* ======================= helpers ======================= */

fn physical_rect(rect: &SurfaceRect, scale: f64) -> ChildRect {
    ChildRect {
        x: (rect.x * scale).round() as i32,
        y: (rect.y * scale).round() as i32,
        width: (rect.w * scale).round().max(0.0) as u32,
        height: (rect.h * scale).round().max(0.0) as u32,
    }
}

fn truncate(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_owned();
    }
    let mut out: String = text.chars().take(max).collect();
    out.push('…');
    out
}

/// Load a system CJK font so the native egui demo can render Chinese labels too.
fn install_cjk_font(ctx: &egui::Context) {
    let candidates = [
        "C:/Windows/Fonts/simhei.ttf",
        "C:/Windows/Fonts/msyh.ttc",
        "C:/Windows/Fonts/Deng.ttf",
    ];
    for path in candidates {
        let Ok(bytes) = std::fs::read(path) else { continue };
        let mut fonts = egui::FontDefinitions::default();
        fonts.font_data.insert(
            "system-cjk".to_owned(),
            Arc::new(egui::FontData::from_owned(bytes)),
        );
        for family in [egui::FontFamily::Proportional, egui::FontFamily::Monospace] {
            fonts
                .families
                .entry(family)
                .or_default()
                .push("system-cjk".to_owned());
        }
        ctx.set_fonts(fonts);
        println!("[real-ui] loaded CJK font for egui: {path}");
        return;
    }
    println!("[real-ui] no CJK font found for egui; native demo text will be latin-only");
}

fn probe_hwnd(window: &winit::window::Window) -> Option<isize> {
    #[cfg(windows)]
    {
        probe::hwnd_of(window)
    }
    #[cfg(not(windows))]
    {
        let _ = window;
        None
    }
}

impl eframe::App for RealUiDemo {
    fn clear_color(&self, _visuals: &egui::Visuals) -> [f32; 4] {
        egui::Color32::from_rgb(13, 17, 23).to_normalized_gamma_f32()
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        self.frames += 1;
        self.heartbeat();
        if self.finished {
            return;
        }
        let ctx = ui.ctx().clone();

        self.lifecycle(&ctx);
        self.apply_surface();
        self.handle_host_actions();
        self.draw_native_ui(ui);
        self.handle_pick_input(&ctx);
        self.advance_demo();
        self.advance_selftest();

        if !self.finished {
            ctx.request_repaint_after(Duration::from_millis(50));
        }
    }
}

fn main() {
    println!("[real-ui] PokeChat real JS UI demo (egui/wgpu host + wry/WebView2 child)");
    println!("[real-ui] page: {EMBED_URL} (default; 可用 POKECHAT_PORT / POKECHAT_EMBED_URL 覆盖)");
    if cfg!(not(windows)) {
        eprintln!("[real-ui] this demo targets Windows (WebView2)");
        std::process::exit(1);
    }

    let args = parse_args();
    if args.self_test {
        println!("[real-ui] mode: --self-test (automated; exit code 0 = all assertions passed)");
    } else if args.demo_pick_after.is_some() {
        println!(
            "[real-ui] mode: scripted demo (pick_after={:?}s submit_after={:?}s panel_after={:?}s)",
            args.demo_pick_after, args.demo_submit_after, args.demo_panel_after
        );
    } else {
        println!(
            "[real-ui] mode: interactive — click 🎯 in the bottom-left launcher, then click a native egui control; Esc cancels"
        );
    }

    let exit_code = Arc::new(AtomicI32::new(0));
    let creator_exit = exit_code.clone();
    let native_options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("PokeChat · real pokechat.js UI in Rust host (egui/wgpu + wry)")
            .with_inner_size([1240.0, 820.0])
            .with_min_inner_size([760.0, 520.0]),
        ..Default::default()
    };
    let result = eframe::run_native(
        "PokeChat real-UI PoC",
        native_options,
        Box::new(move |cc| Ok(Box::new(RealUiDemo::new(cc, args.clone(), creator_exit.clone())))),
    );
    match result {
        Ok(()) => {
            let code = exit_code.load(Ordering::SeqCst);
            println!("[real-ui] eframe exited cleanly (exit_code={code})");
            std::process::exit(code);
        }
        Err(error) => {
            eprintln!("[real-ui] eframe failed: {error}");
            std::process::exit(1);
        }
    }
}
