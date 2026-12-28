# goal news

## 1.2.0

- Wait with automatic goal rounds while a background subagent or workflow run is still running, and start the next round once the last one finishes. A notification turn for finished background work no longer resumes a goal the user stopped or resets the audit round count.
- Count uncached input, cache writes and output toward the goal token budget; cache reads are no longer counted.

## 1.1.4

- Remove dead pre-1.1.2 fallback branches and stale state guards (`#193`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Resume auto-continuation of restored active goals across `/reload` and `/reload config` using `mare.app.ready()` and `reload/completed`.
- Drop redundant v1.1.0-guaranteed Core API guards (`mare.g`, `ctx:get("kernel")`, `ctx:spawn`) and raise `requires` to `>=1.1.1`.

## 1.1.0

- Guard `plan_mode` teardown cleanly across reloads, sync `policy.audit`/`policy.update` thresholds dynamically, and preserve journal durability across restores and cancellations.

## 1.0.0

- Initial release of `goal` with persistent session objectives, idle continuation, round and token budgets, completion audits, `/goal`, and the `goals` service.
