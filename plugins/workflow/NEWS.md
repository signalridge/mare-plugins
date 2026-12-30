# workflow news

## 1.2.0

- Add the saved workflow library: discover `.lua` workflow scripts with long-bracket JSON metadata headers from user, trusted project, and package `workflows/` directories (`user:`, `project:`, `package:` qualifiers), run them by `name` (tool or `/workflow run`), browse them with `/workflow list` and `workflows:list_saved()`, list up to 20 in prompt guidance, and save recorded runs with `/workflow save <name> [run_id] [--project] [--force]` using atomic, symlink-safe writes.
- Add `/workflow resume [run_id]` (with a picker showing phase previews, running as a background job under live policy and refused in plan mode), `/workflow pause [run_id]` (holds back queued agents, drains only already running children and counts only them, records status `paused`, and leaves cancel immediate), a `/workflow status` picker over the 10 latest runs (with an explicit `Close` / `Resume` step for resumable runs and a text fallback when no picker is available), and `resumable`/`resume_of`/`reused`, lazy inspect-only `result_text`, and `paused` status in the `workflows` service and web panel.
- Continue an interrupted, cancelled or failed run by asking the model to resume it (`resume = "<run_id>"`): finished agents are not run again. Resuming a completed run returns its stored result, also after a background job's output is gone. Results and background start messages name the run id, and after a crash the model is told once which runs can be continued. Runs recorded by older versions cannot be resumed.
- `max_concurrent_agents = 0` now means a fixed default of 8 on every platform. It was derived from `/proc/cpuinfo`, so macOS and Windows ran 2 children at a time and Linux used the host CPU count (a 16-core host drops from 14 to 8).
- Split `engine.lua` into focused modules with no behavior change (`#208`).

## 1.1.4

- Disallow `subagent_resume` in workflow children (`#185`), set `approval_policy = "never"` on read-only children (`#186`), and remove dead `record_run` helper (`#193`).

## 1.1.3

- Track retained job buffer bytes incrementally and concatenate lazily on read (`#178`).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Support `agent(prompt, { type = ... })` with read-only `explore`/`plan` ceilings, align deferred tool expansion with Core subagents, and replace custom schema validation with `mare.schema.compile_output`.
- Surface `Invalid arguments` / refusal errors in compact UI views, preserve `false` in `log(false)`, remove redundant fallback defaults, rebuild panel v2, and require `mare >=1.1.1`.

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot and inspection RPC projections.
- Settle foreground `Esc` cancellations cleanly across pending writers, harden background workflow read ceilings, replace invalid `kill` with `jobs.cancel`, and align UTF-8 job buffer reads.

## 1.0.0

- Initial release of `workflow` with deterministic Lua multi-agent workflows inside a bounded sandbox VM, live progress panel, durable session records, and `/workflow`.
