# external-agents news

## 1.1.4

- Initial release of `external-agents`: `delegate_codex` hands a self-contained task to the locally installed Codex CLI, runs it under a Codex sandbox mapped from mare's current permission mode, and returns its final answer with the files it reports as changed. Needs Codex 0.181.0 or later.
- Bridge Codex approval requests (single-use `allow`, `deny` with optional reason sent via `turn/steer`, or `abort`) and non-secret user-input questions into mare. Opaque or unsupported requests, secret questions, closed or unavailable dialogs, and approval policy `never` fail closed; open dialogs close when the turn ends, the CLI exits, or Codex sends `serverRequest/resolved`.
