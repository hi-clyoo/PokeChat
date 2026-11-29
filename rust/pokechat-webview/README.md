# pokechat-webview — wry 子 WebView 叠层 PoC（P0 叠层 + P1 真实 JS UI）

验证 `docs/upgrade-plan.md` §3 / §6.3 里**风险最高**的一个假设：

> 在 Windows 上，`egui/wgpu`（或 `winit`）宿主窗口里叠一个 `wry`（WebView2）子 WebView，
> z-order 和鼠标输入路由是否成立？

**结论：可行（主路径已验证，备选方案不需要启动）。**

- 新增独立 crate `rust/pokechat-webview/`，**不加入 workspace**，不改动 `rust/Cargo.toml`；
  `cd rust && cargo test` 仍然是 9 单元 + 4 集成测试全过。
- `wry 0.58.1` + `winit 0.30.13` 宿主：9 项自动化检查 PASS。
- 可选 feature `egui-host`：`eframe 0.36.2` / `egui 0.36.2` / `wgpu 30.0.2` 宿主 + 同一个
  wry 子 WebView：9 项自动化检查 PASS（wgpu 正常渲染、egui 事件循环不被 WebView2 阻塞）。
- **P1（新）**：`pokechat-webview-real-ui` 加载控制面提供的**真实 `pokechat.js` UI**
  （`http://127.0.0.1:8123/embed.html`，surface 模式），完整跑通
  `ui.ready → config → ui.rect → pick.start → 原生 Registry 拾取 → pick.selected → 原版备注卡
  → submit → 宿主落盘 + reply.sync → 原版 💬 面板显示回复`：**18 项自动化检查 PASS**。
- 视觉证据（手动/脚本模式实拍）：
  - [docs/egui-host-window.png](docs/egui-host-window.png) —— egui(wgpu) 宿主 + wry 子 WebView；
  - [docs/real-js-ui-launcher.png](docs/real-js-ui-launcher.png) —— 原版 JS `launcher` surface 浮在 egui 上；
  - [docs/real-js-ui-note.png](docs/real-js-ui-note.png) —— 原生拾取后原版「组件反馈」备注卡；
  - [docs/real-js-ui-panel.png](docs/real-js-ui-panel.png) —— 原版 💬 对话面板显示宿主 `reply.sync` 回复。

## 环境（本次实测）

| 项 | 值 |
|---|---|
| 系统 | Windows 11 24H2（`build 26100.8328`），会话 1（交互式桌面） |
| Rust | `rustc 1.100.0` / `cargo 1.100.0`，`x86_64-pc-windows-msvc` |
| wry | **0.58.1**（`webview2-com 0.39.1`，MSVC 下静态链接 `WebView2LoaderStatic.lib`） |
| winit | 0.30.13 |
| egui 宿主（可选） | eframe / egui / egui-wgpu 0.36.2，wgpu 30.0.2 |
| Win32 探针 | windows crate 0.62.2 |
| WebView2 Runtime | 158.0.4370.33（Chrome/158、Edge 158；页面 UA 已由自检打印） |
| DPI | 96 DPI / 100% 缩放（高 DPI 未验证，见下文） |
| 控制面（P1 real UI） | `python pokechat.py up --port 8123`，`GET /embed.html` + `/pokechat.js` |

> 首次构建会联网拉取 wry 及其依赖（`cargo fetch` 解析到 511 个 crate，含全平台依赖；
> 实际只编译 Windows 目标）。之后离线可构建（`target/` 已生成）。
>
> P1 的 `real_ui` bin 还通过 path 依赖引用仓库自身的 `pokechat` crate
> （`pokechat = { path = "..", optional = true }`，仅 `egui-host` feature 启用），
> 用于逐帧注册原生控件并从 `Registry` 拾取；`rust/` 本身未改动。

## 文件

```text
rust/pokechat-webview/
├── Cargo.toml                 # 独立 crate；wry/winit/serde_json + 可选 eframe + 可选 pokechat(path)
├── Cargo.lock
├── README.md                  # 本文
├── .gitignore                 # /target/
├── docs/
│   ├── egui-host-window.png   # P0：egui 宿主 + wry 子 WebView 的实拍截图
│   ├── real-js-ui-launcher.png# P1：原版 pokechat.js launcher surface 浮在 egui 上
│   ├── real-js-ui-note.png    # P1：原生拾取后原版备注卡
│   └── real-js-ui-panel.png   # P1：原版 💬 面板显示宿主 reply.sync 回复
└── src/
    ├── lib.rs                 # 内联 HTML/JS、IPC 解析、Win32 探针、PASS/FAIL 报告
    ├── main.rs                # bin: winit 宿主 PoC
    └── bin/
        ├── egui_host.rs       # bin: eframe/egui(wgpu) 宿主 PoC（feature = egui-host）
        └── real_ui.rs         # bin: 真实 pokechat.js UI 演示（feature = egui-host）
```

## 构建

```powershell
# 只验 winit 宿主（默认 feature，不编译 eframe/wgpu）
cargo check --manifest-path rust/pokechat-webview/Cargo.toml

# 编译全部 3 个 bin（含 egui 宿主、真实 JS UI 演示）
cargo build --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host
```

## 运行

### 1) winit 宿主（最小原型）

```powershell
# 交互模式：窗口里是 wry 子 WebView；点页面里的按钮，控制台打印 IPC；关窗退出
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --bin pokechat-webview-poc

# 自动化自检：自己点按钮、跑 Win32 探针、打印 PASS/FAIL、退出码 0/1
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --bin pokechat-webview-poc -- --self-test
```

### 2) egui / wgpu 宿主（叠层风险目标）

```powershell
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host `
    --bin pokechat-webview-egui-poc

cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host `
    --bin pokechat-webview-egui-poc -- --self-test
```

- 交互模式：左侧是 egui/wgpu 画的说明、原生按钮和计数；右侧橙色区域是 wry 子 WebView。
  - 点 egui 原生按钮（在 WebView 矩形**外**）→ 只有 egui 记数，说明矩形外输入仍归宿主。
  - 点 WebView 里的按钮（在 WebView 矩形**内**）→ 只有 WebView/原生 IPC 记数，egui 收不到。
  - 这正是「面板化 WebView + 拾取态隐藏 WebView」设计（§3.2）成立的前提。
- `--self-test`：自动执行同样的 IPC 往返 + Win32 探针，不依赖人工。

### 3) 真实 `pokechat.js` UI 演示（P1，需要控制面在跑着：默认 8123）

先确认控制面：`GET http://127.0.0.1:8123/embed.html` 返回 200。
没跑的话在仓库根目录执行 `python pokechat.py up --port 8123`（daemon 别 kill）。

> **端口可配**：同一台机器可能已有别的 PokeChat 实例占着 8123（例如其它项目的
> `devtools/pokechat`），这时用 `python pokechat.py up --port 8127` 起控制面，再给 demo 设置
> 环境变量 `POKECHAT_PORT=8127`（或完整 URL `POKECHAT_EMBED_URL=http://127.0.0.1:8127/embed.html?autodetect=0`）。
> 默认仍为 8123。

```powershell
# 交互模式：原版 JS UI 浮在 egui 宿主上；点 launcher 的 🎯 → 在 egui 里点一个原生控件
# → 原版备注卡 → 输入 → 发送 → 宿主落盘 + reply.sync → 💬 面板能看到回复；Esc 取消拾取
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host `
    --bin pokechat-webview-real-ui

# 自动化自检：18 项断言，退出码 0/1（DOM 点击是程序化触发，见"已知限制"）
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host `
    --bin pokechat-webview-real-ui -- --self-test

# 截图/演示脚本（仅用于产出 docs/ 截图，会走完整的 pick → note → submit → panel）
cargo run --manifest-path rust/pokechat-webview/Cargo.toml --features egui-host `
    --bin pokechat-webview-real-ui -- --demo-pick-after 6 --demo-submit-after 5 --demo-panel-after 4
```

宿主行为（`src/bin/real_ui.rs`）：

1. `with_url("http://127.0.0.1:8123/embed.html?autodetect=0")` 创建子 WebView（透明尝试失败，
   当前用与 egui 清屏色一致的深色底，见「已知限制」）；
2. 轮询 `window.PokeChat` → 先 `PokeChat.init({enabled:true})`（纯本地 host 模式）→ 再注入
   `window.PokeChat.attachHost({send: msg => window.ipc.postMessage(JSON.stringify(msg))})`；
3. 收到 `ui.ready` 后下发 `config {viewport:[宿主窗口逻辑宽,高], devicePixelRatio, directSend:true}`；
   JS 进入 surface 模式后，宿主再补发一次 `config` 强制 JS 按宿主窗口坐标系重算 `ui.rect`；
4. 收到 `ui.rect` → 逻辑坐标 × `scale_factor` → `WebView::set_bounds`（physical），`visible:false` 时隐藏；
5. `pick.start` → 隐藏 WebView，进入原生拾取；宿主每帧把 egui 控件注册进
   `pokechat::Registry`，点击时 `Registry::pick`（面积最小命中）→ 回 `pick.selected`
   （selector/name/text/route/rect）→ JS 打开原版备注卡；
6. `submit` → 写入 `target/real-ui-demo/submissions/<ts>.json`（**不写仓库 `data/`**）→
   回 `reply.sync {items:[{..., conclusion:"（Rust demo）已收到反馈"}]}`；
7. `ui.focus` → `WebView::focus()` 让备注卡输入框能收键盘；
8. 自检/截图脚本会在 note 面板出现后程序化填备注、点发送、点 💬，并断言原版 💬 面板 DOM
   里出现宿主回复。

## 真实 JS UI 自检（P1，18 项）

| # | 检查项 | 实测结果 |
|---|---|---|
| 1 | `embed_page_loaded_and_pokechat_available` | `GET /embed.html?autodetect=0` 加载，`window.PokeChat.attachHost` 可用 |
| 2 | `ui_ready_received` | `attachHost()` → `ui.ready` 经 `window.ipc.postMessage` 到达 Rust |
| 3 | `config_viewport_sent` | `config viewport=[1240,820] dpr=1.000` 发送成功 |
| 4 | `js_surface_mode_enabled` | JS `html.pc-surface-mode` 生效（surface 模式） |
| 5 | `js_host_submit_mode` | `PokeChat.state()={"mode":"host","hasBackend":false,...}` → submit 走宿主 |
| 6 | `ui_rect_launcher_received` | `ui.rect surface=launcher rect=[16,700,164,40] visible=true`（H-120、左下） |
| 7 | `webview_bounds_launcher` | Win32 `WRY_WEBVIEW` 子窗口实际 rect = (16,700,164x40)，可见 |
| 8 | `pick_start_received` | 程序化点 🎯 → `pick.start` → 宿主隐藏 WebView |
| 9 | `webview_hidden_on_pick` | 拾取态 WebView 子窗口 `IsWindowVisible=false` |
| 10 | `pick_selected_opened_note_surface` | 宿主 `pick.selected` → JS 原版备注卡 → `ui.rect surface=note` |
| 11 | `ui_rect_note_received` | `ui.rect surface=note rect=[284,180,672,460]` |
| 12 | `webview_bounds_note` | 子窗口 rect 跟随 note（672x460 @ scale 1.000） |
| 13 | `ui_focus_note_received` | `ui.focus`×2 → `WebView::focus()` |
| 14 | `submit_received_by_host` | JS `{type:"submit"}` 到达 Rust（items: Export/导出按钮/备注…） |
| 15 | `submit_persisted_to_target_dir` | `target/real-ui-demo/submissions/*.json` 写入成功 |
| 16 | `reply_sync_sent` | 宿主回 `reply.sync`，conclusion=「（Rust demo）已收到反馈」 |
| 17 | `webview_bounds_panel` | `ui.rect surface=panel rect=[179,103,883,615]` 精确生效 |
| 18 | `reply_visible_in_original_js_ui` | 原版 💬 面板 DOM 文本包含宿主 conclusion（「已完成 1」+ AI 回复） |

关键日志：

```text
[real-ui] ui.rect launcher logical=(16, 700, 164x40) -> win32 physical=(16, 700, 164x40)
[real-ui] JS pick.start -> WebView hidden, native pick mode ON (click a native widget)
[real-ui] native pick -> host sends pick.selected: selector=canvas > Export button name=导出按钮
[real-ui] ui.rect note logical=(284, 180, 672x460) -> win32 physical=(284, 180, 672x460)
[real-ui] JS -> host submit: 1 item(s)
[real-ui] submit persisted to ...\target\real-ui-demo\submissions\20261126-...-rust-000.json
[real-ui] host -> JS reply.sync with conclusion="（Rust demo）已收到反馈"
[real-ui] ui.rect panel logical=(179, 103, 883x615) -> win32 physical=(179, 103, 883x615)
[pass] reply_visible_in_original_js_ui — 💬 panel DOM contains host conclusion: yes ("Rust demo")
POC RESULT: PASS (18 checks, 0 failed)
```

截图（脚本模式 `--demo-pick-after/--demo-submit-after/--demo-panel-after`，
窗口临时置顶后 `System.Drawing` 抓屏；DOM 点击为程序化）：

- `docs/real-js-ui-launcher.png`：原版 launcher（「反馈对话」+ 🎯）浮在 egui/wgpu 宿主左下角；
- `docs/real-js-ui-note.png`：宿主 Registry 拾取「Export button」后打开的原版「组件反馈」备注卡；
- `docs/real-js-ui-panel.png`：发送后宿主 `reply.sync`，原版 💬 面板显示 AI 回复「（Rust demo）已收到反馈」。

### P1 集成发现（需要 pokechat.js / 接入文档跟进）

1. **`attachHost()` 会把 JS 误判为「有 HTTP 后端」**：`attachHost` 内部执行
   `doInit(Object.assign({}, cfg, {bridge}))`，而内部 `cfg` 自带默认
   `apiPrefix:"/api/feedback"`，于是 `explicitBackend=true` → `backend.configured=true` →
   `isHostSubmit()` 为 false → `submit` 事件不会发给宿主，而是 POST 到控制面
   （首次实测确实 POST 出过一条 `data/` pending，已立即清理；现在 demo 用下面的办法绕开）。
   **建议修 `pokechat.js`**：`attachHost` 只传 `{bridge}`（或在 host 模式强制
   `backend.configured=false` / 支持 `transport:"host"`）。当前 demo 的绕法是：
   - URL 加 `?autodetect=0`（JS 自身文档里的调试开关，阻止 init 自动探测 HTTP 后端）；
   - 先 `PokeChat.init({enabled:true})` 建纯本地 UI，再 `attachHost`；
   - 自检里用 `PokeChat.state()` 断言 `mode=host` 且 `hasBackend=false`。
2. **透明背景在本机没有生效**：试过 `with_transparent(true)`（原 Flutter 容器也是透明），
   但 WebView2 158 + Windows 11 上窗口化 controller 仍在页面后面画了不透明白底
   （截图上 launcher 周围是一个白色 164x40 方框）。退而求其次用了与 egui 清屏色一致的
   `with_background_color((13,17,23,255))`；截图里 launcher/note/panel 的深色底与 egui 背景基本融合，
   但**不是真正的玻璃透明**。要真透明需要继续试 WebView2 visual hosting / 分层窗口 / DWM 方案。
   **2026-11-27 更新**：surface 模式下备注卡与 💬 面板已由 `pokechat.js` 改为**实心、贴满容器**
   （方角、无渐变），宿主 WebView2 的不透明背景不再在弹窗周围露出「深色方框」，也没有半透明观感；
   浏览器版仍保持原来的玻璃圆角。代价是宿主里这两个面板是方角；launcher 仍是小矩形
   （周围与 egui 背景色可能有轻微差异），真透明仍待后续方案。

## 自检到底验了什么（9 项，winit 与 egui 宿主同款）

| # | 检查项 | 实测结果 |
|---|---|---|
| 1 | `webview_created` | `WebViewBuilder::build_as_child` 成功，宿主出现 WebView2 子窗口 |
| 2 | `webview_is_ws_child_window` | 子窗口 class `WRY_WEBVIEW`，`WS_CHILD=true`、可见、parent=宿主 HWND |
| 3 | `webview_bounds_position` | Win32 实际窗口 rect 与请求的 rect 完全一致（±2px 容差内） |
| 4 | `input_routing_inside_webview` | `RealChildWindowFromPoint` 在面板内返回 `WRY_WEBVIEW`（不是宿主） |
| 5 | `input_routing_outside_webview` | 面板外返回宿主 HWND（`Window Class`） |
| 6 | `webview_bounds_reposition_after_set_bounds` | `WebView::set_bounds()` 移动面板后，Win32 子窗口 rect 立即跟随 |
| 7 | `ipc_js_to_native` | JS `window.ipc.postMessage(...)` → Rust `with_ipc_handler` 收到 `poc.click` |
| 8 | `ipc_native_to_js_roundtrip` | Rust `evaluate_script` 写页面 + `evaluate_script_with_callback` 读回成功 |
| 9 | `host_event_loop_alive` | winit：1.20s 内处理 6 个 200ms 定时事件；egui：11 帧 wgpu 渲染，均未被 WebView2 阻塞 |

关键输出片段（winit 宿主，自检日志）：

```text
[host] wry WebView created (WebView2 child window) in 216ms, panel rect (40, 40, 900x620)
[info] host child windows: 5 (recursive)
[info]   child hwnd=0x61162 class="WRY_WEBVIEW"        visible=true WS_CHILD=true parent=0x9105C screen_rect=(215,224,1051,796) size=836x572
[info]   child hwnd=...     class="Chrome_WidgetWin_0" visible=true WS_CHILD=true parent=0x61162 ...
[info]   child hwnd=...     class="Chrome_WidgetWin_1" visible=true WS_CHILD=true parent=...  ...
[info]   child hwnd=...     class="Chrome_RenderWidgetHostHWND" ...
[info]   child hwnd=...     class="Intermediate D3D Window" ...
[info] RealChildWindowFromPoint(host, inside=(495, 349)) -> HWND=... class="WRY_WEBVIEW" (descendant=true)
[info] RealChildWindowFromPoint(host, outside=(2, 698))  -> HWND=... class="Window Class" (host_itself=true)
[pass] ipc_js_to_native — received 1 poc.click message(s)
[pass] ipc_native_to_js_roundtrip — wrote "native-echo-ok/42", read back Some("\"native-echo-ok/42\"")
[pass] host_event_loop_alive — 6 timer events / 1.20s elapsed
POC RESULT: PASS (9 checks, 0 failed)
```

egui/wgpu 宿主：

```text
[egui-host] wry WebView created over the egui (wgpu) host window in 199ms
[info] host HWND=... dpi=96 client=1180x800 ...
[info]   child hwnd=... class="WRY_WEBVIEW" WS_CHILD=true parent=<egui host HWND> size=614x752
[pass] webview_created_over_egui
[pass] webview_is_ws_child_window — ... paints above the egui/wgpu surface
[pass] egui_host_loop_alive — 11 egui frames rendered (wgpu) / 11 host-loop heartbeats ...
POC RESULT: PASS (9 checks, 0 failed)
[egui-host] eframe exited cleanly (exit_code=0)
```

## 结论明细：z-order / 输入路由 / DPI

### z-order

- `wry` 在 Windows 上用的是**真正的 Win32 子窗口**：direct child `WRY_WEBVIEW`（`WS_CHILD`，
  parent = 宿主窗口 HWND），内部再嵌 `Chrome_WidgetWin_0` → `Chrome_WidgetWin_1` →
  `Chrome_RenderWidgetHostHWND` / `Intermediate D3D Window`。
- Win32 子窗口总是画在**父窗口客户区之上**，所以 WebView 覆盖 wgpu/egui 表面是系统保证，
  不需要 z-order hack；`winit` 宿主与 `eframe/egui(wgpu)` 宿主的观测一致。
- 反面结论同样重要：**宿主无法把 egui 内容画到 WebView 之上**（除非 WebView 设透明/隐藏，
  或改用离屏渲染合成）；布局上只能让 WebView 占据自己的矩形。
- 截图证据：`docs/egui-host-window.png`（同一窗口内左右两套 UI 同时可见）。

### 输入路由

- 鼠标在 WebView 子窗口矩形内：Windows 命中测试返回 `WRY_WEBVIEW`，事件归 WebView2，
  winit/egui 收不到（透明背景只解决绘制、不解决输入，与 §3.2 判断一致）。
- 矩形外：命中宿主窗口，egui/winit 正常收事件。
- 因此设计里的两条硬性要求被实测确认：
  1. 必须**面板化** WebView（每个浮钮/备注卡/IM 面板占自己的小矩形），不能全屏透明覆盖；
  2. 进入拾取态时必须**隐藏全部 WebView**，把鼠标交还原生层。
- 本 PoC 未做点击穿透（不需要），也没有把多个 WebView 叠加验证。

### DPI

- 本机 96 DPI / 100% 缩放：`GetDpiForWindow(host)=96`、页面 `devicePixelRatio=1.0`，
  用 **Physical 像素** `set_bounds` 精确生效。
- 高 DPI（125%/150%、混合 DPI 多显示器）**未验证**；代码按 `window.scale_factor()`
  计算面板边距/尺寸，但需要在实机上复测（尤其 `WM_DPICHANGED` 后重设 bounds）。

## 已验证 / 未验证

已验证：

- [x] `wry 0.58.1` + `winit 0.30.13`：子 WebView 创建、定位、移动/缩放（`set_bounds`）。
- [x] `wry 0.58.1` + `eframe/egui 0.36.2 (wgpu 30.0.2)`：共存，egui 正常渲染、事件循环不阻塞。
- [x] JS → 原生：页面按钮 `window.ipc.postMessage(JSON)` → `with_ipc_handler`。
- [x] 原生 → JS：`evaluate_script` + `evaluate_script_with_callback` 读回。
- [x] z-order / 输入归属的 Win32 级证据（子窗口枚举 + `RealChildWindowFromPoint`）。
- [x] 优雅关闭（`ViewportCommand::Close` + drop WebView）后无 Chromium 报错。
- [x] 96 DPI / 100% 缩放。
- [x] 独立 crate 不影响原有 `rust/`（`cargo test` 9+4 通过）。
- [x] **P1：真实 `pokechat.js` UI** 在 wry 子 WebView 中加载（`/embed.html`），surface 模式
      `launcher/note/panel` 三段式 + 宿主坐标 `ui.rect` 全部生效。
- [x] **P1：完整桥闭环**：`ui.ready → config → ui.rect → pick.start → 宿主 Registry 拾取 →
      pick.selected → 原版备注卡 → submit → 宿主落盘 → reply.sync → 原版 💬 面板显示回复`。
- [x] **P1：原生拾取高亮**：宿主每帧注册 egui 控件，拾取时 hover 绿色描边、点击命中最小面积；
      Win32 探针确认拾取态 WebView 已隐藏。
- [x] **P1：submit 落盘不污染仓库**：写 `rust/pokechat-webview/target/real-ui-demo/submissions/`，
      实测 `data/` 目录无新增。

未验证（不要当成结论）：

- [ ] **真实鼠标点击**：自检/截图脚本用 `evaluate_script` / DOM `.click()` 触发同一套 JS handler；
      未注入 OS 级 `SendInput`（自动化会话不适合抢用户鼠标）。Win32 命中归属有探针证据，
      但「人手点 🎯 再点原生控件」的端到端点击未自动化。交互模式支持人手实测（窗口已可交互）。
- [ ] 高 DPI / 多显示器 / `WM_DPICHANGED` 重排。
- [ ] 透明 WebView：实测 `with_transparent(true)` 在本机失败（见「已知限制」），当前是深色底色兜底。
- [ ] 多 WebView 同时存在（多面板）与每个 WebView 的内存/进程开销。
- [ ] 真实键盘输入/IME 进 WebView 备注卡（`ui.focus` 已调用 `WebView::focus`，但自动化未注入按键）。
- [ ] 无 WebView2 Runtime 的机器（错误路径只打印提示，未做降级/安装引导）。
- [ ] 其他平台（crate 是 Windows PoC；wry API 跨平台但未验证）。
- [ ] 打包分发（本次静态链接 `WebView2LoaderStatic.lib`，运行依赖系统 WebView2 Runtime）。

## 已知限制 / 风险

1. **WebView 创建阻塞宿主线程约 200–250ms**（本次实测：winit 207–216ms，egui 199–253ms）。
   调用发生在窗口创建/首帧阶段，会造成启动期一次可感知卡顿。生产实现建议：
   窗口先显示，首帧后再创建 WebView；或复用/预热 WebView2 environment。
2. 鼠标无法穿透 WebView 矩形（Windows 子窗口输入语义），所以「拾取态隐藏 WebView」是硬约束，
   不是可选优化。P1 demo 也依赖这一点：`pick.start` 后隐藏 WebView 才能点原生控件。
3. **透明背景在本机不生效（P1 实测）**：`with_transparent(true)` 时 WebView2 仍在页面后面画
   不透明白底（截图可见 launcher 周围 164x40 白框）。当前退而求其次用
   `with_background_color((13,17,23,255))`（与 egui 清屏色一致）——截图里视觉基本融合，
   但不是真玻璃透明。若必须真透明，需要继续验证 WebView2 visual hosting / `WS_EX_LAYERED`
   分层窗口 / DWM 合成方案，或改用独立透明置顶窗口 + 点击穿透的备选架构。
4. **`pokechat.js` 的 `attachHost()` 会误设 HTTP 后端**（见 P1 集成发现）：不修 JS 的话
   `submit` 会走 HTTP 而不是宿主。当前 demo 用 `?autodetect=0` + 先 `init({enabled:true})`
   再 `attachHost` 绕开；接入文档需要写明，或由 JS 侧修复。
5. **`submit` 回复链路依赖宿主及时回 `reply.sync`**：JS 的 `status` 是内存态，宿主不应在
   reply 后再触发 HTTP `refreshStatus()`（当前纯本地 host 模式不会轮询，正好成立）；
   若以后同时配了 HTTP 后端，需要设计两者的优先级。
6. `Intermediate D3D Window` 的 rect 在 `set_bounds` 后可能滞后一帧（自检里能看到旧尺寸残留），
   但顶层 `WRY_WEBVIEW` 的 rect/命中已即时更新，不影响输入与布局。
7. 在 `eframe::App::new()`（eframe 启动回调内）创建 WebView 可行，但属于阻塞式初始化；
   若改为异步/延迟创建，要处理 eframe/winit 回调重入。
8. 直接 `std::process::exit` 强杀进程时 Chromium 会打印
   `Failed to unregister class Chrome_WidgetWin_0. Error = 1412`（仅日志噪音）；
   自检/截图脚本退出时会出现（脚本用强杀），功能无影响；正常关窗退出无此报错。
9. P1 截图是**脚本模式**产出的：pick → note → submit → panel 的 DOM 点击均为程序化触发，
   用于在无人值守下稳定复现界面；人手交互请用无参数交互模式。

## 若主路径失败的备选方案（本次未启用）

按 §6.3 备注：**独立透明置顶窗口 + 按 JS 上报矩形动态开关点击穿透**
（`WS_EX_LAYERED | WS_EX_TRANSPARENT`，配合 `SetWindowRgn` 或轮询命中测试）。
本 PoC 主路径已验证通过，不需要走该分支；保留此段作为目标机异常时的兜底说明。

## 下一步建议

1. **修 `pokechat.js` 的 `attachHost()` 后端误判**（最高优先，影响 Flutter/Rust 两端宿主提交）：
   - 方案 A：`attachHost` 内部 `doInit({ bridge: bridge, enabled: true })`，不要 `Object.assign`
     内部 `cfg`（否则默认 `apiPrefix` 会让 `explicitBackend=true`）；
   - 方案 B：host 模式显式 `backend.configured=false`，或实现 `transport:"host"` 分支；
   - 补一条测试：`attachHost` 后 `PokeChat.state().hasBackend === false`，点发送产生
     `{type:"submit"}` 而不是 HTTP POST。
2. 抽 `PokeOverlay` 胶囊封装（宿主侧约 300–400 行）：`new(&window)` + `set_panel_rect(surface, rect)`
   + `ipc` 回调 + `hide_all()/show(surface)`；把真实 JS UI demo 里的 surface/rect/pick/submit/reply
   逻辑固化下来（当前 `real_ui.rs` 就是它的原型）。
3. 桥协议对齐 §3.3 NDJSON（`ui.ready` / `ui.rect` / `pick.start` / `pick.selected` / `submit`），
   并用本地假 JS 页面做 `window.pokechatBridge` 抽象层的无头测试。
4. 拾取态继续打磨：原生 hover 高亮与 JS 主题 token 映射、右键/Esc 取消、
   `pick.cancel` 后 WebView 恢复时序（当前 demo 已能工作，但样式简单）。
5. 透明/玻璃效果专项：验证 WebView2 visual hosting（`CoreWebView2CompositionController`）或
   分层窗口方案；决定"深色底兜底"是否可接受（会直接影响原版 JS UI 的玻璃观感）。
6. 真实输入验证：人手点击 🎯 → 原生控件、键盘/IME 输入备注、`WebView::focus` 与 egui 焦点切换。
7. 多 WebView（浮钮/备注卡/IM 各一个）vs 单容器 surface 模式的取舍，量化每个 WebView
   的内存/进程开销；单容器模式的 `ui.rect` 重排/动画要防抖。
8. 高 DPI / 多显示器验证；WebView 延迟创建与崩溃恢复（WebView2 进程异常退出）。
