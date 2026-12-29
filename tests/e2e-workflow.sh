#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/e2e-init.sh"

git_clean() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"
}

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/mare-workflow-e2e.XXXXXX")"
trap 'rm -rf "$tmp_root"' EXIT

mkdir -p "$tmp_root/package/plugins" "$tmp_root/home/config" "$tmp_root/work"
cp "$repo_root/mare-plugin.toml" "$tmp_root/package/"
cp -R "$repo_root/plugins/workflow" "$tmp_root/package/plugins/"
git_clean -C "$tmp_root/package" init -q -b main
git_clean -C "$tmp_root/package" add -f -A
git_clean -C "$tmp_root/package" -c user.name='mare test' -c user.email='test@example.invalid' -c commit.gpgsign=false commit -qm fixture

export MARE_HOME="$tmp_root/home"
cat >"$MARE_HOME/config/init.lua" <<LUA
mare.setup { model = "faux/echo" }
mare.plugins.add { { "test/workflow", url = "file://$tmp_root/package" } }
LUA

"$mare_bin" -C "$tmp_root/work" plugin sync

# 1. Default disabled: /workflow off by default, tool should not run until /workflow on.
cat >"$tmp_root/faux-off.json" <<'JSON'
[
  {"text":"workflow is disabled check"}
]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-off.json"
"$mare_bin" -C "$tmp_root/work" --yolo -p --no-session 'hello' >"$tmp_root/off.txt"
grep -q "workflow is disabled check" "$tmp_root/off.txt"

# 2. Enable workflow via state.json (same persistence as /workflow on) and run a real workflow tool call.
#    Children must NOT be able to delegate via `subagent` or `workflow` (depth-1 enforcement).
mkdir -p "$MARE_HOME/state"
cat >"$MARE_HOME/state/state.json" <<'JSON'
{"version":1,"workflow_enabled":true}
JSON

cat >"$tmp_root/faux-wf.json" <<'JSON'
[
  {
    "tool_calls": [
      {
        "name": "workflow",
        "arguments": {
          "meta": {
            "name": "e2e-fanout",
            "description": "Verify workflow sandbox, subagent fanout, and depth-1 block"
          },
          "args": { "items": ["alpha", "beta"] },
          "script": "phase('Fanout')\nlocal res = parallel({\n  function() return agent('echo child one', { label = 'c1' }) end,\n  function() return agent('echo child two', { label = 'c2' }) end\n})\nlog('finished fanout')\nreturn { count = res.n, items = res }"
        }
      }
    ]
  },
  {"tool_calls":[{"name":"subagent","arguments":{"prompt":"grandchild forbidden"}}]},
  {"text":"child finished after subagent denied"}
]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-wf.json"
"$mare_bin" -C "$tmp_root/work" --yolo -p --json --session-id wf-e2e-01 'run workflow' >"$tmp_root/wf.jsonl"

python3 - "$tmp_root/wf.jsonl" "$MARE_HOME/state/sessions" <<'PY'
import glob, json, pathlib, sys

jsonl_path, sessions_dir = sys.argv[1], sys.argv[2]
events = [json.loads(line) for line in open(jsonl_path, encoding="utf-8") if line.strip()]
wf_results = [
    e["data"]["item"]
    for e in events
    if e.get("type") == "item/completed"
    and isinstance(e.get("data"), dict)
    and isinstance(e["data"].get("item"), dict)
    and e["data"]["item"].get("name") == "workflow"
]
assert len(wf_results) == 1, f"expected 1 workflow tool result, got {len(wf_results)}"
res = wf_results[0]
assert res["result_status"] == "success", res
out = res["message"]["details"]["result"]
assert out["count"] == 2 and out["items"] == [
    "child finished after subagent denied",
    "child finished after subagent denied",
], f"unexpected non-null child results: {out}"

# Verify parent session journal has properly paired monotonic workflow records
session_files = [
    p
    for p in glob.glob(f"{sessions_dir}/**/*.jsonl", recursive=True)
    if "agents" not in pathlib.Path(p).parts
    and not any(part.endswith(".snapshots") for part in pathlib.Path(p).parts)
]
assert len(session_files) == 1, f"expected 1 parent session file, got {session_files}"
custom_kinds = []
for line in open(session_files[0], encoding="utf-8"):
    obj = json.loads(line)
    if obj.get("type") == "custom" and str(obj.get("kind", "")).startswith("workflow/"):
        custom_kinds.append((obj["kind"], obj.get("data", {})))
# the payload kinds (run-input, agent-value, run-result) only serve a resume
payload_kinds = {"workflow/run-input", "workflow/agent-value", "workflow/run-result"}
assert payload_kinds <= {k for k, _ in custom_kinds}, custom_kinds
kinds = [k for k, _ in custom_kinds if k not in payload_kinds]
assert kinds == [
    "workflow/run-start",
    "workflow/agent-start",
    "workflow/agent-start",
    "workflow/agent-end",
    "workflow/agent-end",
    "workflow/run-end",
] or (
    kinds[0] == "workflow/run-start"
    and kinds[-1] == "workflow/run-end"
    and kinds.count("workflow/agent-start") == 2
    and kinds.count("workflow/agent-end") == 2
), f"unexpected journal sequence: {kinds}"

# Verify workflow child transcripts (`agents/wf-*/*.jsonl`) blocked `subagent` (`Tool call blocked` / denied)
child_files = [
    p
    for p in glob.glob(f"{sessions_dir}/**/agents/wf-*/*.jsonl", recursive=True)
    if ".snapshots/" not in p
]
assert len(child_files) == 2, f"expected 2 workflow child transcripts, got {child_files}"
for cf in child_files:
    body = open(cf, encoding="utf-8").read()
    assert "Unknown tool: subagent" in body or "Tool call blocked" in body or "not declared" in body, (
        f"child {cf} did not block subagent: {body}"
    )
PY

# 3. Verify resume loads cleanly with recorded workflow entries.
cat >"$tmp_root/faux-resume.json" <<'JSON'
[{"text":"resumed ok"}]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-resume.json"
"$mare_bin" -C "$tmp_root/work" --yolo -p --resume wf-e2e-01 'continue' >"$tmp_root/resume.txt"
grep -q "resumed ok" "$tmp_root/resume.txt"

# 3b. Kill mare while the second of two agents runs, then continue the run by its id: the model is
#     told about the lost run once, and only the unfinished agent runs again.
cat >"$tmp_root/faux-crash.json" <<'JSON'
[
  {
    "tool_calls": [
      {
        "name": "workflow",
        "arguments": {
          "meta": { "name": "e2e-crash", "description": "Killed before its second agent finishes" },
          "script": "local one = agent('step one')\nlocal two = agent('step two after ' .. one)\nreturn { one = one, two = two }"
        }
      }
    ]
  },
  {"text":"one finished"},
  {"text":"this reply never finishes because the process is killed first","delay_ms":60000}
]
JSON
python3 - "$mare_bin" "$tmp_root" "$MARE_HOME/state/sessions" <<'PY'
import glob, json, os, pathlib, subprocess, sys, time

mare_bin, tmp_root, sessions_dir = sys.argv[1:4]

def journal():
    for p in glob.glob(f"{sessions_dir}/**/*.jsonl", recursive=True):
        parts = pathlib.Path(p).parts
        if "agents" in parts or any(part.endswith(".snapshots") for part in parts):
            continue
        text = open(p, encoding="utf-8").read()
        if "e2e-crash" in text:
            # a line may still be half written while mare runs
            return [json.loads(line) for line in text.split("\n")[:-1]], text
    return [], ""

def records(kind):
    return [e["data"] for e in journal()[0] if e.get("type") == "custom" and e.get("kind") == f"workflow/{kind}"]

def mare(script, *args):
    env = dict(os.environ, MARE_FAUX_SCRIPT=script)
    return subprocess.Popen(
        [mare_bin, "-C", f"{tmp_root}/work", "--yolo", "-p", *args],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )

proc = mare(f"{tmp_root}/faux-crash.json", "--session-id", "wf-e2e-crash", "run crash workflow")
deadline = time.monotonic() + 60
while not (len(records("agent-end")) == 1 and len(records("agent-start")) == 2):
    assert proc.poll() is None and time.monotonic() < deadline, journal()[1]
    time.sleep(0.05)
proc.kill()
proc.wait()
run_id = records("run-start")[0]["run_id"]

def resume(name, replies):
    script = f"{tmp_root}/{name}.json"
    with open(script, "w", encoding="utf-8") as fh:
        json.dump(replies, fh)
    proc = mare(script, "--resume", "wf-e2e-crash", "continue")
    out, _ = proc.communicate(timeout=60)
    assert proc.returncode == 0, out

resume("faux-crash-resume", [
    {"tool_calls": [{"name": "workflow", "arguments": {"resume": run_id}}]},
    {"text": "two finished"},
    {"text": "continued"},
])
starts, results = records("run-start"), records("run-result")
assert [s.get("resume_of") for s in starts] == [None, run_id], starts
assert [r["run_id"] for r in results] == [starts[1]["run_id"]], results
assert json.loads(results[0]["result_text"]) == {"one": "one finished", "two": "two finished"}, results
sources = [a.get("reused_from") for a in records("agent-end")]
assert sources == [None, f"{run_id}#1", None], sources

resume("faux-crash-again", [{"text": "nothing to do"}])
notices = [e for e in journal()[0] if e.get("type") == "message" and "still running when this session" in json.dumps(e)]
assert len(notices) == 1 and run_id in json.dumps(notices[0]), notices
PY

# 4. Verify fatal workflow errors do not leak raw Lua stack tracebacks in tool output (#75).
cat >"$tmp_root/faux-fatal.json" <<'JSON'
[
  {
    "tool_calls": [
      {
        "name": "workflow",
        "arguments": {
          "meta": { "name": "e2e-fatal", "description": "Verify no raw traceback on fatal failure" },
          "script": "return agent('bad opt', { unknown_opt = 'unsupported' })"
        }
      }
    ]
  },
  {"text":"handled clean fatal error"}
]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-fatal.json"
"$mare_bin" -C "$tmp_root/work" --yolo -p --json --session-id wf-e2e-fatal 'run fatal workflow' >"$tmp_root/fatal.jsonl"
python3 - "$tmp_root/fatal.jsonl" <<'PY'
import json, sys
events = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
wf_results = [
    e["data"]["item"]
    for e in events
    if e.get("type") == "item/completed"
    and isinstance(e.get("data"), dict)
    and isinstance(e["data"].get("item"), dict)
    and e["data"]["item"].get("name") == "workflow"
]
assert len(wf_results) == 1, wf_results
item = wf_results[0]
assert item["result_status"] == "error", item
raw_content = item["message"]["content"]
if isinstance(raw_content, list):
    content = "\n".join(b.get("text", "") for b in raw_content if isinstance(b, dict))
else:
    content = str(raw_content)
assert "agent() unknown option: unknown_opt" in content, content
assert "stack traceback:" not in content, content
assert "__WF_FATAL__" not in content, content
PY

# 5. Verify run_in_background=true survives foreground tool exec_ctx completion and spawns real child (#72).
cat >"$tmp_root/faux-bg.json" <<'JSON'
[
  {
    "tool_calls": [
      {
        "name": "workflow",
        "arguments": {
          "meta": { "name": "e2e-bg", "description": "Background decoupled worker E2E" },
          "run_in_background": true,
          "script": "local r = parallel({ function() return agent('echo bg child', { label = 'bg-c1' }) end })\nreturn { out = r[1] }"
        }
      }
    ]
  },
  {"text":"foreground launched background workflow"},
  {"text":"bg child finished"},
  {"text":"parent woke on background completion"}
]
JSON
export MARE_FAUX_SCRIPT="$tmp_root/faux-bg.json"
python3 - "$mare_bin" "$tmp_root/work" "$tmp_root/bg-events.jsonl" "$MARE_HOME/state/sessions" <<'PY'
import glob, json, pathlib, queue, subprocess, sys, threading, time

mare_bin, workdir, out_jsonl, sessions_dir = sys.argv[1:5]
proc = subprocess.Popen(
    [mare_bin, "-C", workdir, "--yolo", "--rpc"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
)
incoming = queue.Queue()
def reader():
    assert proc.stdout is not None
    for line in proc.stdout:
        line = line.strip()
        if line:
            incoming.put(json.loads(line))
    incoming.put(None)
threading.Thread(target=reader, daemon=True).start()

req_id = 0
events = []
wf_done = False

def call(method, params):
    global req_id, wf_done
    req_id += 1
    wanted = req_id
    assert proc.stdin is not None
    proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": wanted, "method": method, "params": params}) + "\n")
    proc.stdin.flush()
    deadline = time.monotonic() + 30
    while True:
        msg = incoming.get(timeout=max(0.1, deadline - time.monotonic()))
        if msg is None:
            raise RuntimeError("RPC closed: " + proc.stderr.read())
        if msg.get("method") == "event":
            ev = msg["params"]
            events.append(ev)
            if ev.get("type") == "workflow/completed":
                wf_done = True
        if msg.get("id") == wanted:
            assert "error" not in msg, msg
            return msg.get("result")

try:
    init = call("initialize", {"protocol_version": "3.0"})
    sid = init["session"]["session_id"]
    call("events.subscribe", {"session_id": sid, "include": ["turn/*", "item/*", "workflow/*", "agent/*"]})
    call("agent.prompt", {"session_id": sid, "input": "run background workflow"})

    deadline = time.monotonic() + 30
    while not wf_done or sum(1 for e in events if e.get("type") == "turn/completed") < 2:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"background workflow timed out; wf_done={wf_done}; events={events[-8:]}")
        try:
            msg = incoming.get(timeout=min(0.1, rem))
        except queue.Empty:
            continue
        if msg is None:
            raise RuntimeError("RPC ended early: " + proc.stderr.read())
        if msg.get("method") == "event":
            ev = msg["params"]
            events.append(ev)
            if ev.get("type") == "workflow/completed":
                wf_done = True
finally:
    proc.terminate()
    proc.wait(timeout=5)

with open(out_jsonl, "w", encoding="utf-8") as fh:
    for ev in events:
        fh.write(json.dumps(ev) + "\n")

wf_completed = [e for e in events if e.get("type") == "workflow/completed"]
assert len(wf_completed) == 1, wf_completed
assert wf_completed[0]["data"]["status"] == "completed", wf_completed[0]
assert wf_completed[0]["data"]["completed"] == 1, wf_completed[0]

child_files = [
    p
    for p in glob.glob(f"{sessions_dir}/**/agents/wf-*/*.jsonl", recursive=True)
    if ".snapshots/" not in p
]
assert len(child_files) >= 3, f"expected >= 3 child transcripts (2 sync + 1 bg), got {child_files}"
PY

printf 'mare-plugins: workflow E2E passed\n'