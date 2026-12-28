# team news

## 1.2.0

- Remove a deleted session's shared board mirror (`<state>/team/<session_id>.json` and its lock).

## 1.1.4

- Report `active` and `stale` lease counts instead of `in_progress`, rebuild bundled web panel, and remove dead `maps` helper (`#193`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Clear stale `task.result` when reopening tasks, emit confirmation notices for `/team widget on|off`, fix `local _` scoping in `reconcile_locked`, and sync panel-sdk v2.
- Raise `requires` floor to `>=1.1.1`.

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot/projection RPC support and remove unsupported `lease_ms` schema bounds.
- Preserve journal operations across mirror restores and harden snapshot stamp reuse.

## 1.0.0

- Initial release of `team` with a shared multi-agent DAG task board, exclusive owner leases, durable session records, cross-VM shared board sync, `/team`, and the `team` service.
