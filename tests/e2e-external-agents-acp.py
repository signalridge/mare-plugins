#!/usr/bin/env python3
"""E2E test for external-agents ACP driver against a real `mare acp` child with a faux script."""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MARE = os.environ.get("MARE_BIN", str(ROOT.parent / "mare/target/debug/mare"))


def main() -> int:
    if not Path(MARE).is_file() or not os.access(MARE, os.X_OK):
        print(f"SKIP: mare binary not found: {MARE}", file=sys.stderr)
        return 0
    with tempfile.TemporaryDirectory(prefix="mare-ext-acp-e2e-") as tmp:
        env = dict(os.environ, MARE_HOME=tmp, MARE_E2E_BIN=MARE)
        proc = subprocess.run(
            [MARE, "test", str(ROOT / "tests/fixtures/external-agents/e2e_acp.lua")],
            cwd=str(ROOT),
            env=env,
            stdin=subprocess.DEVNULL,
            check=False,
        )
        return proc.returncode


if __name__ == "__main__":
    sys.exit(main())
