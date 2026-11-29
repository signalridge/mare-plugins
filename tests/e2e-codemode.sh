#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
export MARE_BIN="$mare_bin"

python3 "$repo_root/tests/codemode/e2e.py"
python3 "$repo_root/tests/codemode/rpc_e2e.py"
python3 "$repo_root/tests/codemode/catalog_e2e.py"
python3 "$repo_root/tests/codemode/resources_e2e.py"
python3 "$repo_root/tests/codemode/retained_e2e.py"
python3 "$repo_root/tests/codemode/matrix_e2e.py"
