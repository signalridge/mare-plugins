#!/usr/bin/env bash
# budget: run and session caps over the faux provider (no network). The faux usage is the request's
# token count (~5k tokens for the system prompt and tools), so a cap of 1 token stops a run after its
# first step and a 20000-token cap separates the parent's own spend from a child's large prompt.
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-budget-e2e.XXXXXX")"
trap 'rm -rf "$tmp_root"' EXIT
mkdir -p "$tmp_root/package/plugins" "$tmp_root/home/config" "$tmp_root/work"
cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/budget" "$tmp_root/package/plugins/"
# A development core reports the version of the last release, below the package's `requires`; let
# the fixture accept the binary under test (a no-op on a released core).
mare_version="$("$mare_bin" --version | awk 'NR == 1 { print $2 }')"
sed -i.bak "s/^requires = .*/requires = \">=$mare_version\"/" "$tmp_root/package/plugins/budget/mare-plugin.toml"
rm -f "$tmp_root/package/plugins/budget/mare-plugin.toml.bak"
git -C "$tmp_root/package" init -q -b main
git -C "$tmp_root/package" add -A
git -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture
export MARE_HOME="$tmp_root/home" MARE_FAUX_SCRIPT="$tmp_root/script.json"
cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup { model = "faux/echo" }
mare.plugins.add { { "test/budget", url = "file://$tmp_root/package" } }
LUA
printf 'budget fixture\n' >"$tmp_root/work/a.txt"
"$mare_bin" -C "$tmp_root/work" plugin sync >/dev/null

# run <name> <mare args...>: the JSON stream in $tmp_root/<name>.jsonl, the exit code in $rc
run() {
	local name="$1"
	shift
	rc=0
	"$mare_bin" -C "$tmp_root/work" --json -p --yolo "$@" </dev/null >"$tmp_root/$name.jsonl" 2>"$tmp_root/$name.err" || rc=$?
}
settled() { jq -c 'select(.type == "settled") | .data' "$tmp_root/$1.jsonl"; }
# stopped <name>: the run ended on the budget deny, which exits 4 with reason "limit" like
# --max-turns (core: headless_step_deny_with_kind_limit_exits_like_the_turn_limit).
stopped() {
	settled "$1" | jq -e --argjson rc "$rc" '$rc == 4 and .reason == "limit"' >/dev/null
}
session_file() { jq -r 'select(.type == "session") | .data.path' "$tmp_root/$1.jsonl"; }
assistant_messages() { jq -s '[.[] | select(.type == "message" and .message.role == "assistant")] | length' "$1"; }
fail() {
	printf 'budget e2e: %s\n' "$1" >&2
	for f in "$tmp_root"/*.err; do
		tail -n 5 "$f" >&2
	done
	exit 1
}

# 1. The run cap stops the run after the step that reached it: no further request, the run stops
# with the cap as the error. Ported from oh-my-pi
# packages/coding-agent/test/cost-gate.test.ts:361 and
# test/modes/print-mode-output-schema.test.ts:295-302 (a capped print run exits with its own code).
cat >"$MARE_FAUX_SCRIPT" <<'JSON'
[{"tool_calls":[{"name":"read","arguments":{"path":"a.txt"}}]},
 {"tool_calls":[{"name":"read","arguments":{"path":"a.txt"}}]},
 {"text":"not reached"}]
JSON
run runcap --session-id budget-e2e-runcap --set plugins.budget.max_run_tokens=1 'read the fixture'
stopped runcap || fail "run cap: exit $rc, $(settled runcap)"
settled runcap | jq -e '(.error.message | test("^budget cap reached: run tokens [0-9]+ of 1 \\(plugins.budget.max_run_tokens\\)$"))' >/dev/null ||
	fail "run cap: $(settled runcap)"
[[ "$(assistant_messages "$(session_file runcap)")" -eq 1 ]] || fail "run cap: more than one request was sent"

# 2. Past the cap a spawn is refused (Claude Code CHANGELOG.md:9021 behaviour): the subagent call
# made in the step that reached the cap is denied and no child starts.
cat >"$MARE_FAUX_SCRIPT" <<'JSON'
[{"tool_calls":[{"name":"subagent","arguments":{"prompt":"read a.txt","wait":true}}]},
 {"text":"not reached"}]
JSON
run spawn --session-id budget-e2e-spawn --set plugins.budget.max_run_tokens=1 'delegate'
stopped spawn || fail "spawn: exit $rc, $(settled spawn)"
jq -s -e '([.[] | select(.type == "subagent/started")] | length) == 0 and
  ([.[] | select(.type == "item/completed") | .data.item | select(.type == "tool_call" and .name == "subagent" and .status == "denied")] | length) == 1' \
	"$tmp_root/spawn.jsonl" >/dev/null || fail "spawn: the subagent call was not refused"

# 3. The child VM runs the package with the inherited caps and stops its own run (ported from
# oh-my-pi test/task/subagent-cost-cap.test.ts:60-116: the child's own request is refused); the
# child's spend then counts in the parent's run (cost-gate.test.ts:386, Codex
# core/tests/suite/scenarios.rs:937), which stops although the parent itself spent less than the cap.
prompt="$(printf 'read a.txt %.0s' $(seq 1 8000))"
jq -n --arg p "$prompt" '[
  {"tool_calls":[{"name":"subagent","arguments":{"prompt":$p,"wait":true}}]},
  {"tool_calls":[{"name":"read","arguments":{"path":"a.txt"}}]},
  {"tool_calls":[{"name":"read","arguments":{"path":"a.txt"}}]},
  {"text":"child not reached"},
  {"text":"parent not reached"}]' >"$MARE_FAUX_SCRIPT"
run child --session-id budget-e2e-child --set plugins.budget.max_run_tokens=20000 'delegate a big task'
stopped child || fail "child: exit $rc, $(settled child)"
completed="$(jq -c 'select(.type == "subagent/completed") | .data' "$tmp_root/child.jsonl")"
jq -e '.status == "failed" and (.error.message | startswith("budget cap reached: run tokens")) and .usage.input >= 20000' \
	<<<"$completed" >/dev/null || fail "child: $completed"
child_file="$(dirname "$(session_file child)")/agents/$(jq -r '.subagent_id' <<<"$completed")"
[[ "$(assistant_messages "$(find "$child_file" -name '*.jsonl' | head -n 1)")" -eq 1 ]] ||
	fail "child: the child sent more than one request"
settled child | jq -e '.usage.input < 20000 and (.error.message | startswith("budget cap reached: run tokens"))' >/dev/null ||
	fail "child: parent $(settled child)"

# 4. The child's spend is saved in the parent session, so resuming it past the session cap is refused
# before any request (oh-my-pi cost-gate.test.ts:398 and :489); the parent's own spend is under it.
parent_file="$(session_file child)"
before="$(assistant_messages "$parent_file")"
run resume --resume budget-e2e-child --set plugins.budget.max_session_tokens=20000 'continue'
stopped resume || fail "resume: exit $rc, $(settled resume)"
settled resume | jq -e '.error.message | startswith("budget cap reached: session tokens")' >/dev/null ||
	fail "resume: $(settled resume)"
[[ "$(assistant_messages "$parent_file")" -eq "$before" ]] || fail "resume: a request was sent past the session cap"

printf 'budget: run cap, spawn refusal, child VM cap, child spend in the parent run and across resume passed\n'
