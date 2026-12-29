# schedule

`schedule` stores versioned scheduled task definitions in the public `mare.state` namespace `schedule.tasks`, and provides session-scoped `/loop` timers with a seven-day lifetime. Durable definitions survive restarts. Automatic inbox delivery requires Mare to be running, the target to be the current writable durable session, and core support for `ctx.agent:enqueue` (with `ctx.agent:resume_input` additionally required to resume Plan-mode deferred entries). `delivery_limits()` sets `background_targets_available = false`.

## Commands and tools

- `/schedule create JSON`
- `/schedule list`
- `/schedule view ID`
- `/schedule edit JSON`
- `/schedule pause ID`
- `/schedule resume ID`
- `/schedule run ID`
- `/schedule history ID`
- `/schedule delete ID`
- `/schedule delete-inactive`
- `/schedule limits`
- `/loop [interval] <prompt> | list | pause|resume|stop <id>`

Example `/schedule create` and `/schedule edit` payloads:

```text
/schedule create {"title":"Check build","prompt":"Check the build results","timing":{"kind":"after","after_seconds":120},"target":{"kind":"session","session_id":"CURRENT_SESSION_ID"}}
/schedule edit {"id":"TASK_ID","action":"update","patch":{"title":"Updated build check","active":true},"expected_updated_at":"2026-01-01T00:00:00Z"}
```

Timing objects are always nested under `timing` (top-level `kind` is rejected with `Unknown field: kind`). The seven `/schedule` timing selectors pair `kind` with its value field:

- `kind = "after"` with `after_seconds` (`>= 1`), e.g. `{"kind":"after","after_seconds":120}`
- `kind = "every"` with `every_seconds` (`>= 60`), e.g. `{"kind":"every","every_seconds":60}`
- `kind = "at"` with `at` (ISO-8601 string or `{ "date": "YYYY-MM-DD", "time": "HH:MM[:SS]", "time_zone": "Region/City" }`)
- `kind = "daily"` with `daily` (`{ "time": "HH:MM[:SS]", "time_zone": "Region/City" }`)
- `kind = "weekly"` with `weekly` (`{ "time": "HH:MM[:SS]", "time_zone": "Region/City", "weekdays": [1, 3, 5] }`, ISO weekdays `1..7` Monday..Sunday)
- `kind = "cron"` with `cron` (`{ "expression": "0 9 * * 1-5", "time_zone": "Region/City" }`)
- `kind = "rrule"` with `rrule` (`"DTSTART;TZID=UTC:...\nRRULE:..."`)

Date, timezone, recurrence validation, and occurrence calculations use `mare.time.query`.

Model tools:

- `schedule_create`: requires `title`, `prompt`, `rrule` (`DTSTART` + `RRULE`), and `target` (`"current"`). It does not accept the `/schedule create` timing JSON object as-is.
- `schedule_list`, `schedule_view`, and `schedule_edit`: manage durable definitions (delegated subagents with `mare.agent_id` are rejected with `subagent_session`).
- `schedule_set_next_delay`: requires `task_id`, `revision`, `run_token`, `delay_ms` (`60000..3600000`), and `reason`. Adjusts the next delay for a running adaptive `/loop` task.

`/loop` tasks are kept in the session and come back when the same session is resumed (`-c`, `/resume`, `/reload`), until they expire after seven days or are stopped; forks start without them. Fixed intervals of seven days or longer are rejected because they cannot fire within that lifetime. Durable `/schedule` definitions do not expire after seven days.

- A restored task keeps its ID, prompt, interval, and due time. If its due time passed while Mare was not running, it runs once, however many rounds were missed. A task you interrupted during its round stays paused.
- One notice names the restored tasks; `/loop stop <id>` ends one for good.
- Tasks are restored in interactive, RPC, and ACP sessions, not in one-shot runs (`-p`). They are not saved with `--no-session` or in a read-only session.

## Targets, error codes, and delivery stages

Keep four stages distinct: creating a temporary `/loop`, saving a durable `/schedule` definition, receiving an inbox enqueue receipt, and completing a model turn.

- **Target errors**: `new` and `new_once` targets return `target_runtime_unavailable` without spawning a child agent. A `kind = "session"` target pointing to a non-current, ephemeral, read-only, or unstable session returns `target_unavailable`.
- **Delivery history vs. completion**: Delivery history confirms durable inbox enqueue via `ctx.agent:enqueue` and records the native input ID and prompt snapshot; it does not confirm that the model turn finished running. Deleting a task stops future deliveries without cancelling messages already in the inbox.
- **Immediate runs (`schedule:run` vs. `/schedule run ID`)**: triggers an immediate delivery while keeping future scheduled occurrences intact.
  - The Lua service `schedule:run` returns `{ id, admitted = false, delivery_floor_ends_at = ... }` if invoked inside the minimum delivery floor. When `ctx.agent:enqueue` is absent, internal delivery fails with `delivery_unavailable` and the public `schedule:run` service raises `schedule.schedule_unavailable`. If `ctx.agent:enqueue` is present and only `ctx.agent:resume_input` is absent, enqueue can still succeed and return `admitted = true`.
  - The `/schedule` slash command formats results as human-readable UI notifications and returns `{ status = "completed" }` even when `run` reports `admitted = false` (it returns `{ status = "rejected", reason = ... }` on errors, displaying `delivery_unavailable: ...` or `target_unavailable: ...` in the notification). Callers checking slash-command status should inspect the result rather than assuming `status = "completed"` means the prompt was admitted.
- **Concurrency and unconfirmed receipts**: Concurrent edits use namespace revision CAS (external edits can also pass `expected_updated_at`). If an enqueue attempt ends without a confirmed receipt (an unknown ACK), the task stays paused pending reconciliation instead of retrying blindly and risking duplicate prompts. Storage corruption or an unknown schema version fails closed.

## Plan mode, forks, and scheduler loop

`schedule` follows optional `plan_mode` for both durable schedules and `/loop` timers, running plan checks before and after asynchronous reservation publication. It registers policy voters (`ctx.policy:voter`) on both `agent/input-ready` (to defer queued schedule entries if Plan mode turns on before consumption, resuming via `ctx.agent:resume_input` once Plan mode exits) and `agent/step-ready` (to block model steps if Plan mode toggles between input readiness and step start).

Forking a session clears `/loop` tasks and leaves durable definitions pointing at the source session unchanged. Deleting a session removes the durable definitions that target it, because no other session can deliver, edit or delete them. If the source session had active `/loop` entries or non-ended durable tasks targeting it, `schedule` emits a non-waking `agent:notify(..., { wake = false })` reminder in the fork. `schedule_create` also guides approximate recurring schedules toward off-peak minutes instead of `0` or `30`.

The provider-owned coroutine wakes on a single next-due `mare.task.sleep` timer or change token, batches due recurring tasks for the same target, drains non-waking `[SCHEDULE CHANGE]` notices before teardown, reconciles unconfirmed receipts, and summarizes coalesced missed runs. Background runtime support (`new`, `new_once`, unloaded session targeting, and archive cleanup) depends on external core background runtime support.

## Service (`schedule`) and Web Panel

- **`expose = "lua"`**: `create`, `submit`, `create_durable`, `edit`, `delete_inactive`, and `run`.
- **`expose = "both"`**: `list`, `control`, `snapshot`, and `toggle_durable` (`scope = "session"`, with `control`/`toggle_durable` at `access = "primary"`), plus host-scoped read queries `list_durable`, `view`, `history`, and `delivery_limits` (`access = "peer"`), used by the co-located Web Panel (`panel_id = "overview"`, `slot = "inspector"`, `scope = "session"`).
