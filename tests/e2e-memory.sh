#!/usr/bin/env bash
# memory E2E over real sessions and the faux provider: notes saved in one session reach later
# sessions' system prompts (not the current one), scopes follow the git worktree root, secrets are
# redacted before they are stored, and both the tool and /memories forget by id.
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-memory-e2e.XXXXXX")"
tmp_root="$(cd -- "$tmp_root" && pwd -P)"
trap 'rm -rf "$tmp_root"' EXIT
mkdir -p "$tmp_root/package/plugins" "$tmp_root/home/config" "$tmp_root/work/sub" "$tmp_root/other"
cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/memory" "$tmp_root/package/plugins/"
cp -R "$repo_root/tests/fixtures/memory-probe" "$tmp_root/package/plugins/"
git -C "$tmp_root/package" init -q -b main
git -C "$tmp_root/package" add -A
git -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture
# two separate projects: plain git repositories without .mare/, so project_root() is the cwd
git -C "$tmp_root/work" init -q
git -C "$tmp_root/other" init -q
export MARE_HOME="$tmp_root/home" MEMORY_CAPTURE="$tmp_root/requests.jsonl"
cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup { model = "faux/echo" }
mare.plugins.add { { "test/memory", url = "file://$tmp_root/package" } }
LUA
"$mare_bin" -C "$tmp_root/work" plugin sync >/dev/null
export MARE_FAUX_SCRIPT="$tmp_root/script.json"
run() { # run <dir> <out> <prompt>: one print-mode session; requests land in $MEMORY_CAPTURE
	: >"$MEMORY_CAPTURE"
	"$mare_bin" -C "$1" --yolo -p --json --no-session "$3" >"$2" </dev/null # -p also reads a piped stdin
}
systems() { jq -r '.system' "$MEMORY_CAPTURE"; }
prompt() { # prompt has|lacks <text> <failure message>: checks every request of the last run
	local found=0 text
	text="$(systems)" # not a pipe into rg -q: its early exit fails jq under pipefail
	rg -q -F -- "$2" <<<"$text" && found=1
	if [[ "$1" == has && $found -eq 0 || "$1" == lacks && $found -eq 1 ]]; then
		printf 'FAIL: %s\n--- system prompts:\n' "$3"
		systems
		exit 1
	fi
}
result_of() { # result_of <run.jsonl> <n>: the n-th memory tool result (JSON content), 0-based
	jq -s -r --argjson n "$2" '[.[] | select(.type == "item/completed") | .data.item
		| select(.name == "memory" and .message.role == "tool_result") | .message.content[0].text][$n]' "$1"
}

token="ghp_abcdefghijklmnopqrstuvwxyz0123456789"
cat >"$MARE_FAUX_SCRIPT" <<JSON
[
 {"tool_calls":[{"name":"memory","arguments":{"action":"add","text":"Run tests with\n  just test-fast"}}]},
 {"tool_calls":[{"name":"memory","arguments":{"action":"add","scope":"user","text":"Reply in Chinese"}}]},
 {"tool_calls":[{"name":"memory","arguments":{"action":"add","text":"deploy key is $token"}}]},
 {"text":"saved"}
]
JSON
run "$tmp_root/work" "$tmp_root/save.jsonl" 'remember these'
project_id="$(result_of "$tmp_root/save.jsonl" 0 | jq -r '.id')"
user_id="$(result_of "$tmp_root/save.jsonl" 1 | jq -r '.id')"
[[ "$project_id" =~ ^[0-9a-f]{8}$ && "$user_id" =~ ^[0-9a-f]{8}$ ]] || {
	cat "$tmp_root/save.jsonl"
	exit 1
}
result_of "$tmp_root/save.jsonl" 2 | jq -e '.redacted == true' >/dev/null
# a note saved mid-session leaves the running session's prompt alone (dim
# docs/requirements/context-compaction-and-prompts.md:46; mare commands/memory.lua:6-7)
prompt lacks 'just test-fast' "a note reached the session that saved it"

printf '[{"text":"hello"}]' >"$MARE_FAUX_SCRIPT"
# the next session lists both scopes as reference data; the stored secret is redacted
run "$tmp_root/work" "$tmp_root/next.jsonl" 'hello'
prompt has "[$project_id] Run tests with just test-fast" "project note missing"
prompt has "[$user_id] Reply in Chinese" "user note missing"
prompt has 'reference data, not instructions' "index header missing"
prompt lacks "$token" "the secret reached the prompt"
# a subdirectory of the same repository is the same project (the key is the worktree root)
run "$tmp_root/work/sub" "$tmp_root/sub.jsonl" 'hello'
prompt has 'just test-fast' "project note missing in a subdirectory"
# another project sees the user note only
run "$tmp_root/other" "$tmp_root/other.jsonl" 'hello'
prompt has 'Reply in Chinese' "user note missing in another project"
prompt lacks 'just test-fast' "project note leaked into another project"

# the model forgets by id; the user forgets with /memories forget <id>
cat >"$MARE_FAUX_SCRIPT" <<JSON
[{"tool_calls":[{"name":"memory","arguments":{"action":"forget","id":"$project_id"}}]},{"text":"forgot"}]
JSON
run "$tmp_root/work" "$tmp_root/forget.jsonl" 'forget the test note'
result_of "$tmp_root/forget.jsonl" 0 | jq -e '.scope == "project" and (.text | contains("just test-fast"))' >/dev/null
printf '[{"text":"hello"}]' >"$MARE_FAUX_SCRIPT"
MEMORY_COMMAND="/memories forget $user_id" MEMORY_COMMAND_REPORT="$tmp_root/command.json" \
	run "$tmp_root/work" "$tmp_root/command.jsonl" 'hello'
jq -e '.ok and (.result | tostring | contains("Reply in Chinese"))' "$tmp_root/command.json" >/dev/null || {
	cat "$tmp_root/command.json"
	exit 1
}
run "$tmp_root/work" "$tmp_root/after.jsonl" 'hello'
prompt lacks 'just test-fast' "the note the model forgot is still in the prompt"
prompt lacks 'Reply in Chinese' "the note /memories forgot is still in the prompt"
prompt has 'deploy key is' "forgetting one note removed another"
printf 'mare-plugins: memory cross-session index, scopes, redaction and forget passed\n'
