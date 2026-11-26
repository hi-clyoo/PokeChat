//! `pokechat-webview-egui-poc` — `eframe`/`egui` (wgpu renderer) host + `wry` child WebView2.
//!
//! This is the "risky" combination from `docs/upgrade-plan.md` §6.3: an egui/wgpu host window
//! with a `wry` WebView2 child window floating above part of it. The winit-only binary
//! (`pokechat-webview-poc`) proves the wry layer; this binary proves the egui/wgpu host does not
//! break the child-window layering (and vice versa: the host still renders and its event loop
//! still runs while the child webview owns part of the window).
//!
//! Build/run (needs the `egui-host` feature):
//! ```text
//! cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host \
//!     --bin pokechat-webview-egui-poc -- --self-test
//! ```

use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use eframe::egui;
use wry::{WebView, WebViewBuilder};

use pokechat_webview::{
    parse_ipc, set_echo_js, ChildRect, IpcEvent, PocState, Report, CLICK_JS, ECHO_MARKER,
    POC_HTML, READ_ECHO_JS,
};

const SELFTEST_TIMEOUT: Duration = Duration::from_secs(90);

struct EguiHost {
    webview: Option<WebView>,
    state: Arc<Mutex<PocState>>,
    host: Option<isize>,
    panel: ChildRect,
    egui_ctx: egui::Context,
    exit_code: Arc<AtomicI32>,
    selftest: bool,
    started: Instant,
    last_heartbeat: Instant,
    printed_ipc: usize,
    egui_frames: u64,
    egui_button_clicks: u64,
    click_requested: bool,
    echo_requested: bool,
    initial_probed: bool,
    moved_rect: Option<ChildRect>,
    moved_probe_at: Option<Instant>,
    report: Option<Report>,
    finished: bool,
}

impl EguiHost {
    fn new(cc: &eframe::CreationContext<'_>, exit_code: Arc<AtomicI32>) -> Self {
        let selftest = std::env::args().any(|arg| arg == "--self-test");
        let egui_ctx = cc.egui_ctx.clone();

        let window = match cc.winit_window() {
            Some(window) => window.clone(),
            None => {
                eprintln!("[egui-host] eframe CreationContext did not expose a winit window");
                std::process::exit(1);
            }
        };

        // eframe's winit window is a normal top-level window; CreateContext can read its HWND.
        let host = probe_hwnd(window.as_ref());
        let inner = window.inner_size();
        let panel = egui_panel(inner.width, inner.height, window.scale_factor());

        let state = Arc::new(Mutex::new(PocState::default()));
        let ipc_state = state.clone();
        let repaint_ctx = egui_ctx.clone();
        let builder = WebViewBuilder::new()
            .with_html(POC_HTML)
            .with_ipc_handler(move |request| {
                let body = request.body().to_owned();
                if let Ok(mut state) = ipc_state.lock() {
                    state.push_ipc(&body);
                    match parse_ipc(&body) {
                        IpcEvent::Ready(payload) => state.ready_info = Some(payload),
                        IpcEvent::Click { .. } => state.clicks_received += 1,
                        IpcEvent::Other(_) => {}
                    }
                }
                // WebView2 IPC arrives on the winit/egui UI thread while it pumps messages;
                // request a repaint so the app's state machine advances promptly.
                repaint_ctx.request_repaint();
            })
            .with_bounds(panel.to_wry());

        println!(
            "[egui-host] creating wry child webview over eframe/wgpu window: inner_size={}x{} scale={:.3} panel_rect={}",
            inner.width,
            inner.height,
            window.scale_factor(),
            panel
        );

        let build_start = Instant::now();
        let webview = match builder.build_as_child(&window) {
            Ok(webview) => {
                println!(
                    "[egui-host] wry WebView created over the egui (wgpu) host window in {:?}",
                    build_start.elapsed()
                );
                Some(webview)
            }
            Err(error) => {
                eprintln!(
                    "\n[egui-host] FAILED to create wry WebView after {:?}: {error}",
                    build_start.elapsed()
                );
                eprintln!(
                    "[egui-host] check WebView2 Runtime availability and an interactive desktop session"
                );
                std::process::exit(1);
            }
        };

        Self {
            webview,
            state,
            host,
            panel,
            egui_ctx,
            exit_code,
            selftest,
            started: Instant::now(),
            last_heartbeat: Instant::now(),
            printed_ipc: 0,
            egui_frames: 0,
            egui_button_clicks: 0,
            click_requested: false,
            echo_requested: false,
            initial_probed: false,
            moved_rect: None,
            moved_probe_at: None,
            report: None,
            finished: false,
        }
    }

    fn print_new_ipc(&mut self) {
        let pending: Vec<String> = {
            let state = self.state.lock().expect("state lock");
            if state.ipc_log.len() >= self.printed_ipc {
                state.ipc_log[self.printed_ipc..].to_vec()
            } else {
                state.ipc_log.clone()
            }
        };
        if !pending.is_empty() {
            self.printed_ipc = self.state.lock().expect("state lock").ipc_log.len();
        }
        for body in pending {
            println!("[egui-host] ipc <- JS: {body}");
        }
    }

    /// Advance the automated self-test from the egui frame callback.
    fn advance(&mut self, ctx: &egui::Context) {
        self.print_new_ipc();
        if !self.selftest || self.finished {
            return;
        }

        let (ready, clicks, echo) = {
            let state = self.state.lock().expect("state lock");
            (
                state.ready_info.clone(),
                state.clicks_received,
                state.echo_readback.clone(),
            )
        };

        if ready.is_some() && !self.click_requested {
            self.click_requested = true;
            println!("[egui-host] ui.ready received -> evaluate_script(click poc-btn)");
            let mut script_error = None;
            if let Some(webview) = &self.webview {
                if let Err(error) = webview.evaluate_script(CLICK_JS) {
                    script_error = Some(format!("evaluate_script(click) failed: {error}"));
                }
            }
            if let Some(error) = script_error {
                self.fail_now(&error);
                return;
            }
        }

        if clicks > 0 && !self.echo_requested {
            self.echo_requested = true;
            self.state.lock().expect("state lock").echo_sent = true;
            println!("[egui-host] poc.click received (clicks={clicks}) -> evaluate_script(setNativeEcho)");
            let mut script_error = None;
            if let Some(webview) = &self.webview {
                if let Err(error) = webview.evaluate_script(&set_echo_js(ECHO_MARKER)) {
                    script_error = Some(format!("evaluate_script(setNativeEcho) failed: {error}"));
                } else {
                    let state = self.state.clone();
                    if let Err(error) = webview.evaluate_script_with_callback(READ_ECHO_JS, move |value| {
                        if let Ok(mut state) = state.lock() {
                            state.echo_readback = Some(value);
                        }
                    }) {
                        script_error = Some(format!("evaluate_script_with_callback failed: {error}"));
                    }
                }
            }
            if let Some(error) = script_error {
                self.fail_now(&error);
                return;
            }
        }

        if echo.is_some() && !self.initial_probed {
            self.initial_probed = true;
            self.run_initial_probe(ctx);
        }

        if self.initial_probed
            && self.moved_probe_at.is_some_and(|at| Instant::now() >= at)
            && !self.finished
        {
            self.run_moved_probe_and_finish();
        }

        if !self.finished && self.started.elapsed() > SELFTEST_TIMEOUT {
            eprintln!("[egui-host] self-test timeout after {:?}", self.started.elapsed());
            self.fail_now("self-test timeout");
        }

        if !self.finished {
            // Keep the egui/wgpu host repainting; also proves the host loop stays alive.
            ctx.request_repaint_after(Duration::from_millis(80));
        }
    }

    fn run_initial_probe(&mut self, _ctx: &egui::Context) {
        let Some(host) = self.host else {
            eprintln!("[egui-host] no host HWND for probe");
            self.fail_now("host HWND unavailable");
            return;
        };
        let Some(webview) = self.webview.as_ref() else {
            self.fail_now("webview missing");
            return;
        };

        let mut report = Report::default();
        report.info(format!(
            "host: eframe/egui (wgpu renderer) top-level window + wry child webview; requested panel rect {}",
            self.panel
        ));
        if let Some(ready) = self.state.lock().expect("state lock").ready_info.clone() {
            report.info(format!("page ui.ready payload: {ready}"));
        }

        let initial = pokechat_webview::probe::probe(host, self.panel);
        for line in initial.evidence() {
            report.info(line);
        }

        report.check(
            "webview_created_over_egui",
            self.webview.is_some(),
            "wry WebView2 child window was created over the eframe/egui wgpu host window",
        );
        report.check(
            "webview_is_ws_child_window",
            initial
                .matching_child
                .as_ref()
                .is_some_and(|child| child.child_style && child.visible),
            "the panel-sized host child is a visible WS_CHILD window; Win32 composites child windows above the parent client area, so the webview paints above the egui/wgpu surface",
        );
        report.check(
            "webview_bounds_position",
            initial.matching_child.is_some(),
            format!(
                "Win32 child-window screen rect matches requested rect {} (client origin {:?})",
                self.panel, initial.client_origin
            ),
        );
        report.check(
            "input_routing_inside_webview",
            initial.inside_hit != host
                && initial.inside_hit != 0
                && initial.is_descendant(initial.inside_hit),
            format!(
                "RealChildWindowFromPoint inside the panel returns child HWND 0x{:X} ({:?}) => mouse input over the panel belongs to WebView2, egui does not get it",
                initial.inside_hit, initial.inside_hit_class
            ),
        );
        report.check(
            "input_routing_outside_webview_stays_egui",
            initial.outside_hit == host,
            format!(
                "RealChildWindowFromPoint outside the panel returns the host HWND 0x{:X} ({:?}) => the rest of the egui window still owns mouse input",
                initial.outside_hit, initial.outside_hit_class
            ),
        );

        // Reposition proof: the JS `ui.rect` bridge will drive exactly this call.
        let moved = self.panel.shifted(31, 17, -56, -40);
        match webview.set_bounds(moved.to_wry()) {
            Ok(()) => {
                println!("[egui-host] moved webview panel {} -> {}", self.panel, moved);
                self.moved_rect = Some(moved);
                self.moved_probe_at = Some(Instant::now() + Duration::from_millis(250));
            }
            Err(error) => {
                eprintln!("[egui-host] webview.set_bounds failed: {error}");
                self.fail_now("set_bounds failed");
            }
        }
        self.report = Some(report);
    }

    fn run_moved_probe_and_finish(&mut self) {
        let Some(host) = self.host else {
            self.fail_now("host HWND unavailable");
            return;
        };
        let Some(moved) = self.moved_rect else {
            self.fail_now("moved rect unavailable");
            return;
        };
        let Some(mut report) = self.report.take() else {
            self.fail_now("initial report unavailable");
            return;
        };

        let moved_probe = pokechat_webview::probe::probe(host, moved);
        for line in moved_probe.evidence() {
            report.info(line);
        }
        report.check(
            "webview_bounds_reposition_after_set_bounds",
            moved_probe.matching_child.is_some(),
            format!("after WebView::set_bounds({moved}) the Win32 child window rect followed the requested rect"),
        );

        let (clicks, echo, heartbeats) = {
            let state = self.state.lock().expect("state lock");
            (
                state.clicks_received,
                state.echo_readback.clone(),
                state.heartbeats,
            )
        };

        report.check(
            "ipc_js_to_native",
            clicks >= 1,
            format!(
                "JS button click handler -> window.ipc.postMessage -> with_ipc_handler: received {clicks} poc.click message(s) (programmatic click via evaluate_script; a real mouse click uses the same JS path)",
            ),
        );
        report.check(
            "ipc_native_to_js_roundtrip",
            echo.as_deref().is_some_and(|value| value.contains(ECHO_MARKER)),
            format!(
                "native evaluate_script wrote {:?}, read it back through evaluate_script_with_callback: {:?}",
                ECHO_MARKER, echo
            ),
        );
        report.check(
            "egui_host_loop_alive",
            self.egui_frames >= 3 && heartbeats >= 3,
            format!(
                "{} egui frames rendered (wgpu) / {heartbeats} host-loop heartbeats while the child webview was alive: the egui event/render loop was not blocked by WebView2",
                self.egui_frames
            ),
        );
        report.info(format!(
            "DPI: GetDpiForWindow(host)={} page devicePixelRatio={:?}",
            moved_probe.dpi,
            self.state
                .lock()
                .expect("state lock")
                .ready_info
                .as_ref()
                .and_then(|value| value.get("dpr"))
                .and_then(|dpr| dpr.as_f64())
        ));

        let exit_code = report.finish();
        println!(
            "[egui-host] self-test finished with exit code {exit_code} (egui frames={}, ipc clicks={clicks})",
            self.egui_frames
        );
        // Ask eframe to close the window so the WebView2 controller and its child HWNDs are torn
        // down gracefully (abrupt process::exit makes Chromium log a class-unregister warning).
        self.finish(exit_code);
    }

    /// Store the exit code and ask eframe to close the host window. `main()` exits with the
    /// stored code once `run_native` returns.
    fn finish(&mut self, code: i32) {
        if self.finished {
            return;
        }
        self.finished = true;
        self.exit_code.store(code, Ordering::SeqCst);
        self.egui_ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        self.egui_ctx.request_repaint();
    }

    fn fail_now(&mut self, reason: &str) {
        if self.finished {
            return;
        }
        eprintln!("[egui-host] FAIL: {reason}");
        let mut report = Report::default();
        report.check("self_test_completed", false, reason.to_owned());
        report.finish();
        self.finish(1);
    }

    fn draw(&mut self, ui: &mut egui::Ui) {
        let ctx = ui.ctx().clone();
        ui.heading("PokeChat · egui/wgpu host + wry child WebView");
        ui.add_space(4.0);
        ui.label(
            "Left side (this text + buttons) is painted by egui/wgpu. \
             The orange panel on the right is a real WebView2 child window created by wry.",
        );
        ui.label(
            "Click target test: this egui button is OUTSIDE the webview rect -> it must receive the click. \
             Clicks inside the webview never reach egui (that is the input-routing trade-off recorded by the probe).",
        );
        ui.add_space(6.0);
        if ui
            .button(format!("egui native button (clicked {}x)", self.egui_button_clicks))
            .clicked()
        {
            self.egui_button_clicks += 1;
        }
        ui.add_space(6.0);
        let (ready, clicks, echo, heartbeats) = {
            let state = self.state.lock().expect("state lock");
            (
                state.ready_info.is_some(),
                state.clicks_received,
                state.echo_readback.clone(),
                state.heartbeats,
            )
        };
        ui.separator();
        ui.label(format!("webview page ready: {ready}"));
        ui.label(format!("JS -> native IPC clicks received: {clicks}"));
        ui.label(format!("native -> JS echo readback: {echo:?}"));
        ui.label(format!(
            "host frames: {} / heartbeats: {heartbeats}",
            self.egui_frames
        ));
        ui.label(format!(
            "webview panel: {} physical px at ({}, {})",
            self.panel.width, self.panel.x, self.panel.y
        ));
        ui.add_space(6.0);
        ui.label("Note: for the interactive demo keep clicking inside the orange area -> WebView2 handles it.");
        ctx.request_repaint_after(Duration::from_millis(80));
    }
}

impl eframe::App for EguiHost {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        self.egui_frames += 1;
        {
            let mut state = self.state.lock().expect("state lock");
            state.heartbeats += 1;
        }
        self.print_new_ipc();
        self.advance(&ui.ctx().clone());
        if !self.finished {
            self.draw(ui);
        } else {
            ui.label("self-test finished");
        }
        if self.last_heartbeat.elapsed() >= Duration::from_secs(2) {
            self.last_heartbeat = Instant::now();
            println!(
                "[egui-host] heartbeat egui_frames={} ipc_clicks={}",
                self.egui_frames,
                self.state.lock().expect("state lock").clicks_received
            );
        }
    }
}

fn probe_hwnd(window: &winit::window::Window) -> Option<isize> {
    #[cfg(windows)]
    {
        pokechat_webview::probe::hwnd_of(window)
    }
    #[cfg(not(windows))]
    {
        let _ = window;
        None
    }
}

/// Panel rect for the egui host: right side of the client area, leaving the left column for egui.
fn egui_panel(width: u32, height: u32, scale: f64) -> ChildRect {
    let margin = ((24.0 * scale) as i32).max(8);
    let x = ((width as f64 * 0.46) as i32).max(margin);
    ChildRect {
        x,
        y: margin,
        width: (width as i32 - x - margin).max(120) as u32,
        height: (height as i32 - margin * 2).max(80) as u32,
    }
}

fn main() {
    println!("[egui-host] pokechat-webview-egui-poc (eframe/egui wgpu host + wry child WebView)");
    if cfg!(not(windows)) {
        eprintln!("[egui-host] this PoC targets Windows (WebView2)");
        std::process::exit(1);
    }

    let native_options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("PokeChat · egui(wgpu) host + wry child WebView PoC")
            .with_inner_size([1180.0, 800.0])
            .with_min_inner_size([720.0, 480.0]),
        ..Default::default()
    };

    let exit_code = Arc::new(AtomicI32::new(0));
    let creator_exit_code = exit_code.clone();
    let result = eframe::run_native(
        "PokeChat egui+wry PoC",
        native_options,
        Box::new(move |cc| Ok(Box::new(EguiHost::new(cc, creator_exit_code.clone())))),
    );
    match result {
        Ok(()) => {
            let code = exit_code.load(Ordering::SeqCst);
            println!("[egui-host] eframe exited cleanly (exit_code={code})");
            std::process::exit(code);
        }
        Err(error) => {
            eprintln!("[egui-host] eframe failed: {error}");
            std::process::exit(1);
        }
    }
}
