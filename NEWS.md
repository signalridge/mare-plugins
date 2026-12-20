# mare-plugins news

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
