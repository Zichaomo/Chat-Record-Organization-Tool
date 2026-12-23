"""Incremental, local-only collection for the configured personal WeChat account."""

import argparse
import hashlib
import json
import msvcrt
import os
import re
import sys
import tempfile
import time
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path


TOOL = Path(__file__).resolve().parent
PROJECT = TOOL.parents[1]
OUTPUT = PROJECT / ".local" / "dot-wechat"
SCHEMA = "dot-wechat-all/v1"
RETENTION = 14 * 86400
OVERLAP = 30 * 60
CHAT_TABLE = re.compile(r"Msg_[0-9a-f]{32}")
SYSTEM_TALKERS = frozenset({
    "brandsessionholder", "filehelper", "floatbottle", "fmessage", "medianote",
    "newsapp", "notification_messages", "qqmail", "tmessage", "weixin",
})


class CollectionError(Exception):
    pass


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def atomic_json(path, data):
    fd, temporary = tempfile.mkstemp(prefix=f"{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(data, output, ensure_ascii=False, separators=(",", ":"))
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat()


def parse_time(value):
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        raise ValueError("Missing time zone")
    return int(parsed.timestamp())


def table_name(talker):
    return "Msg_" + hashlib.md5(talker.encode("utf-8")).hexdigest()


def scope(talker):
    if talker.endswith("@chatroom"):
        return "group"
    if talker.lower() not in SYSTEM_TALKERS and not talker.startswith("gh_"):
        return "private"
    return None


def empty_conversation(kind):
    return {"type": kind, "covered_from": None, "checked_through": None, "messages": []}


def message_id(row):
    server = str(row.get("serverId") or "").strip()
    if server and server != "0":
        return "s:" + server
    identity = [row.get(key) for key in (
        "localId", "createTime", "localType", "senderUsername", "rawContent", "parsedContent",
    )]
    return "l:" + hashlib.sha256(json.dumps(identity, ensure_ascii=False).encode("utf-8")).hexdigest()


def merge_rows(prior, incoming, cutoff, through, replace_existing=True):
    prior_rows = {row["id"]: row for row in prior if cutoff <= row["createTime"] <= through}
    scanned = {}
    for row in incoming:
        timestamp = row["createTime"]
        if type(timestamp) is not int or not cutoff <= timestamp <= through:
            raise ValueError("Unexpected message time")
        key = message_id(row)
        scanned[key] = {**row, "id": key}
    added = len(scanned.keys() - prior_rows.keys())
    if replace_existing:
        prior_rows.update(scanned)
    else:
        for key, row in scanned.items():
            prior_rows.setdefault(key, row)
    return sorted(prior_rows.values(), key=lambda row: (row["createTime"], row["id"])), added


def bootstrap_manifest():
    preferred = OUTPUT / "bootstrap-14d"
    candidates = sorted(preferred.glob("*/manifest.json"), reverse=True)
    if (preferred / "manifest.json").is_file():
        return preferred / "manifest.json"
    if candidates:
        return candidates[0]
    candidates = sorted((PROJECT / "微信聊天记录").glob("手动采集-近14天-*/manifest.json"), reverse=True)
    return candidates[0] if candidates else None


def bootstrap(manifest, cutoff, through):
    conversations = {}
    details = {"used": False, "imported_conversations": 0, "imported_messages": 0, "unverified_files": 0}
    if manifest is None:
        return conversations, details
    try:
        contents = read_json(manifest)
        start, end = parse_time(contents["from"]), parse_time(contents["to"])
        if not start <= end <= through:
            raise ValueError("Invalid export window")
        entries = contents["conversations"]
        verified = (
            contents.get("complete") is True and contents.get("shards_read", 0) > 0
            and not any(contents.get(key) for key in ("failed_shards", "unmapped_message_tables", "read_issues"))
            and sum(row["messages"] for row in entries) == contents.get("message_count")
        )
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        details["unverified_files"] = 1
        return conversations, details
    details["used"] = True
    details["folder"] = manifest.parent.name
    details["export_end"] = iso(end)
    affected = Counter(row.get("talker") for row in entries)
    for entry in entries:
        talker = entry.get("talker")
        if not isinstance(talker, str) or not talker or not scope(talker):
            continue
        try:
            filename = table_name(talker) + ".json"
            source = manifest.parent / filename
            if filename != entry["file"] or source.resolve().parent != manifest.parent.resolve():
                raise ValueError("Unexpected export path")
            rows = read_json(source)
            if not isinstance(rows, list) or len(rows) != entry["messages"]:
                raise ValueError("Unexpected message count")
            retained, _ = merge_rows([], [row for row in rows if cutoff <= row["createTime"]], cutoff, end)
            if any(type(row["createTime"]) is not int or not start <= row["createTime"] <= end for row in rows):
                raise ValueError("Message outside export window")
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            details["unverified_files"] += 1
            continue
        state = empty_conversation(scope(talker))
        if verified and affected[talker] == 1:
            state.update(covered_from=start, checked_through=end)
        state["messages"] = retained
        conversations[talker] = state
        details["imported_messages"] += len(retained)
    details["imported_conversations"] = len(conversations)
    return conversations, details


def discover(pairs):
    users = set()
    tables = defaultdict(list)
    issues = Counter()
    for path, conn in pairs:
        try:
            for (name,) in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'Msg_*'"
            ):
                if CHAT_TABLE.fullmatch(name):
                    tables[name].append((path, conn))
            users.update(
                name for (name,) in conn.execute("SELECT DISTINCT user_name FROM Name2Id")
                if isinstance(name, str) and name
            )
        except Exception:
            issues["INDEX_READ_FAILED"] += 1

    by_table = {table_name(user): user for user in users}
    resolved = {}
    for table, locations in tables.items():
        user = by_table.get(table)
        if user is None:
            issues["UNMAPPED_MESSAGE_TABLE"] += 1
        elif scope(user):
            resolved[user] = locations
    return resolved, issues


def scan(reader, pairs, failed_shards, conversations, own_id, cutoff, through):
    targets, issues = discover(pairs)
    # An unreadable shard can hold messages for any talker. Reserve per-chat
    # advancement for ranges backed by every relevant readable shard.
    uncertain_shards = bool(failed_shards) or not pairs or bool(issues["INDEX_READ_FAILED"])
    issues["SHARD_OPEN_FAILED"] += len(failed_shards)
    if not pairs:
        issues["NO_READABLE_SHARDS"] += 1
    counters = Counter({
        "private_discovered": 0, "group_discovered": 0,
        "private_covered": 0, "group_covered": 0, "new_messages": 0, "retained_messages": 0,
    })
    result = {}
    for talker in sorted(targets.keys() | conversations.keys()):
        kind = scope(talker)
        if not kind:
            continue
        state = {**conversations.get(talker, empty_conversation(kind))}
        state["messages"], _ = merge_rows(state["messages"], [], cutoff, through)
        locations = targets.get(talker)
        if locations is None:
            if state["messages"]:
                state["status"] = "CONVERSATION_UNAVAILABLE"
                issues["CONVERSATION_UNAVAILABLE"] += 1
                result[talker] = state
            continue

        counters[kind + "_discovered"] += 1
        cursor, covered_from = state["checked_through"], state["covered_from"]
        start = cutoff
        if type(cursor) is int and type(covered_from) is int and covered_from <= cutoff:
            start = max(cutoff, cursor - OVERLAP)
        report = []
        errors = set()
        try:
            reply = reader(
                [conn for _, conn in locations], talker, limit=0, own_wxid=own_id,
                shard_names=[Path(path).name for path, _ in locations], shard_report=report,
                from_time=start, to_time=through,
            )
            if "error" in reply:
                errors.add("MESSAGE_READ_FAILED")
            for row in report:
                reason = row.get("reason")
                if reason:
                    errors.add(reason if re.fullmatch(r"[A-Z_]+", reason) else "MESSAGE_READ_FAILED")
                if {"message_content", "real_sender_id"} & set(row.get("missingColumns", ())):
                    errors.add("REQUIRED_MESSAGE_FIELDS_MISSING")
            if len(report) != len(locations):
                errors.add("SHARD_REPORT_INCOMPLETE")
            if "messages" in reply:
                state["messages"], added = merge_rows(
                    state["messages"], reply["messages"], cutoff, through,
                    replace_existing=not errors,
                )
                counters["new_messages"] += added
        except Exception:
            errors.add("MESSAGE_READ_FAILED")
        if errors or uncertain_shards:
            state["status"] = "PARTIAL"
            state["errors"] = sorted(errors | ({"SHARD_COVERAGE_UNKNOWN"} if uncertain_shards else set()))
            issues.update(errors)
        else:
            state.update(covered_from=cutoff, checked_through=through, status="COVERED")
            state.pop("errors", None)
            counters[kind + "_covered"] += 1
        result[talker] = state

    counters["retained_messages"] = sum(len(state["messages"]) for state in result.values())
    return result, dict(counters), {name: count for name, count in sorted(issues.items()) if count}


def run(args):
    sys.path.insert(0, str(TOOL / "node_modules" / "weflow-cli" / "scripts"))
    from _utils import decrypt_lock, get_db_config, load_config
    from nt_decrypt import cleanup_tmpdirs, connect_message_shards_detailed, get_messages

    config = load_config() or {}
    own_id = config.get("wxid")
    if not config.get("ntDbPath") or not isinstance(own_id, str) or not own_id:
        raise CollectionError("PERSONAL_ACCOUNT_NOT_CONFIGURED")
    account = hashlib.sha256(own_id.encode("utf-8")).hexdigest()
    cutoff = args.through - RETENTION
    path = args.output_dir / "all-inbox.json"
    if path.exists():
        try:
            prior = read_json(path)
            if prior.get("schema") != SCHEMA or not isinstance(prior["conversations"], dict):
                raise ValueError("Invalid schema")
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            raise CollectionError("INVALID_ALL_INBOX") from None
        if prior.get("account_fingerprint") != account:
            raise CollectionError("ACCOUNT_CHANGED")
        if prior["run"]["through"] > args.through:
            raise CollectionError("SYSTEM_CLOCK_MOVED_BACK")
        conversations, source = prior["conversations"], prior["bootstrap"]
    else:
        prior = {}
        conversations, source = bootstrap(bootstrap_manifest(), cutoff, args.through)

    os.environ["WEFLOW_CACHE_ENABLED"] = "0"
    os.environ["WEFLOW_RO_CACHE"] = "off"
    db = get_db_config(config)
    passphrase = decrypt_lock(config.get("favPassphrase") or config.get("decryptKey") or "")
    pairs = []
    started = time.monotonic()
    try:
        pairs, failed = connect_message_shards_detailed(db["nt_db"], db["nt_key"], db["nt_salt"], passphrase)
        conversations, counts, issues = scan(
            get_messages, pairs, failed, conversations, own_id, cutoff, args.through
        )
    finally:
        for _, conn in pairs:
            conn.close()
        cleanup_tmpdirs()

    complete = bool(pairs) and not issues
    stamp = iso(int(time.time()))
    summary = {
        "ok": complete, "through": args.through, "finished_at": stamp,
        "seconds": round(time.monotonic() - started, 3), **counts,
        "shards_read": len(pairs), "shards_failed": len(failed),
        "shard_failures": failed, "issues": issues,
    }
    atomic_json(path, {
        "schema": SCHEMA, "account_fingerprint": account, "retention_days": 14,
        "last_success_at": stamp if complete else prior.get("last_success_at"),
        "run": summary, "bootstrap": source, "conversations": conversations,
    })
    print(json.dumps(summary, ensure_ascii=True))
    return 0 if complete else 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output-dir", type=Path, default=OUTPUT)
    parser.add_argument("--through", type=int, default=int(time.time()))
    args = parser.parse_args()
    args.output_dir = args.output_dir.resolve()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    with (args.output_dir / ".all-collector.lock").open("a+b") as lock:
        lock.seek(0)
        try:
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            raise CollectionError("COLLECTOR_ALREADY_RUNNING") from None
        try:
            return run(args)
        finally:
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except CollectionError as error:
        print(json.dumps({"ok": False, "reason": str(error)}))
        raise SystemExit(1) from None
    except Exception:
        print(json.dumps({"ok": False, "reason": "ALL_COLLECTION_FAILED"}))
        raise SystemExit(1) from None
