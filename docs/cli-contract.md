# PokeChat CLI 契约（自动生成）

> 由 `python pokechat.py schema --format markdown` 生成；改 CLI 时重新生成，不要手改。

PokeChat 控制面 CLI：HTTP 服务 / 收件箱 / 事件监听 / 可选 Agent / 自检 / 机器可读 schema。

给人（手动、CI）和 AI agent 共用的单一 CLI 契约：参数、输出、错误、退出码都是稳定的。
AI 优先使用 `--json`（或环境变量 POKECHAT_JSON=1）：stdout 只输出数据，日志/进度一律走 stderr；
失败时统一返回结构化错误信封（code/message/hint/next/retryable/exitCode），可直接据此自愈。
MCP 暂不提供（目标是把 CLI 本身做成可被 agent 发现和调用的工具）。

## 机器可读输出

- 开关：`--json`（任意子命令）或环境变量 `POKECHAT_JSON=1`
- stdout：数据（JSON / NDJSON）；stderr：日志/进度/警告
- 失败信封：`{ok:false, code, message, hint, next, retryable, exitCode, docs}`

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 1 | doctor 自检有 fail（仅 doctor） |
| 2 | 用法/参数错误（USAGE） |
| 3 | 状态错误（STATE：找不到条目等） |
| 4 | 配置错误（CONFIG：配置/目录不可用） |
| 5 | 环境/服务错误（ENV：端口被占用、服务不可达） |
| 130 | 被 Ctrl+C 中断 |

## 快速开始

- `python pokechat.py init --json`
- `python pokechat.py doctor --json`
- `python pokechat.py up                # 需要 UI/浏览器时起服务`
- `python pokechat.py watch --json      # 用户在自己的 AI 会话里等通知并处理`

## Agent 决策树

- 1. 先 `python pokechat.py doctor --json`；ok=false 就按 checks[].hint / next 修。
- 2. 要等用户反馈：`python pokechat.py watch --json`（被通知后拿到 NDJSON item，然后处理并写 conclusion 到同一条目）。
- 3. 只想看当前待处理：`watch --once --json`（只读，不推进基线）。
- 4. 需要 UI/浏览器拉数据：`python pokechat.py up --json`（服务会常驻，用 Ctrl+C 停）。
- 5. 想让 AI 全自动常驻处理（不推荐默认）：`up --agent auto --json`。
- 6. 处理完一条后：把 conclusion 写回同一条 JSON（或 POST /api/feedback/<id>/conclusion），然后重新挂 watch。
- 7. 任何参数不确定：`python pokechat.py schema --json` 或 `python pokechat.py <cmd> --help`。

## 命令

### `init`

**用途**：初始化项目：生成 .pokechat.json / .pokechat.prompt.md / data 目录 / 追加 .gitignore。

**什么时候用**：第一次接入某个项目时执行；幂等，可重复执行（不加 --force 时不会覆盖已有配置）。

**副作用**：写配置与 prompt 模板、创建 data/ 子目录、向 .gitignore 追加 data/ 与 .pokechat/。

**用法**：

```bash
python pokechat.py init [--dir ROOT] [--force] [--json]
```

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--dir` | string | 否 | cwd | 项目根目录（默认当前目录） |
| `--force` | bool | 否 | False | 覆盖已存在的配置 |
| `--json` | bool | 否 | False | 机器可读输出 |

**输出**：

- 格式：`single-json`
- fields：
  - `ok`：true
  - `event`：init.done
  - `config`：配置文件绝对路径
  - `configCreated`：是否新建配置
  - `configSkipped`：是否因为已存在而跳过
  - `prompt`：prompt 模板路径
  - `promptCreated`：是否新建 prompt 模板
  - `dataDir`：数据目录绝对路径
  - `gitignoreAdded`：本次追加的 .gitignore 条目
  - `next`：建议的下一条命令数组

**示例**：

```bash
python pokechat.py init --json
python pokechat.py init --dir ../my-app --json
```

**错误码**：USAGE, CONFIG_NOT_WRITABLE

**退出码**：

- `0`：成功
- `2`：参数错误
- `4`：目标目录不可写

### `serve`

**用途**：只启动 HTTP 服务（UI 数据面），不处理反馈。

**什么时候用**：只需要浏览器/WebView 客户端拉 UI、状态和历史时；处理反馈用 watch（或 up --agent）。

**副作用**：监听 127.0.0.1:8123（或配置端口），写 data/server.json，Ctrl+C 退出。

**用法**：

```bash
python pokechat.py serve [--dir DATA] [--host HOST] [--port PORT] [--json]
```

**前置条件**：

- 建议先执行 init（没有配置也能用默认值）

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--dir` | string | 否 | — | 数据目录（默认 dataDir） |
| `--host` | string | 否 | 127.0.0.1 | 监听地址 |
| `--port` | int | 否 | 8123 | 端口；被占用时自动向后探测 12 个 |
| `--json` | bool | 否 | False | 启动时打印一行 JSON 事件 |

**输出**：

- 格式：`json-line-then-serve`
- fields：
  - `ok`：true
  - `event`：server.started
  - `url`：实际监听地址
  - `host`：实际 host
  - `port`：实际 port
  - `dataDir`：数据目录
  - `pid`：进程号
  - `agent`：{'mode': 'off'}

**示例**：

```bash
python pokechat.py serve --json
```

**错误码**：ENV_PORT_BUSY, CONFIG_NOT_WRITABLE

**退出码**：

- `0`：正常退出
- `2`：参数错误
- `4`：数据目录不可写
- `5`：端口/网络错误

### `up`

**用途**：启动 HTTP 服务；显式 --agent 时才常驻自动处理反馈（默认不跑任何 AI）。

**什么时候用**：需要 UI + 自动处理时；或 `--once` 只处理一轮 pending。默认推荐 watch（用户在自己会话里处理）。

**副作用**：同 serve；--agent 时额外起后台线程执行命令（并发 1），并写 data/agent.log。

**用法**：

```bash
python pokechat.py up [--dir DATA] [--host HOST] [--port PORT] [--agent [CMD]] [--dry-run] [--once] [--json]
```

**前置条件**：

- 若要 --agent：对应的 agent CLI 已安装，或配置 agent.command

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--dir` | string | 否 | — | 数据目录 |
| `--host` | string | 否 | 127.0.0.1 | 监听地址 |
| `--port` | int | 否 | 8123 | 端口 |
| `--agent` | string | 否 | — | 显式启用处理端：auto / api / 任意命令字符串；不传 = off |
| `--dry-run` | bool | 否 | False | 只打印将执行的内容，不真正执行 |
| `--once` | bool | 否 | False | 只处理一轮 pending 后退出，不起服务 |
| `--json` | bool | 否 | False | 机器可读输出 |

**输出**：

- 格式：`json-line(s)`
- events：
  - `server.started`：同 serve 的字段 + agent.mode/agent.label
  - `up.once`：processed / dryRun / agent / dataDir

**示例**：

```bash
python pokechat.py up --json
python pokechat.py up --agent auto --json
python pokechat.py up --agent "claude -p" --once --json
```

**错误码**：ENV_PORT_BUSY, CONFIG_AGENT_COMMAND, CONFIG_NOT_WRITABLE

**退出码**：

- `0`：成功
- `2`：参数错误
- `4`：配置错误
- `5`：端口/网络错误

### `watch`

**用途**：等待新反馈；发现后输出并退出（退出=通知信号）。

**什么时候用**：推荐处理方式：用户在自己的 AI 会话里把它当后台任务挂上，被通知后用 --json 拿到条目。不要写成死循环。

**副作用**：发现新反馈后更新按项目分开的已见基线（--once 不更新，纯只读）。

**用法**：

```bash
python pokechat.py watch [--dir DATA] [--state FILE] [--interval SEC] [--poll] [--timeout SEC] [--once] [--json]
```

**前置条件**：

- 通常先执行 init；收件箱目录不存在会自动创建

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--dir` | string | 否 | — | 收件箱目录（默认 dataDir） |
| `--state` | string | 否 | — | 已见文件基线路径（默认按项目路径哈希生成） |
| `--interval` | float | 否 | 2.0 | 轮询间隔秒 |
| `--poll` | bool | 否 | False | 强制轮询（Windows 建议；无 kqueue 时自动回退） |
| `--timeout` | float | 否 | — | 阻塞模式最多等待 N 秒；超时返回 timedOut=true |
| `--once` | bool | 否 | False | 只报告当前 pending，不推进基线 |
| `--json` | bool | 否 | False | 机器可读输出 |

**输出**：

- formats：
  - `once+json`：单个信封 {ok,mode:"once",count,items[],inbox,timedOut:false}
  - `block+json`：每条新反馈一行 NDJSON（item 对象）；超时额外一行 {ok,mode:"watch",count:0,timedOut:true,inbox}
  - `once+human`：每条 pending 一行 JSON + 一行人类摘要
  - `block+human`：每条新反馈一行 JSON，无摘要
- itemFields：
  - `file`：收件箱文件名
  - `ts`：条目 id（毫秒级时间戳）
  - `path`：页面/路由
  - `selector`：组件选择器
  - `name`：组件名称（data-name / Semantics）
  - `text`：组件文案
  - `note`：用户备注
  - `image`：截图相对路径（可选）
  - `conclusion`：AI 结论（已处理时存在）

**示例**：

```bash
python pokechat.py watch --json
python pokechat.py watch --once --json
python pokechat.py watch --timeout 30 --json
```

**错误码**：USAGE, CONFIG_NOT_WRITABLE

**退出码**：

- `0`：成功（发现反馈或超时）
- `2`：参数错误
- `4`：目录不可写

### `doctor`

**用途**：全链路自检：配置 / 数据目录 / 服务 / Agent / 客户端 / gitignore。

**什么时候用**：接入后第一步；任何“没反应/没回复”问题先跑它。

**副作用**：只读（会创建必要的空数据目录结构以便探测可写性）。

**用法**：

```bash
python pokechat.py doctor [--dir DATA] [--json]
```

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--dir` | string | 否 | — | 数据目录 |
| `--json` | bool | 否 | False | 机器可读输出 |

**输出**：

- 格式：`single-json`
- fields：
  - `ok`：是否没有 fail
  - `code`：OK | CHECK_FAILED
  - `checks`：每项 {level,name,detail,hint}
  - `exitCode`：0 或 1
  - `next`：失败时建议执行的命令数组

**示例**：

```bash
python pokechat.py doctor --json
```

**错误码**：USAGE

**退出码**：

- `0`：全部通过
- `1`：有 fail 项
- `2`：参数错误

### `schema`

**用途**：输出本 CLI 的机器可读规格（等价 MCP 的 tools/list；MCP 暂不提供）。

**什么时候用**：AI/CI 需要发现命令、参数、输出、错误和退出码时；先读 schema 再调用，不要猜。

**副作用**：只读。

**用法**：

```bash
python pokechat.py schema [--format json|markdown] [--command NAME]
```

**参数**：

| 参数 | 类型 | 必填 | 默认 | 说明 |
|---|---|---|---|---|
| `--format` | enum | 否 | json | 输出格式 |
| `--command` | string | 否 | — | 只看某个命令的规格 |

**输出**：

- 格式：`json-spec-or-markdown`
- fields：
  - `JSON`：本文件的全部内容

**示例**：

```bash
python pokechat.py schema --json
python pokechat.py schema --command watch
python pokechat.py schema --format markdown > docs/cli-contract.md
```

**错误码**：USAGE

**退出码**：

- `0`：成功
- `2`：参数错误

## 相关文档

- `AGENTS.md`：给 AI 的最短使用说明
- `docs/cli-contract.md`：本文件
- `README.md` / `docs/integration-web.md` / `docs/integration-flutter.md`：接入指南

