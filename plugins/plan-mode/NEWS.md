# plan-mode news

## 1.2.0

- Send the plan-mode policy as a context notice when plan mode turns on (again after compaction while it stays on) and a short notice when it ends, instead of a system prompt section that came and went and invalidated the provider's prompt cache for the whole conversation.

## 1.1.4

- Gate `subagent_resume` alongside `subagent` in read-only plan mode (`#185`) and fix the fresh-session approval label (`#193`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Block `subagent_cancel` under the plan-mode tool gate, omit oversized review bodies on `40x10` viewports, align `render` content-block handling, and require `mare >=1.1.1`.

## 1.1.0

- Gate `todo_write` cleanly under plan mode, align `workflow.tool_name` option subscriptions, and preserve externally owned scoped effort settings.

## 1.0.0

- Initial release of `plan-mode` with `/plan`, `exit_plan_mode`, enforcing local-write gating, scoped reasoning effort, and the `plan_mode` service.
