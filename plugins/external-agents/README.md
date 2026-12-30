# external-agents

Lets the model hand a self-contained task to another coding agent installed on your machine. This release supports Codex: `delegate_codex` starts the Codex CLI, runs one turn in your workspace with approvals and questions bridged into mare, and returns its final answer.

```
delegate_codex{ prompt = "...", description = "fix flaky test" }
```

While Codex works, the tool card shows its latest messages, the commands it runs with their exit codes, and the files it changes. The finished card shows the outcome, the model if one was set, the permission mode the run started under, and the tokens Codex reports.

The result ends with one line naming the outcome, the run, the Codex session (`codex resume <session>` opens it) and the files Codex reports as changed.

## Setup

Install the Codex CLI (0.181.0 or later) and run `codex login`. The tool appears when the `codex` command is found; enabling the plugin is the only opt-in. The first delegation checks the CLI's version and sign-in, and says what to fix when it cannot be used.

`/external-agents` lists the configured agents with their state (ready with the CLI version, not installed, sign-in needed, misconfigured, unsupported version, not responding) and shows how to fix one that is not ready. A check that passed is reused until a delegation to that agent fails or the plugin is reloaded; one that failed is repeated each time.

Older Codex versions are refused because they record a project as trusted in your Codex config when another program starts a writable session in it. From 0.181.0 on, Codex refuses instead: open the project in Codex once and choose whether to trust it.

## Configuration

```lua
mare.plugin("external-agents", {
  agents = {
    codex = { model = "gpt-5.5" },
    ["codex-work"] = {
      driver = "codex",
      command = "codex",
      label = "Codex (work)",
      env = { CODEX_HOME = "/path/to/codex-home" },
    },
  },
})
```

Each entry becomes a `delegate_<id>` tool.

| Field | Meaning |
| --- | --- |
| `driver` | `"codex"`. Required for an id other than `codex`. |
| `command` | Executable: a name on `PATH`, or a path. Required for an id other than `codex`. |
| `label` | Display name. |
| `description` | When to use this agent; appended to the tool description. |
| `model` | Vendor model id. Omitted: the vendor's own default. |
| `env` | Environment variables to set. |
| `env_include` | Credential variables to pass through, for example `{ "OPENAI_API_KEY" }`. mare removes credential-shaped variables otherwise. |
| `enabled` | `false` hides the agent. |

## Permissions

A delegation runs outside mare's sandbox, under Codex's own. mare asks before each one, like for any unconfined tool; a headless run needs a rule that allows `delegate_codex`. The Codex sandbox follows mare's mode when the delegation starts:

| mare mode | Codex sandbox |
| --- | --- |
| `read-only` | read-only, no network |
| `auto` | writes to the same roots as mare; network only when mare's is fully open |
| `full-access` | none |

- Under `read-only` and `auto`, Codex uses `on-request`: its approval requests go through mare's `external_agent` approval category as single-use decisions (`allow`, `deny`, or `abort`; never session or rule amendments). A deny reason is sent back to Codex via `turn/steer`. Opaque or unsupported shapes, closed or timed-out prompts, and requests under approval policy `never` fail closed as denials.
- Non-secret Codex questions go through mare's question dialog; secret questions and questions under approval policy `never` or without a UI are declined.
- Under `full-access`, Codex uses `never`.
- The working directory must be inside the workspace, and writable under `auto`.
- Narrowing the mode, or turning the network off, stops a running delegation. Widening it does not change a running one.
- Cancelling the call, switching sessions or unloading the plugin stops the Codex process and everything it started.

## Limits

- mare's credential deny-read list, including mare's own `auth.json`, does not apply to Codex. Codex decides what it reads.
- Under `auto`, Codex keeps `.git`, `.agents` and `.codex` read-only but not `.mare`. A change Codex reports there shows up in the result's list of changed files.
- Codex loads its own user configuration, MCP servers included.
- Tokens are billed to your Codex account and are not part of mare's `/usage`.
- One turn per delegation: there is no way yet to continue a session or run it in the background.
