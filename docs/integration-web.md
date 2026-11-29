# 60 秒接入 Web：PokeChat

> 目标：任何 Web 项目接一行脚本 + 跑一条命令，就能点选组件 → 写备注 → AI 处理 → 面板回复。

## 1. 起服务（一次）

```bash
cd PokeChat
python pokechat.py init     # 一次性：生成 .pokechat.json / data/ / .pokechat.prompt.md
python pokechat.py up       # http://127.0.0.1:8123（默认不跑 AI）
```

## 2. 接客户端（一行）

```html
<script src="pokechat.js"></script>
<script>PokeChat.init();</script>
```

零参 `init()` 的行为：

1. 有原生宿主桥（`window.pokechatBridge`）→ **宿主模式**（UI 由 JS 画，拾取交给原生，见 §4）
2. 否则自动探测后端：`localStorage['pokechat-endpoint']` → 同源 `/api/feedback/status` →
   `http://127.0.0.1:8123`；探测成功 → HTTP 模式
3. 都失败 → **本地模式**：反馈存 `localStorage`（不丢内容），浮窗出现「未连接服务 · 点此连接」，
   点开可填地址、测试连接，不用改代码

固定后端/网关：

```html
<script>PokeChat.init({ endpoint: "http://127.0.0.1:8123" });</script>
```

## 3. 启动处理端（你在自己的 AI 会话里做）

```bash
python pokechat.py watch --json             # 新反馈 → NDJSON → 退出（退出 = 通知信号）
python pokechat.py watch --once --json      # 只读：当前 pending，不推进基线
python pokechat.py watch --timeout 30 --json  # 最多等 30s；超时 {timedOut:true}，方便 agent 循环
```

拿到 `file/path/selector/name/text/note` 后改代码或回答，把 `conclusion` 写回同一条反馈
（或 `POST /api/feedback/<id>/conclusion`）→ 面板 10s 内显示。处理完重新挂 `watch`。

**CLI 契约（AI 用法，无 MCP）**：参数/输出/错误/退出码见 `python pokechat.py schema --json`；
`--json` 时 stdout 只有 JSON/NDJSON、日志走 stderr；失败返回结构化错误信封
（`ok:false, code, message, hint, next, retryable, exitCode`）。最短说明见
[AGENTS.md](../AGENTS.md)，完整契约见 [cli-contract.md](cli-contract.md)。

想要常驻自动处理才显式开（默认不会跑 AI）：

```bash
python pokechat.py up --agent auto --json
```

## 4. 原生宿主（WebView）接入

宿主（Flutter / Rust / 任意 WebView 容器）把 JS UI 装起来，自己负责「拾取」和「摆位」：

```js
// 宿主页面加载完成后注入（send 由宿主提供，把 JSON 传给原生）
window.PokeChat.attachHost({ send: function (msg) { /* 原生通道 */ } });
```

- JS → 宿主：`ui.ready`、`ui.rect {surface:"launcher"|"note"|"panel", rect:[x,y,w,h], visible}`、
  `pick.start`、`pick.cancel`、`ui.focus {surface:"note"}`、`submit {items}`
- 宿主 → JS：`PokeChat.receive({type:"pick.selected", payload:{selector,name,text,path,rect,image}})`
  - `config {payload:{endpoint, apiPrefix, directSend}}`
  - `reply.sync {payload:{status:{pending,processing,done}}}`
- 拾取约定：JS 发 `pick.start` → 宿主**收起 WebView / 转原生全屏拾取** → 命中后回 `pick.selected`
  → JS 弹备注卡（宿主按 `ui.rect.note` 把 WebView 摆回来）

## 5. 配置（全部有默认值）

| 项 | 默认 | 说明 |
|---|---|---|
| `PokeChat.init({endpoint})` | `""` | 不传 = 自动探测 |
| `apiPrefix` | `/api/feedback` | 换后端时改 |
| `directSend` | `true` | `false` = 加入队列后批量发送 |
| `enabled` | `"dev"` | dev-only；生产临时开启 `?pokechat=1` / `init({enabled:true})` |
| `.pokechat.json` | — | `dataDir` / `server.port` / `agent.*`（见 README） |

## 6. 故障对照

| 现象 | 原因 / 修法 |
|---|---|
| 浮窗不出现 | 生产域名默认 dev-only → 加 `?pokechat=1`；或在 iframe / Shadow DOM 内 |
| 发送失败 | 服务没起或端口不同：`python pokechat.py up`，点浮窗上的「未连接服务」连接；失败内容会自动存本地队列 |
| 一直「等待调度」 | 没启动处理端：在你的 AI 会话里 `python pokechat.py watch` |
| 编辑备注没生效 | 旧 `server.py` 缺 PUT；换 `python pokechat.py up` |
| 样式被宿主改坏 | P1 会用 Shadow DOM 隔离；临时可提高宿主容器 z-index 或减少全局 `* { }` reset |
| 多 checkout 互相干扰 | 基线按项目分开；`dataDir` 各自仓库独立，别指向共享目录 |

## 7. 自检与 AI 契约

```bash
python pokechat.py doctor --json           # 全链路自检（结构化 checks/hint/next）
python pokechat.py schema --json           # 机器可读命令规格（AI/CI 用）
python pokechat.py watch --once --json     # 只读查看当前待处理
python tests/web/run_smoke.py              # headless Chrome 真实浏览器冒烟（7 场景）
```
