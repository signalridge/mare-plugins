# external-agents

Lets the model hand a self-contained task to another coding agent installed on your machine. Supports Codex (`delegate_codex`) and Claude Code (`delegate_claude`): each tool starts the vendor CLI, runs one turn in your workspace with approvals and questions bridged into mare, and returns its final answer.

```
delegate_codex{ prompt = "...", description = "fix flaky test" }
delegate_claude{ prompt = "...", description = "review parser" }
```

While the agent works, the tool card shows its latest messages, the commands it runs with their exit codes or status, and the files it changes. The finished card shows the outcome, the model if one was set, the permission mode the run started under, and the tokens the vendor reports.

The result ends with one line naming the outcome, the run, the vendor session (`codex resume <session>` opens a Codex one) and the files the agent reports as changed.

## Setup

Install the CLI you want to use and sign in:

- **Codex**: `0.181.0` or later, then run `codex login`.
- **Claude Code**: `2.1.314` or later, then run `claude auth login`.

Each tool appears when its command is found on `PATH`; enabling the plugin is the only opt-in. The first delegation checks the CLI's version and sign-in, and says what to fix when it cannot be used.

`/external-agents` lists the configured agents with their state (ready with the CLI version, not installed, sign-in needed, misconfigured, unsupported version, not responding) and shows how to fix one that is not ready. A check that passed is reused until a delegation to that agent fails or the plugin is reloaded; one that failed is repeated each time.

Older Codex versions are refused because they record a project as trusted in your Codex config when another program starts a writable session in it. From 0.181.0 on, Codex refuses instead: open the project in Codex once and choose whether to trust it.

Older Claude Code versions are refused because versions before `2.1.314` can still apply auto-mode rules or saved permission consents from settings files excluded with `--setting-sources` (and earlier `2.1.x` releases lacked `sandbox.failIfUnavailable`, `denyWrite` covering the working directory on Linux, or `--setting-sources` scoping sandbox filesystem settings).

## Configuration

```lua
mare.plugin("external-agents", {
  agents = {
    codex = { model = "gpt-5.5" },
    claude = { env_include = { "ANTHROPIC_API_KEY" } },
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
| `driver` | `"codex"` or `"claude-code"`. Required for an id other than `codex` or `claude`. |
| `command` | Executable: a name on `PATH`, or a path. Required for an id other than `codex` or `claude`. |
| `label` | Display name. |
| `description` | When to use this agent; appended to the tool description. |
| `model` | Vendor model id. Omitted: the vendor's own default. |
| `env` | Environment variables to set. |
| `env_include` | Credential variables to pass through, for example `{ "OPENAI_API_KEY" }` or `{ "ANTHROPIC_API_KEY" }`. mare removes credential-shaped variables otherwise. |
| `enabled` | `false` hides the agent. |
| `native_settings` | `true` lets the vendor's own settings apply instead of mare's isolation (Claude Code omits `--setting-sources user` and `--strict-mcp-config`, so vendor allow rules may approve without asking mare). Default `false`. |

## Permissions

A delegation runs outside mare's sandbox, under the vendor CLI's own. mare asks before each one, like for any unconfined tool; a headless run needs a rule that allows `delegate_<id>`. The vendor sandbox follows mare's mode when the delegation starts:

| mare mode | Codex sandbox | Claude Code flags and `--settings` |
| --- | --- | --- |
| `read-only` | read-only, no network | `--permission-mode default`; deny `Write`/`Edit`/`MultiEdit`/`NotebookEdit` plus `Read(//...)` and `Read(//.../**)` for each `deny_read` path; sandbox enabled with `autoAllowBashIfSandboxed: false`, `allowUnsandboxedCommands: false`, `failIfUnavailable: true`, `denyWrite` = workspace dirs, `denyRead` = policy `deny_read` |
| `auto` | writes to the same roots as mare; network only when mare's is fully open | `--permission-mode default`; deny `Read(//...)` and `Read(//.../**)` for each `deny_read` path; sandbox enabled with `autoAllowBashIfSandboxed: true`, `allowUnsandboxedCommands: false`, `failIfUnavailable: true`, `denyWrite` = `.git`, `.mare`, `.agents`, `.claude` in every workspace dir, `denyRead` = policy `deny_read` |
| `full-access` | none | `--permission-mode bypassPermissions --allow-dangerously-skip-permissions` |

Extra workspace directories beyond `cwd` are passed to Claude Code with `--add-dir`. Unless `native_settings = true`, Claude Code also runs with `--setting-sources user --strict-mcp-config`; `--disable-slash-commands` is always passed.

- Under `read-only` and `auto`, Codex uses `on-request` and Claude Code uses `--permission-prompt-tool stdio`: approval requests go through mare's `external_agent` approval category as single-use decisions (`allow`, `deny`, or `abort`; never session or rule amendments, and never `updatedPermissions`).
- For Claude Code under `auto`, file-write tool requests (`Write`, `Edit`, `MultiEdit`, `NotebookEdit`) are auto-allowed without a dialog only when the target path (and `blocked_path`, when given) canonicalizes with its missing tail kept, lies strictly inside `run.roots`, and has a first segment below every containing root and workspace dir other than `.git`, `.mare`, `.agents`, and `.claude`. Dangling symlinks, escapes, and protected paths reach the approval dialog. Under `read-only`, file-write tool requests are denied without a dialog. Under `read-only` and `auto`, `Read`, `Grep`, and `Glob` permission requests for a path inside `deny_read` are also denied without a dialog.
- When mare approves a Claude Code request outside `full-access`, `dangerouslyDisableSandbox` is stripped from `updatedInput`.
- A deny reason is sent back to Codex via `turn/steer` and to Claude Code in the deny message of the `control_response`. Opaque or unsupported shapes, closed or timed-out prompts, and requests under approval policy `never` fail closed as denials. Unsupported Claude Code control request subtypes are answered with an error and fail the run.
- Non-secret questions (Codex `requestUserInput`, Claude Code `AskUserQuestion`) go through mare's question dialog; secret questions and questions under approval policy `never` or without a UI are declined.
- Under `full-access`, Codex uses `never` and Claude Code uses `bypassPermissions`.
- The working directory must be inside the workspace, and writable under `auto`.
- Narrowing the mode, or turning the network off, stops a running delegation. Widening it does not change a running one.
- Cancelling the call, switching sessions or unloading the plugin stops the vendor process and everything it started.

### Project `CLAUDE.md` under `--setting-sources user`

The official Claude Agent SDK documentation states: "To load CLAUDE.md project instructions, include `"project"` in `settingSources`." Excluding `project` and `local` therefore skips project-level `CLAUDE.md`, nested `.claude/rules/*.md` (fixed in Claude Code `2.1.211`), and `CLAUDE.local.md`. **Not verified with a live `claude` run here** (specs use a scripted fake CLI).

## Limits

- mare's built-in credential deny-read list, including mare's own `auth.json`, is not exposed to plugins and is not passed on to Codex or Claude Code. For Claude Code, policy `deny_read` entries are forwarded both to `sandbox.filesystem.denyRead` (commands) and as `Read(//...)` / `Read(//.../**)` deny rules (Claude's built-in file tools, which the Claude Code docs describe as best effort). Claude Code's own sandbox also masks saved SSH and cloud logins by default.
- Commands that your own Claude user settings list in `sandbox.excludedCommands` run outside Claude's sandbox, after asking.
- Under `auto`, Codex keeps `.git`, `.agents` and `.codex` read-only but not `.mare`. A change Codex reports there shows up in the result's list of changed files. Claude Code's `auto` mapping explicitly adds `.git`, `.mare`, `.agents`, and `.claude` to `denyWrite`.
- Codex loads its own user configuration, MCP servers included. Claude Code loads your `user` setting source (excluding `project` and `local`) unless `native_settings = true`.
- Tokens are billed to your vendor account and are not part of mare's `/usage`.
- One turn per delegation: there is no way yet to continue a session or run it in the background.
