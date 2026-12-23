# budget

Spend caps for unattended runs. Once a cap is reached, the next model step is refused and the run fails with `budget cap reached: …`. New subagents are refused and running ones are cancelled. All caps are off by default.

## Configuration

```lua
mare.plugin("budget", {
  max_run_cost_usd = nil,     -- USD this run (one turn) may cost
  max_run_tokens = nil,       -- tokens this run may use
  max_session_cost_usd = nil, -- USD this session may cost
  max_session_tokens = nil,   -- tokens this session may use
})
```

Set a cap for one invocation with `--set`:

```sh
mare -p --set plugins.budget.max_run_cost_usd=2 --set plugins.budget.max_run_tokens=2000000 "Fix the failing tests"
```

Caps are read on every check, so a cap raised while a session is open applies to the next step.

## What counts

- **Session**: the `usage` service's totals for the session (conversation requests, retried and replaced attempts, compaction summaries and other side requests), plus the spend of every subagent that finished in it. Subagent spend is saved in the session (`budget/child-v1` records), so a resumed session keeps it. A new session starts from zero.
- **Run**: what the session spent since the turn's first model step, plus the subagents that finished during it.
- **Tokens**: input + output + cache reads + cache writes, the same count `goal` uses.

A step is refused once `spent >= cap`.

## When a cap is reached

- The next model step is refused, including continuations from `goal`, `schedule`, `hooks` and other plugins, because all of them pass `agent/step-ready`. The run fails with the reason, for example `budget cap reached: run cost $2.0312 of $2.0000 (plugins.budget.max_run_cost_usd)`. A session resumed past its session cap is refused before its first request.
- Headless (`-p`, `--json`): the reason goes to stderr and `settled.error`. The run exits with code 4 and `settled.reason = "limit"`, like `--max-turns`.
- TUI: the turn fails and a notification shows the reason.
- `subagent` and `subagent_resume` calls are refused. Running subagents of the session are cancelled when a step is refused and when a finishing subagent pushes the spend past a cap. A subagent started some other way, for example by a workflow, is cancelled as it starts.

## Limits

- **Overshoot**: a step that was admitted runs to the end, including its streaming, its provider retries and its tool calls. Spend can exceed a cap by up to one step's cost (times its retries).
- **Unknown prices**: a model without a price adds nothing to the cost, so the cost caps undercount it. Subscription requests cost 0. For unattended runs, set a token cap as well.
- **Subagents**: a running subagent's spend is counted in the parent only when it finishes. Each subagent's VM loads this package with the parent's caps and is held to them on its own spend, so a tree can spend up to the parent's cap plus one cap per concurrent subagent. The usage a subagent reports covers its conversation messages, not its own retries, side requests or nested subagents.
- **Install as a user package** for unattended runs. A subagent that runs in another project's directory loads that project's packages, so a project-installed `budget` is absent there. A plugin that starts a subagent with its own `config` can change the subagent's caps. A cap raised in the parent does not reach subagents that are already running.
- If the package is not loaded (not installed, failed to apply, `--clean`), no cap applies. A voter error is a deny, so a broken package refuses every step instead.

## Requirements

Injects `usage` and `policy`; follows optional `session` and `subagent`. See [docs/plugins.md](../../docs/plugins.md#budget).
