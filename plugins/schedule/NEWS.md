# schedule news

## 1.2.0

- Keep `/loop` tasks in the session: they come back after a restart, `-c`, `/resume` or `/reload` of the same session until they expire or are stopped, and one that became overdue meanwhile runs once. Forks still start without them.
- Remove the durable tasks that target a session when that session is deleted; before, they stayed `active` in every list, never fired, and could not be edited or deleted from another session.

## 1.1.4

- Keep queued user input on `/loop` stop, retry busy-rejected due tasks with a bounded timer and settle/compact hooks, and map `not_future` to `invalid_schedule` (`#192`).

## 1.1.3

- Coalesce unresolved delivery reservations into a single batch reconciliation pass (`#179`).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Filter panel Pause/Resume actions to the current session, refresh expanded delivery history, and sync panel-sdk v2 without compatibility nonces.
- Enforce session/readonly/ephemeral `store.target` validation on updates/deletes, wrap `/schedule` JSON parse errors, and raise `requires` to `>=1.1.1`.

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with projection and session-scoped `toggle_durable` RPC support.
- Reject `/loop` fixed intervals exceeding the 7-day task lifetime, format `/schedule list` as human-readable lines, and preserve durability across restores.

## 1.0.0

- Initial release of `schedule` with durable `/schedule` definitions, `schedule_*` tools, temporary `/loop` session timers, and the `schedule` service.
