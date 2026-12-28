# todo news

## 1.2.0

- Take the live checklist out of the system prompt, where every `todo_write` invalidated the provider's prompt cache for the whole conversation. The model sees the list in the `todo_write` result; a context notice repeats it only when no result is in view (after compaction) or reports a reset list.

## 1.1.4

- Align bundled plugin version to 1.1.4 (no plugin-specific changes).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Render the todo widget above the editor and expanded by default (`#176`), and raise `requires` to `>=1.1.2`.

## 1.1.1

- Rebuild the official `todo` web panel bundle with panel-sdk v2 and raise `requires` to `>=1.1.1`.

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with session-scoped snapshot RPC projections.
- Govern `todo_write` via `plan-mode` gating and align Paragraph/narrowing contracts.

## 1.0.0

- Initial release of `todo` with whole-list `todo_write` checklists, diff tracking, collapsible `/todos` progress widget, `plan-mode` guard, and the `todo` service.
