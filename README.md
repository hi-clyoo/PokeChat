# 🎯 PokeChat

**组件选择反馈对话** —— 像 DevTools 一样点选页面组件，写备注，发给 AI，对话式查看处理结果。

零依赖 · 无需安装 · 下载即用 · React/Vue/原生 HTML 都能接

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Language: JavaScript](https://img.shields.io/badge/language-JavaScript-yellowgreen)]()
[![Python](https://img.shields.io/badge/server-Python%20stdlib-blue)]()

> 同一套流程、**同一份 UI**：**浏览器版**（本目录，`pokechat.js` + `pokechat.py`）·
> **Flutter 版**（[`flutter/`](flutter/)，WebView 容器承载同一份 JS UI，Windows PoC 已验证）·
> **Rust 版**（[`rust/`](rust/)，核心库 + `wry` WebView 容器 PoC 已验证）。
>
> 🤖 **让 AI 接入**：先把仓库交给你的 AI 并让它读 [AGENTS.md](AGENTS.md)；
> 命令契约用 `python pokechat.py schema --json`，完整用法见下文「给 AI 的快速上手」。

**文档导航**：[AI 用法](AGENTS.md) · [完整 CLI 契约](docs/cli-contract.md) · [升级设计](docs/upgrade-plan.md) ·
[Web 接入](docs/integration-web.md) · [Flutter 接入](docs/integration-flutter.md) · [Rust 宿主](rust/pokechat-webview/README.md)

---

## ✨ 功能

| 功能 | 说明 |
|---|---|
| 🎯 **组件选择模式** | 悬停虚线高亮（层级可视化）→ 点击选中组件，自动识别组件名/选择器/文案 |
| 📝 **备注弹窗** | 组件上下文自动组织（页面/选择器/内容）+ 备注；默认 Enter / Ctrl+Enter 立即发送 |
| 🚀 **即时发送** | 默认不走待发送队列，点发送就提交；`directSend:false` 可恢复旧的「加入队列 → 批量发送」模式 |
| 📋 **反馈队列** | `directSend:false` 时启用，localStorage 持久化（刷新不丢），批量发送 |
| 💬 **对话面板** | IM 式：左 AI 回复（含处理结论）、右用户消息；直接发消息；自动滚动到最新 |
| 🖥 **极简控制面** | 纯 Python 标准库，`python pokechat.py up` 即可，无任何依赖 |

## 🧩 Flutter 版本（`flutter/`）—— UI 单源，WebView 容器已 PoC 通过

方向（已拍板）：Flutter **不再维护自己的 UI**，用 WebView 承载同一份 `pokechat.js`；
Flutter 只做 WebView 容器 + 原生拾取 + 桥。当前 Windows 容器已实测跑通（详见
[docs/integration-flutter.md](docs/integration-flutter.md)）。

```yaml
dependencies:
  pokechat:
    path: path/to/PokeChat/flutter
```

```dart
MaterialApp(
  builder: (context, child) => PokeOverlay.shared(
    // 原版 pokechat.js UI（由 python pokechat.py up 提供；不自动 init，等宿主 attachHost）
    port: PokeWindowsWebViewPort(
      page: PokeUrlPage(Uri.parse('http://127.0.0.1:8123/embed.html')),
    ),
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    child: child!,
  ),
  home: HomePage(),
);
```

- **WebView UI = 原版 `pokechat.js`**（surface 模式：容器里只渲染当前面板、按宿主窗口算坐标），
  Flutter 不再重写 UI；连不上控制面时 example 只显示「未连接控制面」提示 + 「重新连接」按钮（不再退回手写 PoC UI）。
- 验证图：[launcher](docs/p0-flutter-real-js-launcher.png) / [备注卡](docs/p0-flutter-real-js-note.png)。

- **数据目录已对齐（修坑 C）**：显式 > `POKECHAT_DIR` > 向上找 `.pokechat.json` 的 `dataDir` >
  旧 `devtools/pokechat` 布局 > 本仓库 `flutter/watch.py` 标记 > `<cwd>/.pokechat`；
  `python flutter/watch.py --dir` 与 Dart 侧同一顺序。
- **Windows 实测**：`webview_flutter_windows 1.3.1`（WebView2 离屏合成），
  `flutter build windows --debug` 成功并冒烟拉起 WebView2；`flutter analyze` 0 issue、**25 条测试全过**。
- **dev-only**：`PokeOverlay.defaultEnabled` = `kDebugMode || --dart-define=POKECHAT_ENABLED=true`。
- **环境要求提高**：Flutter >= 3.47 / Dart SDK ^3.13（`material_ui` 迁移），新增
  `webview_flutter_windows` 硬依赖（P1 改注入式）。
- 原生自绘 UI（旧 `PokeChatHost`）**已删除（2026-11-29）**：仓库里只剩 JS 一份 UI；
  数据层 `PokeStore`、拾取/高亮 `PokeElementPicker` / `PokeHighlightPainter` 继续复用。
- 示例：`cd flutter/example && flutter run -d windows`；测试：`cd flutter && flutter test`。

## 🦀 Rust 版本（`rust/`）

给**原生宿主**（桌面端 / egui 应用等，没有 DOM、用不了浏览器覆盖层）嵌入的 PokeChat 核心库
`pokechat`：数据与队列语义和 JS 版一致，但只提供数据层——浮窗与拾取覆盖层由宿主自己画。

```toml
[dependencies]
pokechat = { path = "path/to/PokeChat/rust" }
```

```rust
use pokechat::{Bounds, Feedback, Registry, Store, Target, timestamp_utc};

// 1. 每帧重注册：画到哪个控件就登记哪个（父在前、子在后都没关系，pick 取面积最小者）
registry.clear();
registry.register(Target::new(
    "tool.rect",
    "左轨 > 矩形",
    "矩形",
    Bounds::new(rect.left(), rect.top(), rect.right(), rect.bottom()),
));

// 2. 反馈模式下点击 → 命中组件 → 生成条目
if let Some(target) = registry.pick(pointer.x, pointer.y) {
    let feedback = target.describe(
        Feedback::new(timestamp_utc(std::time::SystemTime::now()), "design")
            .with_text("矩形")
            .with_note("按钮太窄了"),
    );
    // 3. 写入收件箱；AI 处理完用 store.complete(file, "已加宽") 收尾
    store.save_pending(&feedback)?;
}
```

- **条目 JSON 与目录协议和 JS / Python 版完全一致**：`data/<ts>.json`（pending）→
  `data/processing/` → `data/done/` + `conclusion` 字段，所以 `scripts/watch.py`、`pokechat.py`
  不用改就能直接消费
- **不含 UI（按新方向：UI 统一为 JS 一份）**：`Registry` 提供每帧可拾取组件表与命中测试
  （取面积最小的包含点），`Store` 管文件队列；浮窗由 WebView 承载同一份 `pokechat.js`
- **WebView 容器 PoC 已验证（2026-11-26）**：新 crate
  [`rust/pokechat-webview`](rust/pokechat-webview/README.md) 实测「原生宿主 + wry/WebView2 子窗口」
  可行——winit 与 egui/wgpu 两个宿主各 **9/9 自检 PASS**（z-order 成立、输入整块归 WebView、
  `set_bounds` 精确跟随、双向 IPC、宿主事件循环不阻塞）。
- **原版 JS UI 已在 Rust 宿主跑通（P1，2026-11-26）**：`pokechat-webview-real-ui` 加载控制面
  `http://127.0.0.1:8123/embed.html`（surface 模式）→ 原生 `Registry` 拾取 → 原版备注卡 →
  submit → `reply.sync` → 原版 💬 面板显示回复，**18 项自动化断言 PASS**。
  截图：[launcher](rust/pokechat-webview/docs/real-js-ui-launcher.png) /
  [备注卡](rust/pokechat-webview/docs/real-js-ui-note.png) /
  [对话面板](rust/pokechat-webview/docs/real-js-ui-panel.png)。
  限制：WebView2 透明背景在 wry 下不生效（用同色底兜底，不是真玻璃）；高 DPI/多显示器未验证。
- **现状**：`model` / `store` / `registry` 与测试已就绪；Rust 端下一步是把 demo 抽成
  `PokeOverlay` 胶囊（面板矩形 / IPC / 隐藏显示），宿主只做薄调用。

详见 [rust/README.md](rust/README.md)；`cd rust && cargo test`（13 条测试）。

## 📦 安装指引

### 方式一：script 引入（推荐，零依赖零构建）

```html
<!-- 放在页面底部 -->
<script src="pokechat.js"></script>
<script>
  PokeChat.init();  // 零参：自动探测后端（同源 → 127.0.0.1:8123），探不到 = 本地模式
</script>
```

- **零参 `init()`**：自动探测后端；探测成功 = 完整 AI 对话，探测失败 = 本地模式
  （反馈只记在浏览器里，**不丢内容**，界面上会出现「未连接服务 · 点此连接」引导）
- 连自定义后端/网关：`PokeChat.init({ endpoint: "http://127.0.0.1:8123" })`

React / Vue 项目同样适用（在 `index.html` 或组件 mount 时引入即可，原生 DOM 实现，不依赖框架）。

### 方式二：后端（可控；HTTP + 收件箱 + 自检 + 配置）

```bash
python pokechat.py init      # 一次性：生成 .pokechat.json / data/ / .pokechat.prompt.md
python pokechat.py up        # 起服务：http://127.0.0.1:8123（默认不跑任何 AI）
python pokechat.py doctor    # 自检：配置 / 数据目录 / 服务 / Agent / 客户端是否都就绪
```

> **端口冲突**：同一台机器可能已有别的 PokeChat 实例（例如其它项目自己的
> `devtools/pokechat`）占着 8123。我们不会去动别人的进程，换个端口即可：
> `python pokechat.py up --port 8127`，客户端/宿主用 `POKECHAT_PORT=8127`
> （Flutter example 与 Rust demo 都支持这个环境变量；Web 端 `init({endpoint})` 指过去）。
> 端口被占用时 `up` 也会自动向后探测，但**客户端要指向实际端口**。
>
> `server.py` 仍然保留并可用，但它是旧后端（缺 `PUT` 编辑接口、不读 `.pokechat.json`）；
> 新项目请用 `pokechat.py`，接口向后兼容。

## 🤖 启动处理端（AI 由你主动启动；CLI 契约，无 MCP）

PokeChat 前端 + 控制面只负责「收集反馈」。**处理端永远由用户主动启动**——
`pokechat.py up` 默认不探测、不运行任何 AI，反馈安静地躺在收件箱里等你处理。

**主路径：在你自己的 AI 会话里挂 `watch`**（事件驱动，脚本「退出」= 通知信号）：

```bash
python pokechat.py watch --json              # 有新反馈 → NDJSON item → 退出（会话被唤醒）
python pokechat.py watch --once --json       # 只读：当前 pending，不推进基线
python pokechat.py watch --timeout 30 --json # 最多等 30s，超时返回 timedOut=true
```

**给 AI 的调用契约（CLI 优先，暂不提供 MCP）**：

- 机器可读规格：`python pokechat.py schema --json`（每个命令的参数、输出、错误码、退出码）；
- 任意命令加 `--json`（或 `POKECHAT_JSON=1`）：stdout 只输出 JSON/NDJSON，日志走 stderr；
- 失败统一返回 `{ok:false, code, message, hint, next, retryable, exitCode}`，按 `next` 自愈；
- 最短使用说明见 [AGENTS.md](AGENTS.md)，完整契约见 [docs/cli-contract.md](docs/cli-contract.md)。

处理流程：`watch --json` 拿到 `path / selector / name / text / note` → 改代码或回答 →
把 `conclusion` 写回同一条反馈（或 `POST /api/feedback/<id>/conclusion`）→ 面板 10s 内显示。

**可选：让控制面常驻处理**（显式开启才会执行，默认关闭）：

```bash
python pokechat.py up --agent auto --json                           # 探测 claude/codex/dsh
python pokechat.py up --agent "claude -p --permission-mode acceptEdits" --json
python pokechat.py up --agent "python my_agent.py" --dry-run --once --json
```

> 不启动处理端 = 只有收集没有回复，这是设计如此。`scripts/watch.py` 是旧入口，
> 语义与 `pokechat.py watch` 相同，仍可继续用。


## 🔄 数据如何交互（数据流）

| 环节 | 谁 | 做什么 | 数据位置 |
|---|---|---|---|
| 1 提交 | 前端 | `POST /api/feedback` `{items:[{path,selector,text,note}]}` | `data/{时间戳}.json`（pending） |
| 2 轮询 | AI loop | 读根目录 `*.json`（排除 queue.json） | 取 pending |
| 3 处理 | AI loop | 读备注 → 改代码/回答 | — |
| 4 标记处理中 | AI loop | `mv data/*.json data/processing/` | processing/ |
| 5 回写回复 | AI loop | 给文件加 `conclusion` 字段（完整回复） | 文件内 |
| 6 完成 | AI loop | `mv data/processing/*.json data/done/` | done/ |
| 7 展示 | 前端 | 轮询 `GET /api/feedback/status`（10s） | 对话面板显示 |

**也可以直接操作文件**（本地部署）：AI 端不调接口，直接读写 `data/` 目录（pending→processing→done + conclusion 字段），效果相同。

## 🚀 快速开始（无需安装）

```bash
# 下载本仓库
git clone https://github.com/hi-clyoo/PokeChat.git
cd PokeChat

# 1) 一次性初始化（生成 .pokechat.json / data/ / prompt 模板）
python pokechat.py init

# 2) 起服务（HTTP + 收件箱；默认不跑任何 AI）
python pokechat.py up            # http://127.0.0.1:8123

# 3) 在你自己的 AI 会话里启动处理端（事件驱动，脚本退出 = 有新反馈）
python pokechat.py watch --json
```

打开页面后：左下角 **🎯** → 悬停组件（虚线高亮）→ 点击 → 写备注 → 发送。
零参 `PokeChat.init()` 会自动连上本机服务；连不上 = 本地模式（只记录、不丢内容，界面上有连接引导）。

> 快捷键：**Ctrl+F** 开关选择模式 · **右键** 退出 · **Enter** 发送 · **Shift+Enter** 换行
>
> **dev-only（已拍板）**：生产域名默认不挂载；需要在生产调试时加 `?pokechat=1` 或
> `PokeChat.init({ enabled: true })`。

## 🤖 给 AI 的快速上手（CLI 即契约，无 MCP）

本仓库**不提供 MCP**：AI 通过 CLI 使用 PokeChat，命令本身按"工具规格"设计
（参数、输出、错误、退出码都是稳定的）。三份材料按需读：

| 材料 | 用途 |
|---|---|
| [AGENTS.md](AGENTS.md) | 最短使用说明；支持该约定的 agent 会自动读取 |
| `python pokechat.py schema --json` | 机器可读规格：每个命令的参数 / 输出 / 错误码 / 退出码 |
| [docs/cli-contract.md](docs/cli-contract.md) | 完整契约（由 schema 自动生成，含示例与退出码表） |

### AI 的标准动作

```bash
python pokechat.py doctor --json      # 1. 自检；ok=false 就按 checks[].hint / next 修
python pokechat.py watch --json       # 2. 等一条反馈（出现 → NDJSON item → 退出）
#   3. 按 item 的 path / selector / name / text / note 定位源码并修改（或直接回答）
#   4. 把 conclusion 写回同一条反馈（编辑 data/<id>.json，或 POST /api/feedback/<id>/conclusion）
python pokechat.py watch --json       # 5. 处理完重新挂（退出=通知，不要写成死循环）
```

辅助命令：`watch --once --json`（只读查看 pending）、`watch --timeout 30 --json`（超时返回
`timedOut`）、`up --once --json`（处理一轮）、`schema --json`（查参数）。

### 契约要点（AI 必读）

| 约定 | 说明 |
|---|---|
| `--json` / `POKECHAT_JSON=1` | stdout 只输出 JSON/NDJSON；日志、进度、警告都在 stderr |
| 错误即数据 | 失败时 stdout 是 `{ok:false, code, message, hint, next, retryable, exitCode}`，按 `next` 自愈 |
| 退出码 | `0` 成功 · `1` doctor 有 fail · `2` 用法 · `3` 状态 · `4` 配置 · `5` 环境（端口/网络） · `130` 中断 |
| 不要写死端口 | 8123 可能被同机其它 PokeChat 实例占用；用 `--port` / `POKECHAT_PORT`，以 `up --json` 返回的实际端口为准 |
| 反馈条目字段 | `file / ts / path / selector / name / text / note / image / conclusion` |
| 结论回写 | 编辑同一条 JSON 加 `conclusion`，或 `POST /api/feedback/<id>/conclusion`（daemon 在跑时） |

### 直接把这段丢给你的 AI（可选）

```text
你在本项目负责处理 PokeChat 的组件反馈。
规则：
1) 先读 AGENTS.md 与 docs/cli-contract.md，再跑 `python pokechat.py doctor --json`；
2) 所有命令加 --json，只读 stdout 的 JSON，stderr 的日志不要当数据；
3) 一次只处理 `python pokechat.py watch --json` 拿到的一条反馈；
4) 按 path/selector/name/text/note 定位源码并修改（或直接回答），
   然后把结论写回同一条反馈的 conclusion；
5) 处理完重新挂 `python pokechat.py watch --json`，不要写死循环；
6) 不要写死 8123 端口（以 doctor/up --json 返回的实际端口为准）。
现在开始：先 doctor，然后 watch。
```

### 常见坑（AI 版）

| 坑 | 正确做法 |
|---|---|
| 把 `watch` 当常驻循环 | 它「退出」就是通知信号；每次处理完重新挂 |
| 解析人类摘要 | `--json` 的 stdout 是纯 JSON/NDJSON；人类摘要只在默认模式出现 |
| Flutter 版收件箱路径 | 反馈在 `data/inbox/`：用 `python flutter/watch.py` 或 `pokechat.py watch --dir data/inbox --json` |
| 端口冲突 | 8123 可能被其它项目占用；换 `--port` / `POKECHAT_PORT`，不要 kill 别人的进程 |

## 🔌 接入你自己的项目

### 原生 HTML

```html
<script src="pokechat.js"></script>
<script>
  PokeChat.init();  // 零参：自动探测后端；探测不到 = 本地模式
</script>
```

### 接入 Vibe-Astock 本地后端（2026-08-22 实测）

本地后端接口是 `/api/ui-feedback` 系（不是开源 server.py 的 `/api/feedback`），
通过 `apiPrefix` + `queueApi` 对齐：

```html
<script src="/pokechat/pokechat.js"></script>
<script>
  PokeChat.init({
    endpoint: "",                        // 同源：后端就是本站
    apiPrefix: "/api/ui-feedback",       // 反馈提交/状态（开源版默认 /api/feedback）
    queueApi: "/api/ui-feedback/queue",  // 队列后端持久化（刷新不丢；不配则仅 localStorage）
  });
</script>
```

Vibe-Astock 已用此方式把内置反馈系统整体切换为 PokeChat（`frontend/index.html` 引入，
Layout 内置实现移除）。

## 🏷️ 组件标识（data-name）规范（2026-08-23）

选择组件时，PokeChat 会**向上查找最近的 `data-name` 属性**，显示在反馈弹窗「名称」行
（没有则隐藏该行）并随反馈数据提交（`name` 字段），方便 AI 精确定位组件。

`data-name` 是**通用组件标识规范**（不只是 PokeChat——测试/调试/自动化脚本都可读），
PokeChat 只是消费者之一。接入项目建议遵循：

### 命名规则

```text
模块-类型-标识
```

| 场景 | 示例 |
|---|---|
| 唯一标识（指标 key / 股票代码 / 分组名） | `si-item-hist_sideways`、`si-group-历史形态`、`paper-row-600721` |
| 循环组件（无稳定业务标识） | 用序号：`paper-row-0`、`paper-closed-row-2`、`compare-row-5`、`first-board-1` |
| 容器/区块 | `paper-stats`、`paper-holdings`、`compare-table`、`stock-news` |

### 添加规则

1. **粒度**：只给关键可交互组件 / 循环项 / 语义区块加，不需要每个元素都加——
   点选元素内部任意位置时，自动向上命中最近的 data-name
2. **唯一标识优先**：循环项有关键业务标识（指标 key、股票代码）时用业务标识；
   没有稳定标识的纯展示循环项用序号（数据变化后序号错位可接受，配合页面/内容可索引）
3. **稳定优先**：标识不含易变内容（如实时价格、时间戳），避免每次反馈都变
4. 组件删除/重命名时同步更新对应 data-name

### React 示例

```tsx
{indicators.map((it) => (
  <div key={it.key} data-name={`si-item-${it.key}`} className="card">...</div>
))}
{rows.map((r, i) => (
  <tr key={r.code} data-name={`paper-row-${i}`}>...</tr>
))}
```

### React / Vue / 任何框架

`pokechat.js` 是**框架无关**的原生 DOM 实现，直接 `<script>` 引入后 `PokeChat.init()` 即可，不依赖框架运行时。

## 🖥 后端接口

| 接口 | 方法 | 说明 |
|---|---|---|
| `/api/feedback` | POST | `{items:[{path,selector,name,text,note}]}` 批量提交，落盘 `data/` |
| `/api/feedback/status` | GET | `{pending,processing,done}` 状态（done 条目带 `conclusion` 回复） |
| `/api/feedback/<id>` | PUT | 更新等待中的反馈（`note` / `editing`），客户端「编辑」依赖此接口 |
| `/api/feedback/<id>/conclusion` | POST | 处理端回写结论 `{conclusion:"..."}`，自动移入 `done/`（pending/processing/done 位置均可回写） |
| `/api/feedback/config` | GET | 客户端配置（`client` 段 + 服务信息），零参 init 可读 |
| `/api/feedback/health` | GET | 健康检查（doctor / 自动探测用） |

## 🤖 AI 处理端（agent / loop）接入

PokeChat 只负责「收集反馈」；**处理端由用户主动启动**：

> 完整的 AI 使用方式（标准动作、契约要点、可粘贴提示词、AI 版常见坑）见上文
> 「🤖 给 AI 的快速上手」。

**A. 事件监听（推荐）：`python pokechat.py watch --json`**

放在你自己的 AI 会话里当后台任务：脚本「发现新反馈 → 输出 NDJSON → 退出」，
**退出本身就是通知信号**；处理完把结论写回同一条反馈即可。
`--once --json` 只读查看待处理，`--timeout N --json` 最多等 N 秒。
旧入口 `scripts/watch.py` 语义相同，仍可用。
完整的命令/参数/输出/错误/退出码见 `python pokechat.py schema --json`。

**B. 常驻处理（显式开启）：`python pokechat.py up --agent <命令>`**

```bash
python pokechat.py up --agent auto                              # 探测 claude / codex / dsh
python pokechat.py up --agent "claude -p --permission-mode acceptEdits"
python pokechat.py up --agent "python my_agent.py" --dry-run    # 只打印将执行的内容
```

命令契约：**追加一条渲染好的 prompt 作为最后一个参数执行 → stdout 全文 = conclusion**；
超时 / 重试 / 日志见 `.pokechat.json` 的 `agent` 段与 `data/agent.log`。
prompt 模板是 `.pokechat.prompt.md`（可改，含组件路径 / 选择器 / 文案 / 备注 / 截图变量）。

文件状态约定（前端对话面板据此显示）：
- `data/*.json` = 等待调度（pending）
- `data/processing/*.json` = 处理中
- `data/done/*.json` = 已完成（带 `conclusion` = AI 回复全文）

> 两种都不启动 = 只有收集没有回复，属"记录模式"。


### ⚠️ 多项目 / 多工作目录同时使用（2026-09-14 实测踩坑）

同一个 AI agent 会话里接**多个项目**（例如同一份代码的多个 checkout）时，有两个坑会让反馈
**静默丢失**——**没有任何报错**，最难查的一类：

| 坑 | 失败场景 | 正确做法 |
|---|---|---|
| **状态基线文件全局共用** | 事件监听脚本（watcher）用「已见**文件名**」做基线。基线文件是全局一个路径时：A 项目先收到 `120000.json`，B 项目收到**自己**的同名反馈 → 被当成「已见」→ `新文件 - 已见` 为空 → **watcher 永不触发** | 基线文件**必须按项目分开**（路径带项目目录名/哈希）。文件名精度只到秒，跨项目撞名非常常见 |
| **队列目录共用** | 多个 checkout 共用同一个队列目录（如都把 `data/` 指向同一处）时，**谁启动 loop 就用谁的代码处理全部反馈** → 跨项目误改 | 队列放**各自仓库根**下（如 `<repo>/ui_feedback/`），**不要**走共享的 `data/` |

**自检清单**（动这几处代码时逐个核）：
1. watcher / loop 的**收件箱目录** ∈ 本项目
2. watcher 的**状态基线文件** ∈ 本项目（最容易漏的一个）
3. 状态查询接口：不传项目参数时落到本项目；传了参数才是**只读**看别的项目
4. 提交（`POST`）**永远只写本项目**——跨项目只能看不能改

**平台差异**（写 watcher 时）：

| 平台 | 监听方式 | 启动 |
|---|---|---|
| macOS / BSD | `kqueue`（`EVFILT_VNODE` + `NOTE_WRITE`）阻塞监听目录变化，毫秒级、**真事件驱动** | `python3 scripts/watch.py` |
| Windows | **没有 kqueue** → 回退 **2 秒轮询**（`os.listdir` 比对文件名） | `python scripts\watch.py --poll` |

**两个容易踩的细节**：

- 事件驱动的 watcher 发现新反馈后**必须退出**——**「退出」本身就是给 agent 的通知信号**。
  写成死循环就会永远不退出、也就永远不会通知。代价是：**每处理完一条都要重启一次**。
- **Windows 控制台是 GBK**：打印含中文的反馈 JSON 时，`ensure_ascii=False` 会乱码，严重时
  `UnicodeEncodeError` **直接崩掉**（那就永远等不到通知）→ 脚本开头加
  `sys.stdout.reconfigure(encoding="utf-8", errors="replace")`。
  附带一个：Python 原生把 `/tmp/x.json` 解析成**盘符根** `D:\tmp\x.json`，而 Git Bash 的 `/tmp`
  是**另一个目录**——写死 `/tmp` 的路径在两端不是同一个文件，跨工具排查时会看岔。

## 🔧 第三方项目接入 FAQ / 排查

| 现象 | 原因 / 排查 |
|---|---|
| **UI 显示不对**（弹窗/按钮样式被改） | 项目 CSS 覆盖了 PokeChat 样式。PokeChat 所有类带 `pc-` 前缀且选择器用 `[data-pokechat]` 提升优先级；z-index 用 2147483000（最高层）。若仍被覆盖：检查项目是否有全局 `* { ... }` reset 或 transform/filter 创建了新的层叠上下文 |
| **快捷键（Ctrl+F / Enter）不生效** | 1) 项目全局 keydown 拦截并 `stopPropagation`——PokeChat 在 document capture 阶段监听，若项目在 window 级拦截可能失效；2) 页面在 **iframe / Web Components Shadow DOM** 内——document 级监听收不到内部事件；3) 焦点在项目自己的输入框时，PokeChat 的 Enter 只对弹窗内输入框生效 |
| **点击发送 / 直接发送无效** | 1) 未连接服务：零参 `init()` 会自动探测（同源 → `127.0.0.1:8123`），探不到进**本地模式**——反馈存浏览器、不丢内容，界面上有「未连接服务 · 点此连接」引导；要 AI 处理先 `python pokechat.py up`；2) 已连接：看 Network 里 POST `/api/feedback` 是否 200（CORS 由 `pokechat.py` 放行）；3) 按钮被项目 CSS 遮住（z-index 低于项目元素） |
| **无 AI 回复（一直等待调度）** | **PokeChat 只负责收集，处理端要你主动启动**：在 AI 会话里 `python pokechat.py watch`（退出 = 通知）；或显式 `python pokechat.py up --agent auto` 常驻处理。见上方「启动处理端」 |
| **悬浮按钮不显示** | 1) 生产域名 dev-only：默认不挂载，加 `?pokechat=1` 或 `PokeChat.init({enabled:true})`；2) 是否在 iframe/shadow DOM 内（PokeChat 注入 `document.body`，iframe 内互不可见）；3) `body` 未就绪就调用 `init`（新版自动等 DOMContentLoaded） |
| **多项目时反馈被静默吞掉** | 事件监听脚本的**状态基线文件是全局共用的** → 跨项目同名文件被当成「已见」，watcher 永不触发且**无任何报错**。修：基线文件路径带项目标识。详见上方「多项目 / 多工作目录同时使用」 |

**接入检查清单**：
1. `PokeChat.init()` 直接调即可（零参自动探测；需要固定后端就用 `init({ endpoint })`）
2. `python pokechat.py doctor` 全绿：配置 / 数据目录 / 服务 / Agent / 客户端
3. 点 🎯 进入选择模式 → 悬停出现虚线高亮（**若没有：页面在 iframe/Shadow DOM 内**，需把 PokeChat 脚本也放进该容器）
4. 点组件弹备注 → 填备注 → Enter 发送（**若 Enter 无效：焦点在别处**，点一下输入框内再按）
5. 已连接时点发送 → Network 里应有 POST → 状态变"等待调度"（**若没启动处理端：一直等待，属正常**）

## ⚙️ 配置

配置优先级：**CLI 参数 > 环境变量 > `.pokechat.json` > 默认值**。

### `.pokechat.json`（`python pokechat.py init` 生成）

| 字段 | 默认 | 说明 |
|---|---|---|
| `dataDir` | `./data` | 收件箱目录（相对配置文件所在目录） |
| `server.host` / `server.port` | `127.0.0.1` / `8123` | 端口被占用时自动向后探测 |
| `client.enabled` | `"dev"` | **dev-only（已拍板）**：`dev` / `force` / `off` |
| `client.directSend` | `true` | 立即发送；`false` 恢复「加入队列 → 批量发送」 |
| `client.theme` | `"auto"` | 跟随系统明暗；也可固定 `dark` / `light` |
| `agent.mode` | `"off"` | 默认不跑 AI；`command` / `api` 需显式开启 |
| `agent.command` | `[]` | `up --agent` 时执行的命令（stdout 全文 = conclusion） |
| `agent.timeoutSec` / `agent.retries` | `600` / `1` | 单条处理的超时与重试 |

环境变量：`POKECHAT_DIR` / `POKECHAT_PORT` / `POKECHAT_AGENT` / `POKECHAT_AGENT_MODE` /
`POKECHAT_API_KEY` / `POKECHAT_ENABLED` / `POKECHAT_JSON`（=1 时命令默认机器可读输出）。

### 客户端 `PokeChat.init()` 选项

| 选项 | 默认 | 说明 |
|---|---|---|
| `endpoint` | `""` | 后端地址；不传 = 自动探测（同源 → `127.0.0.1:8123`） |
| `apiPrefix` | `"/api/feedback"` | 接口前缀（接其他本地后端时改） |
| `directSend` | `true` | 立即发送 / 队列模式 |
| `enabled` | `"dev"` | `true` 强制挂载、`false` 关闭；生产临时开启：`?pokechat=1` |
| `bridge` | — | 原生宿主注入的桥（WebView 模式，见「宿主接入」） |

### 测试与自检

```bash
python pokechat.py doctor                        # 配置 / 数据目录 / 服务 / Agent / 客户端
python -m unittest discover -s tests -v          # 控制面 + CLI 契约 + HTTP 集成（35 条）
python tests/web/run_smoke.py                    # headless Chrome 真实浏览器冒烟（7 场景）
cargo test --manifest-path rust/Cargo.toml       # Rust 核心库
cd flutter && flutter test                       # Flutter 包（25 条）
```

## 📦 目录结构

```
pokechat/
├── index.html            # Demo 页（由 pokechat.py 服务，也可直接打开）
├── pokechat.js           # 唯一 UI 实现（原生 JS，零依赖）
├── pokechat.py           # 控制面 CLI：init/serve/up/watch/doctor/schema（--json 契约）
├── AGENTS.md             # 给 AI 的最短使用说明（CLI 优先，无 MCP）
├── server.py             # 旧后端（保留兼容；新项目用 pokechat.py）
├── .pokechat.json        # 项目配置（不写 = 全默认）
├── .pokechat.prompt.md   # 处理端 prompt 模板（可改）
├── scripts/
│   └── watch.py          # 旧监听入口（语义同 pokechat.py watch）
├── tests/                # Python 单测 + CLI 契约 + tests/web 浏览器冒烟
├── docs/                 # 升级设计 + 接入文档 + cli-contract.md（自动生成）
├── flutter/              # Flutter 版（UI 统一为 JS + WebView）
│   ├── lib/              # package:pokechat
│   └── example/          # 可直接 flutter run 的示例
├── rust/                 # Rust 版（核心库 + pokechat-webview PoC）
│   ├── src/              # model / store / registry
│   ├── tests/            # 集成测试
│   └── pokechat-webview/ # wry WebView 容器 PoC
├── data/                 # 运行时收件箱（pending → processing → done，git 忽略）
├── README.md
└── LICENSE               # MIT
```

## 🤝 贡献

欢迎 PR / Issue：
- 功能建议（新的选择模式交互、面板主题等）
- Bug 修复
- 前后端集成示例（Vue/React 组件封装）

## 📄 License

[MIT](LICENSE) © hi-clyoo
