# AGENTS.md — PokeChat 的 AI 使用约定（CLI 优先）

> 给 AI coding agent 看：PokeChat 的**唯一集成契约是 CLI**（暂不提供 MCP）。
> 机器可读规格：`python pokechat.py schema --json`
> 完整契约文档：`docs/cli-contract.md`；人类接入指南：`README.md` / `docs/integration-*.md`

## 必须遵守的规则

1. **先自检**：`python pokechat.py doctor --json`；`ok=false` 时按 `checks[].hint` / `next` 修。
2. **不要猜参数**：不确定就跑 `python pokechat.py schema --json` 或 `<cmd> --help`。
3. **用机器可读模式**：命令后加 `--json`（或设 `POKECHAT_JSON=1`）。
   stdout 只输出 JSON/NDJSON；日志在 stderr，不要混读。
4. **错误即数据**：失败时 stdout 是
   `{ok:false, code, message, hint, next, retryable, exitCode}`，
   优先按 `next` / `hint` 自愈，不要盲目重试。
5. **不要写死端口**：8123 可能被同机其它 PokeChat 实例占用；
   用 `--port` / `POKECHAT_PORT`，以 `up --json` 返回的实际端口为准。
6. **不要 kill 别人的 PokeChat 进程**；本项目实例只用自己的端口与 `dataDir`。
7. **`watch` 不要写成死循环**：它的「退出」就是通知信号；处理完重新挂一次。

## 处理一条反馈的标准流程

1. 在当前用户会话里把 `python pokechat.py watch --json` 当后台任务跑。
2. 它发现新反馈后输出 NDJSON item 并退出；读 `file / path / selector / name / text / note`。
3. 定位源码并修改（或直接回答）；改完给用户 1~3 句人话结论。
4. 把结论写回同一条反馈：直接编辑 `data/<id>.json` 加 `conclusion`，
   或（daemon 在跑时）`POST /api/feedback/<id>/conclusion`。
5. 需要看当前待处理：`watch --once --json`（只读，不推进基线）。
6. 想常驻自动处理（不推荐默认）：`up --agent auto --json`，必须由用户显式启动。

## 命令速查

| 目的 | 命令 |
|---|---|
| 初始化项目 | `python pokechat.py init --json` |
| 全链路自检 | `python pokechat.py doctor --json` |
| 起服务（UI 数据面） | `python pokechat.py up --json` |
| 等一条反馈（推荐） | `python pokechat.py watch --json` |
| 看当前待处理 | `python pokechat.py watch --once --json` |
| 最多等 N 秒 | `python pokechat.py watch --timeout 30 --json` |
| 处理一轮 | `python pokechat.py up --once --json` |
| 查命令规格 | `python pokechat.py schema --json` |

## 三端接入（UI 是同一份 `pokechat.js`）

- **Web**：`<script src="pokechat.js"></script>` + `PokeChat.init()`。
- **Flutter**：`PokeOverlay.shared(port: ..., store: ...)` 包一层（见 `docs/integration-flutter.md`）。
  Flutter 版反馈落在 `data/inbox/`：处理端用 `python flutter/watch.py`（stdout 是 NDJSON，
  stderr 是人类描述），或 `python pokechat.py watch --dir data/inbox --json`。
- **Rust / egui**：WebView 容器 + 每帧用 `Registry` 注册可点控件（见 `rust/pokechat-webview/README.md`）。
- native 端只做「WebView 容器 / 拾取 / 桥」，不要重写 UI。

## 不要做

- 不要假设 MCP（暂未提供）；不要依赖 GUI 点击完成自动化任务。
- 不要往仓库 `data/` 提交运行时反馈（已 gitignore）。
- 不要修改 `server.py` 等旧入口来“修问题”，用 `pokechat.py`。
