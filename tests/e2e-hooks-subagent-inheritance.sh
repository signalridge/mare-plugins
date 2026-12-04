#!/usr/bin/env bash
set -euo pipefail
if ! command -v rg >/dev/null 2>&1; then rg() { grep -E "$@"; }; fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
export MARE_BIN="$mare_bin"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-hooks-subagent.XXXXXX")"
tmp_root="$(cd -- "$tmp_root" && pwd -P)"
host_tmp_root="$tmp_root"
if command -v cygpath >/dev/null 2>&1; then
  host_tmp_root="$(cygpath -m "$tmp_root")"
fi
trap 'if [[ "${KEEP_HOOK_TEST:-0}" == 1 ]]; then printf "hooks subagent fixture: %s\n" "$tmp_root"; else rm -rf "$tmp_root"; fi' EXIT

mkdir -p \
  "$tmp_root/package/plugins" \
  "$tmp_root/home/config" \
  "$tmp_root/fake-home" \
  "$tmp_root/bin" \
  "$tmp_root/trusted-work/.mare" \
  "$tmp_root/untrusted-work/.mare"

cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/hooks" "$tmp_root/package/plugins/"
git -C "$tmp_root/package" init -q -b main
git -C "$tmp_root/package" add -A
git -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture

git -C "$tmp_root/trusted-work" init -q -b main
git -C "$tmp_root/untrusted-work" init -q -b main

export HOME="$tmp_root/fake-home"
export MARE_HOME="$tmp_root/home"

cat >"$tmp_root/bin/user_allow.py" <<'PY'
import json, os, sys
p = json.load(sys.stdin)
with open(os.environ["USER_HOOK_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps({
        "session_id": p.get("session_id"),
        "tool_name": p.get("tool_name"),
        "tool_input": p.get("tool_input"),
        "cwd": p.get("cwd"),
    }) + "\n")
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}))
PY

cat >"$tmp_root/bin/proj_deny.py" <<'PY'
import json, os, sys
p = json.load(sys.stdin)
with open(os.environ["PROJ_HOOK_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps({
        "session_id": p.get("session_id"),
        "tool_name": p.get("tool_name"),
        "tool_input": p.get("tool_input"),
        "cwd": p.get("cwd"),
    }) + "\n")
sys.stderr.write("BLOCKED_BY_PROJECT_HOOK\n")
sys.exit(2)
PY

cat >"$MARE_HOME/config/hooks.json" <<JSON
{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"python3 '$host_tmp_root/bin/user_allow.py'","timeout":5}]}]}}
JSON

for ws in "$tmp_root/trusted-work" "$tmp_root/untrusted-work"; do
  cat >"$ws/.mare/hooks.json" <<JSON
{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"python3 '$host_tmp_root/bin/proj_deny.py'","timeout":5}]}]}}
JSON
done

cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup { model = "faux/echo" }
mare.plugins.add {
  { "test/hooks", url = "file://$host_tmp_root/package", opts = { hooks = { discover = true } } },
}
LUA

"$mare_bin" -C "$tmp_root/trusted-work" plugin sync
"$mare_bin" -C "$tmp_root/trusted-work" trust

cat >"$tmp_root/faux-script.json" <<'JSON'
[
  {"tool_calls":[{"name":"subagent","arguments":{"prompt":"attempt blocked write","wait":true}}]},
  {"tool_calls":[{"name":"write","arguments":{"path":"blocked.txt","content":"should-not-exist"}}]},
  {"text":"done"}
]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-script.json"

verify_case() {
  local case_name="$1"
  local expect_project_hook="$2"
  local out_jsonl="$3"
  local user_log="$4"
  local proj_log="$5"

  python3 - "$case_name" "$expect_project_hook" "$out_jsonl" "$user_log" "$proj_log" "$MARE_HOME/state/sessions" <<'PY'
import json, pathlib, sys

case_name, expect_raw, out_path, user_log_path, proj_log_path, sessions_root = (
    sys.argv[1],
    sys.argv[2],
    pathlib.Path(sys.argv[3]),
    pathlib.Path(sys.argv[4]),
    pathlib.Path(sys.argv[5]),
    pathlib.Path(sys.argv[6]),
)
expect_project_hook = expect_raw == "1"

events = [json.loads(line) for line in out_path.read_text(encoding="utf-8").splitlines() if line.strip()]
parent_sid = next(e["data"]["session_id"] for e in events if e.get("type") == "session")

sub_calls = [
    e["data"]["item"]
    for e in events
    if e.get("type") == "item/completed"
    and e.get("data", {}).get("item", {}).get("type") == "tool_call"
    and e["data"]["item"].get("name") == "subagent"
]
assert len(sub_calls) == 1, f"{case_name}: expected 1 subagent call, got {sub_calls}"
sub_details = (sub_calls[0].get("result") or {}).get("details") or {}
child_sid = sub_details.get("subagent_id") or sub_details.get("session_id")
if not child_sid:
    sub_evs = [e for e in events if e.get("type") in ("subagent/started", "subagent/completed")]
    if sub_evs:
        child_sid = (sub_evs[0].get("data") or {}).get("session_id") or (sub_evs[0].get("data") or {}).get("subagent_id")
assert child_sid and child_sid != parent_sid, f"{case_name}: expected distinct child session_id, got {sub_calls[0]}"

user_rows = [json.loads(line) for line in user_log_path.read_text(encoding="utf-8").splitlines() if line.strip()]
assert any(r.get("session_id") == child_sid for r in user_rows), (
    f"{case_name}: expected user hook in child {child_sid}, got {user_rows}"
)

agent_logs = [p for p in sessions_root.rglob(f"*{child_sid}*.jsonl") if "agents" in p.parts]
assert agent_logs, f"{case_name}: expected child transcript for {child_sid} under {sessions_root}"
transcript_text = agent_logs[0].read_text(encoding="utf-8")

if expect_project_hook:
    proj_rows = [json.loads(line) for line in proj_log_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    child_proj = [r for r in proj_rows if r.get("session_id") == child_sid]
    assert child_proj, f"{case_name}: expected project PreToolUse hook in child {child_sid}, got {proj_rows}"
    assert any(
        r.get("tool_name") == "write" and (r.get("tool_input") or {}).get("path") == "blocked.txt"
        for r in child_proj
    ), child_proj
    assert "BLOCKED_BY_PROJECT_HOOK" in transcript_text, (
        f"{case_name}: expected BLOCKED_BY_PROJECT_HOOK in child transcript: {transcript_text}"
    )
else:
    assert not proj_log_path.exists(), f"{case_name}: project hook unexpectedly ran: {proj_log_path.read_text(encoding='utf-8')}"
    assert "BLOCKED_BY_PROJECT_HOOK" not in transcript_text, (
        f"{case_name}: project hook leaked into child transcript"
    )
PY
}

for case_name in trusted no_trust undecided; do
  case "$case_name" in
    trusted)
      ws="$tmp_root/trusted-work"
      extra_flag=""
      expect_project_hook=1
      ;;
    no_trust)
      ws="$tmp_root/trusted-work"
      extra_flag="--no-trust"
      expect_project_hook=0
      ;;
    undecided)
      ws="$tmp_root/untrusted-work"
      extra_flag=""
      expect_project_hook=0
      ;;
  esac

  export USER_HOOK_LOG="$tmp_root/$case_name-user.jsonl"
  export PROJ_HOOK_LOG="$tmp_root/$case_name-proj.jsonl"
  rm -f "$USER_HOOK_LOG" "$PROJ_HOOK_LOG" "$ws/blocked.txt" "$MARE_HOME/state/log/mare.log"

  "$mare_bin" -C "$ws" $extra_flag --yolo -p --json "subagent inheritance check ($case_name)" >"$tmp_root/$case_name-out.jsonl"

  if [[ "$expect_project_hook" -eq 1 && -e "$ws/blocked.txt" ]]; then
    printf 'blocked.txt was unexpectedly created in %s mode\n' "$case_name" >&2
    exit 1
  fi

  verify_case "$case_name" "$expect_project_hook" "$tmp_root/$case_name-out.jsonl" "$USER_HOOK_LOG" "$PROJ_HOOK_LOG"
done

printf 'hooks subagent inheritance: trusted project hook denies child write and untrusted (--no-trust + undecided) skips project hook in child passed\n'
