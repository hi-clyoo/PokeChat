//! Shared plumbing for the `pokechat-webview` PoC binaries.
//!
//! Two binaries live in this crate:
//!
//! * `pokechat-webview-poc` — plain `winit` host window + `wry` (WebView2) child webview.
//! * `pokechat-webview-egui-poc` — `eframe`/`egui` (wgpu renderer) host window + the same
//!   `wry` child webview (enabled by the `egui-host` cargo feature).
//!
//! Both share the inline HTML page, the IPC bridge parsing and the Win32 probe that measures
//! z-order / input-routing facts without a human looking at the screen.
//!
//! The probe answers the questions that gate the "UI 单源" PoC:
//!
//! 1. can a `wry` child webview be created and positioned over a native host window?
//! 2. does `window.ipc.postMessage()` from JS reach the Rust host, and back?
//! 3. does the host event loop keep running while the webview is alive?
//! 4. which window owns mouse input inside the webview rectangle vs. outside it
//!    (`RealChildWindowFromPoint`), and is the webview a real `WS_CHILD` window
//!    (i.e. always painted above the parent's client area)?

use serde_json::Value;

/// The inline page loaded by the PoC webview.
///
/// Deliberately dependency-free (no network, no assets): a button, a counter, a native-echo
/// span, a visible IPC log and a `window.pokechatPoc` bridge object used by the self-test.
pub const POC_HTML: &str = r#"<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PokeChat · wry child WebView PoC</title>
<style>
  html, body { margin: 0; padding: 0; height: 100%; font-family: "Segoe UI", system-ui, sans-serif; background: #fff7ed; color: #1c1917; }
  body { display: flex; flex-direction: column; gap: 10px; padding: 14px; box-sizing: border-box; }
  h1 { font-size: 16px; margin: 0; color: #c2410c; }
  p { margin: 0; font-size: 12px; line-height: 1.5; }
  button { align-self: flex-start; font-size: 14px; padding: 8px 16px; border-radius: 8px; border: 1px solid #ea580c; background: #f97316; color: #fff; cursor: pointer; }
  button:active { transform: translateY(1px); }
  code { background: #ffedd5; padding: 1px 4px; border-radius: 4px; font-size: 11px; }
  #native-echo { font-weight: 600; color: #15803d; }
  #ipc-log { font-size: 11px; color: #57534e; max-height: 96px; overflow: auto; background: #fff; border: 1px solid #fed7aa; border-radius: 6px; padding: 6px; white-space: pre-wrap; }
</style>
</head>
<body>
  <h1>PokeChat · wry 子 WebView PoC</h1>
  <p>这段 UI 跑在 <code>wry</code> 创建的子 WebView（Windows 上是 WebView2）里。点击按钮会通过 <code>window.ipc.postMessage</code> 把 JSON 发给 Rust 宿主。</p>
  <button id="poc-btn">点我 → 发 IPC 消息给原生</button>
  <p>原生收到次数：<b id="native-count">0</b>　|　原生回写：<span id="native-echo">(waiting)</span></p>
  <div id="ipc-log">boot: page script running</div>
<script>
(function () {
  var logEl = document.getElementById('ipc-log');
  function log(message) {
    if (!logEl) return;
    logEl.textContent = message + "\n" + logEl.textContent;
  }
  var btn = document.getElementById('poc-btn');
  var clicks = 0;
  function send(payload) { window.ipc.postMessage(JSON.stringify(payload)); }
  btn.addEventListener('click', function () {
    clicks += 1;
    document.getElementById('native-count').textContent = String(clicks);
    send({ v: 1, type: 'poc.click', clicks: clicks, t: Date.now() });
    log('JS → native: poc.click clicks=' + clicks);
  });
  function rectOf(el) {
    var r = el.getBoundingClientRect();
    return { x: r.x, y: r.y, w: r.width, h: r.height };
  }
  window.pokechatPoc = {
    setNativeEcho: function (value) {
      document.getElementById('native-echo').textContent = String(value);
      log('native → JS: ' + String(value));
    },
    info: function () {
      return {
        dpr: window.devicePixelRatio,
        url: location.href,
        ua: navigator.userAgent,
        size: { w: window.innerWidth, h: window.innerHeight },
        button: rectOf(btn)
      };
    }
  };
  send({ v: 1, type: 'ui.ready', payload: window.pokechatPoc.info() });
  window.addEventListener('focus', function () { log('window focus'); });
  document.addEventListener('mousedown', function (e) { log('mousedown @ ' + e.clientX + ',' + e.clientY); });
})();
</script>
</body>
</html>
"#;

/// Programmatic click used by the automated self-test. This exercises exactly the same JS
/// listener as a real mouse click (the Windows-level click is not injectable in CI/agent runs).
pub const CLICK_JS: &str = "document.getElementById('poc-btn').click();";

/// Read back the value the native side wrote into the page (proves native → JS works).
pub const READ_ECHO_JS: &str = "document.getElementById('native-echo').textContent";

/// Build the JS snippet that writes `echo` into the page through the injected bridge object.
pub fn set_echo_js(echo: &str) -> String {
    format!(
        "window.pokechatPoc.setNativeEcho({});",
        serde_json::to_string(echo).expect("string always serializes")
    )
}

/// The value the self-test writes from native to JS and then reads back.
pub const ECHO_MARKER: &str = "native-echo-ok/42";

/// A parsed IPC message sent by the page (`window.ipc.postMessage(JSON.stringify(...))`).
#[derive(Debug, Clone)]
pub enum IpcEvent {
    /// Page script finished booting and reported its viewport/DPR/button rect.
    Ready(Value),
    /// The PoC button was clicked (real or programmatic).
    Click { clicks: u64 },
    /// Anything else; raw JSON body kept for logging.
    Other(String),
}

/// Parse one IPC body. Never panics; unparseable bodies become [`IpcEvent::Other`].
pub fn parse_ipc(body: &str) -> IpcEvent {
    match serde_json::from_str::<Value>(body) {
        Ok(value) => match value.get("type").and_then(Value::as_str) {
            Some("ui.ready") => IpcEvent::Ready(value.get("payload").cloned().unwrap_or(Value::Null)),
            Some("poc.click") => IpcEvent::Click {
                clicks: value.get("clicks").and_then(Value::as_u64).unwrap_or(0),
            },
            _ => IpcEvent::Other(body.to_owned()),
        },
        Err(error) => IpcEvent::Other(format!("<invalid JSON: {error}> {body}")),
    }
}

/// Mutable bridge/self-test state shared between the webview IPC callback and the host loop.
#[derive(Debug, Default)]
pub struct PocState {
    /// Every IPC body received, for the report.
    pub ipc_log: Vec<String>,
    /// Set once the page reported `ui.ready`; carries its viewport/DPR/button info.
    pub ready_info: Option<Value>,
    /// Number of `poc.click` messages received from the page.
    pub clicks_received: u64,
    /// Whether the host already asked the page for a (programmatic) click.
    pub click_sent: bool,
    /// Whether the host already wrote the echo marker into the page.
    pub echo_sent: bool,
    /// Raw result of reading the echo marker back out of the page.
    pub echo_readback: Option<String>,
    /// Host event-loop heartbeats observed while the webview was alive.
    pub heartbeats: u64,
}

impl PocState {
    /// Record an IPC body, keeping the log bounded.
    pub fn push_ipc(&mut self, body: &str) {
        if self.ipc_log.len() >= 32 {
            self.ipc_log.remove(0);
        }
        self.ipc_log.push(body.to_owned());
    }

    /// `true` once the native → JS round-trip has been observed.
    pub fn echo_roundtrip_ok(&self) -> bool {
        self.echo_readback
            .as_deref()
            .is_some_and(|value| value.contains(ECHO_MARKER))
    }
}

/// One pass/fail assertion in the final report.
#[derive(Debug, Clone)]
pub struct Check {
    pub name: String,
    pub ok: bool,
    pub detail: String,
}

/// Collects human-readable evidence and pass/fail assertions, then prints and returns an exit code.
#[derive(Debug, Default)]
pub struct Report {
    pub info_lines: Vec<String>,
    pub checks: Vec<Check>,
}

impl Report {
    pub fn info(&mut self, line: impl Into<String>) {
        let line = line.into();
        println!("[info] {line}");
        self.info_lines.push(line);
    }

    pub fn check(&mut self, name: &str, ok: bool, detail: impl Into<String>) {
        let check = Check {
            name: name.to_owned(),
            ok,
            detail: detail.into(),
        };
        println!("[{}] {} — {}", if ok { "pass" } else { "fail" }, check.name, check.detail);
        self.checks.push(check);
    }

    pub fn all_ok(&self) -> bool {
        !self.checks.is_empty() && self.checks.iter().all(|check| check.ok)
    }

    /// Print the report and return the process exit code (0 = all checks passed).
    pub fn finish(&self) -> i32 {
        println!("\n================ wry child-webview PoC report ================");
        for line in &self.info_lines {
            println!("[info] {line}");
        }
        for check in &self.checks {
            println!(
                "[{}] {} — {}",
                if check.ok { "pass" } else { "fail" },
                check.name,
                check.detail
            );
        }
        let failed = self.checks.iter().filter(|check| !check.ok).count();
        println!(
            "POC RESULT: {} ({} checks, {} failed)",
            if self.all_ok() { "PASS" } else { "FAIL" },
            self.checks.len(),
            failed
        );
        if self.all_ok() {
            0
        } else {
            1
        }
    }
}

/// The rectangle the host asks the webview to occupy, in **physical pixels** relative to the
/// host window's client area. The probe uses the same numbers to verify where Win32 actually put
/// the webview child window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChildRect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl ChildRect {
    /// Default panel rect: a margin around the host client area, mimicking a PokeChat panel.
    pub fn panel(host_width: u32, host_height: u32, scale: f64) -> Self {
        let margin = (40.0 * scale).round() as i32;
        let margin = margin.max(8);
        let width = (host_width as i32 - margin * 2).max(120) as u32;
        let height = (host_height as i32 - margin * 2).max(80) as u32;
        Self {
            x: margin,
            y: margin,
            width,
            height,
        }
    }

    /// A moved/resized variant used to prove the host can reposition the panel at runtime
    /// (this is what `ui.rect` from the JS bridge will drive).
    pub fn shifted(&self, dx: i32, dy: i32, dw: i32, dh: i32) -> Self {
        Self {
            x: (self.x + dx).max(0),
            y: (self.y + dy).max(0),
            width: (self.width as i32 + dw).max(60) as u32,
            height: (self.height as i32 + dh).max(40) as u32,
        }
    }

    /// Convert to the `wry::Rect` (`dpi` crate types) accepted by `WebView::set_bounds`.
    pub fn to_wry(self) -> wry::Rect {
        wry::Rect {
            position: wry::dpi::Position::Physical(wry::dpi::PhysicalPosition::new(self.x, self.y)),
            size: wry::dpi::Size::Physical(wry::dpi::PhysicalSize::new(self.width, self.height)),
        }
    }
}

impl std::fmt::Display for ChildRect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "({}, {}, {}x{})", self.x, self.y, self.width, self.height)
    }
}

/// Win32 z-order / input-routing probe.
///
/// Only compiled on Windows (this crate's PoC target). The probe is intentionally read-only:
/// it enumerates child windows, asks user32 which window is at a point and compares the actual
/// webview child-window rect with the rect the host asked for.
#[cfg(windows)]
pub mod probe {
    use std::ffi::c_void;

    use winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows::core::BOOL;
    use windows::Win32::Foundation::{HWND, LPARAM, POINT, RECT};
    use windows::Win32::Graphics::Gdi::ClientToScreen;
    use windows::Win32::UI::HiDpi::GetDpiForWindow;
    use windows::Win32::UI::WindowsAndMessaging::{
        EnumChildWindows, GetClassNameW, GetClientRect, GetParent, GetWindow, GetWindowLongPtrW,
        GetWindowRect, IsWindowVisible, RealChildWindowFromPoint, GWL_STYLE, GW_HWNDNEXT,
        GW_HWNDPREV, WS_CHILD,
    };

    use crate::ChildRect;

    /// Extract the raw `HWND` out of a winit window (raw-window-handle 0.6).
    pub fn hwnd_of(window: &winit::window::Window) -> Option<isize> {
        match window.window_handle().ok()?.as_raw() {
            RawWindowHandle::Win32(handle) => Some(handle.hwnd.get()),
            _ => None,
        }
    }

    fn to_hwnd(raw: isize) -> HWND {
        HWND(raw as *mut c_void)
    }

    fn from_hwnd(hwnd: HWND) -> isize {
        hwnd.0 as isize
    }

    /// One child window of the host, as seen by Win32.
    #[derive(Debug, Clone)]
    pub struct ChildWindow {
        pub hwnd: isize,
        pub class: String,
        pub parent: isize,
        /// Screen coordinates `(left, top, right, bottom)`.
        pub rect: (i32, i32, i32, i32),
        pub visible: bool,
        pub child_style: bool,
        /// Sibling directly above this window in z-order (0 = none).
        pub z_prev: isize,
        /// Sibling directly below this window in z-order (0 = none).
        pub z_next: isize,
    }

    impl ChildWindow {
        pub fn width(&self) -> i32 {
            self.rect.2 - self.rect.0
        }

        pub fn height(&self) -> i32 {
            self.rect.3 - self.rect.1
        }

        pub fn matches(&self, origin: (i32, i32), wanted: ChildRect) -> bool {
            let expected = (
                origin.0 + wanted.x,
                origin.1 + wanted.y,
                origin.0 + wanted.x + wanted.width as i32,
                origin.1 + wanted.y + wanted.height as i32,
            );
            let tol = 2;
            (self.rect.0 - expected.0).abs() <= tol
                && (self.rect.1 - expected.1).abs() <= tol
                && (self.rect.2 - expected.2).abs() <= tol
                && (self.rect.3 - expected.3).abs() <= tol
        }

        pub fn describe(&self) -> String {
            format!(
                "hwnd=0x{:X} class={:?} visible={} WS_CHILD={} parent=0x{:X} screen_rect=({},{},{},{}) size={}x{} z_prev=0x{:X} z_next=0x{:X}",
                self.hwnd,
                self.class,
                self.visible,
                self.child_style,
                self.parent,
                self.rect.0,
                self.rect.1,
                self.rect.2,
                self.rect.3,
                self.width(),
                self.height(),
                self.z_prev,
                self.z_next,
            )
        }
    }

    /// Everything the probe measured for one host window + expected panel rect.
    #[derive(Debug)]
    pub struct ProbeResult {
        pub host: isize,
        pub dpi: u32,
        pub client_size: (u32, u32),
        /// Screen coordinates of the host's client-area top-left corner.
        pub client_origin: (i32, i32),
        pub children: Vec<ChildWindow>,
        pub wanted: ChildRect,
        /// A child window whose rect matches `wanted` (the webview panel), if any.
        pub matching_child: Option<ChildWindow>,
        /// Host-client point used as "inside the webview".
        pub inside_point: (i32, i32),
        /// HWND returned by `RealChildWindowFromPoint(host, inside_point)`.
        pub inside_hit: isize,
        pub inside_hit_class: String,
        /// Host-client point used as "outside the webview".
        pub outside_point: (i32, i32),
        pub outside_hit: isize,
        pub outside_hit_class: String,
    }

    impl ProbeResult {
        /// Is `hwnd` one of the host's descendant child windows (i.e. webview-owned)?
        pub fn is_descendant(&self, hwnd: isize) -> bool {
            self.children.iter().any(|child| child.hwnd == hwnd)
        }

        /// Human-readable evidence lines for the report.
        pub fn evidence(&self) -> Vec<String> {
            let mut lines = Vec::new();
            lines.push(format!(
                "host HWND=0x{:X} dpi={} client={}x{} client_origin=({},{})",
                self.host, self.dpi, self.client_size.0, self.client_size.1, self.client_origin.0, self.client_origin.1
            ));
            lines.push(format!(
                "expected panel rect (host client coords, physical px) = {}",
                self.wanted
            ));
            lines.push(format!("host child windows: {} (recursive)", self.children.len()));
            for child in &self.children {
                lines.push(format!("  child {}", child.describe()));
            }
            lines.push(format!(
                "RealChildWindowFromPoint(host, inside={:?}) -> HWND=0x{:X} class={:?} (descendant={})",
                self.inside_point,
                self.inside_hit,
                self.inside_hit_class,
                self.is_descendant(self.inside_hit)
            ));
            lines.push(format!(
                "RealChildWindowFromPoint(host, outside={:?}) -> HWND=0x{:X} class={:?} (host_itself={})",
                self.outside_point,
                self.outside_hit,
                self.outside_hit_class,
                self.outside_hit == self.host
            ));
            match &self.matching_child {
                Some(child) if child.child_style => lines.push(format!(
                    "panel child matches expected rect: {} (WS_CHILD=true -> child windows are composited above the parent client area)",
                    child.describe()
                )),
                Some(child) => lines.push(format!(
                    "panel child matches expected rect BUT WS_CHILD=false: {}",
                    child.describe()
                )),
                None => lines.push(
                    "no host child window matched the expected panel rect (webview may not be windowed)".to_owned(),
                ),
            }
            lines
        }
    }

    fn class_name(hwnd: HWND) -> String {
        let mut buffer = [0u16; 256];
        let len = unsafe { GetClassNameW(hwnd, &mut buffer) };
        if len <= 0 {
            return "<unknown>".to_owned();
        }
        String::from_utf16_lossy(&buffer[..len as usize])
    }

    fn window_rect(hwnd: HWND) -> (i32, i32, i32, i32) {
        let mut rect = RECT::default();
        match unsafe { GetWindowRect(hwnd, &mut rect) } {
            Ok(()) => (rect.left, rect.top, rect.right, rect.bottom),
            Err(_) => (0, 0, 0, 0),
        }
    }

    fn parent_of(hwnd: HWND) -> isize {
        unsafe { GetParent(hwnd) }.map(from_hwnd).unwrap_or(0)
    }

    fn sibling(hwnd: HWND, command: windows::Win32::UI::WindowsAndMessaging::GET_WINDOW_CMD) -> isize {
        unsafe { GetWindow(hwnd, command) }.map(from_hwnd).unwrap_or(0)
    }

    fn describe_child(hwnd: HWND) -> ChildWindow {
        let style = unsafe { GetWindowLongPtrW(hwnd, GWL_STYLE) } as u32;
        ChildWindow {
            hwnd: from_hwnd(hwnd),
            class: class_name(hwnd),
            parent: parent_of(hwnd),
            rect: window_rect(hwnd),
            visible: unsafe { IsWindowVisible(hwnd) }.as_bool(),
            child_style: style & WS_CHILD.0 != 0,
            z_prev: sibling(hwnd, GW_HWNDPREV),
            z_next: sibling(hwnd, GW_HWNDNEXT),
        }
    }

    unsafe extern "system" fn enum_child_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        // SAFETY: `lparam` is a `&mut Vec<ChildWindow>` owned by `probe()` for the duration of
        // the synchronous EnumChildWindows call.
        let children = unsafe { &mut *(lparam.0 as *mut Vec<ChildWindow>) };
        children.push(describe_child(hwnd));
        BOOL(1)
    }

    fn client_to_screen(host: HWND, point: (i32, i32)) -> (i32, i32) {
        let mut point = POINT {
            x: point.0,
            y: point.1,
        };
        let _ = unsafe { ClientToScreen(host, &mut point) };
        (point.x, point.y)
    }

    fn real_child_hit(host: HWND, client_point: (i32, i32)) -> (isize, String) {
        let point = POINT {
            x: client_point.0,
            y: client_point.1,
        };
        let hwnd = unsafe { RealChildWindowFromPoint(host, point) };
        (from_hwnd(hwnd), class_name(hwnd))
    }

    /// Probe the host's child windows and input routing for the expected panel rect.
    ///
    /// `wanted` is in physical pixels relative to the host client area (same value passed to
    /// `WebView::set_bounds`).
    pub fn probe(host_raw: isize, wanted: ChildRect) -> ProbeResult {
        let host = to_hwnd(host_raw);

        let mut client_rect = RECT::default();
        unsafe { GetClientRect(host, &mut client_rect) }.ok();
        let client_size = (client_rect.right.max(0) as u32, client_rect.bottom.max(0) as u32);
        let client_origin = client_to_screen(host, (0, 0));

        let mut children: Vec<ChildWindow> = Vec::new();
        let _ = unsafe {
            EnumChildWindows(
                Some(host),
                Some(enum_child_proc),
                LPARAM(&mut children as *mut Vec<ChildWindow> as isize),
            )
        };

        let matching_child = children
            .iter()
            .find(|child| child.matches(client_origin, wanted))
            .cloned();

        // Pick probe points: inside = centre of the expected panel, outside = bottom-left
        // corner of the host client area (the panel is always inset by a margin).
        let inside_point = (
            wanted.x + wanted.width as i32 / 2,
            wanted.y + wanted.height as i32 / 2,
        );
        let outside_point = (
            2,
            client_size.1.saturating_sub(2) as i32,
        );
        let (inside_hit, inside_hit_class) = real_child_hit(host, inside_point);
        let (outside_hit, outside_hit_class) = real_child_hit(host, outside_point);

        ProbeResult {
            host: host_raw,
            dpi: unsafe { GetDpiForWindow(host) },
            client_size,
            client_origin,
            children,
            wanted,
            matching_child,
            inside_point,
            inside_hit,
            inside_hit_class,
            outside_point,
            outside_hit,
            outside_hit_class,
        }
    }
}
