# goal news

## 1.2.0

- Opening a session with an active goal (`mare -c`, `mare -r`, `/resume`) no longer starts an unattended goal round at once: the goal waits for a message or `/goal resume`, and the resume prompt now also offers it. `/reload` still keeps a running goal going, and keeps a disarmed one waiting.
- Wait with automatic goal rounds while a background subagent or workflow run is still running, and start the next round once the last one finishes. A notification turn for finished background work no longer resumes a goal the user stopped or resets the audit round count.
- Limit a new or edited goal objective to 4000 characters, since it is resent in every goal turn and goal record; put long task descriptions in a file and reference its path. A longer objective saved earlier still restores, and `/goal budget` and `/goal rounds` keep working on it.
- Count uncached input, cache writes and output toward the goal token budget; cache reads are no longer counted.
- The `goal:state` prompt section keeps only the fixed update policy. The live goal data, whose usage counters changed on every request and invalidated the provider's prompt cache, reaches the model through the goal tool replies, goal-turn prompts and a context notice when those do not show the current goal, lifecycle revision or fault.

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
