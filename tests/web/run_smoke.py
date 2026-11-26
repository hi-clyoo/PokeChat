#!/usr/bin/env python3
"""Web 端冒烟测试：用 headless Chrome 真实运行 pokechat.js。

覆盖三个场景：
  1. host    —— WebView 宿主模式：bridge 注入 → pick.selected → 备注卡 → submit 回传
  2. local   —— 零参 init、无后端：自动探测失败 → 本地模式（坑 A 回归）→ DOM 拾取 → localStorage 队列
  3. auto    —— 页面在 :8899、后端在 :8123：自动探测成功 → HTTP POST 落到临时数据目录

用法：
    python tests/web/run_smoke.py
依赖：本机 Chrome（可用环境变量 POKECHAT_CHROME 覆盖路径）。
"""
from __future__ import annotations

import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, REPO)
import pokechat  # noqa: E402

STATIC_PORT = 8899
BACKEND_PORT = 8123
CHROME_CANDIDATES = [
    r"C:\Program Files\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
]
SMOKE_URL = "http://127.0.0.1:%d/tests/web/%%s.html" % STATIC_PORT


def find_chrome() -> str:
    env = os.environ.get("POKECHAT_CHROME")
    if env and os.path.isfile(env):
        return env
    for path in CHROME_CANDIDATES:
        if os.path.isfile(path):
            return path
    raise RuntimeError("找不到 Chrome，请设置 POKECHAT_CHROME 指向 chrome.exe")


def wait_port(port: int, timeout: float = 5.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        with socket.socket() as sock:
            sock.settimeout(0.2)
            if sock.connect_ex(("127.0.0.1", port)) == 0:
                return True
        time.sleep(0.05)
    return False


def start_static(root: str) -> ThreadingHTTPServer:
    class QuietHandler(SimpleHTTPRequestHandler):
        def log_message(self, fmt, *args):  # noqa: A003 - 基类签名
            pass

    httpd = ThreadingHTTPServer(("127.0.0.1", STATIC_PORT), partial(QuietHandler, directory=root))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd


def chrome_dump(chrome: str, url: str, profile: str, budget: int = 12000, extra=None) -> str:
    argv = [
        chrome,
        "--headless=new",
        "--disable-gpu",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-background-networking",
        "--user-data-dir=" + profile,
        "--virtual-time-budget=%d" % budget,
    ]
    if extra:
        argv.extend(extra)
    argv.extend(["--dump-dom", url])
    proc = subprocess.run(
        argv, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=120
    )
    return proc.stdout or ""


def parse_result(dom: str) -> dict:
    match = re.search(r'<pre id="result">(.*?)</pre>', dom, re.S)
    if not match:
        return {"pass": False, "error": "no #result in DOM", "domTail": dom[-500:]}
    raw = match.group(1).strip()
    try:
        return json.loads(raw)
    except Exception as exc:  # noqa: BLE001
        return {"pass": False, "error": "bad result json: %r" % (exc,), "raw": raw[:800]}


def check_demo(dom: str) -> dict:
    """demo 页：UI 构建成功 + 同源自动连上后端（未连接提示应隐藏）。"""
    if "data-pokechat" not in dom:
        return {"pass": False, "error": "demo 页面没有 PokeChat UI"}
    button = re.search(r"<button[^>]*data-pc-connect[^>]*>", dom)
    chip_hidden = False
    if button:
        class_attr = re.search(r'class="([^"]*)"', button.group(0))
        chip_hidden = bool(class_attr and "hidden" in class_attr.group(1))
    return {
        "pass": "data-pc-pickbtn" in dom and chip_hidden,
        "chipHidden": chip_hidden,
        "hasLauncher": "data-pc-pickbtn" in dom,
    }


def main() -> int:
    chrome = find_chrome()
    tmp_root = tempfile.mkdtemp(prefix="pokechat-web-smoke-")
    profile = os.path.join(tmp_root, "chrome-profile")
    results = {}
    static = None
    backend = None

    try:
        static = start_static(REPO)
        if not wait_port(STATIC_PORT):
            raise RuntimeError("静态测试服务器没起来")

        # 1) host 模式（不依赖后端）
        results["host"] = parse_result(
            chrome_dump(chrome, SMOKE_URL % "smoke-host", profile)
        )
        # 1b) surface 模式：原版 UI + 单容器 WebView（Fllutter/Rust 的承载方式）
        results["surface"] = parse_result(
            chrome_dump(chrome, SMOKE_URL % "smoke-surface", profile)
        )
        # 1c) attachHost 入口（Rust/Flutter 标准接入）：不能误判成 HTTP 后端
        results["attach-host"] = parse_result(
            chrome_dump(chrome, SMOKE_URL % "smoke-attach-host", profile)
        )
        # 2) 本地模式（!autodetect=0 强制本地，避免连到外部正在运行的 daemon）
        results["local"] = parse_result(
            chrome_dump(chrome, (SMOKE_URL % "smoke-local") + "?autodetect=0", profile)
        )
        # 2b) 生产域名 dev-only：非 localhost 默认不挂载，init({enabled:true}) 可显式开启
        results["prod"] = parse_result(
            chrome_dump(
                chrome,
                "http://pokechat.test:%d/tests/web/smoke-prod.html" % STATIC_PORT,
                profile,
                extra=["--host-resolver-rules=MAP pokechat.test 127.0.0.1"],
            )
        )
        # 3) 启动后端（临时数据目录），验证自动探测 + HTTP 落盘
        cfg = pokechat.resolve_config()
        cfg["dataDir"] = os.path.join(tmp_root, "data")
        cfg["server"] = {"host": "127.0.0.1", "port": BACKEND_PORT}
        cfg["_root"] = REPO
        pokechat.ensure_layout(cfg["dataDir"])
        backend, actual_port = pokechat.create_server(cfg, port=BACKEND_PORT)
        threading.Thread(target=backend.serve_forever, daemon=True).start()
        if not wait_port(actual_port):
            raise RuntimeError("pokechat 后端没起来")
        endpoint = "http://127.0.0.1:%d" % actual_port
        auto_url = (SMOKE_URL % "smoke-auto") + "?endpoint=%s&port=%d" % (
            urllib.parse.quote(endpoint, safe=""),
            actual_port,
        )
        results["auto"] = parse_result(chrome_dump(chrome, auto_url, profile))
        # 后端是否真的收到 HTTP POST（auto 场景的发送）
        posted = []
        deadline = time.time() + 5
        while time.time() < deadline and not posted:
            for name in os.listdir(cfg["dataDir"]):
                if name.endswith(".json") and name not in (
                    "server.json",
                    "queue.json",
                ):
                    try:
                        with open(
                            os.path.join(cfg["dataDir"], name), encoding="utf-8"
                        ) as fh:
                            posted.append(json.load(fh))
                    except Exception:  # noqa: BLE001
                        pass
            if not posted:
                time.sleep(0.1)
        results["auto"]["daemonReceived"] = bool(posted)
        results["auto"]["note"] = posted[0].get("note", "") if posted else ""

        # 4) demo 页（由后端自身服务）：UI + 同源自动连接
        results["demo"] = check_demo(chrome_dump(chrome, "http://127.0.0.1:%d/" % actual_port, profile))

        ok = True
        for name, result in results.items():
            passed = bool(result.get("pass"))
            extra = ""
            if name == "auto":
                extra = " daemonReceived=%s note=%r" % (
                    result.get("daemonReceived"),
                    result.get("note"),
                )
            print("[%s] %s%s" % ("PASS" if passed else "FAIL", name, extra))
            if not passed:
                ok = False
                print("      " + json.dumps(result, ensure_ascii=False)[:800])
        if not ok:
            for name, result in results.items():
                print("---", name, "---")
                print(json.dumps(result, ensure_ascii=False, indent=2)[:1500])
        return 0 if ok else 1
    finally:
        if backend is not None:
            backend.shutdown()
            backend.server_close()
        if static is not None:
            static.shutdown()
            static.server_close()
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
