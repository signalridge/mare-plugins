#!/usr/bin/env bash
# otel plugin E2E: faux provider + local mock OTLP collector (tests/otel-collector.py), no network.
# Ported cases:
# - wire: opencode packages/util/test/observability-otlp.test.ts:5-49 (local server, /v1/traces
#   path, env header delivery, resourceSpans shape); Codex codex-rs/otel/tests/suite/
#   otlp_http_loopback.rs:620 (traces reach a loopback collector).
# - content off by default, switches independent: Codex codex-rs/otel/src/events/
#   session_telemetry.rs:1264-1275 (prompt redacted unless log_user_prompts), Claude Code
#   CHANGELOG.md:9588 (behaviour: a response switch must not inherit the prompt switch).
# - opt-in / off switches: dsh packages/host/product-telemetry-otel/tests/telemetry.spec.ts:118
#   (no export on mount); goose crates/goose/src/otel/otlp.rs:725-752 (OTEL_SDK_DISABLED,
#   OTEL_TRACES_EXPORTER=none overrides endpoint, a metrics-only endpoint does not enable traces).
#   Unlike goose's "generic endpoint enables traces" case (:748), an endpoint alone must not
#   export here: the owner decided export needs `enabled = true` (#1169 Q1).
# - collector failures: dsh telemetry.spec.ts:142 (permanent rejection does not fail the caller),
#   :125 (transient 503 then retry of the same payload); Codex codex-rs/otel/src/otlp.rs:256-258
#   (credential headers never follow a collector redirect).
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"
while IFS='=' read -r name _; do
	unset "$name"
done < <(env | grep '^OTEL_' || true)
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-otel-e2e.XXXXXX")"
collector_pids=()
cleanup() {
	for pid in "${collector_pids[@]}"; do kill "$pid" 2>/dev/null || true; done
	if [[ ${E2E_OTEL_KEEP:-0} != 1 ]]; then rm -rf "$tmp_root"; fi
}
trap cleanup EXIT
fail() {
	printf 'e2e-otel: %s\n' "$*" >&2
	exit 1
}

mkdir -p "$tmp_root/package/plugins" "$tmp_root/home/config" "$tmp_root/work"
cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/otel" "$repo_root/tests/fixtures/otel-probe" "$tmp_root/package/plugins/"
git -C "$tmp_root/package" init -q -b main
git -C "$tmp_root/package" add -A
env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture
export MARE_HOME="$tmp_root/home"
cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup { model = "faux/echo" }
mare.plugins.add { { "test/otel", url = "file://$tmp_root/package" } }
local content = mare.env("E2E_CONTENT")
mare.plugin("otel", {
  -- unset (not false) without E2E_ENABLED: a full install never mentions otel, so the plugin
  -- loads on its schema default; plugins.<name>.enabled = false would not load it at all
  enabled = mare.env("E2E_ENABLED") == "1" or nil,
  log_user_prompts = content == "prompts",
  log_assistant_responses = content == "responses",
  log_tool_content = content == "tools",
})
LUA
"$mare_bin" -C "$tmp_root/work" plugin sync >/dev/null
printf 'SENTINEL_RESULT\n' >"$tmp_root/work/SENTINEL_ARG.txt"
script="$tmp_root/script.json"
export MARE_FAUX_SCRIPT="$script"
fast_script='[{"tool_calls":[{"name":"read","arguments":{"path":"SENTINEL_ARG.txt"}}]},{"text":"SENTINEL_RESPONSE done"}]'
printf '%s' "$fast_script" >"$script"

# start_collector <dir> [collector args...]: sets $port
start_collector() {
	local dir=$1
	shift
	mkdir -p "$dir"
	python3 "$repo_root/tests/otel-collector.py" --port-file "$dir/port" --capture "$dir/capture.jsonl" "$@" &
	collector_pids+=("$!")
	for _ in $(seq 100); do
		[[ -s "$dir/port" ]] && break
		sleep 0.05
	done
	port="$(cat "$dir/port")"
	: >"$dir/capture.jsonl"
}
# run_mare <dir> [VAR=value...]: one headless turn, bounded so a hang fails instead of stalling
run_mare() {
	local dir=$1
	shift
	env "$@" timeout 60 "$mare_bin" -C "$tmp_root/work" -p --json 'SENTINEL_PROMPT read the fixture' \
		>"$dir/out.jsonl" 2>"$dir/err.txt" </dev/null || fail "mare exited $? in $dir: $(cat "$dir/err.txt")"
}
final_text() { jq -r 'select(.type == "turn/completed") | .data.text' "$1/out.jsonl"; }
spans() { jq -s '[.[] | select(.path == "/v1/traces" and .status == 200) | .body.resourceSpans[].scopeSpans[].spans[]]' "$1/capture.jsonl"; }
# keys of string attributes whose value contains <needle>, over every captured span
attr_keys_with() {
	jq -r --arg needle "$2" '.body.resourceSpans[]?.scopeSpans[].spans[].attributes[]
		| select((.value.stringValue // "") | contains($needle)) | .key' "$1/capture.jsonl" | sort -u | paste -sd, -
}

# 1. wire contract: one trace per turn, tool span ids, token metrics, env headers delivered.
case_dir="$tmp_root/wire"
start_collector "$case_dir"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port" \
	OTEL_EXPORTER_OTLP_HEADERS='authorization=Bearer%20e2e-token,x-e2e=1'
baseline_text="$(final_text "$case_dir")"
[[ "$baseline_text" == "SENTINEL_RESPONSE done" ]] || fail "unexpected baseline reply: $baseline_text"
spans "$case_dir" >"$case_dir/spans.json"
session_id="$(jq -r 'select(.type == "session") | .data.session_id' "$case_dir/out.jsonl")"
tool_call_id="$(jq -r 'select(.type == "item/completed" and .data.item.type == "tool_call") | .data.item.tool_call_id' "$case_dir/out.jsonl")"
jq -e --arg sid "$session_id" --arg call "$tool_call_id" '
	def attr($k): first(.attributes[] | select(.key == $k) | .value | (.stringValue // .intValue // .boolValue));
	(map(select(.name == "invoke_agent mare" and (.parentSpanId // "") == "")) | length == 1) as $one_root
	| (map(select(.name == "invoke_agent mare"))[0]) as $root
	| $one_root
	and (map(select(.name | startswith("chat "))) | length >= 2)
	and (map(select(.name == "execute_tool read")) | length == 1)
	and all(.[]; .traceId == $root.traceId)
	and all(.[] | select(.spanId != $root.spanId); .parentSpanId == $root.spanId)
	and ($root | attr("session.id")) == $sid
	and (map(select(.name == "execute_tool read"))[0] | attr("gen_ai.tool.call.id")) == $call
' "$case_dir/spans.json" >/dev/null || fail "span tree does not match the turn: $(cat "$case_dir/spans.json")"
jq -s -e '[.[] | select(.path == "/v1/metrics") | .body.resourceMetrics[].scopeMetrics[].metrics[]
	| select(.name == "mare.token.usage") | .sum.dataPoints[].asInt | tonumber] | add > 0' \
	"$case_dir/capture.jsonl" >/dev/null || fail "no token usage metrics exported"
jq -s -e 'length > 0 and all(.[]; .headers.authorization == "Bearer e2e-token" and .headers["x-e2e"] == "1")' \
	"$case_dir/capture.jsonl" >/dev/null || fail "OTEL_EXPORTER_OTLP_HEADERS not delivered"
# 2a. no prompt, response, tool argument or tool result leaves the machine by default
if grep -q SENTINEL "$case_dir/capture.jsonl"; then fail "content exported by default: $(attr_keys_with "$case_dir" SENTINEL)"; fi
printf 'otel: wire contract and default privacy passed\n'

# 1c. a turn started from another listener's turn/completed keeps both turns' outcome
case_dir="$tmp_root/nested"
start_collector "$case_dir"
printf '%s' "${fast_script%]}"',{"text":"follow-up reply"}]' >"$script"
run_mare "$case_dir" E2E_ENABLED=1 E2E_FOLLOW_UP=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
printf '%s' "$fast_script" >"$script"
spans "$case_dir" >"$case_dir/spans.json"
jq -e '
	def attr($k): first((.attributes[] | select(.key == $k) | .value | (.stringValue // .intValue // .boolValue)), null);
	map(select(.name == "invoke_agent mare"))
	| length == 2 and all(.[]; attr("mare.turn.status") == "completed" and attr("mare.span.unfinished") == null)
' "$case_dir/spans.json" >/dev/null || fail "a nested turn hid the outer turn's outcome: $(cat "$case_dir/spans.json")"
printf 'otel: a nested turn keeps the outer turn outcome\n'

# 2b. each content switch exports only its own field
for content in prompts responses tools; do
	case_dir="$tmp_root/content-$content"
	start_collector "$case_dir"
	run_mare "$case_dir" E2E_ENABLED=1 E2E_CONTENT="$content" OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
	got="prompt=$(attr_keys_with "$case_dir" SENTINEL_PROMPT) response=$(attr_keys_with "$case_dir" SENTINEL_RESPONSE) arg=$(attr_keys_with "$case_dir" SENTINEL_ARG) result=$(attr_keys_with "$case_dir" SENTINEL_RESULT)"
	case "$content" in
	prompts) want='prompt=mare.prompt response= arg= result=' ;;
	responses) want='prompt= response=mare.response arg= result=' ;;
	tools) want='prompt= response= arg=gen_ai.tool.call.arguments result=gen_ai.tool.call.result' ;;
	esac
	[[ "$got" == "$want" ]] || fail "log switch $content exported [$got], want [$want]"
done
printf 'otel: content switches are independent\n'

# 3. never on without enabled = true (owner decision); standard off switches still win
case_dir="$tmp_root/off"
start_collector "$case_dir"
run_mare "$case_dir" OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port" OTEL_TRACES_EXPORTER=otlp OTEL_METRICS_EXPORTER=otlp
[[ ! -s "$case_dir/capture.jsonl" ]] || fail "exported without enabled = true"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_SDK_DISABLED=true OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
[[ ! -s "$case_dir/capture.jsonl" ]] || fail "exported with OTEL_SDK_DISABLED=true"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_TRACES_EXPORTER=none OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
jq -s -e 'length > 0 and all(.[]; .path == "/v1/metrics")' "$case_dir/capture.jsonl" >/dev/null ||
	fail "OTEL_TRACES_EXPORTER=none did not switch traces alone off: $(jq -c .path "$case_dir/capture.jsonl")"
: >"$case_dir/capture.jsonl"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_METRICS_ENDPOINT="http://127.0.0.1:$port/custom-metrics"
jq -s -e 'length > 0 and all(.[]; .path == "/custom-metrics" and (.body | has("resourceMetrics")))' "$case_dir/capture.jsonl" >/dev/null ||
	fail "a metrics-only endpoint enabled traces: $(jq -c .path "$case_dir/capture.jsonl")"
printf 'otel: opt-in and off switches passed\n'

# 4. a failing collector never changes the turn's outcome or output
assert_unaffected() {
	local dir=$1
	[[ "$(final_text "$dir")" == "$baseline_text" ]] || fail "reply changed under a failing collector ($dir)"
	if grep -qi 'otel' "$dir/err.txt"; then fail "export error leaked to stderr ($dir): $(cat "$dir/err.txt")"; fi
	if jq -e 'select(.type == "kernel/error" or (.type | test("error$")))' "$dir/out.jsonl" >/dev/null; then
		fail "export error leaked to the event stream ($dir)"
	fi
}
case_dir="$tmp_root/http-500"
start_collector "$case_dir" --default-status 500
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
[[ -s "$case_dir/capture.jsonl" ]] || fail "the 500 collector saw no request"
assert_unaffected "$case_dir"
case_dir="$tmp_root/unreachable"
start_collector "$case_dir"
kill "${collector_pids[-1]}"
wait "${collector_pids[-1]}" 2>/dev/null || true
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
assert_unaffected "$case_dir"
# redirects are not followed: the redirect target never sees the credential header
start_collector "$tmp_root/redirect-target"
target_port=$port
case_dir="$tmp_root/redirect"
start_collector "$case_dir" --default-status 307 --location "http://127.0.0.1:$target_port/v1/traces"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port" OTEL_EXPORTER_OTLP_HEADERS='authorization=secret'
[[ -s "$case_dir/capture.jsonl" ]] || fail "the redirecting collector saw no request"
[[ ! -s "$tmp_root/redirect-target/capture.jsonl" ]] || fail "exporter followed a collector redirect"
assert_unaffected "$case_dir"
printf 'otel: collector failures do not affect the turn\n'

# 5. a transient 503 keeps the batch and the next period re-sends the same spans
case_dir="$tmp_root/retry"
start_collector "$case_dir" --plan '{"/v1/traces": [503]}'
# faux applies delay_ms per 8-byte chunk: the 16-byte reply spans ~12 s, past the 5 s and 10 s
# ticks, so a later tick (not the shutdown drain) re-sends the 503 batch.
printf '[{"tool_calls":[{"name":"read","arguments":{"path":"SENTINEL_ARG.txt"}}]},{"text":"slow reply text!","delay_ms":6000}]' >"$script"
run_mare "$case_dir" E2E_ENABLED=1 OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$port"
printf '%s' "$fast_script" >"$script"
jq -s -e '[.[] | select(.path == "/v1/traces")] as $t
	| ($t[0].status == 503)
	and ([$t[0].body.resourceSpans[].scopeSpans[].spans[].spanId] | length > 0)
	and ([$t[0].body.resourceSpans[].scopeSpans[].spans[].spanId]
		- [$t[1:][] | select(.status == 200) | .body.resourceSpans[].scopeSpans[].spans[].spanId] | length == 0)' \
	"$case_dir/capture.jsonl" >/dev/null || fail "503 batch was not re-sent: $(jq -c '[.path, .status]' "$case_dir/capture.jsonl")"
printf 'otel: transient failure retried\n'
