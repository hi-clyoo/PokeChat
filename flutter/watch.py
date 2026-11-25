#!/usr/bin/env python3
"""pokechat 反馈监听：有新反馈就打印 JSON 然后退出。

给 AI 会话当后台任务跑：脚本退出本身就是通知信号，agent 醒来读 stdout 即可。
启动时先把收件箱里已有的文件记进基线，历史反馈不会一启动就触发。

用法：
    python devtools/pokechat/watch.py            # 等到有新反馈再退出
    python devtools/pokechat/watch.py --once     # 只报告当前 pending，不改基线
    python devtools/pokechat/watch.py --poll 1   # 轮询间隔（默认 2 秒）

协议：
    data/inbox/<id>.json   有 conclusion 字段的视为已处理，不再触发
    data/done/<id>.json    AI 挪走的历史（不影响判断）
    data/.watch-baseline.json  已见 id 基线（本脚本维护，勿手改）
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
DATA = ROOT / "data"
INBOX = DATA / "inbox"
BASELINE = DATA / ".watch-baseline.json"


def load_baseline() -> set[str]:
    if not BASELINE.exists():
        return set()
    try:
        raw = json.loads(BASELINE.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return set()
    return {str(item) for item in raw.get("seen", [])}


def save_baseline(seen: set[str]) -> None:
    DATA.mkdir(parents=True, exist_ok=True)
    BASELINE.write_text(
        json.dumps({"seen": sorted(seen)}, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


def read_items() -> list[tuple[str, dict]]:
    """收件箱里所有待处理（没有 conclusion）的条目。"""
    if not INBOX.exists():
        return []
    items: list[tuple[str, dict]] = []
    for path in sorted(INBOX.glob("*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            continue  # 半写入的文件，下一轮再读
        if not isinstance(data, dict):
            continue
        if (data.get("conclusion") or "").strip():
            continue
        item_id = data.get("id") or path.stem
        data.setdefault("id", item_id)
        items.append((path, data))
    return items


def describe(item: dict) -> str:
    piece = [
        item.get("route"),
        item.get("selector"),
        item.get("text"),
        item.get("note"),
    ]
    return " | ".join(str(part) for part in piece if part)


def main() -> int:
    parser = argparse.ArgumentParser(description="pokechat 反馈监听")
    parser.add_argument("--once", action="store_true", help="只报告当前 pending")
    parser.add_argument("--poll", type=float, default=2.0, help="轮询间隔（秒）")
    args = parser.parse_args()

    # Windows 控制台是 GBK：中文直接 print 会乱码，严重时 UnicodeEncodeError 崩掉。
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except AttributeError:  # pragma: no cover - 老 Python
            pass

    items = read_items()
    if args.once:
        for _, item in items:
            print(json.dumps(item, ensure_ascii=False))
        if not items:
            print("没有待处理反馈")
        return 0

    seen = load_baseline()
    for _, item in items:
        seen.add(str(item["id"]))
    save_baseline(seen)

    while True:
        fresh = [item for _, item in items if str(item["id"]) not in seen]
        if fresh:
            for item in fresh:
                seen.add(str(item["id"]))
                print(json.dumps(item, ensure_ascii=False))
                print(f"# {describe(item)}", file=sys.stderr)
            save_baseline(seen)
            return 0
        time.sleep(max(0.2, args.poll))
        items = read_items()


if __name__ == "__main__":
    raise SystemExit(main())
