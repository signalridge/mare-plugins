#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
export MARE_BIN="$mare_bin"
python3 "$repo_root/tests/mermaid-workflow.py"
python3 "$repo_root/tests/mermaid-pty.py"
