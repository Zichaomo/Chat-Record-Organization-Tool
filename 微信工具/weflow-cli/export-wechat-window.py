"""Export a time window from the initialized local WeFlow account."""

import argparse
import hashlib
import json
import os
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path


TOOL_DIR = Path(__file__).resolve().parent
PROJECT_DIR = TOOL_DIR.parents[1]
BEIJING = timezone(timedelta(hours=8))
MESSAGE_TABLE = re.compile(r"Msg_[0-9a-f]{32}")


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding="utf-8")


def conversation_tables(pairs):
    usernames = set()
    tables = set()
    issues = []
    for path, conn in pairs:
        try:
            tables.update(
                name for (name,) in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'Msg_*'"
                )
                if MESSAGE_TABLE.fullmatch(name)
            )
            usernames.update(
                name for (name,) in conn.execute("SELECT DISTINCT user_name FROM Name2Id")
                if isinstance(name, str) and name
            )
        except Exception:
            issues.append({"shard": Path(path).name, "reason": "会话索引读取失败"})

    resolved = {}
    for username in sorted(usernames):
        table = "Msg_" + hashlib.md5(username.encode("utf-8")).hexdigest()
        if table in tables:
            resolved[table] = username
    return resolved, sorted(tables - resolved.keys()), issues


def export_window(reader, pairs, output, start, end, own_id):
    conversations, unmapped, issues = conversation_tables(pairs)
    paths = [Path(path).name for path, _ in pairs]
    connections = [conn for _, conn in pairs]
    exports = []
    for table, talker in conversations.items():
        report = []
        try:
            result = reader(
                connections,
                talker,
                limit=0,
                own_wxid=own_id,
                shard_names=paths,
                shard_report=report,
                from_time=int(start.timestamp()),
                to_time=int(end.timestamp()),
            )
        except Exception:
            issues.append({"talker": talker, "reason": "消息读取失败"})
            continue
        issues.extend(
            {"talker": talker, "shard": shard["name"], "reason": shard["reason"]}
            for shard in report if shard["reason"]
        )
        if "error" in result:
            issues.append({"talker": talker, "reason": "消息读取失败"})
            continue
        messages = result["messages"]
        if not messages:
            continue
        filename = f"{table}.json"
        write_json(output / filename, messages)
        exports.append({
            "talker": talker,
            "is_group": talker.endswith("@chatroom"),
            "file": filename,
            "messages": len(messages),
        })
    return exports, unmapped, issues


def main():
    parser = argparse.ArgumentParser(description="导出已初始化的微信 4.x 本地消息")
    parser.add_argument("--days", type=int, default=14, help="从运行时刻往前计算的天数")
    args = parser.parse_args()
    if args.days < 1:
        parser.error("--days 必须大于零")

    sys.path.insert(0, str(TOOL_DIR / "node_modules" / "weflow-cli" / "scripts"))
    from _utils import decrypt_lock, get_db_config, load_config
    from nt_decrypt import cleanup_tmpdirs, connect_message_shards_detailed, get_messages

    config = load_config() or {}
    if not config.get("ntDbPath"):
        raise SystemExit("当前 Windows 用户没有配置好的 WeFlow 微信 4.x 消息库。")

    end = datetime.now(BEIJING).replace(microsecond=0)
    start = end - timedelta(days=args.days)
    stamp = end.strftime("%Y%m%d-%H%M%S")
    output = PROJECT_DIR / "微信聊天记录" / f"手动采集-近{args.days}天-{stamp}"
    output.mkdir(parents=True, exist_ok=False)
    os.environ["WEFLOW_CACHE_ENABLED"] = "0"
    os.environ["WEFLOW_RO_CACHE"] = "off"

    pairs = []
    try:
        db = get_db_config(config)
        passphrase = decrypt_lock(config.get("favPassphrase") or config.get("decryptKey") or "")
        pairs, failed_shards = connect_message_shards_detailed(
            db["nt_db"], db["nt_key"], db["nt_salt"], passphrase
        )
        exports, unmapped, issues = export_window(
            get_messages, pairs, output, start, end, config.get("wxid")
        )
    finally:
        for _, conn in pairs:
            conn.close()
        cleanup_tmpdirs()

    complete = bool(pairs) and not (failed_shards or unmapped or issues)
    manifest = {
        "from": start.isoformat(),
        "to": end.isoformat(),
        "complete": complete,
        "shards_read": len(pairs),
        "failed_shards": failed_shards,
        "unmapped_message_tables": unmapped,
        "read_issues": issues,
        "conversations": exports,
        "message_count": sum(entry["messages"] for entry in exports),
    }
    write_json(output / "manifest.json", manifest)
    print(f"输出目录：{output}")
    print(f"已导出 {len(exports)} 个会话，{manifest['message_count']} 条消息。")
    if not complete:
        print("存在未确认的读取范围，详情见 manifest.json。", file=sys.stderr)
    return 0 if complete else 1


if __name__ == "__main__":
    raise SystemExit(main())
