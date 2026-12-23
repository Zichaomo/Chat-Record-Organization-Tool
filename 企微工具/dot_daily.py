"""Build a local Dot handoff from the WeComArchive 0.0.18 SQLite archive."""

import argparse
import json
import os
import sqlite3
import tempfile
from datetime import date, datetime, time, timedelta, timezone
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DATABASE = ROOT / "企微工具/wecom-archive/0.0.18/serverData/archive.db"
HANDOFF = ROOT / ".local/wecom-dot"
CHINA = timezone(timedelta(hours=8))


def parse_timestamp(value):
    timestamp = datetime.fromisoformat(value)
    if timestamp.tzinfo is None:
        raise ValueError("归档时间缺少时区")
    return timestamp.astimezone(CHINA)


def read_archive(database, day, scope):
    start = datetime.combine(day, time.min, CHINA)
    end = start + timedelta(days=1)
    with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
        db.execute("PRAGMA query_only = ON")
        db.execute("BEGIN")
        latest = db.execute(
            "SELECT max(collected_at) FROM collection_batches WHERE status = 'completed'"
        ).fetchone()[0]
        if not scope:
            return latest, []
        selected = {}
        for label in scope:
            matches = db.execute(
                "SELECT conversation_id FROM conversations WHERE display_name = ?", (label,)
            ).fetchall()
            if len(matches) != 1:
                raise ValueError("指定会话不存在或存在同名会话，请核对配置")
            selected[matches[0][0]] = label
        placeholders = ",".join("?" for _ in selected)
        rows = db.execute(
            f"""SELECT m.stable_message_id, m.conversation_id, p.display_name,
                       m.sent_at, m.direction, m.message_type, m.body_text
                FROM messages m LEFT JOIN participants p ON p.participant_id = m.sender_id
                WHERE m.conversation_id IN ({placeholders})
                  AND m.sent_at >= ? AND m.sent_at < ?
                  AND m.lifecycle = 'active'
                  AND m.message_type IN ('text', 'file', 'image', 'link', 'audio')
                ORDER BY m.sent_at, m.stable_message_id""",
            (*selected, start.astimezone(timezone.utc).isoformat(),
             end.astimezone(timezone.utc).isoformat()),
        )
        messages = [
            dict(id=identifier, conversation=selected[conversation], sender=sender,
                 time=parse_timestamp(sent_at).isoformat(), direction=direction,
                 type=kind, text=body if kind == "text" else None)
            for identifier, conversation, sender, sent_at, direction, kind, body in rows
        ]
        return latest, messages


def write_atomic(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=path.parent, delete=False
    ) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(report, stream, ensure_ascii=False, indent=2)
            stream.write("\n")
            stream.close()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--date", type=date.fromisoformat)
    parser.add_argument("--database", type=Path, default=DATABASE)
    parser.add_argument("--config", type=Path, default=HANDOFF / "scope.json")
    parser.add_argument("--output-dir", type=Path, default=HANDOFF / "daily")
    args = parser.parse_args()
    now = datetime.now(CHINA)
    day = args.date or now.date()
    config = json.loads(args.config.read_text(encoding="utf-8-sig")) if args.config.exists() else {}
    scope = config.get("conversations", [])
    if not isinstance(scope, list) or any(not isinstance(s, str) or not s.strip() for s in scope):
        parser.error("conversations 应为会话名称列表")
    latest, messages = read_archive(args.database.resolve(), day, list(dict.fromkeys(scope)))
    collected = parse_timestamp(latest) if latest else None
    status = "scope_unconfigured" if not scope else (
        "archive_stale" if collected is None or collected.date() < day
        or (day == now.date() and now - collected > timedelta(hours=2)) else "ready"
    )
    report = dict(date=day.isoformat(), timezone="Asia/Shanghai",
                  generated_at=now.isoformat(), status=status,
                  last_successful_collection=collected.isoformat() if collected else None,
                  configured_conversations=len(set(scope)), self_name=config.get("self_name"),
                  message_count=len(messages), messages=messages)
    write_atomic(args.output_dir / f"{day.isoformat()}.json", report)
    print(json.dumps({key: report[key] for key in
                      ("date", "status", "message_count", "last_successful_collection")}))


if __name__ == "__main__":
    main()
