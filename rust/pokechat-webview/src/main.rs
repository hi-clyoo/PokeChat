//! `pokechat-webview-poc` — minimal `winit` host + `wry` (WebView2) child webview.
//!
//! Run with `--self-test` for the automated proof (creates the window + webview, drives a
//! programmatic button click over the IPC bridge, probes Win32 z-order/input routing, prints a
//! PASS/FAIL report and exits). Run without arguments for the interactive version (a human can
//! click the button and watch the native log).
//!
//! Build/run:
//! ```text
//! cargo run --manifest-path rust/pokechat-webview/Cargo.toml --bin pokechat-webview-poc -- --self-test
//! ```

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use winit::application::ApplicationHandler;
use winit::dpi::LogicalSize;
use winit::event::WindowEvent;
use winit::event_loop::{ActiveEventLoop, ControlFlow, EventLoop};
use winit::window::{Window, WindowId};
use wry::{WebView, WebViewBuilder};

use pokechat_webview::{
    parse_ipc, set_echo_js, ChildRect, IpcEvent, PocState, Report, CLICK_JS, ECHO_MARKER,
    POC_HTML, READ_ECHO_JS,
};

const TICK_INTERVAL: Duration = Duration::from_millis(200);
const SELFTEST_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Debug)]
enum UserEvent {
    Tick,
}

/// Set to `true` by the CLI flag; kept in the state machine so the same binary serves both modes.
struct App {
    window: Option<Window>,
    webview: Option<WebView>,
    state: Arc<Mutex<PocState>>,
    selftest: bool,
    started: Instant,
    last_heartbeat: Instant,
    ticks: u64,
    printed_ipc: usize,
    latest_rect: Option<ChildRect>,
    moved_rect: Option<ChildRect>,
    moved_probe_at: Option<Instant>,
    probe_stage: ProbeStage,
    initial_probe: Option<Report>,
    exit_code: i32,
    finished: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProbeStage {
    Idle,
    AwaitEcho,
    AwaitMovedBounds,
}

impl App {
    fn new(selftest: bool) -> Self {
        Self {
            window: None,
            webview: None,
            state: Arc::new(Mutex::new(PocState::default())),
            selftest,
            started: Instant::now(),
            last_heartbeat: Instant::now(),
            ticks: 0,
            printed_ipc: 0,
            latest_rect: None,
            moved_rect: None,
            moved_probe_at: None,
            probe_stage: ProbeStage::Idle,
            initial_probe: None,
            exit_code: 0,
            finished: false,
        }
    }

    fn print_new_ipc(&mut self) {
        let pending: Vec<String> = {
            let state = self.state.lock().expect("state lock");
            state.ipc_log[self.printed_ipc.min(state.ipc_log.len())..].to_vec()
        };
        for body in pending {
            println!("[host] ipc <- JS: {body}");
            self.printed_ipc += 1;
        }
    }

    fn drain_state(&mut self) -> (Option<serde_json::Value>, u64, Option<String>) {
        let mut state = self.state.lock().expect("state lock");
        let ready = state.ready_info.clone();
        let clicks = state.clicks_received;
        let echo = state.echo_readback.clone();
        if state.ipc_log.len() < self.printed_ipc {
            // defensive: log was rotated, re-sync the cursor
            state.ipc_log.clear();
            self.printed_ipc = 0;
        }
        (ready, clicks, echo)
    }

    fn advance_selftest(&mut self, event_loop: &ActiveEventLoop) {
        if !self.selftest || self.finished {
            return;
        }
        self.print_new_ipc();
        let (ready, clicks, echo) = self.drain_state();

        // 1. page reported ready -> fire a programmatic click that walks the exact same JS
        //    listener as a real mouse click, then postMessage to the host.
        if ready.is_some() && !self.state.lock().expect("state lock").click_sent {
            self.state.lock().expect("state lock").click_sent = true;
            println!("[host] ui.ready received -> evaluate_script(click poc-btn) (JS -> native)");
            if let Some(webview) = &self.webview {
                match webview.evaluate_script(CLICK_JS) {
                    Ok(()) => println!("[host] evaluate_script(click) dispatched"),
                    Err(error) => {
                        eprintln!("[host] evaluate_script(click) failed: {error}");
                        self.abort_with(1);
                    }
                }
            }
        }

        // 2. click IPC arrived -> write marker from native into the page and read it back.
        if clicks > 0 && !self.state.lock().expect("state lock").echo_sent {
            self.state.lock().expect("state lock").echo_sent = true;
            println!("[host] poc.click received (clicks={clicks}) -> evaluate_script(setNativeEcho)");
            if let Some(webview) = &self.webview {
                if let Err(error) = webview.evaluate_script(&set_echo_js(ECHO_MARKER)) {
                    eprintln!("[host] evaluate_script(setNativeEcho) failed: {error}");
                    self.abort_with(1);
                } else {
                    let state = self.state.clone();
                    let result = webview.evaluate_script_with_callback(READ_ECHO_JS, move |value| {
                        if let Ok(mut state) = state.lock() {
                            state.echo_readback = Some(value);
                        }
                    });
                    if let Err(error) = result {
                        eprintln!("[host] evaluate_script_with_callback failed: {error}");
                        self.abort_with(1);
                    }
                }
            }
        }

        // 3. native -> JS -> native round-trip observed -> run the Win32 probe.
        if echo.is_some() && self.probe_stage == ProbeStage::AwaitEcho {
            println!("[host] native -> JS readback: {}", echo.as_deref().unwrap_or("<none>"));
            self.probe_stage = ProbeStage::AwaitMovedBounds;
            self.run_initial_probe(event_loop);
        }

        if self.probe_stage == ProbeStage::AwaitMovedBounds {
            self.run_moved_probe_and_finish(event_loop);
        }
    }

    fn run_initial_probe(&mut self, _event_loop: &ActiveEventLoop) {
        let Some(window) = self.window.as_ref() else {
            self.abort_with(1);
            return;
        };
        let Some(webview) = self.webview.as_ref() else {
            self.abort_with(1);
            return;
        };
        let Some(rect) = self.latest_rect else {
            self.abort_with(1);
            return;
        };
        let Some(host) = probe_host(window) else {
            eprintln!("[host] could not read host HWND from winit window");
            self.abort_with(1);
            return;
        };

        let mut report = Report::default();
        report.info(format!(
            "host: winit window + wry child webview; scale_factor={:.3}; requested panel rect {}",
            window.scale_factor(),
            rect
        ));
        let ready = self.state.lock().expect("state lock").ready_info.clone();
        if let Some(ready) = &ready {
            report.info(format!("page ui.ready payload: {ready}"));
        }
        let ping = Instant::now();
        let initial = pokechat_webview::probe::probe(host, rect);
        report.info(format!(
            "initial probe took {:?}; children={}",
            ping.elapsed(),
            initial.children.len()
        ));
        for line in initial.evidence() {
            report.info(line);
        }

        report.check(
            "webview_created",
            self.webview.is_some(),
            "WebViewBuilder::build_as_child succeeded and a WebView2 child window exists after ui.ready",
        );
        report.check(
            "webview_is_ws_child_window",
            initial
                .matching_child
                .as_ref()
                .is_some_and(|child| child.child_style && child.visible),
            "the panel-sized host child is a visible WS_CHILD window (Win32 composites child windows above the parent's client area => webview paints above egui/winit content)",
        );
        report.check(
            "webview_bounds_position",
            initial.matching_child.is_some(),
            format!(
                "Win32 child-window screen rect matches requested rect {} (client origin {:?})",
                rect, initial.client_origin
            ),
        );
        report.check(
            "input_routing_inside_webview",
            initial.inside_hit != host && initial.inside_hit != 0 && initial.is_descendant(initial.inside_hit),
            format!(
                "RealChildWindowFromPoint inside the panel returns child HWND 0x{:X} ({:?}) => mouse input over the panel is owned by the WebView, the host does NOT receive it",
                initial.inside_hit, initial.inside_hit_class
            ),
        );
        report.check(
            "input_routing_outside_webview",
            initial.outside_hit == host,
            format!(
                "RealChildWindowFromPoint outside the panel returns the host HWND 0x{:X} ({:?}) => mouse input outside panels stays with the host (pick mode can take over)",
                initial.outside_hit, initial.outside_hit_class
            ),
        );

        self.initial_probe = Some(report);

        // Move/resize the panel: this is the operation the JS `ui.rect` bridge will drive.
        let moved = rect.shifted(37, 23, -64, -48);
        match webview.set_bounds(moved.to_wry()) {
            Ok(()) => {
                println!("[host] moved webview panel {} -> {}", rect, moved);
                self.latest_rect = Some(moved);
                self.moved_rect = Some(moved);
                // wait one tick so WebView2 can apply the new controller bounds
                self.moved_probe_at = Some(Instant::now() + TICK_INTERVAL);
            }
            Err(error) => {
                eprintln!("[host] webview.set_bounds failed: {error}");
                self.abort_with(1);
            }
        }
    }

    fn run_moved_probe_and_finish(&mut self, event_loop: &ActiveEventLoop) {
        if let Some(at) = self.moved_probe_at {
            if Instant::now() < at {
                return;
            }
        }
        let Some(window) = self.window.as_ref() else {
            self.abort_with(1);
            return;
        };
        let Some(host) = probe_host(window) else {
            self.abort_with(1);
            return;
        };
        let Some(moved) = self.moved_rect else {
            self.abort_with(1);
            return;
        };
        let Some(mut report) = self.initial_probe.take() else {
            self.abort_with(1);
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

        let ready = self.state.lock().expect("state lock").ready_info.clone();
        let echo = self.state.lock().expect("state lock").echo_readback.clone();
        let clicks = self.state.lock().expect("state lock").clicks_received;
        let heartbeats = self.state.lock().expect("state lock").heartbeats;

        report.check(
            "ipc_js_to_native",
            clicks >= 1,
            format!(
                "JS button click handler -> window.ipc.postMessage -> with_ipc_handler: received {clicks} poc.click message(s) (programmatic click via evaluate_script; a real mouse click is the same JS path)",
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
            "host_event_loop_alive",
            heartbeats >= 3 && self.started.elapsed() > Duration::from_millis(300),
            format!(
                "{heartbeats} timer-driven user events (200ms tick) processed while the webview was alive, {:?} elapsed (host loop was not blocked)",
                self.started.elapsed()
            ),
        );
        if let Some(ready) = &ready {
            let dpr = ready.get("dpr").cloned();
            let ua = ready.get("ua").cloned();
            report.info(format!("WebView2 page dpr={dpr:?} ua={ua:?}"));
        }
        report.info(format!(
            "DPI: GetDpiForWindow(host)={} winit scale_factor={:.3}",
            moved_probe.dpi,
            window.scale_factor()
        ));

        self.exit_code = report.finish();
        self.finished = true;
        // Drop the webview before the host window goes away (child HWND must outlive nothing).
        self.webview = None;
        self.window = None;
        event_loop.exit();
    }

    fn abort_with(&mut self, code: i32) {
        self.exit_code = code;
        self.finished = true;
        self.webview = None;
        self.window = None;
    }

    fn on_tick(&mut self, event_loop: &ActiveEventLoop) {
        self.ticks += 1;
        {
            let mut state = self.state.lock().expect("state lock");
            state.heartbeats += 1;
        }
        if self.selftest {
            if !self.finished
                && self.probe_stage == ProbeStage::AwaitEcho
                && self.started.elapsed() > SELFTEST_TIMEOUT
            {
                eprintln!(
                    "[host] self-test timeout after {:?}: ready={:?} clicks={:?} echo={:?}",
                    self.started.elapsed(),
                    self.state.lock().expect("state lock").ready_info,
                    self.state.lock().expect("state lock").clicks_received,
                    self.state.lock().expect("state lock").echo_readback,
                );
                self.abort_with(1);
            }
            self.advance_selftest(event_loop);
            return;
        }

        if self.last_heartbeat.elapsed() >= Duration::from_secs(1) {
            self.last_heartbeat = Instant::now();
            let state = self.state.lock().expect("state lock");
            println!(
                "[host] heartbeat tick={} ipc_clicks={} ready={} (manual mode: click the button in the webview; close the window to exit)",
                self.ticks,
                state.clicks_received,
                state.ready_info.is_some(),
            );
        }
        self.print_new_ipc();
    }
}

impl ApplicationHandler<UserEvent> for App {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.window.is_some() {
            return;
        }
        let window = match event_loop.create_window(
            Window::default_attributes()
                .with_title("PokeChat · wry child WebView PoC (winit host)")
                .with_inner_size(LogicalSize::new(980.0, 700.0))
                .with_min_inner_size(LogicalSize::new(420.0, 320.0)),
        ) {
            Ok(window) => window,
            Err(error) => {
                eprintln!("[host] failed to create winit window: {error}");
                self.abort_with(1);
                event_loop.exit();
                return;
            }
        };

        let inner = window.inner_size();
        let scale = window.scale_factor();
        let rect = ChildRect::panel(inner.width, inner.height, scale);

        println!(
            "[host] creating wry child webview over winit window: inner_size={}x{} scale={:.3} panel_rect={}",
            inner.width, inner.height, scale, rect
        );

        let state = self.state.clone();
        let builder = WebViewBuilder::new()
            .with_html(POC_HTML)
            .with_ipc_handler(move |request| {
                let body = request.body().to_owned();
                let mut state = state.lock().expect("state lock");
                state.push_ipc(&body);
                match parse_ipc(&body) {
                    IpcEvent::Ready(payload) => state.ready_info = Some(payload),
                    IpcEvent::Click { .. } => state.clicks_received += 1,
                    IpcEvent::Other(_) => {}
                }
            })
            .with_bounds(rect.to_wry());

        let build_start = Instant::now();
        match builder.build_as_child(&window) {
            Ok(webview) => {
                println!(
                    "[host] wry WebView created (WebView2 child window) in {:?}, panel rect {}",
                    build_start.elapsed(),
                    rect
                );
                self.webview = Some(webview);
                self.latest_rect = Some(rect);
                if self.selftest {
                    self.probe_stage = ProbeStage::AwaitEcho;
                }
            }
            Err(error) => {
                eprintln!(
                    "\n[host] FAILED to create wry WebView after {:?}: {error}",
                    build_start.elapsed()
                );
                eprintln!(
                    "[host] possible causes: WebView2 Runtime missing (https://developer.microsoft.com/microsoft-edge/webview2/), \
                     no interactive desktop session, or WebView2LoaderStatic.lib link failure"
                );
                self.abort_with(1);
                event_loop.exit();
                return;
            }
        }
        self.window = Some(window);
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, _window_id: WindowId, event: WindowEvent) {
        match event {
            WindowEvent::CloseRequested => {
                self.webview = None;
                event_loop.exit();
            }
            WindowEvent::Resized(size) => {
                // During the automated probe the panel rect is controlled by the self-test itself;
                // an OS resize arriving mid-probe must not clobber the bounds being measured.
                if self.selftest && self.moved_rect.is_some() {
                    return;
                }
                if let (Some(window), Some(webview)) = (self.window.as_ref(), self.webview.as_ref()) {
                    let rect = ChildRect::panel(size.width, size.height, window.scale_factor());
                    if let Err(error) = webview.set_bounds(rect.to_wry()) {
                        eprintln!("[host] set_bounds on resize failed: {error}");
                    } else {
                        self.latest_rect = Some(rect);
                    }
                }
            }
            WindowEvent::Destroyed => {
                self.webview = None;
            }
            _ => {}
        }
    }

    fn user_event(&mut self, event_loop: &ActiveEventLoop, event: UserEvent) {
        match event {
            UserEvent::Tick => self.on_tick(event_loop),
        }
    }

    fn exiting(&mut self, _event_loop: &ActiveEventLoop) {
        // Make sure the WebView2 controller is torn down before the host window is destroyed.
        self.webview = None;
    }
}

fn probe_host(window: &Window) -> Option<isize> {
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

fn main() {
    println!("[host] pokechat-webview-poc (winit + wry child WebView)");
    let selftest = std::env::args().any(|arg| arg == "--self-test");
    println!(
        "[host] mode: {}",
        if selftest {
            "--self-test (automated: click button via JS, probe z-order/input, exit with code)"
        } else {
            "manual (click the button in the webview; close the window to exit)"
        }
    );

    let event_loop = match EventLoop::<UserEvent>::with_user_event().build() {
        Ok(event_loop) => event_loop,
        Err(error) => {
            eprintln!("[host] failed to create winit event loop: {error}");
            std::process::exit(1);
        }
    };
    event_loop.set_control_flow(ControlFlow::Wait);

    // A plain timer thread: if these ticks keep arriving while the WebView2 child is alive, the
    // host event loop was not blocked by the webview.
    let ticker = event_loop.create_proxy();
    std::thread::spawn(move || loop {
        std::thread::sleep(TICK_INTERVAL);
        if ticker.send_event(UserEvent::Tick).is_err() {
            break;
        }
    });

    let mut app = App::new(selftest);
    let run_result = event_loop.run_app(&mut app);
    if let Err(error) = run_result {
        eprintln!("[host] winit event loop error: {error}");
        std::process::exit(1);
    }
    std::process::exit(app.exit_code);
}
