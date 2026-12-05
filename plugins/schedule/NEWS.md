# schedule news

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with projection and session-scoped `toggle_durable` RPC support.
- Reject `/loop` fixed intervals exceeding the 7-day task lifetime, format `/schedule list` as human-readable lines, and preserve durability across restores.

## 1.0.0

- Initial release of `schedule` with durable `/schedule` definitions, `schedule_*` tools, temporary `/loop` session timers, and the `schedule` service.
