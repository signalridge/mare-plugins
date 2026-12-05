# terminals news

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot, inspection, and signal RPC projections.
- Resolve target backend shells/UNC paths cleanly, fix multi-byte UTF-8 buffer reads, keep `enable_run_in_background` metadata consistent, and harden cleanup teardown.

## 1.0.0

- Initial release of `terminals` with persistent interactive PTYs (`bash` and `pwsh` backends), `terminal_*` tools, and the `terminals` service.
