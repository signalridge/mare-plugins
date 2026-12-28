# goal

Persistent session goals with idle continuation, round and token budgets, completion audits, and optional reference attachments.

Automatic goal rounds wait while background subagents or workflow runs are still running. A background notification does not resume a goal you stopped.

Opening a session does not continue its active goal by itself: after `mare -c`, `mare -r` or `/resume` the goal waits until you send a message or use `/goal resume` (the TUI offers to resume it). `/reload` keeps a running goal going and a waiting one waiting.

## Command

- `/goal <objective>`: start or replace the active session goal. A new objective has at most 4000 characters; put a long task description in a file and reference its path.
- `/goal status`: show current objective, status, round/token budgets, and elapsed time.
- `/goal pause | resume | clear`: pause, resume, or clear the active goal.
- `/goal edit <objective> | budget <tokens> | rounds <count>`: update goal fields. The token budget counts uncached input, cache writes and output; cache reads are not counted.

## Tools

Mutating tools require an active model turn (`mare.exec.current()`); Lua callers can use the `goals` service directly.

- `get_goal`: no parameters. Returns the current goal, status, budgets, token usage, and elapsed time.
- `create_goal`: required `objective` (`string`, at most 4000 characters; reference long task descriptions by file path); optional `token_budget` (`integer`), `max_goal_rounds` (`integer`).
- `update_goal`: required `status` (`"complete" | "blocked" | "paused"`), `goal_id` (`string`), `revision` (`integer`); `blocked_reason` (`string`, required and nonblank when `status = "blocked"`).

## Lua service (`goals`)

Session-scoped Lua contract (`expose = "lua"`): `get`, `create`, `replace`, `edit`, `pause`, `resume`, `complete`, `block`, and `clear`.

## Configuration

```lua
mare.plugin("goal", {
  default_max_rounds = 256,               -- minimum 1
  blocked_after_consecutive_rounds = 3,   -- minimum 1
  max_token_budget = nil,                 -- optional integer >= 1
})
```

See [docs/plugins.md](../../docs/plugins.md#goal) for full details and `plan_mode` / `agent:enqueue` boundaries.
