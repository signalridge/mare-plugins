# mare-plugins news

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
