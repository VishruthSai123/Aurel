"""Run both AUREL LiveKit workers in one agent container.

LiveKit Cloud's current plan permits one deployed agent image, so the image
supervises both worker processes and keeps them alive together. Each worker
registers under its own agent name (aurel / aurel-translate), which is what the
API dispatches to.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import time

WORKERS = (
    ("agent.py", "aurel", "8081"),
    ("translation_agent.py", "aurel-translate", "8082"),
)

_processes: list[subprocess.Popen[bytes]] = []
_stopping = False


def _stop(*_: object) -> None:
    global _stopping
    _stopping = True
    for process in _processes:
        if process.poll() is None:
            process.terminate()


def main() -> int:
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    for script, name, port in WORKERS:
        print(f"[supervisor] starting {name} ({script}) on :{port}", flush=True)
        _processes.append(
            subprocess.Popen(
                [sys.executable, script, "start"],
                env={**os.environ, "AUREL_AGENT_PORT": port},
            )
        )

    while not _stopping:
        for process, (_, name, _) in zip(_processes, WORKERS):
            code = process.poll()
            if code is not None:
                print(f"[supervisor] {name} exited with {code}", flush=True)
                _stop()
                return code if code else 1
        time.sleep(1.0)

    for process in _processes:
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            process.kill()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
