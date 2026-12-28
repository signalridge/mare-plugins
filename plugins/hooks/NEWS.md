# hooks news

## 1.2.0

- In a discovered hook file (such as a Claude Code `settings.json`), skip only a matcher group whose matcher the Rust `regex` engine cannot compile (lookaround, backreferences), with a startup warning, instead of blocking every request; explicit `sources` still fail startup.

## 1.1.4

- Cover `powershell`/`PowerShell` under `Bash` aliases and `find` under `Glob` aliases (`#188`), and remove dead literal matcher branch (`#193`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Wire `tool/before` cancellation tokens, deduplicate hooks per `plugin_root`, reject JSON array gate output, and rotate `session_trusted` across `session/changed` and `session/new`.
- Fail closed on missing `mare.state` or SHA-256 support, unify interactive `/hooks` rejection feedback, handle curly quotes / raw non-UTF-8 stderr safely, and require `mare >=1.1.1`.

## 1.1.0

- Declare the `task` service dependency in `inject` so background hook spawns resolve cleanly on Mare 1.1.0+.
- Drain async hooks before cancellation, account for separator bytes against prompt context budgets, precompile matchers, and fail closed on unsupported hook types.

## 1.0.0

- Initial release of `hooks` supporting sync and bounded async Claude Code and Codex command hooks across 9 lifecycle events plus `notify`, SHA-256 trust prompts, and `/hooks`.
