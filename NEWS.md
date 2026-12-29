# mare-plugins news

## 1.2.0

- Add four plugins: `usage-stats` (`/stats` for cross-session usage and cost, `#201`), `memory` (agent-managed project and user notes, `#203`), `otel` (opt-in OTLP/HTTP JSON export of turns, tool calls and usage, `#204`) and `provider-vertex` (Claude and Gemini on Google Vertex AI, `#205`).
- `goal`: automatic rounds wait for running background subagents and workflow runs, background notifications no longer resume a stopped goal or reset its audit, and the token budget no longer counts cache reads.
- `todo`, `plan-mode` and `goal`: live checklist, plan-mode policy and goal data no longer sit in the system prompt, where each change invalidated the provider's prompt cache for the whole conversation; they reach the model through tool results and context notices sent only on a change.
- `hooks`: a discovered matcher group whose matcher mare's regex engine cannot compile is skipped with a warning instead of blocking every request.
- `workflow`: `max_concurrent_agents = 0` is a fixed default of 8 on every platform instead of a `/proc/cpuinfo` count; `engine.lua` is split into focused modules (`#208`).
- `goal`: opening a session with an active goal no longer starts an unattended round; the goal waits for a message or `/goal resume`.
- `team` and `schedule`: deleting a session removes its shared board mirror and the durable tasks that target it.
- `goal`: a new or edited objective is limited to 4000 characters.
- Remove the unused `plugins.toml` migration table (Mare stopped reading it in v1.1.1) and add the shrink-only file-size ratchet to `just lint` (`#208`).
- `workflow`: continue an interrupted, cancelled or failed run with `resume = "<run_id>"` without running its finished agents again; a completed run returns its stored result, and after a crash the model is told once which runs can be continued.
- `schedule`: `/loop` tasks are kept in the session and come back when the same session is resumed, until they expire or are stopped; an overdue one runs once, and forks start without them.
- Add `external-agents`: `delegate_codex` hands a self-contained task to the locally installed Codex CLI and returns its final answer. Needs Codex 0.181.0 or later; older versions are refused because they mark a project as trusted on their own.

## 1.1.4

- Gate `subagent_resume` in `plan-mode` and `workflow` children, and align read-only `workflow` children with Mare's non-interactive `approval_policy = "never"` contract (`#185`, `#186`).
- Retain partial `toolbelt` grep matches on `rg` exit 2 with a bounded stderr warning and deterministic pagination across both complete and truncated captures (`#187`).
- Add `powershell`/`PowerShell` and `find` to `hooks` matcher aliases (`#188`).
- Fix `mermaid` zero-argument zoom invalidation, 200-row modal expansion, UTF-8 summary slicing, ephemeral streaming previews, and deduplicated concurrent artifact promotion (`#189`).
- Bound oversized `session-title` prompt inputs via encoded-size binary search instead of failing (`#190`).
- Preserve queued user input on `schedule` `/loop` stop, retry busy-rejected due tasks on a bounded timer and settle/compaction hooks, and map `not_future` to `invalid_schedule` (`#192`).
- Polish `ask_user_question` CJK wrapping/Esc/draft persistence, `plan-mode` fresh-session label, `team` active/stale lease counts, `session-search` limit forwarding, and remove dead compatibility branches below `>=1.1.2` (`#191`, `#193`).

## 1.1.3

- Track retained `workflow` job buffer bytes incrementally and concatenate lazily on read (`#178`).
- Coalesce unresolved `schedule` delivery reservations into a single batch reconciliation pass (`#179`).

## 1.1.2

- Bump minimum `requires` floor to `>=1.1.2` across the root manifest and all 20 bundled plugins to align with Mare `v1.1.2`.
- Render the `todo` widget above the editor and expanded by default (`#176`).

## 1.1.1

- Raise minimum `requires` floor to `>=1.1.1` across the root manifest and all 20 bundled plugins, removing redundant v1.1.0-guaranteed Core API fallback guards.
- Move `ask_user_question` length and array item bounds into `mare.schema`, enforce `mare.schema.compile_output` in `workflow`, and sync `packages/panel-sdk` with unified v2 panels.
- Fix background idle settlement and sequential `op:read` in `terminals`, `tool/before` cancellation and `plugin_root` deduplication in `hooks`, `/reload` goal continuation in `goal`, and compact/UI error display across plugins.

## 1.1.0

- Align all 20 bundled plugins with Mare 1.1.0 (`v1.1.0`) contracts and strict LuaLS type checking.
- Add co-located official web panels (`dist/` + `mare.panel/1`) and service projections for `schedule`, `team`, `terminals`, `todo`, and `workflow`.
- Declare the missing `task` service inject dependency in `hooks` and fix foreground `Esc` cancellation, journal durability, UTF-8 buffer reads, and background capability isolation across bundled plugins.

## 1.0.0

- Initial public release (v1.0.0).
