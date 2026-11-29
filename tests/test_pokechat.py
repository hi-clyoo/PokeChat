"""pokechat.py 的单元 / 集成测试（零依赖：unittest + stdlib）。

跑法：
    python -m unittest discover -s tests -v
"""
from __future__ import annotations

import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from contextlib import redirect_stdout

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, REPO)

import pokechat  # noqa: E402


def _cfg_for(data_dir: str) -> dict:
    cfg = pokechat.resolve_config()
    cfg["dataDir"] = data_dir
    cfg["server"] = {"host": "127.0.0.1", "port": 0}
    cfg["_root"] = REPO
    cfg["_config_path"] = None
    return cfg


class TempDirTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="pokechat-test-")
        self.tmp = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()


# --------------------------------------------------------------------------- #
# 纯函数
# --------------------------------------------------------------------------- #
class NormalizeTest(TempDirTest):
    def test_web_shape(self):
        rec = {
            "ts": "20261126-160000-123",
            "path": "/a",
            "selector": "button.primary",
            "name": "保存",
            "text": "保存",
            "note": "改红色",
        }
        out = pokechat.normalize_record(rec)
        self.assertEqual(out["ts"], rec["ts"])
        self.assertEqual(out["path"], "/a")
        self.assertEqual(out["selector"], "button.primary")
        self.assertEqual(out["note"], "改红色")
        self.assertEqual(out["conclusion"], "")
        self.assertEqual(out["kind"], "feedback")

    def test_flutter_shape(self):
        rec = {
            "id": "20261125-190312-482",
            "kind": "message",
            "route": "示例页",
            "selector": "Text",
            "note": "你好",
        }
        out = pokechat.normalize_record(rec)
        self.assertEqual(out["ts"], rec["id"])
        self.assertEqual(out["path"], "示例页")
        self.assertEqual(out["kind"], "message")
        self.assertEqual(out["conclusion"], "")

    def test_missing_strings_are_empty(self):
        out = pokechat.normalize_record({"note": None})
        self.assertEqual(out["path"], "")
        self.assertEqual(out["selector"], "")
        self.assertEqual(out["conclusion"], "")

    def test_render_prompt(self):
        template = "页面={route} 选择器={selector} 备注={note} 仓库={repo}"
        text = pokechat.render_prompt(
            template,
            {"ts": "1", "path": "/p", "selector": "div.card", "note": "太窄"},
            "/data",
            "/repo",
        )
        self.assertIn("页面=/p", text)
        self.assertIn("选择器=div.card", text)
        self.assertIn("备注=太窄", text)
        self.assertIn("仓库=/repo", text)

    def test_render_prompt_unknown_variable_kept(self):
        text = pokechat.render_prompt("{unknown} {note}", {"note": "x"}, "/d", "/r")
        self.assertIn("{unknown}", text)
        self.assertIn("x", text)


# --------------------------------------------------------------------------- #
# HTTP 服务
# --------------------------------------------------------------------------- #
class ServerTest(TempDirTest):
    def setUp(self):
        super().setUp()
        self.cfg = _cfg_for(self.tmp)
        pokechat.ensure_layout(self.tmp)
        self.httpd, self.port = pokechat.create_server(self.cfg, port=0)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        self.base = "http://127.0.0.1:%d" % self.port

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()
        super().tearDown()

    def _request(self, method, path, payload=None):
        data = None if payload is None else json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(self.base + path, data=data, method=method)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))

    def test_health_and_config(self):
        status, health = self._request("GET", "/api/feedback/health")
        self.assertEqual(status, 200)
        self.assertTrue(health["ok"])
        status, cfg = self._request("GET", "/api/feedback/config")
        self.assertEqual(status, 200)
        self.assertEqual(cfg["server"]["port"], self.port)
        self.assertIn("client", cfg)

    def test_status_empty(self):
        status, body = self._request("GET", "/api/feedback/status")
        self.assertEqual(status, 200)
        self.assertEqual(body, {"pending": [], "processing": [], "done": []})

    def test_post_feedback_then_status(self):
        status, body = self._request(
            "POST",
            "/api/feedback",
            {"items": [{"path": "/p", "selector": "div", "name": "卡片", "text": "hi", "note": "改一下"}]},
        )
        self.assertEqual(status, 200)
        self.assertEqual(body["count"], 1)
        rid = body["ids"][0]
        self.assertTrue(os.path.isfile(os.path.join(self.tmp, rid + ".json")))

        status, status_body = self._request("GET", "/api/feedback/status")
        self.assertEqual(status, 200)
        self.assertEqual(len(status_body["pending"]), 1)
        item = status_body["pending"][0]
        self.assertEqual(item["ts"], rid)
        self.assertEqual(item["name"], "卡片")
        self.assertEqual(item["note"], "改一下")

    def test_put_updates_note_and_editing(self):
        _, body = self._request("POST", "/api/feedback", {"items": [{"path": "/p", "note": "旧"}]})
        rid = body["ids"][0]
        status, body = self._request("PUT", "/api/feedback/" + rid, {"note": "新", "editing": True})
        self.assertEqual(status, 200)
        self.assertEqual(body["item"]["note"], "新")
        _, saved = self._request("GET", "/api/feedback/status")
        self.assertEqual(saved["pending"][0]["note"], "新")
        with open(os.path.join(self.tmp, rid + ".json"), encoding="utf-8") as fh:
            self.assertTrue(json.load(fh).get("editing"))

    def test_conclusion_moves_to_done(self):
        _, body = self._request("POST", "/api/feedback", {"items": [{"path": "/p", "note": "改"}]})
        rid = body["ids"][0]
        status, body = self._request(
            "POST", "/api/feedback/%s/conclusion" % rid, {"conclusion": "已改成红色"}
        )
        self.assertEqual(status, 200)
        self.assertTrue(body["ok"])
        _, saved = self._request("GET", "/api/feedback/status")
        self.assertEqual(saved["pending"], [])
        self.assertEqual(len(saved["done"]), 1)
        self.assertEqual(saved["done"][0]["conclusion"], "已改成红色")
        self.assertFalse(os.path.isfile(os.path.join(self.tmp, rid + ".json")))
        self.assertTrue(
            os.path.isfile(os.path.join(self.tmp, "done", rid + ".json"))
        )

    def test_put_unknown_id_404(self):
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            self._request("PUT", "/api/feedback/does-not-exist", {"note": "x"})
        self.assertEqual(ctx.exception.code, 404)

    def test_flutter_record_visible_in_status(self):
        # Flutter 原生 PokeStore 写的是 id/route/kind 形状，服务端读取侧要归一化
        rec = {
            "id": "20261125-190312-482",
            "kind": "feedback",
            "createdAt": "2026-11-25T19:03:12.482",
            "route": "示例页",
            "selector": "ListTile",
            "name": "通知",
            "text": "消息通知",
            "note": "字号太小",
        }
        with open(
            os.path.join(self.tmp, "20261125-190312-482.json"), "w", encoding="utf-8"
        ) as fh:
            json.dump(rec, fh, ensure_ascii=False)
        _, body = self._request("GET", "/api/feedback/status")
        item = body["pending"][0]
        self.assertEqual(item["ts"], rec["id"])
        self.assertEqual(item["path"], "示例页")
        self.assertEqual(item["kind"], "feedback")

    def test_utf8_bom_record_is_tolerated(self):
        # Windows 工具链（PowerShell Set-Content 等）可能写带 BOM 的 UTF-8
        path = os.path.join(self.tmp, "with-bom.json")
        with open(path, "w", encoding="utf-8-sig") as fh:
            json.dump({"ts": "with-bom", "path": "/p", "note": "bom"}, fh, ensure_ascii=False)
        self.assertEqual(pokechat._load_json(path)["note"], "bom")
        _, body = self._request("GET", "/api/feedback/status")
        self.assertEqual(len(body["pending"]), 1)
        self.assertEqual(body["pending"][0]["note"], "bom")

    def test_options_cors(self):
        req = urllib.request.Request(self.base + "/api/feedback", method="OPTIONS")
        with urllib.request.urlopen(req, timeout=5) as resp:
            self.assertEqual(resp.status, 204)
            self.assertEqual(resp.headers.get("Access-Control-Allow-Origin"), "*")

    def test_abrupt_client_disconnect_keeps_server_alive(self):
        """WebView/浏览器强制断开（半截请求 + RST）不应拖垮服务（daemon 崩溃回归）。"""
        sock = socket.create_connection(("127.0.0.1", self.port), timeout=3)
        sock.sendall(b"GET /api/feedback/status HTTP/1.1\r\nHost: localhost\r\n")
        sock.shutdown(socket.SHUT_WR)
        sock.close()
        time.sleep(0.2)
        status, health = self._request("GET", "/api/feedback/health")
        self.assertEqual(status, 200)
        self.assertTrue(health["ok"])


# --------------------------------------------------------------------------- #
# watch / agent / init
# --------------------------------------------------------------------------- #
class WatchTest(TempDirTest):
    def test_once_reports_pending_without_touching_baseline(self):
        inbox = self.tmp
        state = os.path.join(self.tmp, ".state.json")
        with open(os.path.join(inbox, "1.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "1", "path": "/p", "note": "x"}, fh, ensure_ascii=False)
        result = pokechat.watch_run(inbox, state, once=True)
        self.assertTrue(result["ok"])
        self.assertEqual(result["mode"], "once")
        self.assertEqual(result["count"], 1)
        self.assertEqual(result["items"][0]["file"], "1.json")
        self.assertEqual(result["items"][0]["note"], "x")
        self.assertFalse(os.path.exists(state), "--once 不应写基线")

    def test_poll_picks_new_file_and_exits(self):
        inbox = self.tmp
        state = os.path.join(self.tmp, ".state.json")
        # 历史文件在启动时被基线吞掉，不应触发
        with open(os.path.join(inbox, "old.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "old"}, fh)

        def writer():
            time.sleep(0.5)
            with open(os.path.join(inbox, "new.json"), "w", encoding="utf-8") as fh:
                json.dump({"ts": "new", "path": "/p", "note": "新反馈"}, fh, ensure_ascii=False)

        threading.Thread(target=writer, daemon=True).start()
        result = pokechat.watch_run(inbox, state, interval=0.05, force_poll=True)
        names = [item["file"] for item in result["items"]]
        self.assertEqual(names, ["new.json"])
        self.assertFalse(result["timedOut"])
        self.assertTrue(os.path.isfile(state))

    def test_timeout_returns_structured_empty_result(self):
        state = os.path.join(self.tmp, ".state.json")
        started = time.monotonic()
        result = pokechat.watch_run(
            self.tmp, state, interval=0.05, force_poll=True, timeout=0.4
        )
        elapsed = time.monotonic() - started
        self.assertTrue(result["timedOut"])
        self.assertEqual(result["count"], 0)
        self.assertEqual(result["items"], [])
        self.assertLess(elapsed, 5)


class AgentTest(TempDirTest):
    def test_command_agent_writes_conclusion_and_moves_done(self):
        cfg = _cfg_for(self.tmp)
        cfg["agent"] = dict(cfg["agent"])
        cfg["agent"]["retries"] = 0
        with open(os.path.join(self.tmp, "20261126-120000-001.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "20261126-120000-001", "path": "/p", "note": "改红色"}, fh, ensure_ascii=False)
        adapter = {
            "kind": "command",
            "command": [sys.executable, "-c", "print('已改成红色')"],
            "label": "test-agent",
        }
        count = pokechat.process_pending_once(cfg, adapter)
        self.assertEqual(count, 1)
        self.assertEqual(pokechat.pending_files(self.tmp), [])
        done_file = os.path.join(self.tmp, "done", "20261126-120000-001.json")
        self.assertTrue(os.path.isfile(done_file))
        with open(done_file, encoding="utf-8") as fh:
            saved = json.load(fh)
        self.assertEqual(saved["conclusion"], "已改成红色")
        log_path = os.path.join(self.tmp, "agent.log")
        self.assertTrue(os.path.isfile(log_path))

    def test_editing_items_are_skipped(self):
        cfg = _cfg_for(self.tmp)
        with open(os.path.join(self.tmp, "e.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "e", "note": "x", "editing": True}, fh, ensure_ascii=False)
        adapter = {"kind": "command", "command": [sys.executable, "-c", "print('x')"], "label": "t"}
        self.assertEqual(pokechat.process_pending_once(cfg, adapter), 0)
        self.assertEqual(len(pokechat.pending_files(self.tmp)), 1)

    def test_failure_is_written_as_conclusion(self):
        cfg = _cfg_for(self.tmp)
        with open(os.path.join(self.tmp, "f.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "f", "note": "x"}, fh, ensure_ascii=False)
        adapter = {"kind": "command", "command": [sys.executable, "-c", "raise SystemExit(2)"], "label": "t"}
        pokechat.process_pending_once(cfg, adapter)
        with open(os.path.join(self.tmp, "done", "f.json"), encoding="utf-8") as fh:
            saved = json.load(fh)
        self.assertTrue(saved["conclusion"].startswith("处理失败："))


class InitTest(TempDirTest):
    def test_init_creates_config_prompt_data_and_gitignore(self):
        root = os.path.join(self.tmp, "proj")
        os.makedirs(root)
        result = pokechat.init_project(root, os.path.join(root, ".pokechat.json"))
        self.assertTrue(result["ok"])
        self.assertTrue(result["configCreated"])
        self.assertTrue(os.path.isfile(os.path.join(root, ".pokechat.json")))
        self.assertTrue(os.path.isfile(os.path.join(root, ".pokechat.prompt.md")))
        self.assertTrue(os.path.isdir(os.path.join(root, "data", "done")))
        self.assertTrue(os.path.isdir(os.path.join(root, "data", "processing")))
        with open(os.path.join(root, ".gitignore"), encoding="utf-8") as fh:
            content = fh.read()
        self.assertIn("data/", content)
        self.assertIn(".pokechat/", content)

    def test_init_quiet_returns_structured_result_without_stdout(self):
        root = os.path.join(self.tmp, "proj2")
        os.makedirs(root)
        out = io.StringIO()
        with redirect_stdout(out):
            result = pokechat.init_project(
                root, os.path.join(root, ".pokechat.json"), quiet=True
            )
        self.assertEqual(out.getvalue(), "")
        self.assertTrue(result["ok"])
        self.assertEqual(result["event"], "init.done")
        self.assertIn("next", result)

    def test_resolve_config_reads_data_dir_relative_to_config(self):
        root = os.path.join(self.tmp, "proj")
        os.makedirs(root)
        with open(os.path.join(root, ".pokechat.json"), "w", encoding="utf-8") as fh:
            json.dump({"dataDir": "./inbox"}, fh)
        cfg = pokechat.resolve_config(os.path.join(root, ".pokechat.json"))
        self.assertEqual(os.path.normcase(cfg["dataDir"]), os.path.normcase(os.path.join(root, "inbox")))
        self.assertEqual(cfg["_root"], root)


# --------------------------------------------------------------------------- #
# CLI 契约（agent-friendly：--json / schema / 结构化错误 / 退出码）
# --------------------------------------------------------------------------- #
class CliContractTest(TempDirTest):
    """通过子进程验证 CLI 契约（真实 argv/env/exit code/stdout-stderr 分离）。"""

    def _run(self, args, env=None, cwd=None):
        cmd = [sys.executable, os.path.join(REPO, "pokechat.py")] + list(args)
        clean_env = dict(os.environ)
        for key in (
            "POKECHAT_JSON",
            "POKECHAT_DIR",
            "POKECHAT_PORT",
            "POKECHAT_AGENT",
            "POKECHAT_AGENT_MODE",
        ):
            clean_env.pop(key, None)
        clean_env.update(env or {})
        return subprocess.run(
            cmd,
            cwd=cwd or REPO,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=clean_env,
            timeout=90,
        )

    def test_schema_json_lists_all_commands(self):
        proc = self._run(["schema", "--json"])
        self.assertEqual(proc.returncode, 0)
        spec = json.loads(proc.stdout)
        self.assertEqual(spec["name"], "pokechat.py")
        expected = {"init", "serve", "up", "watch", "doctor", "schema"}
        self.assertTrue(expected <= set(spec["commands"]))
        for name in expected:
            self.assertIn("usage", spec["commands"][name])
            self.assertIn("output", spec["commands"][name])
        self.assertIn("exitCodes", spec)
        self.assertIn("agentDecisionTree", spec)
        self.assertIn("errorEnvelope", spec["machineReadable"])

    def test_schema_command_filter_and_markdown(self):
        proc = self._run(["schema", "--command", "watch", "--json"])
        self.assertEqual(proc.returncode, 0)
        spec = json.loads(proc.stdout)
        self.assertEqual(list(spec["commands"].keys()), ["watch"])
        md = self._run(["schema", "--format", "markdown"])
        self.assertEqual(md.returncode, 0)
        self.assertIn("## 命令", md.stdout)
        self.assertIn("### `watch`", md.stdout)
        self.assertIn("python pokechat.py watch --json", md.stdout)

    def test_usage_error_returns_json_envelope(self):
        proc = self._run(["nosuchcmd", "--json"])
        self.assertEqual(proc.returncode, 2)
        envelope = json.loads(proc.stdout)
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["code"], "USAGE")
        self.assertEqual(envelope["exitCode"], 2)
        self.assertTrue(envelope["hint"])
        self.assertTrue(envelope["next"])

    def test_bad_argument_returns_json_envelope(self):
        proc = self._run(["up", "--port", "abc", "--json"])
        self.assertEqual(proc.returncode, 2)
        envelope = json.loads(proc.stdout)
        self.assertEqual(envelope["code"], "USAGE")
        self.assertIn("invalid int value", envelope["message"])

    def test_doctor_json_envelope(self):
        proc = self._run(["doctor", "--json", "--dir", self.tmp])
        self.assertIn(proc.returncode, (0, 1))
        envelope = json.loads(proc.stdout)
        self.assertIn("checks", envelope)
        self.assertEqual(envelope["exitCode"], proc.returncode)
        self.assertTrue(all("level" in c and "name" in c for c in envelope["checks"]))

    def test_watch_once_json_is_pure_json(self):
        proc = self._run(["watch", "--once", "--json", "--dir", self.tmp])
        self.assertEqual(proc.returncode, 0)
        envelope = json.loads(proc.stdout)  # 必须是纯 JSON（没有人类摘要混入）
        self.assertTrue(envelope["ok"])
        self.assertEqual(envelope["mode"], "once")
        self.assertEqual(envelope["count"], 0)
        self.assertEqual(envelope["items"], [])

        with open(os.path.join(self.tmp, "1.json"), "w", encoding="utf-8") as fh:
            json.dump({"ts": "1", "path": "/p", "note": "改红"}, fh, ensure_ascii=False)
        proc2 = self._run(["watch", "--once", "--json", "--dir", self.tmp])
        envelope2 = json.loads(proc2.stdout)
        self.assertEqual(envelope2["count"], 1)
        self.assertEqual(envelope2["items"][0]["file"], "1.json")
        self.assertEqual(envelope2["items"][0]["note"], "改红")

    def test_watch_timeout_json(self):
        started = time.monotonic()
        proc = self._run(
            [
                "watch",
                "--json",
                "--poll",
                "--interval",
                "0.1",
                "--timeout",
                "1",
                "--dir",
                self.tmp,
            ]
        )
        elapsed = time.monotonic() - started
        self.assertEqual(proc.returncode, 0)
        envelope = json.loads(proc.stdout)
        self.assertTrue(envelope["timedOut"])
        self.assertEqual(envelope["count"], 0)
        self.assertLess(elapsed, 15)

    def test_env_json_mode(self):
        proc = self._run(
            ["watch", "--once", "--dir", self.tmp], env={"POKECHAT_JSON": "1"}
        )
        self.assertEqual(proc.returncode, 0)
        json.loads(proc.stdout)  # 纯 JSON

    def test_human_mode_output_unchanged(self):
        proc = self._run(["watch", "--once", "--dir", self.tmp])
        self.assertEqual(proc.returncode, 0)
        self.assertIn("[watch] --once：", proc.stdout)
        with self.assertRaises(json.JSONDecodeError):
            json.loads(proc.stdout)

    def test_init_json(self):
        root = os.path.join(self.tmp, "proj")
        os.makedirs(root)
        proc = self._run(["init", "--json", "--dir", root])
        self.assertEqual(proc.returncode, 0)
        result = json.loads(proc.stdout)
        self.assertTrue(result["ok"])
        self.assertEqual(result["event"], "init.done")
        self.assertTrue(os.path.isfile(os.path.join(root, ".pokechat.json")))
        self.assertTrue(os.path.isdir(os.path.join(root, "data", "done")))
        self.assertIn("next", result)

    def test_up_once_json_with_agent_off(self):
        proc = self._run(["up", "--once", "--json", "--dir", self.tmp])
        self.assertEqual(proc.returncode, 0)
        result = json.loads(proc.stdout)
        self.assertTrue(result["ok"])
        self.assertEqual(result["event"], "up.once")
        self.assertEqual(result["processed"], 0)
        self.assertEqual(result["agent"]["mode"], "off")


if __name__ == "__main__":
    unittest.main()
