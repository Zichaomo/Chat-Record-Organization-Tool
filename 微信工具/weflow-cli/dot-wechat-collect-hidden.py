import subprocess
from pathlib import Path


def main() -> int:
    collector = Path(__file__).resolve().with_name("dot-wechat-collect.cjs")
    try:
        completed = subprocess.run(
            [r"C:\Program Files\nodejs\node.exe", str(collector)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=subprocess.CREATE_NO_WINDOW,
            check=False,
        )
    except OSError:
        return 1
    return completed.returncode


if __name__ == "__main__":
    raise SystemExit(main())
