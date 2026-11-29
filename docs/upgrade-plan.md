# PokeChat 升级设计：接入方「两次动作、0 配置、100% 原样」

> 目标：任何项目/团队把 PokeChat 拿过去，只需
> ① 在客户端接一行（Web `<script>` / Flutter `builder` / Rust widget），
> ② 在仓库根跑一条 `python pokechat.py up`，
> 点选 → 备注 → AI 处理 → 回复的闭环就和本仓库 100% 一致。
> 配置只在「要偏离默认」时才出现。
>
> **当前状态（2026-11-29 滚动）**：P0 闭环 + UI 单源已完成（Web / Flutter / Rust 三端跑通）；
> CLI 契约（`schema --json` / `--json` / 结构化错误）已完成，**MCP 暂不做**；
> Flutter 原生自绘 UI 已删除（仓库里只剩 JS UI）；
> 未做：多 WebView 三面板常驻、移动端/macOS WebView 后端、Rust `PokeOverlay` 胶囊抽取。

---

## 1. 现状体检（实测）

> 本节是升级**开工前**的快照（2026-11-26），保留作背景；当前实现状态见顶部「当前状态」
> 与 §13 实施进度。

### 1.1 三端接入成本

| | 客户端接入 | 配置面 | AI 闭环 | 现成坑 |
|---|---|---|---|---|
| **Web（JS）** | 1 行 `<script>` + `init()` ✅ 已经很简单 | 只能改代码里的 `init({...})`，没有运行时配置面板 | ❌ 要自己跑 `server.py` + `watch.py` + 手工 Claude Code loop | 默认 `init()` **不是**本地模式（见坑 A）；`server.py` 不支持客户端依赖的 PUT（坑 B）；无截图、CSS 冲突靠 FAQ 手工排查 |
| **Flutter** | pubspec 3 行 + `builder` 5 行 ✅ | 只有 `PokeStore(dataDir:)` / `enabled` 等构造参数 | ❌ 同上，且收件箱目录对不上（坑 C） | example 按文档跑**永远等不到回复**；watch.py 只读硬编码 `flutter/data` |
| **Rust** | 无 UI 层，宿主必须自己写浮窗 ❌ | 无 | ❌ | egui 外壳在 Artilume Studio 仓库里（`crates/lg-ui/src/poke_ui.rs`），本仓库只有数据层 |

### 1.2 四个「拿去就坏」的坑（有代码/数据证据）

**坑 A：Web 端默认 `init()` 不是「本地模式」，而是直接「发送失败」**

- 自 `3c5c174`（支持 Vibe-Astock 接入）起：`var cfg = { endpoint: "", apiPrefix: "/api/feedback" }`，
  且 `hasBackend()` 判断 `!!(cfg.endpoint || cfg.apiPrefix)` → **恒为 true**。
- 结果：`open index.html` 纯前端打开时，点发送会 POST 到 `file:///api/feedback` → 失败 →
  toast「发送失败，请检查反馈服务」。README「方式一：纯前端（零后端）· `open index.html`」
  （第 184 行）这条路径已经失效。
- 且失败后**不落 localStorage**（`sendFeedback` 的 else 分支走不到），用户输入直接丢。

**坑 B：`server.py` 没实现客户端调用的 PUT 接口**

- `pokechat.js` 有 3 处 `PUT /api/feedback/<ts>`（编辑等待中的反馈、保存备注、取消编辑，行 305/335/355），
- `server.py` 只有 `do_GET` / `do_POST` / `do_OPTIONS` → PUT 返回 501，
  客户端 `.catch(function(){})` 静默吞掉 →「编辑反馈备注」功能在开源后端上**静默失效**。

**坑 C：Flutter 的收件箱目录与 `watch.py` 不一致**

- `PokeStore.resolveDefaultDataDir()` 向上找的标记是 `devtools/pokechat/watch.py`（Artilume Studio 的目录布局），
  本仓库根本没有这个路径 → 冷启动落到 `<cwd>/.pokechat/`；
- 而 `flutter/watch.py` 读死 `<flutter>/data/inbox`；
- 证据：仓库里 `flutter/data` 至今不存在（说明按文档跑的 example 从没写出过数据）。
  也就是说 README 的 Flutter 演示流程「写 flutter/data → watch.py 读」实际走不通。

**坑 D：没有 AI 处理端 —— 拿到的只有「收集」，永远「等待调度」**

- `scripts/watch.py` 的设计是「发现新反馈 → 打印 JSON → **退出**」，退出信号交给外部 AI 会话；
- 对方如果没有一个常驻的 Agent 会话（Claude Code / Codex / DSH）按 README 的 prompt 手工编排循环，
  面板永远停在「等待调度」。这是「100% 原样」最大的缺口。

### 1.3 协议已经分叉

Web/Rust 与 Flutter 写出的 JSON **不是同一套字段**：

| | Web / Rust | Flutter |
|---|---|---|
| 主键 | `ts`（`YYYYMMDD-HHMMSS`） | `id`（`YYYYMMDD-HHMMSS-mmm`） |
| 页面 | `path` | `route` |
| 类型 | 无 | `kind: feedback / message` |
| 额外字段 | — | `createdAt`、`image`（截图相对路径）、`rect` |
| 结论 | `conclusion` | `conclusion` |

`rust/README.md` 里「条目 JSON 完全一致」只对 Web/Rust 成立，Flutter 已偏离。
一个统一控制面必须**归一化读取两种 v1**，否则两种客户端共用一个队列时会出问题。

---

## 2. 设计原则

1. **一个控制面 + 一份 UI + 薄宿主适配**：UI 只实现一次（`pokechat.js`，Flutter/Rust 不写界面），
   队列/监听/Agent 只实现一次（Python 单文件，零第三方依赖）；Flutter/Rust 只做 WebView 容器与拾取。
2. **0 配置优先**：端口、数据目录、Agent、主题、样式隔离、后端地址全部自动探测；只有偏离默认才写配置。
3. **协议向后兼容**：现有 `data/*.json`、`data/processing`、`data/done` 与 `conclusion` 语义不动；
   读取侧兼容两套 v1 字段，新写入统一为 v2 归一化字段。
4. **接入即诊断**：`pokechat doctor` 一次列出「哪一步没通、怎么修」，避免「无报错静默失败」这类历史坑。
5. **不改宿主**：客户端只做加法（自动探测、配置面板、Shadow DOM 隔离），不要求宿主改路由/构建/主题。
6. **AI 由用户主动启动**：daemon 不自动跑 Agent、不探测 CLI；处理端是用户在自己 AI 会话里挂
   `pokechat watch`（退出即通知），要常驻才显式 `up --agent`。

---

## 3. 目标架构：JS 单源 UI + 原生宿主薄适配层（核心决策）

**UI 只写一份 —— 就是现在的 `pokechat.js`（浮窗、备注卡、消息、对话记录、队列、主题全部复用）。
Flutter / Rust 不再维护自己的界面，只保留「WebView 容器 + 拾取 + 桥接」三件事。**

```
┌───────────────────────────── 宿主窗口 ─────────────────────────────┐
│                                                                   │
│  宿主层（每端约 300–400 行，仅三件事）                                │
│  ├── 拾取：hover 命中 + 虚线高亮 + 点击 → {selector,name,text,rect}   │
│  ├── WebView 容器：按 JS 上报的矩形摆放 浮钮 / 备注卡 / IM 面板        │
│  └── 桥：pick.start · pick.selected · ui.rect · submit · reply       │
│                                                                   │
│   ┌────────── WebView（唯一 UI 实现 = pokechat.js）──────────┐      │
│   │ 🎯 浮钮 · 备注卡 · 消息 · IM 对话面板 · 队列 · 主题         │      │
│   └──────────────────────────────────────────────────────────┘      │
│                                                                   │
│                        HTTP（同一 dataDir / 同一控制面）              │
└───────────────────────────────┬───────────────────────────────────┘
                                │
                    pokechat.py（serve / watch / agent / doctor / init）
```

### 3.1 三层职责

| 层 | 谁做 | 内容 |
|---|---|---|
| **UI 层（唯一）** | `pokechat.js` | 浮钮、备注卡、消息列表、IM 对话面板、队列、主题、配置引导 |
| **宿主适配层（每端一份）** | Flutter / Rust / 任意 WebView 宿主 | WebView 容器（面板定位）、**拾取**（命中测试 + 高亮）、桥、可选的截图 |
| **控制面（唯一）** | `pokechat.py` | HTTP API、收件箱监听、可选 Agent（`--agent` 显式启用）、doctor、init |

- **Web**：宿主就是浏览器 → `pokechat.js` 直接跑、DOM 拾取，零适配层（现状不变）。
- **Flutter**：`pokechat_host.dart` 里约 1000 行原生 UI（浮钮/备注卡/IM/主题**作废**），
  只保留 `_pickAt`（`BoxHitTestResult` + `Semantics` 命中）和拾取高亮绘制，
  换成 `WebView` 容器 + 桥。
- **Rust**：原计划的 `pokechat-egui`（重写一套 UI）**取消**；复用现有 `Registry` 命中测试 +
  一个 WebView 容器（`wry`）即可。

### 3.2 为什么必须「面板化 WebView」

不能简单地把一个全屏透明 WebView 当覆盖层：多数平台 WebView 会吞掉**整个矩形**的鼠标事件
（透明背景只解决绘制，不解决输入），宿主就永远收不到点击 → 拾取态失效。

所以：

- 浮钮 / 备注卡 / IM 面板各自是一个**小矩形 WebView**（或一个由宿主按需移动到目标矩形的容器）；
- JS 用 `ResizeObserver` 监听自己每个面板的尺寸并上报 `ui.rect`，宿主据此摆放；
- **点 🎯 进入拾取态时，宿主收起全部 WebView**，由原生全屏接管鼠标 → hover/click 命中原生控件；
- 选中后宿主把 `pick.selected` 发回 JS，JS 弹出自己的备注卡（WebView 重新出现）；
- 拖拽：JS 算出新矩形 → 桥告诉宿主 → 宿主移动 WebView（JS 动不了自己的宿主容器）；
- 该模式下 WebView 只负责「画 UI」，**永远不需要点击穿透**，这是方案能跨平台成立的关键。

### 3.3 桥协议（v1，JSON，双向）

JS → 宿主（每行一条 JSON，`[...]` / `{...}` 为占位）：

```ndjson
{"v":1,"type":"ui.ready"}
{"v":1,"type":"ui.rect","surface":"launcher","rect":[x,y,w,h],"visible":true}
{"v":1,"type":"pick.start"}
{"v":1,"type":"pick.cancel"}
{"v":1,"type":"ui.focus","surface":"note"}
{"v":1,"type":"submit","items":[]}
```

宿主 → JS：

```ndjson
{"v":1,"type":"pick.selected","payload":{"selector":"button.primary","name":"保存","text":"保存","rect":[x,y,w,h],"image":"shots/xxx.png"}}
{"v":1,"type":"pick.hover","payload":{}}
{"v":1,"type":"config","payload":{"directSend":true,"theme":"auto","endpoint":"http://127.0.0.1:8123"}}
{"v":1,"type":"reply.sync","payload":{"items":[]}}
```

各平台通道：

| 平台 | WebView | JS ↔ 宿主 |
|---|---|---|
| Windows | WebView2（`wry` / `webview_windows`） | `window.chrome.webview.postMessage` / `message` 事件 |
| macOS / iOS | WKWebView（内置） | `webkit.messageHandlers.pokechat.postMessage` + `evaluateJavaScript` |
| Android | 系统 WebView | `addJavascriptInterface` 或插件 `JavaScriptChannel` |
| Flutter | `webview_flutter` / `webview_windows` / `flutter_inappwebview` | `runJavaScript` + `JavaScriptChannel` 统一封装 |

JS 侧新增 `window.pokechatBridge` 抽象层：**不存在时走原生 DOM 逻辑（浏览器模式，行为完全不变）**。

**Flutter PoC 实测补充（2026-11-26，实现细节以此为准）**：

- `config.payload` 额外携带 `viewport:[w,h]` + `devicePixelRatio`：单容器 WebView 模式下
  JS 拿不到宿主窗口尺寸，而 `ui.rect` 用**宿主窗口坐标**（Flutter 侧 `Positioned.fromRect` 摆放）。
- `pick.selected.payload` 额外带 `route`（页面名）；`image` 目前可为 `null`（截图 P1 接）。
- **单容器模式**：Flutter PoC 用一个可移动 WebView（`PokeOverlay.shared`），按
  `note > panel > launcher` 优先级取可见 surface 的矩形摆放；三面板常驻是 P1。
  **surface 模式已实现（2026-11-26）**：宿主下发 `config.viewport` 后，`pokechat.js` 自动切到
  「容器里只渲染当前 surface、按宿主窗口算宿主坐标」，因此原版 UI 可直接跑在单容器 WebView 里
  （Flutter demo 加载 `http://127.0.0.1:8123/embed.html` 即原版 UI）。
- `reply.sync.payload.items` 是消息数组（`PokeMessage` JSON + `ts`/`path` 别名），
  不是另一套 status；JS 宿主模式按「有 conclusion → done，否则 pending」归类（已实现）。
- 宿主自己响应 `Ctrl+Shift+F` / `Esc`；**JS 在宿主模式必须禁用自身快捷键**（已实现并进浏览器冒烟）。

### 3.4 JS 需要新增的能力（其余不动）

| 能力 | 说明 |
|---|---|
| `mode:"host"` | 检测到 `window.pokechatBridge` 即宿主模式；拾取交给宿主，DOM 拾取不启用 |
| 面板矩形上报 | `ResizeObserver` → `ui.rect`（宿主据此摆 WebView） |
| 拖拽转发 | 现有拖拽逻辑改为「算新矩形 → `ui.rect`」 |
| 数据源可插拔 | `transport: http` 或 `transport: host`；提交/状态轮询/编辑走同一抽象 |
| 配置注入 | 宿主下发 `config`（主题、directSend、服务地址） |
| 截图 | 宿主给 `image` 路径即带上；浏览器模式可选 html2canvas |
| 对外事件 | `onPickStart / onPickResult / onSubmit / onReply`，供宿主与测试用 |

### 3.5 控制面（唯一）

```
pokechat.py（单文件，Python 标准库，无 pip 依赖）
├── serve   HTTP API + 静态 demo
├── watch   收件箱监听（复用 scripts/watch.py 语义，默认主路径）
├── agent   可选：仅 `--agent` 显式启用时用（CLI/API 适配器，见 §5）
├── doctor  全链路自检
└── init    生成配置 + 打印客户端片段
```

- 控制面只做「服务 + 队列 + 可选 Agent」，**不碰 UI、默认不跑 AI**。
- 两条数据通道都落到同一个 `dataDir`：宿主模式默认走 HTTP（与 Web 共享队列），
  daemon 不在时降级「宿主写文件」（Flutter 现有 `PokeStore` / Rust 现有 `Store`）。
- 本仓库继续以「单文件下载即用」为卖点。

### 3.6 拾取支持矩阵：哪些端需要「原项目主动支持」

选中组件这一步，各端成本差别很大，接入文档必须写清楚：

| 端 | 拾取来源 | 宿主需要做什么 | 能否自动 |
|---|---|---|---|
| **Web** | DOM | 引入脚本；iframe / Shadow DOM 内要另放一份脚本 | ✅ 自动（Canvas / WebGL 自绘内容不可拾取） |
| **Flutter** | 渲染树（`BoxHitTestResult` + `RenderParagraph` / `Semantics` / `Tooltip`） | 把应用包一层 `PokeOverlay`（`MaterialApp.builder`） | ✅ 接入后自动，**无需逐控件标注**；`PlatformView`、原生弹窗、内嵌 WebView 内部不可见 |
| **Rust / egui** | 宿主每帧注册的 `Registry` | **每个希望可点的控件都要 `register(Target::new(id, path, label, bounds))`** | ❌ 必须主动注册（egui 是立即模式，没有可查询的控件树） |
| 任意 WebView 宿主 | 同 Flutter 或 Rust | 提供 pick 回调 | 取决于宿主 |

结论：

- **「简单配置」对 Web / Flutter 成立；对 Rust 是「注册即接入」——Rust 端做不到零接入**，
  接入文档里要明说，别承诺成纯配置。
- 降低 Rust 成本的手段（P1）：
  - 一行包装：`registry.track(&response, "tool.save")`（从 `Response.rect` 自动取 bounds）；
  - 宏：`poke!(ui.button("保存"))`；
  - 进阶（需 PoC 验证）：用 egui 的 AccessKit 树做半自动采集，能自动采集时作为兜底。
- 无论哪端，拾取高亮都由宿主原生绘制，颜色/虚线从 JS 主题 token 映射，保证与 Web 一致。

---

## 4. 配置设计

### 4.1 `.pokechat.json`（仓库根，v1）

```json
{
  "version": 1,
  "dataDir": "./data",
  "server": { "host": "127.0.0.1", "port": 8123 },
  "client": {
    "enabled": "dev",
    "directSend": true,
    "theme": "auto",
    "isolation": "shadow",
    "zIndex": 2000
  },
  "agent": {
    "mode": "off",
    "command": [],
    "cwd": ".",
    "promptFile": ".pokechat.prompt.md",
    "timeoutSec": 600,
    "concurrency": 1,
    "retries": 1
  }
}
```

- **只有需要偏离默认的字段才写**；`pokechat init` 生成一个最小文件（通常只有 `version`）。
- `agent.mode` 默认 `off`：**处理端由用户主动启动**（§5.2），daemon 默认不跑 AI。
- 优先级：**CLI 参数 > 环境变量 > `.pokechat.json` > 默认值**。
  环境变量：`POKECHAT_DIR` / `POKECHAT_PORT` / `POKECHAT_AGENT` / `POKECHAT_AGENT_MODE` /
  `POKECHAT_API_KEY` / `POKECHAT_ENABLED`。
- 三端共享：Web 通过 `GET /api/feedback/config` 读（拿 client 段），Flutter/Rust 读同一文件；
  Flutter 的 `resolveDefaultDataDir()` 改为「向上找 `.pokechat.json` → 读 dataDir」，找不到才回落 `.pokechat/`。

### 4.2 默认值即「对方不用配」

| 项 | 默认 | 自动行为 |
|---|---|---|
| `dataDir` | `./data`（config 文件所在目录） | 自动创建 inbox/processing/done/shots |
| `server.port` | 8123 | 被占用时 8123→8132 探测并把实际端口写回状态文件，客户端据此自动连 |
| `agent.mode` | `off` | daemon 只起服务，**不跑 AI、不探测 CLI**；处理端由用户在自己 AI 会话里 `pokechat watch` 启动，或显式 `up --agent`（§5.2） |
| `client.theme` | `auto` | 跟随 `prefers-color-scheme` / Flutter 宿主 brightness |
| `client.isolation` | `shadow` | **已拍板默认开**：Web 端挂到 Shadow DOM，彻底避免宿主 CSS 冲突 |
| 快捷键 | `Ctrl+Shift+F`（Mac `Cmd+Shift+F`） | 与宿主冲突时可关：`"keys": false` |

### 4.3 启用环境：dev-only（已拍板）

反馈工具天然是开发期工具（AI 改的是源码，改完要重新构建/热重载），三端统一三档：

| 档位 | 行为 | 典型用途 |
|---|---|---|
| `dev`（默认） | 只在 debug / dev 构建挂载 | 日常开发 |
| `force` | 任何构建都挂载（显式开关） | 内测 / QA / 演示包 |
| `off` | 完全不挂载 | 生产 |

- **Flutter**：`PokeOverlay.auto(child:)` = `kDebugMode || const bool.fromEnvironment('POKECHAT_ENABLED')`。
  现状是「包本身不做环境判断、`enabled` 默认 `true`，由宿主用 `Config.ENABLE_POKE` 决定」；
  升级后包内默认 dev-only；原生 UI（`PokeChatHost`）已按 §6.2 删除（2026-11-29），接入方无需自己写判断。
- **Rust**：`#[cfg(debug_assertions)]` 挂载 + optional feature `pokechat`；release 不启用 feature 时
  连 WebView 依赖都不编入（零体积、零开销）。
- **Web**：`init()` 默认只在开发环境启用（`localhost` / `127.0.0.1` 或宿主 dev 变量），
  显式 `?pokechat=1` / `localStorage['pokechat-force']` 可覆盖；生产构建可用条件引入彻底剔除。
- 统一由 `.pokechat.json` 的 `client.enabled` 控制，`POKECHAT_ENABLED=1` 覆盖；`doctor` 打印当前档位。
- 注意：**拾取能力本身与 debug/release 无关**（Flutter 渲染树命中、Rust 注册在 release 也能跑），
  gating 是产品决策；Rust 用 feature gate 还能顺带把每帧注册的开销从生产包剔除。
- 内测包场景：`force` 开启后 UI 照常收集反馈，但 AI 改的是源码，需要重新构建/发版才生效——
  这正是「开发期工具」的原样语义。

---

## 5. AI 处理端（核心新增）

### 5.1 状态机（沿用现有文件协议）

```
inbox/<id>.json  ──claim──→  processing/<id>.json  ──conclusion──→  done/<id>.json
      ↑                            │
      └──── editing:true 跳过 ─────┘（客户端正在编辑，沿用现有语义）
                                  └── 失败：retries 次后写 conclusion:「处理失败：<原因>」并移入 done，避免前端卡「处理中」
```

- 结论回写兼容两条通道：直接改文件（watcher / 宿主代理轮询得到）或
  `POST /api/feedback/<id>/conclusion`（JS 面板 10s 轮询得到）。
- `up --agent` 模式的处理产物（命令、耗时、退出码、stdout 摘要）追加到 `data/agent.log`，排障可查。
- `concurrency` 默认 1（Agent 会改宿主代码，并发改同一仓库会互相覆盖）；`watch` 模式天然串行。

### 5.2 处理端形态：全部由用户主动启动（已拍板）

**原则：daemon 默认不跑任何 AI、不探测 Agent、不自动改代码。** 反馈只落到收件箱，
处理由用户在自己已启动的 AI 会话里完成；想要常驻自动处理必须显式开启。

| 形态 | 谁启动 | 依赖 | 说明 |
|---|---|---|---|
| **`watch`（默认主路径）** | 用户在自己的 AI 会话里当后台任务启动 | 无（纯标准库） | 新反馈 → 打印 JSON → **退出 = 通知**；会话醒来处理后回写 `conclusion`，面板轮询显示 |
| **`up --agent`（可选常驻）** | 用户显式运行 | 任意 Agent CLI | daemon 内部循环执行命令（§5.3）；**只有显式 `--agent` 才做 CLI 探测**，默认不探测 |
| **`api`（可选）** | 用户显式配置 key / 端点后启动 | OpenAI 兼容端点 | 只回答 / 给方案、不改代码；结论自动标注「（仅回答，未改代码）」 |
| 不启动 | — | — | 纯收集（记录模式），反馈留在 inbox 等人工处理 |

- `agent.mode` 默认 `off`：`python pokechat.py up` 只起 HTTP 服务。
- 「消息发到主动启动的对话」：用户在自己的 AI 会话里挂 `watch`，新反馈的 JSON 就打印进这个会话；
  处理完的结论回写到同一条反馈，UI 的 IM 面板显示。对话记录仍然是 PokeChat 的 JS 面板。

### 5.3 CLI 适配器契约（仅 `up --agent` 显式启用时生效）

```jsonc
"agent": {
  "mode": "command",           // off（默认）| command | api
  "command": ["claude", "-p", "--permission-mode", "acceptEdits"]  // 或 ["codex","exec","--full-auto"]
}
```

- 执行：`<command...> "<渲染后的 prompt>"`，`cwd = agent.cwd`（默认仓库根），超时按 `timeoutSec` 杀进程；
- **stdout 全量 = conclusion**（stderr 进日志，不丢）；退出码非 0 视为失败并带上 stderr 尾部；
- prompt 来自 `agent.promptFile` 模板，变量：
  `{id} {route} {selector} {name} {text} {note} {image} {rect} {dataDir} {repo}`；
  默认模板随仓库提供（`.pokechat.prompt.md`），对方可改；
- 安全：只监听 127.0.0.1；`up --dry-run` 打印将执行的命令不执行；日志写 `data/agent.log`；
  首次启动把「将使用哪个 Agent、什么命令」打印出来（用户显式开启才可能有自动改代码发生）。
- `--agent auto` 是**显式**的便捷探测（`POKECHAT_AGENT` → `claude`/`codex`/`dsh` → API key），
  没有 `--agent` 时绝不探测、绝不执行。

### 5.4 与现有 `watch.py` 的关系（watch 是主路径）

- `watch.py` 语义保留并升级为 `pokechat watch`：**发现新反馈 → 打印 JSON → 退出 = 通知信号**；
- 这正是「用户主动启动」模型：用户把它挂在当前 AI 会话的后台任务里，退出即通知，处理完重启；
- daemon 的 `up` **不再默认自走**；只有用户显式 `--agent` 才常驻处理。

---

## 6. 客户端升级清单（按文件）

### 6.1 Web（`pokechat.js`）

| 改动 | 说明 |
|---|---|
| **修坑 A** | `apiPrefix` 默认置空；`hasBackend()` 只认显式配置；恢复 README 的「本地模式」；发送失败时**落 localStorage 兜底**，不丢内容 |
| **零参自动探测** | `init()` 无参数时：读 `window.POKECHAT_CONFIG` → `localStorage['pokechat-config']` → 探测同源 `/api/feedback/status` → 探测 `127.0.0.1:8123` → 都失败进本地模式 |
| **连接引导面板** | 本地模式下浮窗显示「未连接服务，点这里连接」，可填地址/点「检测」；配置存 localStorage（对方无需改代码） |
| **Shadow DOM 隔离** | 把 UI 挂到 `<pokechat-root>` shadowRoot（样式已在字符串里，迁移成本低）；`isolation:false` 保留旧行为 |
| **主题 auto** | 默认跟随 `prefers-color-scheme`；三套配色（橙/蓝/紫）保留；仍存 localStorage |
| **可选截图** | 页面已加载 html2canvas 时随反馈带上截图（缺失则跳过），对齐 Flutter |
| **对外事件** | `onSend` / `onReply` / `onError` 回调，方便宿主集成 |

### 6.2 Flutter（`flutter/`）—— 原生 UI 已删除，WebView 容器（P0 完成 ✅）

| 改动 | 说明 |
|---|---|
| **UI 退役** | ✅ **已删除（2026-11-29）**：`pokechat_host.dart`（836 行原生 UI）与 `pokechat_host_test.dart` 移出仓库；example 内联 PoC UI（309 行）一并删除，离线改为「提示 + 重新连接」。拾取/高亮保留在 `PokeElementPicker` / `PokeHighlightPainter`，供 `PokeOverlay` 复用 |
| **`PokeOverlay` widget**（已实现） | `PokeOverlay(ports:{surface: port})` 或 `PokeOverlay.shared(port:..., store:..., child:...)`；`PokeOverlay.defaultEnabled` = `kDebugMode` 或 `POKECHAT_ENABLED` |
| **拾取保留** | 复用 `PokeElementPicker`（`BoxHitTestResult` + `Semantics`）；`pick.start` 时 `Offstage` 隐藏 WebView（不卸载），原生全屏接管，命中后回 `pick.selected` 再恢复 |
| **WebView 插件（实测定案）** | **Windows：`webview_flutter_windows 1.3.1`**（WebView2 离屏合成进 Flutter 纹理，无 airspace 问题）→ `flutter build windows --debug` 成功、运行时拉起 WebView2；移动端/macOS 后端 P1 再接官方 `webview_flutter` |
| **桥实现** | `JavaScriptChannel`/webMessage → `PokeBridgeEvent.parse`；`runJavaScript` 注入 `PokeChat.receive(...)`；`ui.rect` 驱动 `Positioned.fromRect` |
| **环境要求变化** | Flutter **>= 3.47** / Dart SDK **^3.13**；新增依赖 `material_ui ^1.11.1`（`flutter/material.dart` 自 3.47 起 deprecated） |
| **修坑 C（已修）** | 数据目录：显式 > `POKECHAT_DIR` > 向上找 `.pokechat.json` 读 `dataDir` > 旧 `devtools/pokechat` 标记 > 本仓库 `flutter/watch.py` 标记 > `<cwd>/.pokechat`；`flutter/watch.py --dir` 同步 |
| **验证证据** | `flutter analyze` 0 issue；`flutter test` **25 条全过**（删除原生 UI 测试后）；Windows example 构建成功并冒烟拉起 WebView2 |
| **P1 待办** | 真实 `pokechat.js` 的 surface 模式联调；三面板常驻（多 WebView）；移动端后端；`PokeHttpStore` |

### 6.3 Rust（`rust/`）—— 不写 UI，只做容器（P0 PoC ✅）

| 改动 | 说明 |
|---|---|
| **取消 `pokechat-egui`** | 不再实现一套 egui UI，省掉原 P2 最大的一块工作量 |
| **新 `pokechat-webview` crate** | `wry` 子窗口 + WebView2/WKWebView 容器；PoC 已验证（winit 与 egui/wgpu 宿主各 9/9 自检 PASS） |
| **拾取** | 复用现有 `Registry`（面积最小包含点命中）与 `Bounds`；**宿主必须逐控件注册**（见 §3.6）；拾取态隐藏 WebView，鼠标交给原生 |
| **高亮** | 宿主原生绘制，颜色/虚线宽度从 JS 主题 token 映射，保证与 Web 同源 |
| **启用门控** | `#[cfg(debug_assertions)]` + optional feature `pokechat`；release 不启用时连 WebView 依赖和每帧注册代码都不编入 |
| **可选 http feature** | 复用统一控制面，而不是只能写文件 |
| **模型兼容** | 读取侧兼容 Flutter 变体字段（`id`/`route`/`kind`），写入保持现有字段 |

> ✅ 「egui/wgpu 宿主上叠 wry 子窗口」的风险 **已验证并解除**：wry 0.58.1 子窗口 z-order 由系统保证、
> 输入整块归 WebView（正好支撑「拾取态隐藏 WebView」）、`set_bounds` 精确跟随、双向 IPC、宿主事件循环不阻塞。
> 备选方案（独立透明置顶窗 + 点击穿透）不需要启用。

### 6.4 服务端（`server.py` → `pokechat.py`）

| 改动 | 说明 |
|---|---|
| **补 PUT**（修坑 B） | `PUT /api/feedback/<id>` 支持 `note` / `editing` 更新（客户端现有调用立刻生效） |
| **配置化** | dataDir / host / port 读 `.pokechat.json` + env |
| **`GET /api/feedback/config`** | 返回 client 段，Web 零参 init 直接吃 |
| **端口占用** | 自动探测下一个可用端口，写 `data/server.json`（含实际端口）供客户端探测 |
| **日志** | `data/server.log`；错误响应带原因（不再只有 404/501） |
| **`/status` 增量**（P1） | `?since=` 只返回变化，done 不再无限增长 |
| **静态 demo** | 继续服务 `index.html` / `pokechat.js` |

---

## 7. 协议归一化（v2）

### 7.1 读取兼容（必须）

| v2 字段 | 来源 |
|---|---|
| `id` | Web/Rust 的 `ts`；Flutter 的 `id`；缺省用文件名 stem |
| `kind` | Flutter `kind`；缺省 `feedback` |
| `route` | Web/Rust `path`；Flutter `route` |
| `selector` / `name` / `text` / `note` | 同名直取，缺省 `""` |
| `image` / `rect` | Flutter 独有，可选 |
| `createdAt` | Flutter `createdAt`；Web 由 `id` 反解；缺失取文件 mtime |
| `conclusion` | 同名，映射为「已回复」 |
| `thread` | Flutter 可选；Web 缺省 `default` |

### 7.2 写入约定（新写入）

- UI 统一后，**新反馈全部由同一份 JS UI 提交**（宿主模式经 HTTP 或宿主代写），
  因此新写入统一用 Web 形状的字段（`ts`/`path`/`selector`/`name`/`text`/`note`），
  主键 `ts` 升级为毫秒级 `YYYYMMDD-HHMMSS-mmm`（避免跨客户端撞名，已有踩坑记录）；
- Flutter 旧的原生 `PokeStore` 写入（`id`/`route`/`kind`）降级为「历史数据」，
  只保留读取兼容；过渡期内新旧写入都要能读；
- 结论只写 `conclusion`，两种消费者（HTTP 面板 / 宿主代理）都能看到。

---

## 8. 「100% 原样」怎么保证

1. **同一控制面**：三端共用同一个队列/Agent 实现，行为天然一致。
2. **UI 同源**：浮窗/备注卡/消息/对话记录只有一份 JS 实现，三端像素级一致（不再靠三套 UI 对齐）；
   原生端只决定「在哪个矩形里显示 WebView」，拾取高亮用同一套 token 绘制；主题 auto 跟随宿主。
3. **黄金测试矩阵**（新增验收资产）：

   | 场景 | Web | Flutter | Rust |
   |---|---|---|---|
   | 点选 → 备注 → 发送 → 落盘 | Playwright（可选 dev） | widget test | cargo test |
   | 等待 → 处理中 → 已回复（轮询 2s/10s） | ✔ | ✔ | ✔ |
   | 编辑等待中反馈（PUT） | ✔ | ✔ | ✔ |
   | 重启后历史仍在 | ✔ | ✔ | ✔ |
   | 关闭后端 = 本地模式不丢内容 | ✔ | n/a | n/a |

4. **`doctor` 自检**（对方配置错了立刻知道）：

   ```
   [ok]   配置文件      .pokechat.json（dataDir=./data）
   [ok]   数据目录      可写，pending 0 / processing 0 / done 9
   [ok]   服务          http://127.0.0.1:8123
   [info] Agent         默认 off，处理端由用户主动启动
          → 在 AI 会话里挂：python pokechat.py watch（退出即通知）
          → 或显式常驻：python pokechat.py up --agent auto
   [ok]   客户端接入     检测到 pokechat.js 已加载（/pokechat.js 200）
   [warn] 数据目录 gitignore 缺失 data/
   ```
   支持 `--json` 供 CI 用。

5. **一页接入文档** + 故障对照表（把当前 README 里 FAQ 的坑前置成「接入检查」）。

---

## 9. 升级后的接入体验

| | 客户端 | 启动服务 | AI 处理（用户主动启动） | 配置 |
|---|---|---|---|---|
| **Web** | `<script src="pokechat.js"></script>` + `PokeChat.init()` | `python pokechat.py up` | 在你自己的 AI 会话里挂 `pokechat watch` | 0（连不上时有 UI 引导） |
| **Flutter** | pubspec 2 行 + `PokeOverlay.auto(child:)` 1 行 | 同一条命令 | 同上 | 0 |
| **Rust** | `cargo add pokechat pokechat-webview` + `PokeOverlay::new(&window, store)` 1 行 | 同一条命令 | 同上 | 0 |
| 可选：常驻自动处理 | — | — | 显式 `up --agent`（不做默认） | 1 行 `agent.command` |
| 可选：无 CLI 环境 | — | — | 显式 `up --agent api`（只回答，不改代码） | 1~3 个环境变量 |

对比现状（Web 为例）：从前需要「配 endpoint → 起 server.py → 起 watch.py → 开 Claude Code 会话 → 手工按 prompt 循环」5 步；
升级后「接一行 + 一条命令 + 挂一个 watch」。Flutter/Rust 侧则从「再维护一套 UI」变成「只接一个 WebView 容器」。

---

## 10. 路线图

### P0 — 闭环可用 + UI 单源 PoC（先让对方真的能跑起来）

1. 新增 `pokechat.py`（serve + watch + `init` + `doctor` + `up`；`--agent` 适配器为**显式可选项**，默认不启用）
2. 修坑 A / B / C（默认本地模式、server PUT、Flutter 数据目录 + `flutter/watch.py --dir`）
3. Web `init()` 自动探测 + 连接引导面板；`mode:"host"` 抽象层与 `window.pokechatBridge`
4. **UI 单源 PoC（Flutter / Rust 两端都做，已拍板）**：
   - Flutter：内嵌 WebView 跑通 JS UI（浮钮 / 备注卡 / IM 面板三段式矩形），保留原生 `_pickAt` 拾取
   - Rust：egui 宿主 + `wry` 子窗口叠层 PoC（风险最高，先验证 z-order 与输入路由）
   - 共同链路：点 🎯 收起 WebView → 原生高亮 → 点击 → `pick.selected` → JS 备注卡 → 发送 → 面板显示回复
5. `.pokechat.prompt.md` 默认模板（含「改完代码给用户一句人话结论」的约束）
6. 文档：Web/Flutter 各一页「60 秒接入」+ 故障对照表

**验收**：新机器上克隆仓库 → `python pokechat.py up` → 打开 demo 点选发送 → 在 AI 会话里 `pokechat watch`
→ 2~10s 内面板出现结论；`python pokechat.py doctor` 全绿；`flutter test` / `cargo test` 仍全过；
Flutter 与 Rust 各走通「原生拾取 → JS UI」全链路（至少 Windows）。

### P1 — 单源 UI 落地

- Flutter 原生 UI **直接删除**（✅ 2026-11-29 已完成；不留 `ui:"native"` 降级开关）；
- Rust `pokechat-webview` crate 化 + 跨平台矩阵补全；
- Web Shadow DOM 隔离 + 主题 auto + 设置面板 + 可选截图 + 对外事件；
- `PokeHttpStore`（Flutter 接 HTTP）、`/api/feedback/config`、`/status?since=`；
- **分发：拷仓库即用**（已拍板，不做 pip/npm 发布；Flutter/Rust 用仓库内 path/git 依赖）；
- 桥协议契约测试（同一份 JS 跑在浏览器 / WebView 假宿主上）。

### P2 — 生态

- Rust WebView 容器跨平台矩阵（Windows / macOS / Linux WebKitGTK）+ 独立置顶窗备选方案；
- **CLI 契约作为唯一集成入口**（`schema --json` / `--json` 输出 / 结构化错误信封）；
  **MCP 暂不做**——若未来需要，可由同一份 CLI spec 生成 stdio 适配器（不占端口、不改业务）；
- 多项目隔离（状态基线/端口/数据目录）、并发与优先级、`data/errors/`。

---

## 11. 风险与取舍

| 风险 | 影响 | 对策 |
|---|---|---|
| 引入 Python 作为唯一控制面 | 对方环境没有 Python 时只能记录模式 | 优先单文件零依赖；`python pokechat.py up` 即用；不做 Node 双实现（维护成本翻倍）；无 Python 时客户端仍可本地记录 |
| Agent 自动改代码有风险 | 误改/越权 | **默认 `agent.mode:"off"`，不自动、不探测**；只有用户显式 `up --agent` 才执行；concurrency=1 + 超时 + 日志 |
| 协议改动破坏已有接入 | Vibe-Astock 等现有接入 | 只做读取侧兼容，写入侧不改；`apiPrefix` 默认变更需在文档标「破坏性」并给出旧写法 |
| Shadow DOM 改动渲染路径 | 老接入样式可能变 | **已拍板默认开**；外观 CSS 原样搬进 shadowRoot，先做视觉回归；`isolation:"none"` 留后门 |
| **原生端引入 WebView 依赖** | Windows 需 WebView2 运行时、Linux 需 WebKitGTK；Flutter Windows 插件维护度不一 | 做平台矩阵 PoC；确实没有 WebView 的宿主只能不用统一 UI（后续再议原生降级） |
| **WebView 引擎差异**（`color-mix`/字体/IME） | 旧 WebKit 上主题色可能失效、输入观感差异 | 主题色改为预计算值或 `@supports` 降级；输入用标准 textarea |
| **面板化 WebView 的定位/DPI/拖拽** | 视觉错位、拖动抖动 | `ui.rect` 节流 + 宿主 DPI 换算；拖拽结束再吸附 |
| **egui/wgpu 宿主叠 wry 子窗口** | z-order 与输入路由可能不成立 | 先 PoC；备选「独立透明置顶窗口 + 按矩形动态开关点击穿透」 |
| **原生 UI 直接删除的回归** | 老用户观感/功能回退 | 已拍板不留降级开关；先上 PoC、验收通过后再删，历史留在 git |
| **生产包误带调试 UI / WebView** | 体积、安全面、用户观感 | 默认 `client.enabled:"dev"`（见 §4.3）；`force` 需显式开启；`doctor` 打印当前档位 |
| 主题默认从 dark 改为 auto | 现有用户观感变化 | 配置 `theme:"dark"` 保持原样；文档写明变更 |
| 无报错的静默失败（历史坑） | 难排查 | doctor + 日志 + 失败兜底（发送失败落 localStorage） |
| 多 checkout / 多项目共用 | 反馈交叉处理 | 沿用已踩坑结论：基线按项目、dataDir 各仓库独立、端口按项目分配 |

---

## 12. 已拍板（2026-11-26）

| # | 问题 | 决定 |
|---|---|---|
| 1 | AI 处理端启动方式 | **用户主动启动**：daemon 不跑 AI、不探测 CLI；默认 `agent.mode:"off"`，用户在自己 AI 会话里挂 `pokechat watch`，要常驻才显式 `up --agent` |
| 2 | Web 隔离默认值 | **默认开 Shadow DOM**（浏览器原生 CSS 隔离，防宿主样式串味；代价是宿主不能用外部 CSS 定制，本来也没提供该能力） |
| 3 | WebView 容器先行端 | **Flutter 和 Rust 两端都做 PoC**，不再二选一（对应 P0-4） |
| 4 | Flutter 原生 UI | **直接删除**，不留 `ui:"native"` 降级开关 |
| 5 | 启用环境 | **dev-only 默认**（§4.3：`dev` / `force` / `off` 三档） |
| 6 | 分发优先级 | **拷仓库即用**，不做 pip/npm 发布 |
| 7 | AI 集成形态 | **CLI-first，暂不做 MCP**：CLI 提供 `schema --json`（等价 MCP tools/list）、全命令 `--json`、结构化错误信封；`AGENTS.md` 给 AI 最短用法 |

**仍待验证（PoC 性质，不阻塞开工）**：

- ~~Flutter Windows WebView 插件实机可用性~~ → ✅ **已验证通过**（2026-11-26：
  `webview_windows` 0.4 不支持 Dart 3、`webview_flutter` 不含 Windows；最终选
  **`webview_flutter_windows 1.3.1`**，`flutter build windows --debug` 成功且运行时拉起 WebView2；
  `flutter analyze` 0 issue、30 条测试全过（当时；原生 UI 删除后 25 条））
- ~~Rust egui + `wry` 子窗口叠层的 z-order / 输入路由~~ → ✅ **已验证通过**（2026-11-26，
  `rust/pokechat-webview`：winit 与 egui/wgpu 两个宿主各 9/9 自检 PASS；子窗口 z-order 成立、
  输入整块归 WebView、`set_bounds` 精确、IPC 双向、事件循环不阻塞；见该目录 README 与实拍图）
- egui AccessKit 半自动拾取的可行性（§3.6 的降成本手段）。

> 大方向已定：**UI 只保留 JS 一份**；Flutter/Rust 不写自己的 UI，只做 WebView 容器 + 拾取 + 桥；
> AI 处理由用户主动启动，daemon 只做服务与队列。

---

## 13. P0 实施进度（2026-11-26，滚动更新）

| P0 项 | 状态 | 证据 / 说明 |
|---|---|---|
| `pokechat.py` 控制面（serve / watch / init / doctor / up --agent） | ✅ | 单文件、零第三方依赖；`tests/test_pokechat.py` **35 条全过**；`doctor` / `watch --once` / `up --agent --once` CLI 端到端实测 |
| **CLI 契约（agent-friendly，无 MCP）** | ✅ | `schema --json` 机器可读命令规格（参数/输出/错误/退出码，等价 MCP tools/list）+ 全命令 `--json`（stdout 纯数据 / stderr 日志）+ 结构化错误信封与语义化退出码 + `watch --once --json` / `--timeout`；`AGENTS.md`（AI 用法）+ 自动生成 `docs/cli-contract.md`；**35 条 Python 测试（含 12 条 CLI 契约子进程测试）全过** |
| 坑 A（默认本地模式 + 发送失败兜底） | ✅ | 默认 `apiPrefix` 不再恒真；发送失败自动转存本地队列；零参 `init()` 自动探测 |
| 坑 B（服务端 PUT） | ✅ | `PUT /api/feedback/<id>` 支持 note/editing；35 条 Python 测试覆盖 |
| 坑 C（Flutter 数据目录 + watch --dir） | ✅ | `poke_store.dart` 新解析顺序（含 `.pokechat.json`/BOM）+ `flutter/watch.py --dir`；10 条新分辨率测试；真实联调两端都解析到 `D:\Code\PokeChat\data` |
| Web host 模式桥（attachHost / receive / ui.rect / pick.start / submit） | ✅ | `tests/web/run_smoke.py` headless Chrome **7 个场景 PASS**：host 桥 / surface / attach-host / 本地模式 / 生产 dev-only / 自动探测+HTTP 落盘 / demo 同源自连；宿主模式已禁用 JS 自身快捷键 |
| dev-only | ✅（Web + Flutter） | Web：生产域名默认不挂载、`?pokechat=1` 可开；Flutter：`PokeOverlay.defaultEnabled = kDebugMode 或 POKECHAT_ENABLED` |
| Rust WebView 容器 PoC | ✅ | `rust/pokechat-webview`：wry 0.58.1；winit + egui/wgpu 宿主各 **9/9 PASS**；未改原 crate，`cargo test` 13 条仍全过 |
| Rust 接真实 `pokechat.js` UI（P1） | ✅ | `pokechat-webview-real-ui`：`/embed.html` + surface 模式 + `Registry` 原生拾取 + submit + `reply.sync`，**18/18 自检 PASS**；实拍 [launcher](../rust/pokechat-webview/docs/real-js-ui-launcher.png) / [备注卡](../rust/pokechat-webview/docs/real-js-ui-note.png) / [💬 面板](../rust/pokechat-webview/docs/real-js-ui-panel.png) |
| `attachHost` 误判 HTTP 后端（Rust 验证发现） | ✅ 已修 | 原 `attachHost` 会把模块默认 `apiPrefix` 当显式后端 → `submit` POST 到控制面而非宿主；改为 `doInit({bridge})`，并加浏览器冒烟回归 `smoke-attach-host.html` |
| 控制面健壮性（WebView 断开 / 端口冲突） | ✅ | WebView/浏览器强制断开不再刷 `ConnectionResetError` traceback（`_Server.handle_error` 静默 + 主循环异常明确记录）；新增「半截请求 + RST 后服务仍存活」回归测试；清理残留 daemon；8123 被其它项目实例占用时用 `POKECHAT_PORT` 切换（Flutter/Rust demo 均支持） |
| surface 模式弹窗观感（不透明 / 去底框） | ✅ | 备注卡与 💬 面板在宿主容器里改为**实心、贴满容器、无圆角留缝、无背景渐变**，宿主 WebView2 的不透明背景不再露出「深色方框」；浏览器冒烟新增样式断言（背景 alpha=1 / background-image none / radius 0）；实拍 [备注卡](p1-surface-opaque-note.png) / [💬 面板](p1-surface-opaque-panel.png) |
| Flutter WebView 容器 PoC | ✅ | `webview_flutter_windows 1.3.1`；`flutter analyze` 0 issue；**25 条测试全过**；Windows example 构建成功并冒烟拉起 WebView2；桥/拾取/矩形/单容器/焦点已实现 |
| **Flutter 原生 UI / 内联 PoC 删除（废弃方案清理）** | ✅ | 删除 `pokechat_host.dart`（836 行原生 UI）、`pokechat_host_test.dart`（5 条）、`example/lib/poke_ui_poc.dart`（309 行手写兜底 UI）；example 离线改为「未连接控制面」提示 + 「重新连接」（实机验证 online / offline / 重连三态）；`flutter analyze` 0 issue、**25 条测试全过**、example 构建成功 |
| JS surface 模式（原版 UI 进单容器 WebView） | ✅ | 宿主下发 `config.viewport` 自动切 surface 模式；`tests/web/run_smoke.py` **7 个场景 PASS**（surface：launcher 宿主坐标 / pick.selected → note 容器 / 取消回 launcher；另含 attach-host 回归） |
| Flutter 接真实 `pokechat.js` | ✅ | example 加载控制面 `/embed.html`（默认 8123，`POKECHAT_PORT` 可配），窗口实拍就是原版 UI：[launcher](p0-flutter-real-js-launcher.png) / [备注卡](p0-flutter-real-js-note.png)；连不上控制面只显示提示+「重新连接」，不再有手写 PoC UI |
| `.pokechat.prompt.md` 默认模板 | ✅ | 变量渲染 + agent 命令契约已实测 |
| 接入文档（Web / Flutter） | ✅ | [integration-web.md](integration-web.md) / [integration-flutter.md](integration-flutter.md) |

**Flutter 环境要求变化（需在接入文档写明）**：Flutter >= 3.47、Dart SDK ^3.13，
新增依赖 `material_ui ^1.11.1` 与 `webview_flutter_windows ^1.3.1`。

**P1 剩余项（surface 模式已完成，不再列）**：三面板常驻（多 WebView）；拖拽/窗口 resize 的
viewport 重发；移动端/macOS 后端；Rust demo 抽成 `PokeOverlay` 胶囊 + WebView2 透明背景专项；
Flutter 硬依赖改注入式。

**已验证的边界（如实记录）**：Rust PoC 的「真实鼠标点击」用 `evaluate_script` 触发同一 JS handler，
「人真点一下」未做；高 DPI / 多显示器 / 多 WebView 并发 / 透明 WebView 未验证。
Flutter 侧未做人工点击验收（仅编译 + 单测 + 10s 冒烟），移动端未验证。

