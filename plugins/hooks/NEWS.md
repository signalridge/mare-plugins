# hooks news

## 1.1.0

- Declare the `task` service dependency in `inject` so background hook spawns resolve cleanly on Mare 1.1.0+.
- Drain async hooks before cancellation, account for separator bytes against prompt context budgets, precompile matchers, and fail closed on unsupported hook types.

## 1.0.0

- Initial release of `hooks` supporting sync and bounded async Claude Code and Codex command hooks across 9 lifecycle events plus `notify`, SHA-256 trust prompts, and `/hooks`.
