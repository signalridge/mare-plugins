# todo

Whole-list session task checklists with diff tracking, a collapsible `above-editor` progress widget (expanded by default), and `plan-mode` write protection.

## Command

- `/todos [expand|collapse|toggle]`: expand, collapse, or toggle the todo progress widget.

## Tool

- `todo_write`:
  - Required: `todos` (complete array replacing any previous list; pass `[]` to clear). Each entry requires `content` (`string`) and `status` (`"pending" | "in_progress" | "completed"`).
  - Optional: `explanation` (`string`).
  - Rejects writes in child sessions (`tool_context_unavailable`), read-only sessions (`readonly_session`), or when blocked by the `plan-mode` gate while `plan_mode` is active with `enforce = true` (`todo_write` is excluded from plan mode unless `enforce = false` or listed in `allow_tools`).
  - **Model view**: the checklist is not in the system prompt. The model sees it in the `todo_write` result; a context notice repeats it only when no result is in view (after compaction) or says the list was reset.
  - **Per-turn lifecycle**: checklists are scoped to the current user turn and reset automatically when a new user prompt starts (`turn/started` when `trigger` is neither `"continue"` nor `"notification"`, protected by a `request/ready` policy voter). Continuing turns and notifications preserve the checklist.

## Service (`todo`) and Web Panel

- **Service (`todo`, `expose = "both"`, `access = "peer"`, `session` scope)**: `snapshot()`.
- **Web Panel (`[web]`)**: `panel_id = "checklist"` (`slot = "inspector"`, `scope = "session"`, entry `dist/index.html` with `web-build.json`).

## Configuration

```lua
mare.plugin("todo", {
  allow_parallel_in_progress = false, -- allow more than one in_progress item at once
})
```

See [docs/plugins.md](../../docs/plugins.md#todo) for full details.
