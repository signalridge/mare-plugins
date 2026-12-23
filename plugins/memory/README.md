# memory

Notes the model saves for later sessions — how to build or test a project, a user preference, a decision and its reason — kept apart from `AGENTS.md` in private Mare state, never in the repository. Each new session's system prompt lists them as reference data, not instructions.

## Tools

- `memory` (`side_effect = "write"`, hidden in subagents):
  - `action = "add"`: required `text` (one line, at most 300 characters; whitespace runs are folded); optional `scope` (`"project"` default, or `"user"`). Credential-shaped text is redacted with `mare.text.redact` before it is stored, and the result says `redacted: true`. Saving text that is already stored returns the existing note with `duplicate: true`.
  - `action = "forget"`: required `id`. Returns the deleted note.
  - Every call leaves a one-line notice in the transcript (`Remembered project note [id]: …`, `Forgot …`).
- `memory_list` (read-only): optional `scope` (`"project"`, `"user"`, or `"all"` default). Returns every note with `id`, `scope`, `text`, and `created_at`, newest first.

## Command

- `/memories`: pick a note (grouped by scope) and confirm to forget it. Without an interactive UI it returns the list as text.
- `/memories forget <id>`: forget a note without a dialog.

## Prompt index

- A `memory_notes` section (tag `memory`, order `1600`) lists project notes, then user notes, newest first, within a 6000-byte budget; notes that do not fit are counted (`+N more notes not shown; memory_list shows all`).
- The index is read when the plugin starts and when the session changes. A note saved or forgotten mid-session reaches the prompt from the next session; the tools and `/memories` always read the current store.

## Storage and limits

- `user` notes live in the `mare.state` namespace `memory.user`; `project` notes in `memory.p.<hash>`, keyed by the git worktree root that contains `mare.fs.project_root()` (or `project_root()` itself outside git). Each git worktree has its own project notes.
- Each scope holds at most 200 notes; `add` then fails until a note is forgotten. Nothing is evicted automatically.
- Concurrent sessions never overwrite each other's notes: every write re-reads the store and publishes with `compare_exchange`.
- A store that does not decode is reported by the tools and `/memories` and left untouched; the index omits that scope.
- Known limitation: moving or renaming a project directory detaches its project notes (they stay in state but no longer match).

Injects `tools`, `context`, `commands`, `ui`, and `task`. No options. See [docs/plugins.md](../../docs/plugins.md#memory) for details.
