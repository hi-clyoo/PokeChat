#!/usr/bin/env python3
"""PokeChat 控制面 —— 服务 / 收件箱 / 事件监听 / Agent / 自检 / 初始化。

单文件、零第三方依赖（仅 Python 标准库）。它是 `server.py` 的升级替代：
HTTP 接口向后兼容，额外补上了客户端一直在调、但旧后端没实现的 PUT 接口，
并统一了 `.pokechat.json` 配置。**默认不跑任何 AI**：处理端由用户主动启动
（`pokechat watch` 挂在自己的 AI 会话里，或显式 `pokechat up --agent`）。

用法：
    python pokechat.py init                 # 生成 .pokechat.json + 数据目录 + 提示
    python pokechat.py up                   # 起服务（HTTP + 收件箱），不跑 AI
    python pokechat.py serve                # 只起服务（同 up 的默认行为）
    python pokechat.py watch                # 事件监听：新反馈打印 JSON 后退出（给 AI 会话）
    python pokechat.py watch --once         # 只看当前 pending，不推进基线
    python pokechat.py up --agent auto      # 显式常驻自动处理（用户主动才开）
    python pokechat.py up --agent "claude -p --permission-mode acceptEdits"
    python pokechat.py doctor               # 全链路自检

接口（与 server.py 兼容并补充）：
    POST /api/feedback                    {items:[{path,selector,name,text,note}]} → 落盘
    GET  /api/feedback/status             {pending,processing,done}（含 conclusion）
    GET  /api/feedback/config             客户端配置（client 段 + 服务信息）
    GET  /api/feedback/health             健康检查
    PUT  /api/feedback/<id>               {note?, editing?, ...} 更新等待中的反馈
    POST /api/feedback/<id>/conclusion    {conclusion:"..."} → 回写并移入 done/
    GET  /                                静态 demo（index.html / pokechat.js）

目录协议（与 scripts/watch.py、Flutter、Rust 一致）：
    data/<id>.json          pending
    data/processing/<id>.json
    data/done/<id>.json     （带 conclusion）
"""
from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

# Windows 控制台默认 GBK：打印中文反馈 JSON 会乱码甚至 UnicodeEncodeError。
try:  # pragma: no cover - 平台相关
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
except Exception:  # noqa: BLE001
    pass

VERSION = "0.2.0"
ROOT = os.path.dirname(os.path.abspath(__file__))
CONFIG_NAME = ".pokechat.json"
PROMPT_NAME = ".pokechat.prompt.md"
GITIGNORE_ENTRIES = ("data/", ".pokechat/")

# 这些文件不算「新反馈」：队列存档、服务状态文件、隐藏文件
SKIP_FILES = {"queue.json", "server.json"}

DEFAULT_PROMPT = """你正在处理一条来自 PokeChat 的 UI 反馈（用户点选了界面元素并写了备注）。

## 组件上下文
- 页面 / 路由：{route}
- 组件选择器：{selector}
- 组件名称：{name}
- 组件文案：{text}
- 用户备注：{note}
- 截图：{image}

## 你要做的
1. 优先用「组件选择器 / 名称 / 文案」在仓库里定位到对应源码（不要凭空猜文件路径）。
2. 按用户备注修改代码；如果不需要改代码（例如纯提问），直接回答。
3. 改完后用 1~3 句用户能看懂的话总结你做了什么、改在哪个文件。

## 输出要求
- 只输出给用户看的结论文字，不要输出 JSON，不要用代码块把整段回复包起来。
- 如果没能改动代码，明确说明原因和你建议的下一步。
"""

DEFAULT_CONFIG = {
    "version": 1,
    "dataDir": "./data",
    "server": {"host": "127.0.0.1", "port": 8123},
    "client": {
        "enabled": "dev",
        "directSend": True,
        "theme": "auto",
        "isolation": "shadow",
        "zIndex": 2000,
    },
    "agent": {
        "mode": "off",
        "command": [],
        "cwd": ".",
        "promptFile": PROMPT_NAME,
        "timeoutSec": 600,
        "concurrency": 1,
        "retries": 1,
    },
}


# --------------------------------------------------------------------------- #
# CLI 契约（agent-friendly）：退出码 / JSON 输出 / 结构化错误信封
# --------------------------------------------------------------------------- #
# 设计目标：CLI 也可以像 MCP 工具一样被 AI 使用——
#   * `schema` 命令给出机器可读的「工具描述」（参数/输出/错误/退出码）；
#   * `--json`（或 POKECHAT_JSON=1）时 stdout 只输出数据，日志走 stderr；
#   * 出错统一返回 {ok:false, code, message, hint, next, retryable, exitCode}。
EXIT_OK = 0
EXIT_CHECK_FAILED = 1  # 仅 doctor：自检有 fail
EXIT_USAGE = 2
EXIT_STATE = 3
EXIT_CONFIG = 4
EXIT_ENV = 5

DOCS_CLI = "docs/cli-contract.md"

# 在 argparse 解析之前就要知道是否要 JSON（argparse 的报错也要走信封）
_JSON_REQUESTED = False


def _env_json_default() -> bool:
    return os.environ.get("POKECHAT_JSON", "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    )


def json_requested(args=None) -> bool:
    """当前调用是否要求机器可读输出（--json / POKECHAT_JSON=1）。"""
    if _JSON_REQUESTED or _env_json_default():
        return True
    return bool(getattr(args, "json", False)) if args is not None else False


def _emit(obj) -> None:
    """stdout 输出一行 JSON（机器可读模式）。"""
    print(json.dumps(obj, ensure_ascii=False), flush=True)


class PokeChatError(Exception):
    """可被 CLI 规约化的错误：结构化信封 + 语义化退出码。

    对 AI 来说，`hint` 解释为什么错，`next` 给出可直接复制执行的下一步命令。
    """

    def __init__(
        self,
        code: str,
        message: str,
        hint: str = "",
        next_cmd: str = "",
        retryable: bool = False,
        exit_code: int = EXIT_STATE,
        docs: str = DOCS_CLI,
    ):
        super().__init__(message)
        self.code = code
        self.message = message
        self.hint = hint
        self.next_cmd = next_cmd
        self.retryable = retryable
        self.exit_code = exit_code
        self.docs = docs

    def envelope(self) -> dict:
        return {
            "ok": False,
            "code": self.code,
            "message": self.message,
            "hint": self.hint,
            "next": self.next_cmd,
            "retryable": self.retryable,
            "exitCode": self.exit_code,
            "docs": self.docs,
        }

    def report(self, use_json: bool) -> int:
        if use_json:
            _emit(self.envelope())
        else:
            log("[pokechat] 错误 %s：%s" % (self.code, self.message))
            if self.hint:
                log("  原因/提示：" + self.hint)
            if self.next_cmd:
                log("  下一步：" + self.next_cmd)
            log("  命令说明：python pokechat.py schema --json")
        return self.exit_code


def _usage_error(message: str, json_mode: bool) -> int:
    return PokeChatError(
        "USAGE",
        message,
        hint="命令或参数不合法；用 `python pokechat.py schema --json` 查看完整参数定义",
        next_cmd="python pokechat.py --help",
        exit_code=EXIT_USAGE,
    ).report(json_mode)


# --------------------------------------------------------------------------- #
# 基础工具
# --------------------------------------------------------------------------- #
def log(msg: str) -> None:
    """控制台日志（stderr，避免污染 watch 的 stdout JSON）。"""
    print(msg, file=sys.stderr, flush=True)


def _deep_merge(base: dict, patch: dict) -> dict:
    """递归合并配置：patch 覆盖 base（dict 逐键合并，其余直接替换）。"""
    out = dict(base)
    for key, value in (patch or {}).items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = _deep_merge(out[key], value)
        else:
            out[key] = value
    return out


def _load_json(path: str):
    """读取 JSON：用 utf-8-sig 容忍 Windows 工具写入的 BOM（否则条目会被静默跳过）。"""
    with open(path, encoding="utf-8-sig") as fh:
        return json.load(fh)


def _atomic_write_json(path: str, obj) -> None:
    """原子写 JSON（先写临时文件再 rename），避免 watcher/面板读到半截文件。"""
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".pokechat-", suffix=".json", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(obj, fh, ensure_ascii=False, indent=None)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.remove(tmp)
            except OSError:
                pass


def _now_stamp() -> str:
    """毫秒级时间戳 id：YYYYMMDD-HHMMSS-mmm（跨客户端避免撞名）。"""
    now = time.time()
    return time.strftime("%Y%m%d-%H%M%S", time.localtime(now)) + "-%03d" % (
        int(now * 1000) % 1000
    )


# --------------------------------------------------------------------------- #
# 配置
# --------------------------------------------------------------------------- #
def locate_config(explicit: str | None = None) -> str | None:
    """定位配置文件：显式路径 > 当前目录向上找 .pokechat.json。"""
    if explicit:
        return os.path.abspath(explicit)
    cur = os.path.abspath(os.getcwd())
    while True:
        candidate = os.path.join(cur, CONFIG_NAME)
        if os.path.isfile(candidate):
            return candidate
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def resolve_config(
    explicit: str | None = None, data_dir: str | None = None, port: int | None = None
) -> dict:
    """加载配置：默认值 < .pokechat.json < 环境变量 < CLI 参数。"""
    cfg = json.loads(json.dumps(DEFAULT_CONFIG))  # deep copy
    root = ROOT
    cfg_path = locate_config(explicit)
    if cfg_path:
        root = os.path.dirname(cfg_path)
        try:
            user_cfg = _load_json(cfg_path)
            if isinstance(user_cfg, dict):
                cfg = _deep_merge(cfg, user_cfg)
        except Exception as exc:  # noqa: BLE001
            log("[pokechat] 读取配置失败，使用默认值：%r" % (exc,))
    else:
        cfg_path = None

    env = os.environ
    if env.get("POKECHAT_DIR"):
        cfg["dataDir"] = env["POKECHAT_DIR"]
    if data_dir:
        cfg["dataDir"] = data_dir
    if env.get("POKECHAT_PORT"):
        try:
            cfg["server"]["port"] = int(env["POKECHAT_PORT"])
        except ValueError:
            log("[pokechat] POKECHAT_PORT 不是整数，忽略")
    if port:
        cfg["server"]["port"] = port
    if env.get("POKECHAT_AGENT_MODE"):
        cfg["agent"]["mode"] = env["POKECHAT_AGENT_MODE"]

    data_path = cfg.get("dataDir") or "./data"
    if not os.path.isabs(data_path):
        data_path = os.path.normpath(os.path.join(root, data_path))
    cfg["dataDir"] = data_path
    cfg["_root"] = root
    cfg["_config_path"] = cfg_path
    return cfg


def ensure_layout(data_dir: str) -> None:
    """创建数据目录结构。"""
    for sub in ("", "processing", "done", "shots"):
        os.makedirs(os.path.join(data_dir, sub), exist_ok=True)


# --------------------------------------------------------------------------- #
# 条目协议（读取侧兼容 Web/Rust 与 Flutter 两套 v1 字段）
# --------------------------------------------------------------------------- #
def normalize_record(rec: dict, stem: str = "") -> dict:
    """把任意 v1 条目归一化：id/ts、route/path、kind 缺省、保留原字段。"""
    out = dict(rec or {})
    rid = str(rec.get("ts") or rec.get("id") or stem or "")
    out["ts"] = rid
    out["path"] = str(rec.get("path") or rec.get("route") or "")
    out.setdefault("selector", "")
    out.setdefault("name", "")
    out.setdefault("text", "")
    out.setdefault("note", "")
    out.setdefault("kind", "feedback")
    out["conclusion"] = str(rec.get("conclusion") or "")
    return out


def _iter_records(directory: str, status: str):
    """遍历某状态目录下的条目（跳过隐藏文件 / queue.json / server.json）。"""
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return
    for name in names:
        if not name.endswith(".json") or name.startswith(".") or name in SKIP_FILES:
            continue
        path = os.path.join(directory, name)
        if not os.path.isfile(path):
            continue
        try:
            rec = _load_json(path)
        except Exception:  # noqa: BLE001
            continue
        if not isinstance(rec, dict):
            continue
        item = normalize_record(rec, stem=name[:-5])
        item["_status"] = status
        item["_file"] = name
        yield item


def collect_status(data_dir: str) -> dict:
    """{pending, processing, done}，每条已归一化，并去掉内部字段。"""
    out = {"pending": [], "processing": [], "done": []}
    for status, sub in (("pending", ""), ("processing", "processing"), ("done", "done")):
        for item in _iter_records(os.path.join(data_dir, sub), status):
            out[status].append({k: v for k, v in item.items() if not k.startswith("_")})
    return out


def pending_files(data_dir: str) -> list:
    """收件箱根目录下的待处理文件（绝对路径，按文件名排序）。"""
    inbox = data_dir
    try:
        names = sorted(os.listdir(inbox))
    except OSError:
        return []
    result = []
    for name in names:
        if not name.endswith(".json") or name.startswith(".") or name in SKIP_FILES:
            continue
        path = os.path.join(inbox, name)
        if os.path.isfile(path):
            result.append(path)
    return result


def find_record(data_dir: str, rid: str):
    """按 id 找条目：返回 (path, status, record) 或 None。"""
    rid = unquote(rid or "")
    for status, sub in (("pending", ""), ("processing", "processing"), ("done", "done")):
        directory = os.path.join(data_dir, sub)
        try:
            names = os.listdir(directory)
        except OSError:
            continue
        for name in names:
            if not name.endswith(".json"):
                continue
            path = os.path.join(directory, name)
            if name[:-5] == rid:
                try:
                    return path, status, _load_json(path)
                except Exception:  # noqa: BLE001
                    return path, status, {}
        # 再按记录内字段匹配（Flutter 的 id / Web 的 ts 可能与文件名不一致）
        for name in names:
            if not name.endswith(".json"):
                continue
            path = os.path.join(directory, name)
            try:
                rec = _load_json(path)
            except Exception:  # noqa: BLE001
                continue
            if not isinstance(rec, dict):
                continue
            if str(rec.get("ts") or rec.get("id") or "") == rid:
                return path, status, rec
    return None


def save_feedback(data_dir: str, items: list) -> list:
    """把客户端提交的条目落盘到 pending，返回生成的 id 列表。"""
    saved = []
    for item in items or []:
        if not isinstance(item, dict):
            continue
        rid = _now_stamp()
        path = os.path.join(data_dir, rid + ".json")
        suffix = 1
        while os.path.exists(path):
            suffix += 1
            path = os.path.join(data_dir, rid + "-%d.json" % suffix)
        rid = os.path.basename(path)[:-5]
        record = {
            "ts": rid,
            "path": str(item.get("path") or ""),
            "selector": str(item.get("selector") or ""),
            "name": str(item.get("name") or ""),
            "text": str(item.get("text") or ""),
            "note": str(item.get("note") or ""),
        }
        for extra in ("route", "kind", "image", "rect"):
            if extra in item:
                record[extra] = item[extra]
        _atomic_write_json(path, record)
        saved.append(rid)
    return saved


def update_record(path: str, patch: dict) -> dict:
    """原地更新条目字段（PUT 用），保留其余字段。"""
    rec = {}
    try:
        rec = _load_json(path)
        if not isinstance(rec, dict):
            rec = {}
    except Exception:  # noqa: BLE001
        rec = {}
    allowed = ("note", "text", "selector", "name", "path", "route", "editing")
    for key in allowed:
        if key in patch:
            rec[key] = patch[key]
    _atomic_write_json(path, rec)
    return rec


def complete_record(data_dir: str, rid: str, conclusion: str):
    """回写结论并移入 done/；返回 (ok, 记录或错误信息)。"""
    found = find_record(data_dir, rid)
    if not found:
        return False, "not found: %s" % rid
    path, status, rec = found
    if not isinstance(rec, dict):
        rec = {}
    rec = dict(rec)
    rec["conclusion"] = str(conclusion or "")
    done_dir = os.path.join(data_dir, "done")
    os.makedirs(done_dir, exist_ok=True)
    target = os.path.join(done_dir, os.path.basename(path))
    _atomic_write_json(target, rec)
    if os.path.abspath(target) != os.path.abspath(path):
        try:
            os.remove(path)
        except OSError:
            pass
    return True, rec


# --------------------------------------------------------------------------- #
# HTTP 服务
# --------------------------------------------------------------------------- #
class _Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64
    # ⚠️ Windows 的 SO_REUSEADDR 允许两个进程绑同一端口（与 Linux 语义不同），
    # 会让「测试服务器 + 正在运行的 daemon」共享端口、请求随机落到其中一个。
    # 所以 Windows 不开端口复用；Linux/macOS 保留（便于快速重启）。
    allow_reuse_address = os.name != "nt"

    def handle_error(self, request, client_address):
        """客户端（WebView2 / 浏览器 / 脚本）断开连接不是错误。

        WebView 页面关闭、Chrome headless 退出时会强制关闭 keep-alive 连接，
        socketserver 默认会给每个这类连接打印一整段 traceback（线上刷屏），
        这里静默掉；真正的处理异常仍然记录，方便排查。
        """
        exc = sys.exc_info()[1]
        if isinstance(
            exc,
            (ConnectionResetError, ConnectionAbortedError, BrokenPipeError, TimeoutError),
        ):
            return
        log("[pokechat] 请求处理异常（来自 %s）：%r" % (client_address, exc))


def _port_in_use(host: str, port: int) -> bool:
    """探测端口是否已被占用（避免 Windows 上错误地复用同端口）。"""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.2)
        try:
            return sock.connect_ex((host, port)) == 0
        except OSError:
            return False


def make_handler(cfg: dict):
    data_dir = cfg["dataDir"]
    host = cfg["server"]["host"]

    class Handler(BaseHTTPRequestHandler):
        server_version = "PokeChat/" + VERSION

        def log_message(self, fmt, *args):  # noqa: A003 - 基类签名
            pass  # 静默：需要排障时看 data/server.log

        # ---------------- helpers ----------------
        def _cors(self):
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")

        def _send(self, code, obj, extra_headers=None):
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self._cors()
            for key, value in (extra_headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(body)

        def _body(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            if not raw:
                return {}
            data = json.loads(raw.decode("utf-8"))
            return data if isinstance(data, dict) else {}

        def _serve_file(self, name, ctype):
            path = os.path.join(ROOT, name)
            if not os.path.isfile(path):
                self._send(404, {"ok": False, "error": "missing " + name})
                return
            with open(path, "rb") as fh:
                body = fh.read()
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _path_id(self):
            """从 /api/feedback/<id> 或 /api/feedback/<id>/conclusion 取 id。"""
            parts = [p for p in urlparse(self.path).path.split("/") if p]
            # ['api','feedback',id,...]
            if len(parts) >= 3 and parts[0] == "api" and parts[1] == "feedback":
                return parts[2]
            return None

        # ---------------- GET ----------------
        def do_GET(self):  # noqa: N802 - 基类命名
            path = urlparse(self.path).path
            if path == "/api/feedback/status":
                self._send(200, collect_status(data_dir))
                return
            if path == "/api/feedback/config":
                self._send(200, build_client_config(cfg))
                return
            if path == "/api/feedback/health":
                self._send(200, health_payload(cfg))
                return
            if path in ("/", "/index.html"):
                self._serve_file("index.html", "text/html; charset=utf-8")
                return
            if path == "/pokechat.js":
                self._serve_file("pokechat.js", "text/javascript; charset=utf-8")
                return
            if path in ("/embed.html", "/embed"):
                # 原生宿主（Flutter/Rust WebView）专用页：不自动 init，等宿主注入 attachHost
                self._serve_file("embed.html", "text/html; charset=utf-8")
                return
            if path == "/favicon.ico":
                self.send_response(204)
                self.end_headers()
                return
            self._send(404, {"ok": False, "error": "not found: " + path})

        # ---------------- OPTIONS ----------------
        def do_OPTIONS(self):  # noqa: N802
            self.send_response(204)
            self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", "0")
            self.end_headers()

        # ---------------- POST ----------------
        def do_POST(self):  # noqa: N802
            path = urlparse(self.path).path
            try:
                body = self._body()
            except Exception as exc:  # noqa: BLE001
                self._send(400, {"ok": False, "error": "bad json: %r" % (exc,)})
                return

            if path.startswith("/api/feedback/") and path.endswith("/conclusion"):
                rid = self._path_id()
                ok, detail = complete_record(
                    data_dir, rid, str(body.get("conclusion") or "")
                )
                if not ok:
                    self._send(404, {"ok": False, "error": detail})
                    return
                self._send(200, {"ok": True, "ts": rid})
                return

            if path != "/api/feedback":
                self._send(404, {"ok": False, "error": "not found: " + path})
                return
            saved = save_feedback(data_dir, body.get("items") or [])
            self._send(200, {"ok": True, "count": len(saved), "ids": saved})

        # ---------------- PUT ----------------
        def do_PUT(self):  # noqa: N802
            rid = self._path_id()
            path = urlparse(self.path).path
            if not rid or path.endswith("/conclusion"):
                self._send(404, {"ok": False, "error": "not found: " + path})
                return
            try:
                body = self._body()
            except Exception as exc:  # noqa: BLE001
                self._send(400, {"ok": False, "error": "bad json: %r" % (exc,)})
                return
            found = find_record(data_dir, rid)
            if not found:
                self._send(404, {"ok": False, "error": "not found: %s" % rid})
                return
            file_path, _status, _rec = found
            rec = update_record(file_path, body)
            self._send(200, {"ok": True, "ts": rid, "item": normalize_record(rec)})

    Handler.protocol_version = "HTTP/1.1"
    return Handler


def build_client_config(cfg: dict) -> dict:
    """给客户端（JS）的配置：client 段 + 服务信息。"""
    return {
        "ok": True,
        "version": VERSION,
        "client": cfg.get("client") or {},
        "server": {
            "host": cfg["server"]["host"],
            "port": cfg["server"]["port"],
        },
        "dataDir": cfg["dataDir"],
        "agent": {"mode": (cfg.get("agent") or {}).get("mode", "off")},
    }


def health_payload(cfg: dict) -> dict:
    return {
        "ok": True,
        "version": VERSION,
        "dataDir": cfg["dataDir"],
        "pid": os.getpid(),
    }


def create_server(cfg: dict, host: str | None = None, port: int | None = None):
    """绑定端口并返回 (httpd, 实际端口)。被占用时自动向后探测。

    `port=0` 表示让系统分配临时端口（测试用），**不会**回落到默认 8123。
    """
    host = host or cfg["server"]["host"]
    requested = port if port is not None else cfg["server"]["port"]
    requested = int(requested or 0)
    ensure_layout(cfg["dataDir"])
    handler = make_handler(cfg)
    if requested == 0:
        candidates = [0]
    else:
        candidates = list(range(requested, requested + 12))
    last_error = None
    for candidate in candidates:
        if candidate != 0 and _port_in_use(host, candidate):
            last_error = OSError("端口 %d 已被占用" % candidate)
            continue
        try:
            httpd = _Server((host, candidate), handler)
        except OSError as exc:
            last_error = exc
            continue
        actual_port = httpd.server_address[1]
        cfg["server"]["port"] = actual_port
        _write_server_state(cfg, host, actual_port)
        return httpd, actual_port
    raise OSError("端口 %s 起不来：%r" % (requested or cfg["server"]["port"], last_error))


def _write_server_state(cfg: dict, host: str, port: int) -> None:
    state = {
        "ok": True,
        "version": VERSION,
        "url": "http://%s:%d" % (host, port),
        "host": host,
        "port": port,
        "pid": os.getpid(),
        "dataDir": cfg["dataDir"],
        "startedAt": time.strftime("%Y-%m-%dT%H:%M:%S"),
    }
    try:
        _atomic_write_json(os.path.join(cfg["dataDir"], "server.json"), state)
    except OSError:
        pass


# --------------------------------------------------------------------------- #
# watch：事件监听（发现 → 打印 → 退出 = 通知）
# --------------------------------------------------------------------------- #
def watch_state_default(inbox: str, root: str) -> str:
    import hashlib

    sig = hashlib.md5(os.path.abspath(inbox).encode("utf-8")).hexdigest()[:6]
    return os.path.join(
        tempfile.gettempdir(),
        "pokechat_watch_seen_%s_%s.json" % (os.path.basename(root or inbox), sig),
    )


def _pending_names(inbox: str) -> set:
    try:
        return {
            name
            for name in os.listdir(inbox)
            if name.endswith(".json")
            and name not in SKIP_FILES
            and not name.startswith(".")
            and os.path.isfile(os.path.join(inbox, name))
        }
    except OSError:
        return set()


def _load_seen(state: str) -> set:
    try:
        with open(state, encoding="utf-8") as fh:
            return set(json.load(fh))
    except Exception:  # noqa: BLE001
        return set()


def _save_seen(state: str, seen: set) -> None:
    try:
        os.makedirs(os.path.dirname(os.path.abspath(state)), exist_ok=True)
        with open(state, "w", encoding="utf-8") as fh:
            json.dump(sorted(seen), fh, ensure_ascii=False)
    except OSError:
        pass


def _read_item(inbox: str, name: str) -> dict:
    """读取一条收件箱条目，附带文件名并归一化字段。"""
    try:
        item = _load_json(os.path.join(inbox, name))
    except Exception:  # noqa: BLE001
        item = {}
    payload = {"file": name}
    if isinstance(item, dict):
        payload.update(normalize_record(item, stem=name[:-5]))
    return payload


def _read_news(inbox: str, news: list) -> list:
    return [_read_item(inbox, name) for name in news]


def _time_left(deadline):
    if deadline is None:
        return None
    return deadline - time.monotonic()


def _watch_result(inbox: str, news: list, timed_out: bool = False) -> dict:
    items = _read_news(inbox, news)
    return {
        "ok": True,
        "mode": "watch",
        "count": len(items),
        "items": items,
        "timedOut": bool(timed_out),
        "inbox": inbox,
    }


def watch_run(
    inbox: str,
    state: str,
    interval: float = 2.0,
    once: bool = False,
    force_poll: bool = False,
    timeout: float | None = None,
) -> dict:
    """监听收件箱并返回结构化结果（本函数不写 stdout，由 CLI 渲染）。

    - `once=True`：只读报告当前 pending，不推进基线；
    - 阻塞模式：发现新反馈 → 返回 items 并更新基线（退出即通知）；
    - `timeout`：阻塞模式下最多等 N 秒，超时返回 timedOut=True（供 agent 循环用）。
    """
    inbox = os.path.abspath(inbox)
    os.makedirs(inbox, exist_ok=True)
    deadline = time.monotonic() + float(timeout) if timeout else None

    if once:
        # 纯只读：不能先跑基线（那会把现存文件全吞进基线，什么都查不出来）
        news = sorted(_pending_names(inbox) - _load_seen(state))
        items = _read_news(inbox, news)
        return {
            "ok": True,
            "mode": "once",
            "count": len(items),
            "items": items,
            "timedOut": False,
            "inbox": inbox,
        }

    if not force_poll:
        try:
            import select  # noqa: PLC0415

            if hasattr(select, "kqueue"):
                return _watch_kqueue(inbox, state, deadline=deadline)
        except Exception as exc:  # noqa: BLE001
            log("[watch] kqueue 不可用，回退轮询：%r" % (exc,))

    log("[watch] 轮询模式（%.1fs）监听 %s" % (interval, inbox))
    return _watch_poll(inbox, state, interval, deadline)


def _watch_poll(inbox: str, state: str, interval: float, deadline=None) -> dict:
    seen = _load_seen(state) | _pending_names(inbox)
    _save_seen(state, seen)
    while True:
        news = sorted(_pending_names(inbox) - seen)
        if news:
            _save_seen(state, seen | set(news))
            return _watch_result(inbox, news)
        left = _time_left(deadline)
        if left is not None and left <= 0:
            return _watch_result(inbox, [], timed_out=True)
        time.sleep(min(interval, left) if left is not None else interval)


def _watch_kqueue(inbox: str, state: str, deadline=None, timeout: float = 60.0) -> dict:
    import select  # noqa: PLC0415

    fd = os.open(inbox, os.O_RDONLY)
    kq = select.kqueue()
    ev = select.kevent(
        fd,
        filter=select.KQ_FILTER_VNODE,
        flags=select.KQ_EV_ADD | select.KQ_EV_ENABLE | select.KQ_EV_CLEAR,
        fflags=(
            select.KQ_NOTE_WRITE
            | select.KQ_NOTE_EXTEND
            | select.KQ_NOTE_ATTRIB
            | select.KQ_NOTE_RENAME
        ),
    )
    kq.control([ev], 0, 0)
    seen = _load_seen(state) | _pending_names(inbox)
    _save_seen(state, seen)
    while True:
        left = _time_left(deadline)
        if left is not None and left <= 0:
            return _watch_result(inbox, [], timed_out=True)
        wait = min(timeout, left) if left is not None else timeout
        try:
            kq.control(None, 16, wait)
        except OSError:
            time.sleep(1)
        news = sorted(_pending_names(inbox) - seen)
        if news:
            _save_seen(state, seen | set(news))
            return _watch_result(inbox, news)
        try:
            kq.control([ev], 0, 0)
        except OSError:
            pass


# --------------------------------------------------------------------------- #
# Agent（默认关闭；仅用户显式 up --agent 或 config agent.mode 启用时运行）
# --------------------------------------------------------------------------- #
def render_prompt(template: str, record: dict, data_dir: str, root: str) -> str:
    """渲染 prompt 模板变量（未知变量保持原样，不抛异常）。"""
    item = normalize_record(record)
    values = {
        "id": item.get("ts", ""),
        "ts": item.get("ts", ""),
        "route": item.get("path", ""),
        "path": item.get("path", ""),
        "selector": item.get("selector", ""),
        "name": item.get("name", ""),
        "text": item.get("text", ""),
        "note": item.get("note", ""),
        "image": item.get("image", ""),
        "rect": json.dumps(item.get("rect", ""), ensure_ascii=False),
        "dataDir": data_dir,
        "repo": root,
    }
    out = template
    for key, value in values.items():
        out = out.replace("{" + key + "}", str(value))
    return out


def load_prompt(cfg: dict) -> str:
    prompt_path = cfg["agent"].get("promptFile") or PROMPT_NAME
    if not os.path.isabs(prompt_path):
        prompt_path = os.path.join(cfg["_root"], prompt_path)
    try:
        with open(prompt_path, encoding="utf-8") as fh:
            text = fh.read()
        if text.strip():
            return text
    except OSError:
        pass
    return DEFAULT_PROMPT


def _run_command_agent(cfg: dict, command: list, prompt: str) -> str:
    cwd = cfg["agent"].get("cwd") or "."
    if not os.path.isabs(cwd):
        cwd = os.path.normpath(os.path.join(cfg["_root"], cwd))
    argv = list(command) + [prompt]
    timeout = float(cfg["agent"].get("timeoutSec") or 600)
    if cfg.get("_dry_run"):
        return "[dry-run] 将执行：%s" % " ".join(shlex.quote(a) for a in argv)
    # The agent command's own stdout/stderr must be UTF-8: on Windows a piped
    # Python child otherwise writes in the ANSI code page (e.g. cp936) and the
    # UTF-8 decode below turns the conclusion into mojibake.
    child_env = dict(os.environ)
    child_env.setdefault("PYTHONIOENCODING", "utf-8")
    child_env.setdefault("PYTHONUTF8", "1")
    proc = subprocess.run(
        argv,
        cwd=cwd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        env=child_env,
        timeout=timeout,
    )
    if proc.returncode != 0:
        tail = (proc.stderr or proc.stdout or "").strip()[-500:]
        raise RuntimeError("agent 退出码 %s：%s" % (proc.returncode, tail))
    return (proc.stdout or "").strip()


def _run_api_agent(cfg: dict, prompt: str) -> str:
    base = (os.environ.get("POKECHAT_API_BASE") or "https://api.openai.com/v1").rstrip("/")
    key = os.environ.get("POKECHAT_API_KEY") or ""
    model = os.environ.get("POKECHAT_MODEL") or "gpt-4o-mini"
    if not key:
        raise RuntimeError("缺少 POKECHAT_API_KEY（api 模式需要）")
    payload = json.dumps(
        {
            "model": model,
            "messages": [
                {"role": "system", "content": "你是 PokeChat 的反馈处理助手。"},
                {"role": "user", "content": prompt},
            ],
        }
    ).encode("utf-8")
    req = urllib.request.Request(
        base + "/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + key},
        method="POST",
    )
    timeout = float(cfg["agent"].get("timeoutSec") or 600)
    with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310 - 用户显式配置
        data = json.loads(resp.read().decode("utf-8"))
    try:
        return str(data["choices"][0]["message"]["content"]).strip()
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError("API 响应异常：%r" % (exc,)) from exc


def resolve_agent(cfg: dict, cli_agent: str | None) -> dict:
    """决定处理端：{kind: off|command|api, command: [...], label}。

    默认 off；只有 CLI 显式 --agent 或配置 agent.mode=command/api 才启用。
    """
    if cli_agent:
        value = cli_agent.strip()
        if value == "api":
            return {"kind": "api", "command": [], "label": "API"}
        if value == "auto":
            command = _detect_agent_command()
            if command:
                return {
                    "kind": "command",
                    "command": command,
                    "label": " ".join(command),
                }
            if os.environ.get("POKECHAT_API_KEY"):
                return {"kind": "api", "command": [], "label": "API（自动回退）"}
            return {"kind": "off", "command": [], "label": "off（未探测到可用 Agent）"}
        return {
            "kind": "command",
            "command": shlex.split(value, posix=os.name != "nt"),
            "label": value,
        }

    agent_cfg = cfg.get("agent") or {}
    mode = str(agent_cfg.get("mode") or "off")
    if mode == "api":
        return {"kind": "api", "command": [], "label": "API"}
    if mode == "command":
        command = agent_cfg.get("command") or []
        if isinstance(command, str):
            command = shlex.split(command, posix=os.name != "nt")
        if command:
            return {"kind": "command", "command": list(command), "label": " ".join(command)}
        return {"kind": "off", "command": [], "label": "off（agent.command 为空）"}
    return {"kind": "off", "command": [], "label": "off"}


def _detect_agent_command() -> list:
    env_cmd = os.environ.get("POKECHAT_AGENT")
    if env_cmd:
        return shlex.split(env_cmd, posix=os.name != "nt")
    for name, argv in (
        ("claude", ["claude", "-p"]),
        ("codex", ["codex", "exec"]),
        ("dsh", ["dsh"]),
    ):
        if shutil.which(name):
            return argv
    return []


def agent_log(cfg: dict, entry: dict) -> None:
    line = json.dumps(
        dict(entry, at=time.strftime("%Y-%m-%dT%H:%M:%S")), ensure_ascii=False
    )
    try:
        with open(os.path.join(cfg["dataDir"], "agent.log"), "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def process_pending_once(cfg: dict, adapter: dict, dry_run: bool = False) -> int:
    """处理一轮 pending（顺序执行、跳过 editing），返回处理条数。"""
    data_dir = cfg["dataDir"]
    processed = 0
    for path in pending_files(data_dir):
        try:
            record = _load_json(path)
        except Exception:  # noqa: BLE001
            continue
        if not isinstance(record, dict):
            continue
        if record.get("editing"):
            continue  # 客户端正在编辑，跳过（沿用旧语义）
        rid = os.path.basename(path)[:-5]
        if dry_run:
            prompt = render_prompt(load_prompt(cfg), record, data_dir, cfg["_root"])
            print(
                "[dry-run] %s → %s" % (rid, adapter.get("label") or "?"),
                flush=True,
            )
            print(prompt, flush=True)
            processed += 1
            continue

        # 移到 processing 再执行（watcher 不会重复触发；面板显示「处理中」）
        processing_dir = os.path.join(data_dir, "processing")
        os.makedirs(processing_dir, exist_ok=True)
        processing_path = os.path.join(processing_dir, os.path.basename(path))
        try:
            os.replace(path, processing_path)
        except OSError:
            continue

        prompt = render_prompt(load_prompt(cfg), record, data_dir, cfg["_root"])
        retries = int(cfg["agent"].get("retries") or 0)
        conclusion = ""
        error = None
        started = time.time()
        for attempt in range(retries + 1):
            try:
                if adapter["kind"] == "api":
                    conclusion = _run_api_agent(cfg, prompt)
                else:
                    conclusion = _run_command_agent(cfg, adapter["command"], prompt)
                error = None
                break
            except subprocess.TimeoutExpired:
                error = "超时（%ss）" % cfg["agent"].get("timeoutSec")
            except Exception as exc:  # noqa: BLE001
                error = str(exc)
            agent_log(
                cfg,
                {
                    "id": rid,
                    "attempt": attempt + 1,
                    "error": error,
                },
            )
        elapsed = round(time.time() - started, 2)
        if error or not conclusion:
            conclusion = "处理失败：%s" % (error or "Agent 没有输出结论")
        record = dict(record)
        record["conclusion"] = conclusion
        done_dir = os.path.join(data_dir, "done")
        os.makedirs(done_dir, exist_ok=True)
        _atomic_write_json(os.path.join(done_dir, os.path.basename(path)), record)
        try:
            os.remove(processing_path)
        except OSError:
            pass
        agent_log(
            cfg,
            {
                "id": rid,
                "ok": error is None and bool(conclusion),
                "elapsedSec": elapsed,
                "conclusion": conclusion[:200],
            },
        )
        print("[agent] %s 完成（%.2fs）" % (rid, elapsed), flush=True)
        processed += 1
    return processed


def agent_loop(cfg: dict, adapter: dict, dry_run: bool = False, once: bool = False) -> None:
    while True:
        try:
            process_pending_once(cfg, adapter, dry_run=dry_run)
        except Exception:  # noqa: BLE001
            log("[agent] 循环异常：\n" + traceback.format_exc())
        if once:
            return
        time.sleep(2)


# --------------------------------------------------------------------------- #
# doctor
# --------------------------------------------------------------------------- #
def _http_json(url: str, timeout: float = 1.0):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:  # noqa: S310 - 本机
            return json.loads(resp.read().decode("utf-8"))
    except Exception:  # noqa: BLE001
        return None


def doctor_checks(cfg: dict) -> list:
    checks = []

    def add(level, name, detail, hint=""):
        checks.append({"level": level, "name": name, "detail": detail, "hint": hint})

    add("ok", "Python", "%d.%d.%d" % sys.version_info[:3])

    if cfg["_config_path"]:
        add("ok", "配置文件", cfg["_config_path"])
    else:
        add("warn", "配置文件", "未找到 .pokechat.json（使用默认值）",
            "运行 python pokechat.py init 生成")

    data_dir = cfg["dataDir"]
    try:
        ensure_layout(data_dir)
        probe = os.path.join(data_dir, ".pokechat-doctor")
        with open(probe, "w", encoding="utf-8") as fh:
            fh.write("ok")
        os.remove(probe)
        status = collect_status(data_dir)
        add("ok", "数据目录", "%s（pending %d / processing %d / done %d）" % (
            data_dir, len(status["pending"]), len(status["processing"]), len(status["done"])))
    except OSError as exc:
        add("fail", "数据目录", "不可写：%r" % (exc,), "检查目录权限或 POKECHAT_DIR")
        status = {"pending": [], "processing": [], "done": []}

    host = cfg["server"]["host"]
    port = int(cfg["server"]["port"] or 8123)
    health = _http_json("http://%s:%d/api/feedback/health" % (host, port))
    if health:
        add("ok", "服务", "http://%s:%d（PokeChat %s，pid %s）" % (
            host, port, health.get("version", "?"), health.get("pid", "?")))
    else:
        state_path = os.path.join(data_dir, "server.json")
        state = None
        try:
            state = _load_json(state_path)
        except Exception:  # noqa: BLE001
            state = None
        if isinstance(state, dict) and _http_json(
            "http://%s:%d/api/feedback/health" % (state.get("host", host), int(state.get("port", port)))
        ):
            add("ok", "服务", state.get("url", ""))
        else:
            add("warn", "服务", "http://%s:%d 无响应" % (host, port),
                "运行 python pokechat.py up")

    agent_cfg = cfg.get("agent") or {}
    mode = str(agent_cfg.get("mode") or "off")
    if mode == "off":
        add("info", "Agent", "默认 off（处理端由用户主动启动）",
            "在 AI 会话里挂：python pokechat.py watch；或显式：up --agent auto")
    elif mode == "api":
        if os.environ.get("POKECHAT_API_KEY"):
            add("ok", "Agent", "api 模式（POKECHAT_API_KEY 已设置）")
        else:
            add("warn", "Agent", "api 模式缺少 POKECHAT_API_KEY", "设置环境变量后重启 up --agent")
    elif mode == "command":
        command = agent_cfg.get("command") or []
        executable = command[0] if command else ""
        if executable and shutil.which(executable):
            add("ok", "Agent", "command 模式：%s" % " ".join(command))
        else:
            add("warn", "Agent", "command 模式但找不到可执行文件：%r" % executable,
                "检查 agent.command 或改用 --agent")
    else:
        add("warn", "Agent", "未知模式：%r" % mode, "可选 off / command / api")

    for name in ("pokechat.js", "index.html"):
        if os.path.isfile(os.path.join(ROOT, name)):
            add("ok", "客户端文件", name)
        else:
            add("fail", "客户端文件", "缺少 %s" % name)

    gitignore = os.path.join(cfg["_root"], ".gitignore")
    has_ignore = False
    try:
        with open(gitignore, encoding="utf-8") as fh:
            has_ignore = "data/" in fh.read()
    except OSError:
        has_ignore = False
    if has_ignore:
        add("ok", "gitignore", "已忽略 data/")
    else:
        add("warn", "gitignore", "未忽略 data/", "运行 python pokechat.py init 或手动添加")

    if os.path.isdir(os.path.join(cfg["_root"], "flutter")):
        add("info", "Flutter", "flutter/ 存在（用 python pokechat.py up 提供数据目录）")
    return checks


def print_doctor(checks: list) -> None:
    for item in checks:
        prefix = {"ok": "[ok]  ", "warn": "[warn]", "fail": "[fail]", "info": "[info]"}[
            item["level"]
        ]
        print(prefix + " %-10s %s" % (item["name"], item["detail"]))
        if item.get("hint"):
            print("        → " + item["hint"])


# --------------------------------------------------------------------------- #
# init / serve / up
# --------------------------------------------------------------------------- #
def init_project(
    root: str, config_path: str, force: bool = False, quiet: bool = False
) -> dict:
    """初始化项目：配置 / prompt 模板 / 数据目录 / .gitignore。

    返回结构化结果（供 `--json` 直接输出）；`quiet=True` 时不打印过程日志。
    """
    root = os.path.abspath(root)
    config_path = os.path.abspath(config_path)
    os.makedirs(os.path.dirname(config_path) or root, exist_ok=True)

    def say(msg: str) -> None:
        if not quiet:
            print(msg)

    wrote_config = False
    skipped_config = False
    if os.path.isfile(config_path) and not force:
        skipped_config = True
        say("[init] 已存在 %s（跳过；--force 可覆盖）" % config_path)
    else:
        _atomic_write_json(config_path, {"version": 1})
        wrote_config = True
        say("[init] 写入 %s" % config_path)

    prompt_path = os.path.join(root, PROMPT_NAME)
    wrote_prompt = False
    if not os.path.isfile(prompt_path):
        with open(prompt_path, "w", encoding="utf-8") as fh:
            fh.write(DEFAULT_PROMPT)
        wrote_prompt = True
        say("[init] 写入 %s（可自行修改）" % prompt_path)

    data_dir = os.path.join(root, "data")
    ensure_layout(data_dir)
    say("[init] 数据目录 %s（inbox / processing / done / shots）" % data_dir)

    gitignore = os.path.join(root, ".gitignore")
    existing = ""
    if os.path.isfile(gitignore):
        with open(gitignore, encoding="utf-8") as fh:
            existing = fh.read()
    missing = [entry for entry in GITIGNORE_ENTRIES if entry not in existing.splitlines()]
    if missing:
        with open(gitignore, "a", encoding="utf-8") as fh:
            if existing and not existing.endswith("\n"):
                fh.write("\n")
            for entry in missing:
                fh.write(entry + "\n")
        say("[init] .gitignore 追加：%s" % ", ".join(missing))

    say("")
    say("下一步：")
    say("  1) 起服务：   python pokechat.py up")
    say("  2) 接入 Web：  <script src=\"pokechat.js\"></script> + PokeChat.init()")
    say("  3) 启动处理端（在你自己的 AI 会话里）：python pokechat.py watch --json")
    return {
        "ok": True,
        "event": "init.done",
        "root": root,
        "config": config_path,
        "configCreated": wrote_config,
        "configSkipped": skipped_config,
        "prompt": prompt_path,
        "promptCreated": wrote_prompt,
        "dataDir": data_dir,
        "gitignoreAdded": missing,
        "next": [
            "python pokechat.py doctor --json",
            "python pokechat.py up",
            "python pokechat.py watch --json",
        ],
        "docs": DOCS_CLI,
    }


def _bind_or_raise(cfg: dict, host: str | None, port: int | None):
    try:
        return create_server(cfg, host=host, port=port)
    except OSError as exc:
        raise PokeChatError(
            "ENV_PORT_BUSY",
            "无法绑定 HTTP 端口：%r" % (exc,),
            hint="端口可能被其它进程占用（默认 8123）；换端口或停掉占用进程",
            next_cmd="python pokechat.py up --port 8127",
            retryable=True,
            exit_code=EXIT_ENV,
        ) from exc


def cmd_serve(cfg: dict, host: str | None, port: int | None, json_mode: bool = False) -> int:
    httpd, actual_port = _bind_or_raise(cfg, host, port)
    url = "http://%s:%d" % (cfg["server"]["host"], actual_port)
    if json_mode:
        _emit(
            {
                "ok": True,
                "event": "server.started",
                "url": url,
                "host": cfg["server"]["host"],
                "port": actual_port,
                "dataDir": cfg["dataDir"],
                "pid": os.getpid(),
                "agent": {"mode": "off"},
            }
        )
        log("[pokechat] 服务已启动：%s（Ctrl+C 退出）" % url)
    else:
        print("[pokechat] 服务已启动：%s" % url)
        print("[pokechat] 数据目录：%s" % cfg["dataDir"])
        print("[pokechat] 处理端默认未启动：在你自己的 AI 会话里跑 python pokechat.py watch")
        print("[pokechat] Ctrl+C 退出")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        if not json_mode:
            print("\n[pokechat] 已停止")
        else:
            log("[pokechat] 已停止")
    except Exception as exc:  # noqa: BLE001 - 主循环异常要清楚记录，不能裸崩
        log("[pokechat] 服务异常退出：%r" % (exc,))
        traceback.print_exc()
        return 1
    finally:
        httpd.server_close()
        try:
            os.remove(os.path.join(cfg["dataDir"], "server.json"))
        except OSError:
            pass
    return 0


def cmd_up(cfg: dict, args, json_mode: bool = False) -> int:
    adapter = resolve_agent(cfg, args.agent)
    dry_run = bool(args.dry_run)
    cfg["_dry_run"] = dry_run
    agent_info = {"mode": adapter["kind"], "label": adapter.get("label") or ""}

    if getattr(args, "once", False):
        if adapter["kind"] == "off":
            result = {
                "ok": True,
                "event": "up.once",
                "processed": 0,
                "agent": agent_info,
                "note": "处理端为 off（默认，用户主动启动）；没有处理任何反馈",
                "dataDir": cfg["dataDir"],
            }
            if json_mode:
                _emit(result)
            else:
                print("[pokechat] 处理端：off（默认，用户主动启动）")
                print("[pokechat] --once：处理端为 off，无需处理")
            return 0
        count = process_pending_once(cfg, adapter, dry_run=dry_run)
        result = {
            "ok": True,
            "event": "up.once",
            "processed": count,
            "dryRun": dry_run,
            "agent": agent_info,
            "dataDir": cfg["dataDir"],
        }
        if json_mode:
            _emit(result)
        else:
            if adapter["kind"] != "off":
                print(
                    "[pokechat] 处理端：%s（%s）"
                    % (adapter["kind"], adapter.get("label") or "?")
                )
            print("[pokechat] --once：处理 %d 条" % count)
        return 0

    httpd, actual_port = _bind_or_raise(cfg, None, None)
    url = "http://%s:%d" % (cfg["server"]["host"], actual_port)
    if json_mode:
        _emit(
            {
                "ok": True,
                "event": "server.started",
                "url": url,
                "host": cfg["server"]["host"],
                "port": actual_port,
                "dataDir": cfg["dataDir"],
                "pid": os.getpid(),
                "agent": agent_info,
            }
        )
        log("[pokechat] 服务已启动：%s（Ctrl+C 退出）" % url)
    else:
        if adapter["kind"] == "off":
            print("[pokechat] 处理端：off（默认，用户主动启动）")
            print("[pokechat] 要在自己的 AI 会话里处理反馈：python pokechat.py watch")
        else:
            print(
                "[pokechat] 处理端：%s（%s）"
                % (adapter["kind"], adapter.get("label") or "?")
            )
        print("[pokechat] 服务已启动：%s" % url)
        print("[pokechat] 数据目录：%s" % cfg["dataDir"])
    if adapter["kind"] != "off":
        thread = threading.Thread(
            target=agent_loop,
            args=(cfg, adapter, dry_run),
            daemon=True,
            name="pokechat-agent",
        )
        thread.start()
        (log if json_mode else print)("[pokechat] Agent 常驻线程已启动（Ctrl+C 退出）")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        if not json_mode:
            print("\n[pokechat] 已停止")
        else:
            log("[pokechat] 已停止")
    except Exception as exc:  # noqa: BLE001
        log("[pokechat] 服务异常退出：%r" % (exc,))
        traceback.print_exc()
        return 1
    finally:
        httpd.server_close()
    return 0


def cmd_watch(cfg: dict, args, json_mode: bool = False) -> int:
    inbox = os.path.abspath(args.dir or cfg["dataDir"])
    state = args.state or watch_state_default(inbox, cfg["_root"])
    result = watch_run(
        inbox,
        state,
        interval=float(args.interval),
        once=bool(args.once),
        force_poll=bool(args.poll),
        timeout=args.timeout,
    )
    if json_mode:
        if result["mode"] == "once":
            _emit(
                {
                    "ok": True,
                    "mode": "once",
                    "count": result["count"],
                    "items": result["items"],
                    "inbox": result["inbox"],
                    "timedOut": False,
                }
            )
        else:
            for item in result["items"]:
                _emit(item)  # 阻塞模式：每条反馈一行 NDJSON
            if result.get("timedOut"):
                _emit(
                    {
                        "ok": True,
                        "mode": "watch",
                        "count": 0,
                        "items": [],
                        "timedOut": True,
                        "inbox": result["inbox"],
                    }
                )
        return 0
    for item in result["items"]:
        print(json.dumps(item, ensure_ascii=False), flush=True)
    if result["mode"] == "once":
        print(
            "[watch] --once：%d 条待处理（%d 个文件在收件箱）"
            % (result["count"], len(_pending_names(inbox))),
            flush=True,
        )
    elif result.get("timedOut"):
        log("[watch] 超时（%ss）：没有新反馈" % args.timeout)
    return 0


def cmd_doctor(cfg: dict, args, json_mode: bool = False) -> int:
    checks = doctor_checks(cfg)
    ok = not any(c["level"] == "fail" for c in checks)
    exit_code = EXIT_OK if ok else EXIT_CHECK_FAILED
    if json_mode:
        _emit(
            {
                "ok": ok,
                "code": "OK" if ok else "CHECK_FAILED",
                "checks": checks,
                "exitCode": exit_code,
                "dataDir": cfg["dataDir"],
                "config": cfg["_config_path"],
                "next": []
                if ok
                else [
                    "python pokechat.py init",
                    "python pokechat.py up",
                    "python pokechat.py doctor --json",
                ],
                "docs": DOCS_CLI,
            }
        )
    else:
        print_doctor(checks)
    return exit_code


def cmd_schema(args) -> int:
    spec = _schema_payload(getattr(args, "command", None))
    if getattr(args, "format", "json") == "markdown":
        print(_render_schema_markdown(spec))
    else:
        print(json.dumps(spec, ensure_ascii=False, indent=2))
    return 0


# --------------------------------------------------------------------------- #
# CLI 契约（机器可读 schema，单一事实源）
# --------------------------------------------------------------------------- #
def _p(name, type_, description, required=False, default=None, choices=None):
    item = {"name": name, "type": type_, "description": description}
    if required:
        item["required"] = True
    if default is not None:
        item["default"] = default
    if choices:
        item["choices"] = list(choices)
    return item


CLI_SPEC = {
    "name": "pokechat.py",
    "version": VERSION,
    "protocolVersion": 1,
    "summary": "PokeChat 控制面 CLI：HTTP 服务 / 收件箱 / 事件监听 / 可选 Agent / 自检 / 机器可读 schema。",
    "description": (
        "给人（手动、CI）和 AI agent 共用的单一 CLI 契约：参数、输出、错误、退出码都是稳定的。\n"
        "AI 优先使用 `--json`（或环境变量 POKECHAT_JSON=1）：stdout 只输出数据，日志/进度一律走 stderr；\n"
        "失败时统一返回结构化错误信封（code/message/hint/next/retryable/exitCode），可直接据此自愈。\n"
        "MCP 暂不提供（目标是把 CLI 本身做成可被 agent 发现和调用的工具）。"
    ),
    "usage": "python pokechat.py [--config FILE] [--json] {init,serve,up,watch,doctor,schema} ...",
    "machineReadable": {
        "flag": "--json",
        "env": "POKECHAT_JSON=1",
        "streams": {
            "stdout": "数据：JSON / NDJSON（--json）或人类可读结果（默认）",
            "stderr": "日志、进度、警告；--json 时不污染 stdout",
        },
        "successEnvelope": "每条命令不同，见 commands.<name>.output",
        "errorEnvelope": {
            "ok": False,
            "code": "USAGE | ENV_PORT_BUSY | CONFIG_NOT_WRITABLE | ...（见 commands.<name>.errors）",
            "message": "给机器/人都能读的错误说明",
            "hint": "为什么会错、怎么修",
            "next": "可直接复制执行的下一条命令（可能为空）",
            "retryable": "是否值得重试（bool）",
            "exitCode": "语义化退出码（int）",
            "docs": DOCS_CLI,
        },
    },
    "exitCodes": {
        "0": "成功",
        "1": "doctor 自检有 fail（仅 doctor）",
        "2": "用法/参数错误（USAGE）",
        "3": "状态错误（STATE：找不到条目等）",
        "4": "配置错误（CONFIG：配置/目录不可用）",
        "5": "环境/服务错误（ENV：端口被占用、服务不可达）",
        "130": "被 Ctrl+C 中断",
    },
    "commands": {
        "init": {
            "summary": "初始化项目：生成 .pokechat.json / .pokechat.prompt.md / data 目录 / 追加 .gitignore。",
            "whenToUse": "第一次接入某个项目时执行；幂等，可重复执行（不加 --force 时不会覆盖已有配置）。",
            "sideEffects": "写配置与 prompt 模板、创建 data/ 子目录、向 .gitignore 追加 data/ 与 .pokechat/。",
            "preconditions": [],
            "usage": "python pokechat.py init [--dir ROOT] [--force] [--json]",
            "parameters": [
                _p("--dir", "string", "项目根目录（默认当前目录）", default="cwd"),
                _p("--force", "bool", "覆盖已存在的配置", default=False),
                _p("--json", "bool", "机器可读输出", default=False),
            ],
            "output": {
                "format": "single-json",
                "fields": {
                    "ok": "true",
                    "event": "init.done",
                    "config": "配置文件绝对路径",
                    "configCreated": "是否新建配置",
                    "configSkipped": "是否因为已存在而跳过",
                    "prompt": "prompt 模板路径",
                    "promptCreated": "是否新建 prompt 模板",
                    "dataDir": "数据目录绝对路径",
                    "gitignoreAdded": "本次追加的 .gitignore 条目",
                    "next": "建议的下一条命令数组",
                },
            },
            "examples": [
                "python pokechat.py init --json",
                "python pokechat.py init --dir ../my-app --json",
            ],
            "errors": ["USAGE", "CONFIG_NOT_WRITABLE"],
            "exitCodes": {"0": "成功", "2": "参数错误", "4": "目标目录不可写"},
        },
        "serve": {
            "summary": "只启动 HTTP 服务（UI 数据面），不处理反馈。",
            "whenToUse": "只需要浏览器/WebView 客户端拉 UI、状态和历史时；处理反馈用 watch（或 up --agent）。",
            "sideEffects": "监听 127.0.0.1:8123（或配置端口），写 data/server.json，Ctrl+C 退出。",
            "preconditions": ["建议先执行 init（没有配置也能用默认值）"],
            "usage": "python pokechat.py serve [--dir DATA] [--host HOST] [--port PORT] [--json]",
            "parameters": [
                _p("--dir", "string", "数据目录（默认 dataDir）"),
                _p("--host", "string", "监听地址", default="127.0.0.1"),
                _p("--port", "int", "端口；被占用时自动向后探测 12 个", default=8123),
                _p("--json", "bool", "启动时打印一行 JSON 事件", default=False),
            ],
            "output": {
                "format": "json-line-then-serve",
                "fields": {
                    "ok": "true",
                    "event": "server.started",
                    "url": "实际监听地址",
                    "host": "实际 host",
                    "port": "实际 port",
                    "dataDir": "数据目录",
                    "pid": "进程号",
                    "agent": {"mode": "off"},
                },
            },
            "examples": ["python pokechat.py serve --json"],
            "errors": ["ENV_PORT_BUSY", "CONFIG_NOT_WRITABLE"],
            "exitCodes": {"0": "正常退出", "2": "参数错误", "4": "数据目录不可写", "5": "端口/网络错误"},
        },
        "up": {
            "summary": "启动 HTTP 服务；显式 --agent 时才常驻自动处理反馈（默认不跑任何 AI）。",
            "whenToUse": "需要 UI + 自动处理时；或 `--once` 只处理一轮 pending。默认推荐 watch（用户在自己会话里处理）。",
            "sideEffects": "同 serve；--agent 时额外起后台线程执行命令（并发 1），并写 data/agent.log。",
            "preconditions": ["若要 --agent：对应的 agent CLI 已安装，或配置 agent.command"],
            "usage": "python pokechat.py up [--dir DATA] [--host HOST] [--port PORT] [--agent [CMD]] [--dry-run] [--once] [--json]",
            "parameters": [
                _p("--dir", "string", "数据目录"),
                _p("--host", "string", "监听地址", default="127.0.0.1"),
                _p("--port", "int", "端口", default=8123),
                _p("--agent", "string", "显式启用处理端：auto / api / 任意命令字符串；不传 = off", default=None),
                _p("--dry-run", "bool", "只打印将执行的内容，不真正执行", default=False),
                _p("--once", "bool", "只处理一轮 pending 后退出，不起服务", default=False),
                _p("--json", "bool", "机器可读输出", default=False),
            ],
            "output": {
                "format": "json-line(s)",
                "events": {
                    "server.started": "同 serve 的字段 + agent.mode/agent.label",
                    "up.once": "processed / dryRun / agent / dataDir",
                },
            },
            "examples": [
                "python pokechat.py up --json",
                "python pokechat.py up --agent auto --json",
                "python pokechat.py up --agent \"claude -p\" --once --json",
            ],
            "errors": ["ENV_PORT_BUSY", "CONFIG_AGENT_COMMAND", "CONFIG_NOT_WRITABLE"],
            "exitCodes": {"0": "成功", "2": "参数错误", "4": "配置错误", "5": "端口/网络错误"},
        },
        "watch": {
            "summary": "等待新反馈；发现后输出并退出（退出=通知信号）。",
            "whenToUse": "推荐处理方式：用户在自己的 AI 会话里把它当后台任务挂上，被通知后用 --json 拿到条目。不要写成死循环。",
            "sideEffects": "发现新反馈后更新按项目分开的已见基线（--once 不更新，纯只读）。",
            "preconditions": ["通常先执行 init；收件箱目录不存在会自动创建"],
            "usage": "python pokechat.py watch [--dir DATA] [--state FILE] [--interval SEC] [--poll] [--timeout SEC] [--once] [--json]",
            "parameters": [
                _p("--dir", "string", "收件箱目录（默认 dataDir）"),
                _p("--state", "string", "已见文件基线路径（默认按项目路径哈希生成）"),
                _p("--interval", "float", "轮询间隔秒", default=2.0),
                _p("--poll", "bool", "强制轮询（Windows 建议；无 kqueue 时自动回退）", default=False),
                _p("--timeout", "float", "阻塞模式最多等待 N 秒；超时返回 timedOut=true", default=None),
                _p("--once", "bool", "只报告当前 pending，不推进基线", default=False),
                _p("--json", "bool", "机器可读输出", default=False),
            ],
            "output": {
                "formats": {
                    "once+json": "单个信封 {ok,mode:\"once\",count,items[],inbox,timedOut:false}",
                    "block+json": "每条新反馈一行 NDJSON（item 对象）；超时额外一行 {ok,mode:\"watch\",count:0,timedOut:true,inbox}",
                    "once+human": "每条 pending 一行 JSON + 一行人类摘要",
                    "block+human": "每条新反馈一行 JSON，无摘要",
                },
                "itemFields": {
                    "file": "收件箱文件名",
                    "ts": "条目 id（毫秒级时间戳）",
                    "path": "页面/路由",
                    "selector": "组件选择器",
                    "name": "组件名称（data-name / Semantics）",
                    "text": "组件文案",
                    "note": "用户备注",
                    "image": "截图相对路径（可选）",
                    "conclusion": "AI 结论（已处理时存在）",
                },
            },
            "examples": [
                "python pokechat.py watch --json",
                "python pokechat.py watch --once --json",
                "python pokechat.py watch --timeout 30 --json",
            ],
            "errors": ["USAGE", "CONFIG_NOT_WRITABLE"],
            "exitCodes": {"0": "成功（发现反馈或超时）", "2": "参数错误", "4": "目录不可写"},
        },
        "doctor": {
            "summary": "全链路自检：配置 / 数据目录 / 服务 / Agent / 客户端 / gitignore。",
            "whenToUse": "接入后第一步；任何“没反应/没回复”问题先跑它。",
            "sideEffects": "只读（会创建必要的空数据目录结构以便探测可写性）。",
            "preconditions": [],
            "usage": "python pokechat.py doctor [--dir DATA] [--json]",
            "parameters": [
                _p("--dir", "string", "数据目录"),
                _p("--json", "bool", "机器可读输出", default=False),
            ],
            "output": {
                "format": "single-json",
                "fields": {
                    "ok": "是否没有 fail",
                    "code": "OK | CHECK_FAILED",
                    "checks": "每项 {level,name,detail,hint}",
                    "exitCode": "0 或 1",
                    "next": "失败时建议执行的命令数组",
                },
            },
            "examples": ["python pokechat.py doctor --json"],
            "errors": ["USAGE"],
            "exitCodes": {"0": "全部通过", "1": "有 fail 项", "2": "参数错误"},
        },
        "schema": {
            "summary": "输出本 CLI 的机器可读规格（等价 MCP 的 tools/list；MCP 暂不提供）。",
            "whenToUse": "AI/CI 需要发现命令、参数、输出、错误和退出码时；先读 schema 再调用，不要猜。",
            "sideEffects": "只读。",
            "preconditions": [],
            "usage": "python pokechat.py schema [--format json|markdown] [--command NAME]",
            "parameters": [
                _p("--format", "enum", "输出格式", default="json", choices=["json", "markdown"]),
                _p("--command", "string", "只看某个命令的规格", default=None),
            ],
            "output": {"format": "json-spec-or-markdown", "fields": {"JSON": "本文件的全部内容"}},
            "examples": [
                "python pokechat.py schema --json",
                "python pokechat.py schema --command watch",
                "python pokechat.py schema --format markdown > docs/cli-contract.md",
            ],
            "errors": ["USAGE"],
            "exitCodes": {"0": "成功", "2": "参数错误"},
        },
    },
    "quickstart": [
        "python pokechat.py init --json",
        "python pokechat.py doctor --json",
        "python pokechat.py up                # 需要 UI/浏览器时起服务",
        "python pokechat.py watch --json      # 用户在自己的 AI 会话里等通知并处理",
    ],
    "agentDecisionTree": [
        "1. 先 `python pokechat.py doctor --json`；ok=false 就按 checks[].hint / next 修。",
        "2. 要等用户反馈：`python pokechat.py watch --json`（被通知后拿到 NDJSON item，然后处理并写 conclusion 到同一条目）。",
        "3. 只想看当前待处理：`watch --once --json`（只读，不推进基线）。",
        "4. 需要 UI/浏览器拉数据：`python pokechat.py up --json`（服务会常驻，用 Ctrl+C 停）。",
        "5. 想让 AI 全自动常驻处理（不推荐默认）：`up --agent auto --json`。",
        "6. 处理完一条后：把 conclusion 写回同一条 JSON（或 POST /api/feedback/<id>/conclusion），然后重新挂 watch。",
        "7. 任何参数不确定：`python pokechat.py schema --json` 或 `python pokechat.py <cmd> --help`。",
    ],
    "related": {
        "agents": "AGENTS.md",
        "docs": [DOCS_CLI, "README.md", "docs/integration-web.md", "docs/integration-flutter.md"],
    },
}


def _schema_payload(command: str | None = None) -> dict:
    import copy

    spec = copy.deepcopy(CLI_SPEC)
    if command:
        if command not in spec["commands"]:
            raise PokeChatError(
                "USAGE",
                "未知命令：%s" % command,
                hint="可用命令：%s" % ", ".join(spec["commands"]),
                next_cmd="python pokechat.py schema --json",
                exit_code=EXIT_USAGE,
            )
        spec["commands"] = {command: spec["commands"][command]}
    return spec


def _render_schema_markdown(spec: dict) -> str:
    lines = [
        "# PokeChat CLI 契约（自动生成）",
        "",
        "> 由 `python pokechat.py schema --format markdown` 生成；改 CLI 时重新生成，不要手改。",
        "",
        spec["summary"],
        "",
        spec["description"],
        "",
        "## 机器可读输出",
        "",
        "- 开关：`--json`（任意子命令）或环境变量 `POKECHAT_JSON=1`",
        "- stdout：数据（JSON / NDJSON）；stderr：日志/进度/警告",
        "- 失败信封：`{ok:false, code, message, hint, next, retryable, exitCode, docs}`",
        "",
        "## 退出码",
        "",
        "| 码 | 含义 |",
        "|---|---|",
    ]
    for code, meaning in spec["exitCodes"].items():
        lines.append("| %s | %s |" % (code, meaning))
    lines += ["", "## 快速开始", ""]
    for item in spec["quickstart"]:
        lines.append("- `%s`" % item)
    lines += ["", "## Agent 决策树", ""]
    for item in spec["agentDecisionTree"]:
        lines.append("- " + item)
    lines += ["", "## 命令", ""]
    for name, cmd in spec["commands"].items():
        lines += [
            "### `%s`" % name,
            "",
            "**用途**：%s" % cmd["summary"],
            "",
            "**什么时候用**：%s" % cmd.get("whenToUse", ""),
            "",
            "**副作用**：%s" % cmd.get("sideEffects", ""),
            "",
            "**用法**：",
            "",
            "```bash",
            cmd["usage"],
            "```",
            "",
        ]
        if cmd.get("preconditions"):
            lines += ["**前置条件**：", ""]
            for pre in cmd["preconditions"]:
                lines.append("- " + pre)
            lines.append("")
        params = cmd.get("parameters") or []
        if params:
            lines += ["**参数**：", "", "| 参数 | 类型 | 必填 | 默认 | 说明 |", "|---|---|---|---|---|"]
            for param in params:
                lines.append(
                    "| `%s` | %s | %s | %s | %s |"
                    % (
                        param["name"],
                        param["type"],
                        "是" if param.get("required") else "否",
                        param.get("default", "—"),
                        param["description"],
                    )
                )
            lines.append("")
        output = cmd.get("output") or {}
        lines += ["**输出**：", ""]
        if output.get("format"):
            lines.append("- 格式：`%s`" % output["format"])
        for key in ("fields", "events", "formats", "itemFields"):
            value = output.get(key)
            if isinstance(value, dict):
                lines.append("- %s：" % key)
                for k, v in value.items():
                    lines.append("  - `%s`：%s" % (k, v))
            elif isinstance(value, str):
                lines.append("- %s：%s" % (key, value))
        lines.append("")
        if cmd.get("examples"):
            lines += ["**示例**：", "", "```bash"]
            lines += list(cmd["examples"])
            lines += ["```", ""]
        if cmd.get("errors"):
            lines += ["**错误码**：%s" % ", ".join(cmd["errors"]), ""]
        if cmd.get("exitCodes"):
            lines += ["**退出码**：", ""]
            for code, meaning in cmd["exitCodes"].items():
                lines.append("- `%s`：%s" % (code, meaning))
            lines.append("")
    lines += [
        "## 相关文档",
        "",
        "- `AGENTS.md`：给 AI 的最短使用说明",
        "- `docs/cli-contract.md`：本文件",
        "- `README.md` / `docs/integration-web.md` / `docs/integration-flutter.md`：接入指南",
        "",
    ]
    return "\n".join(lines)


# --------------------------------------------------------------------------- #
# CLI 解析与入口
# --------------------------------------------------------------------------- #
class _CliParser(argparse.ArgumentParser):
    """argparse 报错也按 CLI 契约走：--json 时输出结构化错误信封。"""

    def error(self, message):  # noqa: D401 - argparse 约定
        if _JSON_REQUESTED or _env_json_default():
            PokeChatError(
                "USAGE",
                message,
                hint="命令/参数不合法；用 `python pokechat.py schema --json` 查看完整定义",
                next_cmd="python pokechat.py --help",
                exit_code=EXIT_USAGE,
            ).report(True)
            raise SystemExit(EXIT_USAGE)
        super().error(message)


def _add_json_flag(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--json",
        action="store_true",
        default=argparse.SUPPRESS,
        help="机器可读输出：stdout 只输出 JSON，日志走 stderr（等价 POKECHAT_JSON=1）",
    )


def build_parser() -> argparse.ArgumentParser:
    parser = _CliParser(
        prog="pokechat.py",
        description=(
            "PokeChat 控制面 CLI：服务 / 收件箱 / 事件监听 / 可选 Agent / 自检。\n"
            "AI 用法：优先加 --json；参数不确定时先跑 `python pokechat.py schema --json`。"
        ),
        epilog=(
            "示例：python pokechat.py doctor --json | "
            "python pokechat.py watch --json | "
            "python pokechat.py schema --json"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--config", default=None, help="配置文件路径（默认向上找 .pokechat.json）"
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="全局机器可读输出（也可放在子命令后）",
    )
    parser.add_argument("--version", action="version", version="pokechat.py " + VERSION)
    sub = parser.add_subparsers(dest="cmd", metavar="{init,serve,up,watch,doctor,schema}")

    init = sub.add_parser("init", help="生成配置 / 数据目录 / prompt 模板")
    init.add_argument("--dir", default=None, help="项目根目录（默认当前目录）")
    init.add_argument("--force", action="store_true", help="覆盖已存在的配置")
    _add_json_flag(init)

    serve = sub.add_parser("serve", help="只起 HTTP 服务（UI 数据面）")
    serve.add_argument("--dir", default=None, help="数据目录")
    serve.add_argument("--host", default=None, help="监听地址（默认 127.0.0.1）")
    serve.add_argument("--port", type=int, default=None, help="端口（默认 8123）")
    _add_json_flag(serve)

    up = sub.add_parser("up", help="起服务；--agent 时同时常驻处理（显式才开）")
    up.add_argument("--dir", default=None, help="数据目录")
    up.add_argument("--host", default=None, help="监听地址")
    up.add_argument("--port", type=int, default=None, help="端口")
    up.add_argument(
        "--agent",
        nargs="?",
        const="auto",
        default=None,
        help="显式启用处理端：auto 自动探测 / api / 任意命令字符串",
    )
    up.add_argument("--dry-run", action="store_true", help="只打印将执行的内容，不真正执行")
    up.add_argument("--once", action="store_true", help="只处理一轮 pending 后退出")
    _add_json_flag(up)

    watch = sub.add_parser(
        "watch", help="事件监听：新反馈打印后退出（退出=通知；推荐 --json）"
    )
    watch.add_argument("--dir", default=None, help="收件箱目录（默认 dataDir）")
    watch.add_argument("--state", default=None, help="已见文件基线（默认按项目分开）")
    watch.add_argument("--interval", type=float, default=2.0, help="轮询间隔秒")
    watch.add_argument("--poll", action="store_true", help="强制轮询（Windows 建议）")
    watch.add_argument(
        "--timeout", type=float, default=None, help="阻塞模式最多等待 N 秒（超时返回 timedOut=true）"
    )
    watch.add_argument("--once", action="store_true", help="只报告当前 pending，不改基线")
    _add_json_flag(watch)

    doctor = sub.add_parser("doctor", help="全链路自检")
    doctor.add_argument("--dir", default=None, help="数据目录")
    _add_json_flag(doctor)

    schema = sub.add_parser("schema", help="输出机器可读 CLI 规格（JSON/Markdown）")
    schema.add_argument(
        "--format", choices=["json", "markdown"], default="json", help="输出格式"
    )
    schema.add_argument("--command", default=None, help="只看某个命令的规格")
    _add_json_flag(schema)
    return parser


def main(argv=None) -> int:
    global _JSON_REQUESTED
    argv = list(sys.argv[1:] if argv is None else argv)
    _JSON_REQUESTED = ("--json" in argv) or _env_json_default()
    parser = build_parser()
    args = parser.parse_args(argv)
    json_mode = json_requested(args)

    if not args.cmd:
        if json_mode:
            return _usage_error("缺少子命令", True)
        parser.print_help()
        return EXIT_USAGE

    try:
        if args.cmd == "schema":
            return cmd_schema(args)
        if args.cmd == "init":
            root = os.path.abspath(args.dir or os.getcwd())
            config_path = args.config or os.path.join(root, CONFIG_NAME)
            result = init_project(root, config_path, force=args.force, quiet=json_mode)
            if json_mode:
                _emit(result)
            return EXIT_OK

        data_dir = getattr(args, "dir", None)
        port = getattr(args, "port", None)
        cfg = resolve_config(args.config, data_dir=data_dir, port=port)
        if args.cmd == "serve":
            return cmd_serve(cfg, getattr(args, "host", None), port, json_mode)
        if args.cmd == "up":
            cfg["server"]["host"] = getattr(args, "host", None) or cfg["server"]["host"]
            return cmd_up(cfg, args, json_mode)
        if args.cmd == "watch":
            return cmd_watch(cfg, args, json_mode)
        if args.cmd == "doctor":
            return cmd_doctor(cfg, args, json_mode)
        return _usage_error("未知子命令：%s" % args.cmd, json_mode)
    except PokeChatError as err:
        return err.report(json_mode)
    except KeyboardInterrupt:
        return 130
    except OSError as exc:
        return PokeChatError(
            "ENV_IO",
            "系统/网络错误：%r" % (exc,),
            hint="检查目录权限 / 端口占用 / 磁盘空间",
            retryable=True,
            exit_code=EXIT_ENV,
        ).report(json_mode)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
