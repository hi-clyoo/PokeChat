#!/usr/bin/env python3
"""pokechat 反馈监听：有新反馈就打印 JSON 然后退出。

给 AI 会话当后台任务跑：脚本退出本身就是通知信号，agent 醒来读 stdout 即可。
启动时先把收件箱里已有的文件记进基线，历史反馈不会一启动就触发。

数据目录解析（与 Flutter 的 `PokeStore.resolveDefaultDataDir` 对齐）：
    1. `--dir` 显式指定；
    2. `POKECHAT_DIR` 环境变量；
    3. 从脚本目录向上最多 8 层找 `.pokechat.json`，读它的 `dataDir`
       （相对配置文件所在目录解析，缺省 `./data`）；
    4. 回落 `<脚本目录>/data`（旧行为）。

用法：
    python flutter/watch.py                 # 等到有新反馈再退出
    python flutter/watch.py --once          # 只报告当前 pending，不改基线
    python flutter/watch.py --poll 1        # 轮询间隔（默认 2 秒）
    python flutter/watch.py --dir ../data   # 显式数据目录

协议：
    <data>/inbox/<id>.json   有 conclusion 字段的视为已处理，不再触发
    <data>/done/<id>.json    AI 挪走的历史（不影响判断）
    <data>/.watch-baseline.json  已见 id 基线（本脚本维护，勿手改）
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
MAX_UPSTEPS = 8


def find_config(start: Path) -> Path | None:
    """从 start 向上最多 8 层找 `.pokechat.json`。"""
    current = start
    for _ in range(MAX_UPSTEPS):
        candidate = current / ".pokechat.json"
        if candidate.is_file():
            return candidate
        parent = current.parent
        if parent == current:
            break
        current = parent
    return None


def data_dir_from_config(config: Path) -> Path | None:
    """读配置里的 dataDir；缺省为配置文件所在目录的 `./data`。"""
    try:
        # utf-8-sig：Windows 编辑器可能写出带 BOM 的 UTF-8。
        raw = json.loads(config.read_text(encoding="utf-8-sig"))
    except (json.JSONDecodeError, OSError):
        return None
    if not isinstance(raw, dict):
        return None
    value = raw.get("dataDir")
    if value is None or (isinstance(value, str) and not value.strip()):
        return config.parent / "data"
    if not isinstance(value, str):
        return None
    path = Path(value.strip())
    return path if path.is_absolute() else config.parent / path


def resolve_data_dir(cli_dir: str | None) -> Path:
    """--dir > POKECHAT_DIR > .pokechat.json > <脚本目录>/data。"""
    if cli_dir:
        return Path(cli_dir).expanduser().resolve()
    env = os.environ.get("POKECHAT_DIR", "").strip()
    if env:
        return Path(env).expanduser().resolve()
    config = find_config(ROOT)
    if config is not None:
        from_config = data_dir_from_config(config)
        if from_config is not None:
            return from_config.expanduser().resolve()
    return ROOT / "data"


def load_baseline(data_dir: Path) -> set[str]:
    baseline = data_dir / ".watch-baseline.json"
    if not baseline.exists():
        return set()
    try:
        raw = json.loads(baseline.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return set()
    return {str(item) for item in raw.get("seen", [])}


def save_baseline(data_dir: Path, seen: set[str]) -> None:
    data_dir.mkdir(parents=True, exist_ok=True)
    baseline = data_dir / ".watch-baseline.json"
    baseline.write_text(
        json.dumps({"seen": sorted(seen)}, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


def read_items(data_dir: Path) -> list[tuple[Path, dict]]:
    """收件箱里所有待处理（没有 conclusion）的条目。"""
    inbox = data_dir / "inbox"
    if not inbox.exists():
        return []
    items: list[tuple[Path, dict]] = []
    for path in sorted(inbox.glob("*.json")):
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
    # Windows 控制台是 GBK：中文直接 print 会乱码，严重时 UnicodeEncodeError 崩掉。
    # 放在 argparse 之前，`--help` / 参数错误提示也不会乱码。
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except AttributeError:  # pragma: no cover - 老 Python
            pass

    parser = argparse.ArgumentParser(description="pokechat 反馈监听")
    parser.add_argument("--once", action="store_true", help="只报告当前 pending")
    parser.add_argument("--poll", type=float, default=2.0, help="轮询间隔（秒）")
    parser.add_argument(
        "--dir",
        default=None,
        help="数据目录（默认：向上找 .pokechat.json 的 dataDir，否则脚本目录下的 data）",
    )
    args = parser.parse_args()

    data_dir = resolve_data_dir(args.dir)
    print(f"# 数据目录：{data_dir}", file=sys.stderr)

    items = read_items(data_dir)
    if args.once:
        for _, item in items:
            print(json.dumps(item, ensure_ascii=False))
        if not items:
            print("没有待处理反馈")
        return 0

    seen = load_baseline(data_dir)
    for _, item in items:
        seen.add(str(item["id"]))
    save_baseline(data_dir, seen)

    while True:
        fresh = [item for _, item in items if str(item["id"]) not in seen]
        if fresh:
            for item in fresh:
                seen.add(str(item["id"]))
                print(json.dumps(item, ensure_ascii=False))
                print(f"# {describe(item)}", file=sys.stderr)
            save_baseline(data_dir, seen)
            return 0
        time.sleep(max(0.2, args.poll))
        items = read_items(data_dir)


if __name__ == "__main__":
    raise SystemExit(main())
