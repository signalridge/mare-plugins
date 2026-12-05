# workflow news

## 1.1.0

- Add co-located official web panel (`dist/` + `mare.panel/1`) with snapshot and inspection RPC projections.
- Settle foreground `Esc` cancellations cleanly across pending writers, harden background workflow read ceilings, replace invalid `kill` with `jobs.cancel`, and align UTF-8 job buffer reads.

## 1.0.0

- Initial release of `workflow` with deterministic Lua multi-agent workflows inside a bounded sandbox VM, live progress panel, durable session records, and `/workflow`.
