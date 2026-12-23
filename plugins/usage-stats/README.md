# usage-stats

Token usage and cost across every saved session, by local day, project, and model. Core `/usage` stays the view of the current session; `/stats` adds up the sessions on disk.

## Command

- `/stats`: the last 7 local days (today included), all projects.
- `/stats --days N`: the last `N` local days (`N >= 1`; `1` is today).
- `/stats --all`: all history (cannot be combined with `--days`).
- `/stats --project`: only sessions of the current project (the same Git root); combines with either range.

The overlay shows a summary (sessions, requests, input, output, cache read, cache write, cost) and breakdowns by day (newest first; `--all` lists the latest 30 days), by project, and by model (both by cost, highest first). Through RPC `commands.run` the command returns the same data as a table: `range`, `scope`, `sessions`, `requests`, `subscription_requests`, `tokens`, `cost` (`usd`, `incomplete`, `text`), `days`, `projects`, `models`, `skipped_sessions`, and `skipped_entries`.

## What is counted

- Every indexed session: main sessions, forks, sub-agent sessions, and archived ones. Deleted sessions are gone from disk and no longer count; `--no-session` runs are never saved.
- Each assistant response that carries usage, and each request outside the conversation that the core `usage` plugin records (`usage/side-v1`: compaction summaries, `/btw`, detached attempts).
- A fork copies the entries of its source, so each entry counts once. A fork whose source was deleted still counts what it inherited. A session counts in `sessions` when it has usage in the range, even if a fork or its source already counted that usage.
- Tokens spent on abandoned branches (rewind, `/tree`) count, as in `/usage`.
- Days are local calendar days of the machine running `/stats`.
- Damaged lines are skipped and counted in `skipped_entries`; a session that cannot be read at all is listed in `skipped_sessions` and the rest still count.

## Cost

A provider-reported cost (for example OpenRouter's) is used as is. Other requests are priced with the model's **current** catalog price or the `cost` override in `mare.setup { models = ... }`; past price changes are not replayed, so the total can differ from the bill. A request whose model is no longer configured or has no price makes the cost `unknown` or `(incomplete)`. Subscription requests are shown as `subscription, not billed`.

## Notes

- Sessions are read only when you run `/stats`, never at startup or resume. Nothing is written apart from bringing the session index up to date with the session files.
- With `--days`, files last modified before the range are not opened. `--all` reads every session file, which can take a while with a large history.
- Only usage numbers, model names, and project paths are read; message content is not returned.
