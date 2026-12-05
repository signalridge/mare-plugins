# team news

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot/projection RPC support and remove unsupported `lease_ms` schema bounds.
- Preserve journal operations across mirror restores and harden snapshot stamp reuse.

## 1.0.0

- Initial release of `team` with a shared multi-agent DAG task board, exclusive owner leases, durable session records, cross-VM shared board sync, `/team`, and the `team` service.
