import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path


def report(ok, count=0, reason=None, exit_code=None, operation=None):
    output = {
        "ok": ok,
        "message_count": count,
        "checked_at": datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds"),
    }
    if reason:
        output.update(
            reason=reason,
            exit_code=exit_code,
            config_present=(Path.home() / ".weflow-cli" / "config.json").is_file(),
        )
        if operation:
            output["blocked_operation"] = operation
    serialized = json.dumps(output)
    if sys.argv[1:] == ["--receipt"]:
        receipt = Path(__file__).with_name("dot-eperm-receipt.json")
        receipt.write_text(serialized + "\n", encoding="utf-8")
    print(serialized)
    return 0 if ok else 1


def main():
    root = Path(__file__).resolve().parent
    node = shutil.which("node")
    if not node:
        return report(False, reason="node_unavailable")

    env = os.environ.copy()
    env["PATH"] = str(root / ".weflow-cli" / "venv" / "Scripts") + os.pathsep + env.get("PATH", "")
    try:
        result = subprocess.run(
            [node, str(root / "node_modules" / "weflow-cli" / "cli.cjs"),
             "messages", "示例会话甲", "-n", "5", "--json", "--non-interactive"],
            capture_output=True, encoding="utf-8", errors="replace", timeout=60,
            env=env,
        )
    except subprocess.TimeoutExpired:
        return report(False, reason="query_timeout")
    except OSError:
        return report(False, reason="launch_failed")

    try:
        response = json.loads(result.stdout)
        messages = response.get("messages")
        count = len(messages) if isinstance(messages, list) else 0
    except (ValueError, AttributeError):
        error = result.stderr.lower()
        reason = "access_denied" if "access is denied" in error or "eacces" in error or "eperm" in error else "invalid_cli_output"
        operation = next((label for marker, label in (
            ("uv_os_get_passwd", "windows_user_identity_lookup"),
            ("spawn", "child_process_launch"),
            ("open ", "file_open"),
            ("mkdir", "directory_creation"),
        ) if marker in error), None)
        return report(False, reason=reason, exit_code=result.returncode, operation=operation)

    if result.returncode == 0 and response.get("success") is True:
        return report(count == 5, count, "unexpected_message_count" if count != 5 else None, result.returncode)
    if response.get("error") == "未完成初始化":
        reason = "cli_not_initialized_for_runtime"
    elif response.get("code") == "READ_FAILED":
        reason = "database_read_failed"
    else:
        reason = "cli_query_failed"
    return report(False, count, reason, result.returncode)


if __name__ == "__main__":
    raise SystemExit(main())
