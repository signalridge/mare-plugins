#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-usage-stats-e2e.XXXXXX")"
tmp_root="$(cd -- "$tmp_root" && pwd -P)"
trap 'if [[ ${STATS_KEEP:-0} != 1 ]]; then rm -rf "$tmp_root"; fi' EXIT
mkdir -p "$tmp_root/package/plugins" "$tmp_root/home/config" "$tmp_root/A" "$tmp_root/B"
cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/usage-stats" "$tmp_root/package/plugins/"
git -C "$tmp_root/package" init -q -b main
git -C "$tmp_root/package" add -A
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture
# two projects: each directory is its own git root
git -C "$tmp_root/A" init -q -b main
git -C "$tmp_root/B" init -q -b main

export MARE_HOME="$tmp_root/home"
# faux/echo is priced explicitly; faux/echo2 has no price (its cost is unknown)
cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup {
  model = "faux/echo",
  models = { ["faux/echo"] = { cost = { input = 3, output = 15 } } },
}
mare.plugins.add { { "test/usage-stats", url = "file://$tmp_root/package" } }
LUA
"$mare_bin" -C "$tmp_root/A" plugin sync </dev/null

python3 "$repo_root/tests/usage-stats-rpc.py" "$mare_bin" "$tmp_root"
printf 'mare-plugins: usage-stats cross-session totals, fork dedupe, side/sub-agent usage, days, cost, and damaged lines passed\n'
