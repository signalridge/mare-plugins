# workflow

Deterministic Lua multi-agent workflow orchestration running inside a bounded `mare.sandbox` VM, integrated with the core `tasks` dock (`kind = "workflow"` runs and phase-grouped members), optional background job tracking, and durable session records.

## Activation and command

The `workflow` tool starts disabled by default (`tool_enabled = false`) and toggles persistently in `state.json` (`workflow_enabled`):

- `/workflow on`: enable the `workflow` tool and prompt guidance.
- `/workflow off`: disable the `workflow` tool and prompt guidance.
- `/workflow` or `/workflow status`: when a picker is available and the session has recorded runs, opens a `mare.ui.select` list of up to the 10 latest runs (titled with the on/off state, sharing the resume picker's row format, phase preview and `resumable` mark). Picking a resumable run opens a second `Close` / `Resume` prompt so Enter alone never starts a run. When no picker is available (for example `mare -p` or RPC without a UI) or there are no recorded runs, prints the text list instead.
- `/workflow list`: list saved workflows with scope, description, shadowing and validation errors (opens a picker with a `Close` / `Run` confirmation when a UI picker is available, or prints a text list otherwise).
- `/workflow run <name> [json-args]`: run a saved workflow as a background job under the session's live permission policy and sandbox (with the tool ceiling derived from `llm:current()` only). Refused while plan mode is active or pending, or when the `jobs` service is unavailable.
- `/workflow save <name> [run_id] [--project] [--force]`: save the recorded script of `run_id` (default: the latest run of this session) into `<config>/workflows/<name>.lua`, or `<project>/.mare/workflows/<name>.lua` with `--project` (requires trust and a project root). Strips any existing header, writes a generated one at the lowest safe long-bracket level, and refuses to overwrite without `--force`.
- `/workflow resume [run_id]`: continue a resumable run as a background job under the session's live permission policy and sandbox (with the tool ceiling derived from `llm:current()` only). Without `run_id`, opens a picker showing each resumable run's status, name, progress, age and a phase-count preview. Refused while plan mode is active or pending, or when the `jobs` service is unavailable.
- `/workflow pause [run_id]`: cooperatively pause an active run; see [Pausing a run](#pausing-a-run). Without `run_id`, pauses the sole active run or opens a picker when more than one is active.

## Tool (`workflow`)

The plugin registers `workflow` (or a custom `tool_name`) unconditionally at startup, so the name is already occupied in the tool registry while disabled; `/workflow on` and `/workflow off` toggle its `enabled` predicate and prompt guidance. On Mare versions that expose `mare.target`, it declares `target = "local"` and is hidden in sessions bound to a remote execution environment. A call passes exactly one of `script` (with `meta`), `name`, or `resume` (`run_in_background` goes with all three; `args` goes with `script` and `name`). Parameters:

- `script` (`string`): Lua orchestration script ending with `return <json-value>`.
- `name` (`string`): name of a saved workflow (optionally `user:`, `project:`, or `package:` qualified); see [Saved workflows](#saved-workflows). Not allowed together with `script`, `meta` or `resume`.
- `meta` (`object`, required with `script`):
  - `name` (required, `string`): lowercase kebab-case identifier (1 to 64 chars matching `^[a-z][a-z0-9-]*$`, with no consecutive `--` and no trailing `-`).
  - `description` (required, `string`): one-line run summary.
  - `when_to_use` (optional, `string`)
  - `phases` (optional, array of `{ title, detail?, model? }`)
- `args` (optional, JSON object): exposed as the `args` global inside `script`.
- `resume` (`string`): the `run_id` of a recorded run to continue; see [Resuming a run](#resuming-a-run). Not allowed together with `script`, `name`, `meta` or `args`.
- `run_in_background` (optional, `boolean`): requires the optional `jobs` service; starts the workflow asynchronously and returns a job ID for `job_output` and `job_kill`.

Subagents cannot start nested workflows (depth limit 1, enforced via `mare.mode == "child"`). Spawned subagents automatically disable `subagent` and `workflow`, strip the exact built-in names (`subagent`, `subagent_wait`, `subagent_steer`, `subagent_cancel`, `subagent_list`) plus the configured `tool_name` from `opts.tools`, and inherit `team = { session_id = origin_session.id }` on durable sessions so child agents share the parent's team board.

Every result names its run, for example `workflow "pr-review" (run wf-1a2b3c4d5e6f) completed (40 agents).`, and the background start message carries the run id too.

## Saved workflows

Reusable workflow scripts are discovered in precedence order (first found wins):

1. **user**: `<mare.paths.config>/workflows/<name>.lua`
2. **project**: `<mare.project.root or cwd>/.mare/workflows/<name>.lua` (only when `mare.trusted` is true)
3. **package**: `<package dir>/workflows/<name>.lua` for each entry in `mare.plugins.dirs()`

Use `user:<name>`, `project:<name>` or `package:<name>` to select a specific source when names collide. Shadowed entries stay visible in `/workflow list` marked `shadowed`, and invalid files report their error there without blocking startup. The library rescans at startup, on `trust/changed`, after `/workflow save`, and before each prompt via an mtime/size check.

Each file starts with a Lua long-bracket comment header of any level (`--[=[workflow ... ]=]`) containing JSON `meta` (`name` must match the file stem, checked with `mare.json.decode_unique` and `validate_meta`):

```lua
--[=[workflow
{"name":"pr-review","description":"Review each changed file","when_to_use":"before merging","phases":[{"title":"Review"}]}
]=]
phase("Review")
local r = pipeline(args.files, function(f) return agent("Review " .. f, { label = f }) end)
return { reviews = r }
```

Because the header is a Lua comment, error line numbers match the file. Up to 20 valid non-shadowed entries are listed in `workflow:guidance`. Runs started by name record `source = { kind = "saved", name, scope }` on `workflow/run-start` and snapshot the full file into `workflow/run-input` so later resumes do not depend on the file. `/workflow save` writes with an atomic, anchored write (`create_new = not force`) that refuses to overwrite without `--force` and never follows symlinks out of the workflow directory.

## Resuming a run

A run that was interrupted, cancelled, paused or failed can be continued with `resume = "<run_id>"` (or `/workflow resume [run_id]`), in the same session. It becomes a new run with its own id that executes the recorded script with the recorded `args`, `meta` and working directory. Agents that already finished are not run again: their recorded values are returned to the script at once. All others (failed, cancelled, interrupted or never started) run live. The result reports the counts, for example `(run wf-new, resumed from wf-old) completed (40 agents, 35 reused, 5 ran again).`

- **What is reused**: an `agent()` call whose input is identical to that of a finished agent. The input is the prompt, the type, `model`, `effort` and `system` (after type and phase defaults), `tools`, `cwd` and `schema` as the script gave them. `label` and `phase` do not count, and neither does the order in which agents finished.
- **Pass results on**: when a rerun agent's output goes into a later prompt, that prompt changes and the later agent runs again as well. A script that ignores a `nil` from a failed `agent()` and then starts an agent with a constant prompt that relies on the failed agent's file changes gets the old value of that later agent. Put upstream results into downstream prompts, or check for `nil`.
- **Completed runs**: resuming one returns its stored result and runs nothing, even if some of its agents failed. This is also how to get back the result of a background run whose job output is gone.
- **Refused**: runs that are still running or already being resumed, runs recorded by older versions, runs whose script is larger than 256 KiB, and runs whose working directory no longer exists.
- **After a crash**: when a session is opened and the tool is enabled, the model is told once which resumable runs were still running when the session was last closed. Nothing continues on its own; the model is asked to resume a run only if you want it to.

## Pausing a run

`/workflow pause [run_id]` drains an active run instead of killing it mid-flight: only children that are already running finish and record their outputs, while the pause notice counts only those running children. Queued agents waiting for a concurrency slot never start a child; they settle as `cancelled` (closing their dock entry and releasing any slot) and park so the script does not continue. New `agent()` calls park without allocating a sequence number or writing `workflow/agent-start`. Once nothing is in flight, the VM stops and the run ends with status `paused` (no `workflow/run-result` is written). The returned text tells the model not to resume the run unless you ask; continue it later with `/workflow resume` or `resume = "<run_id>"`.

Immediate cancellation (Esc, the tasks dock, or `job_kill`) stays immediate and takes precedence over a pending pause; cancelled runs remain resumable.

## Script globals and helpers

Scripts run inside a bounded Lua sandbox (`max_instructions = 100000000`, `max_pending_calls = 1024`) with `setTimeout`, `clearTimeout`, and `sleep` hidden from user code. A watchdog cancels synchronous slices that make no host progress for `sync_timeout_ms` (default `5000` ms).

- `agent(prompt, opts?)`: spawns a child subagent under the concurrency semaphore and returns its text output (truncated to `child_result_chars`) or validated structured JSON object, or `nil` on subagent failure. Allowed `opts`: `label` (alias `name`), `type` (default `"general"`, aliases `subagent_type` / `agent_type`, e.g. `"general"`, `"explore"`, `"plan"`, or any registered type), `phase`, `model`, `effort` (`"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`), `system`, `cwd`, `tools` (dense string array), and `schema` (alias `output_schema`; JSON Schema with `type = "object"` root validated via `mare.schema.compile_output`). Phase `model` takes precedence over the type's default `model`, and empty/whitespace `model`/`effort`/`system` values fall back to defaults.
- `parallel(fns)`: runs a dense array of functions concurrently (up to `max_items_per_call`). Returns a packed array with `results.n` and `results.errors` so individual agent failures do not abort sibling work. `results.errors` is a sparse table keyed by 1-based item index; convert it to a dense array (or string-keyed object) before returning it in JSON.
- `pipeline(items, stage1, stage2, ...)`: passes each item through stage functions `fn(val, item, index)` concurrently. Stops an item early if a stage returns `nil` from a failed `agent()` call and records per-item failures in the sparse `results.errors` table.
- `phase(title)`: switches the active phase for subsequent agents.
- `log(msg)`: appends a JSON-safe log entry and emits `workflow/log`.
- `args` and `json`: input object and JSON helpers (`json.encode`, `json.decode`, `json.array`, `json.null`).

Example script:

```lua
phase("Analyze")
local reviews = pipeline(args.files, function(file)
  return agent("Inspect " .. file .. " for bugs.", { label = file })
end)
local errors = json.array({})
for i = 1, reviews.n do
  if reviews.errors[i] then
    errors[#errors + 1] = { index = i, error = reviews.errors[i] }
  end
end
return { count = reviews.n, reviews = reviews, errors = errors }
```

## Events, tasks, and session records

- **Live `tasks` dock integration**: runs register with the optional core `tasks` service (`kind = "workflow"`, phase progress, cooperative cancellation) and attach each member under `parent_id = run_id` with `phase`, `subagent_id` binding, live tool progress, and per-member cancellation.
- **Service (`workflows`, `expose = "both"`, `access = "peer"`)**: `workflows:tool_name()` (`host` scope) returns the active registered workflow tool name captured at plugin startup/reload (never an un-reloaded `plugins.workflow.tool_name` option update); `workflows:snapshot()` and `workflows:inspect(run_id)` (`session` scope) return detached read-only run/phase/agent projections for the Web Panel (`panel_id = "runs"`, `slot = "inspector"`, `scope = "session"`); `workflows:list_saved()` (`host` scope) lists discovered saved workflows with `name`, `scope`, `description`, and optional `when_to_use`, `problem` and `shadowed`. Runs include optional `resumable`, `resume_of` and `reused` fields; `result_text` is inspect-only and read lazily from `workflow/run-result`. `snapshot().counts` includes `paused`.
- **Durable history**: on writable non-ephemeral parent sessions, the engine writes serialized monotonic records (`workflow/run-start`, `workflow/agent-start`, `workflow/agent-end`, `workflow/run-end`) and registers a `workflow/run-start` entry renderer so `/resume` reconstructs run summaries (marking unfinished runs `interrupted`). Three more kinds are read only to resume a run: `workflow/run-input` (script, args and working directory), `workflow/agent-value` (the value of a finished agent) and `workflow/run-result` (the result text). Switching sessions cancels active runs for the previous session; they can be resumed later.
- **Bus events**: emits `workflow/changed`, `workflow/started`, `workflow/phase`, `workflow/log`, `workflow/agent-started`, `workflow/agent-completed`, and `workflow/completed` on `ctx.bus` with bus listener isolation.

## Configuration

```lua
mare.plugin("workflow", {
  tool_enabled = false,
  tool_name = "workflow",
  max_result_chars = 50000,
  child_result_chars = 12000,
  child_timeout_ms = 7200000,
  stop_grace_ms = 3000, -- 1..600000 ms
  max_concurrent_agents = 0, -- 0 = default 8
  max_total_agents = 1000,
  max_items_per_call = 4096,
  sync_timeout_ms = 5000,
})
```

Options reference:

- Activation and naming: `tool_enabled` (`false`), `tool_name` (`"workflow"`).
- Execution bounds: `max_result_chars` (`50000`, `1..500000`), `child_result_chars` (`12000`, `1..200000`), `child_timeout_ms` (`7200000`), `stop_grace_ms` (`3000`, `1..600000`), `max_concurrent_agents` (`0` = auto), `max_total_agents` (`1000`), `max_items_per_call` (`4096`), `sync_timeout_ms` (`5000`).
- Inspector Web Panel (`[web]`): `panel_id = "runs"`, `slot = "inspector"`, `scope = "session"` (serves `dist/index.html` with `web-build.json`, powered by `workflows:snapshot()` and `workflows:inspect(run_id)`).
