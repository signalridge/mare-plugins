# terminals news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Align bundled plugin version to 1.1.4 (no plugin-specific changes).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Guard `inferred_idle` / `stdin_read` settlement so background sends do not exit early and switch `op:read()` to sequential `buffer:read_at` with unread-aware `done`.
- Capture actual exit codes in `op:status()`, sync panel-sdk v2, and raise `requires` to `>=1.1.1`.

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot, inspection, and signal RPC projections.
- Resolve target backend shells/UNC paths cleanly, fix multi-byte UTF-8 buffer reads, keep `enable_run_in_background` metadata consistent, and harden cleanup teardown.

## 1.0.0

- Initial release of `terminals` with persistent interactive PTYs (`bash` and `pwsh` backends), `terminal_*` tools, and the `terminals` service.
