# external-agents

Lets the model hand a self-contained task to another coding agent installed on your machine. Supports Codex (`delegate_codex`), Claude Code (`delegate_claude`), Gemini CLI (`delegate_gemini`), and any ACP v1 agent (`delegate_<id>`): each tool starts the vendor CLI, runs one turn in your workspace with approvals bridged into mare, and returns its final answer.

```
delegate_codex{ prompt = "...", description = "fix flaky test" }
delegate_claude{ prompt = "...", description = "review parser" }
delegate_gemini{ prompt = "...", description = "summarize module" }
```

While the agent works, the tool card shows its latest messages, the commands it runs with their exit codes or status, and the files it changes. The finished card shows the outcome, the model if one was set, the permission mode the run started under, and the tokens the vendor reports.

The result ends with one line naming the outcome, the run, the vendor session (`codex resume <session>` opens a Codex one) and the files the agent reports as changed.

## Setup

Install the CLI you want to use and sign in:

- **Codex**: `0.181.0` or later, then run `codex login`.
- **Claude Code**: `2.1.314` or later, then run `claude auth login`.
- **Gemini CLI**: `0.30.0` or later (`--policy` was added in `0.30.0`), signed in with your Gemini CLI auth method.
- **Any ACP v1 agent**: configure `driver = "acp"`, `command`, `args`, and (to use it from read-only sessions) `modes.read_only`.

Each tool appears when its command is found on `PATH`; enabling the plugin is the only opt-in. On Mare versions that expose `mare.target`, each `delegate_<id>` tool declares `target = "local"` and is hidden in sessions bound to a remote execution environment. The first delegation checks the CLI's version (and sign-in for Codex and Claude Code), and says what to fix when it cannot be used. For ACP agents, the check runs `initialize` (and `--version` for the Gemini preset) only; it does not verify sign-in until the first session runs.

`/external-agents` lists the configured agents with their state (ready with the CLI version when reported, not installed, sign-in needed, misconfigured, unsupported version, not responding) and shows how to fix one that is not ready. A check that passed is reused until a delegation to that agent fails or the plugin is reloaded; one that failed is repeated each time.

Older Codex versions are refused because they record a project as trusted in your Codex config when another program starts a writable session in it. From 0.181.0 on, Codex refuses instead: open the project in Codex once and choose whether to trust it.

Older Claude Code versions are refused because versions before `2.1.314` can still apply auto-mode rules or saved permission consents from settings files excluded with `--setting-sources` (and earlier `2.1.x` releases lacked `sandbox.failIfUnavailable`, `denyWrite` covering the working directory on Linux, or `--setting-sources` scoping sandbox filesystem settings).

Older Gemini CLI versions are refused because `--policy` (used to write the read-only TOML policy file) was added in `0.30.0`.

## Configuration

```lua
mare.plugin("external-agents", {
  agents = {
    codex = { model = "gpt-5.5" },
    claude = { env_include = { "ANTHROPIC_API_KEY" } },
    gemini = { enabled = false },
    ["codex-work"] = {
      driver = "codex",
      command = "codex",
      label = "Codex (work)",
      env = { CODEX_HOME = "/path/to/codex-home" },
    },
    -- Unverified example: check the CLI's ACP subcommand and mode ids before enabling.
    kimi = {
      driver = "acp",
      command = "kimi",
      args = { "acp" },
      label = "Kimi Code",
      modes = { read_only = "<mode id>" },
    },
  },
})
```

Each entry becomes a `delegate_<id>` tool.

| Field | Meaning |
| --- | --- |
| `driver` | `"codex"`, `"claude-code"`, or `"acp"`. Required for an id other than `codex`, `claude`, or `gemini`. |
| `command` | Executable: a name on `PATH`, or a path. Required for an id other than `codex`, `claude`, or `gemini`. |
| `args` | Arguments for an ACP agent (`driver = "acp"` only). Setting `args` on `gemini` replaces the Gemini preset flags. |
| `modes` | `{ read_only?, auto?, full_access? }` ACP mode ids sent with `session/set_mode` (`driver = "acp"` only). A user-defined ACP agent without `modes.read_only` is refused before spawn when run from a read-only session. |
| `label` | Display name. |
| `description` | When to use this agent; appended to the tool description. |
| `model` | Vendor model id. Omitted: the vendor's own default. |
| `env` | Environment variables to set. |
| `env_include` | Credential variables to pass through, for example `{ "OPENAI_API_KEY" }` or `{ "ANTHROPIC_API_KEY" }`. mare removes credential-shaped variables otherwise. |
| `enabled` | `false` hides the agent. |
| `native_settings` | `true` lets the vendor's own settings apply instead of mare's isolation (Claude Code omits `--setting-sources user` and `--strict-mcp-config`; Gemini CLI omits `--allowed-mcp-server-names` and `--extensions`, while keeping `--approval-mode` and `--policy` under `read-only`). Default `false`. |

## Permissions

A delegation runs outside mare's sandbox, under the vendor CLI's own. mare asks before each one, like for any unconfined tool; a headless run needs a rule that allows `delegate_<id>`. The vendor sandbox follows mare's mode when the delegation starts:

| mare mode | Codex sandbox | Claude Code flags and `--settings` | ACP generic / Gemini preset |
| --- | --- | --- | --- |
| `read-only` | read-only, no network | `--permission-mode default`; deny `Write`/`Edit`/`MultiEdit`/`NotebookEdit` plus `Read(//...)` and `Read(//.../**)` for each `deny_read` path; sandbox enabled with `autoAllowBashIfSandboxed: false`, `allowUnsandboxedCommands: false`, `failIfUnavailable: true`, `denyWrite` = workspace dirs, `denyRead` = policy `deny_read` | Bridge denies `edit`, `delete`, `move`, and `switch_mode` asks with `reject_once` and no dialog; agent-initiated mode changes stop the run with `external_agent.permissions_changed`. Gemini preset: `--acp --approval-mode default` with a temporary read-only TOML `--policy` file (denies `write_file`, `replace`, mode/agent tools, and MCP tools; asks for `run_shell_command` and `web_fetch`). User-defined ACP agents require `modes.read_only`, which must be advertised by the agent and accepted by `session/set_mode`. |
| `auto` | writes to the same roots as mare; network only when mare's is fully open | `--permission-mode default`; deny `Read(//...)` and `Read(//.../**)` for each `deny_read` path; sandbox enabled with `autoAllowBashIfSandboxed: true`, `allowUnsandboxedCommands: false`, `failIfUnavailable: true`, `denyWrite` = `.git`, `.mare`, `.agents`, `.claude` in every workspace dir, `denyRead` = policy `deny_read` | Gemini preset: `--acp --approval-mode default` (writes and shell ask, bridged). User-defined ACP agents switch to `modes.auto` when configured. |
| `full-access` | none | `--permission-mode bypassPermissions --allow-dangerously-skip-permissions` | Gemini preset: `--acp --approval-mode yolo`. User-defined ACP agents switch to `modes.full_access` when configured. |

Extra workspace directories beyond `cwd` are passed to Claude Code with `--add-dir`. Unless `native_settings = true`, Claude Code also runs with `--setting-sources user --strict-mcp-config` (`--disable-slash-commands` is always passed), and the Gemini preset passes `--allowed-mcp-server-names __mare_disabled__ --extensions __mare_disabled__`.

- Under `read-only` and `auto`, Codex uses `on-request`, Claude Code uses `--permission-prompt-tool stdio`, and ACP uses `session/request_permission`: approval requests go through mare's `external_agent` approval category as single-use decisions (`allow`, `deny`, or `abort`; never session or rule amendments, never `updatedPermissions`, and never ACP `allow_always`). An ACP request that offers no `allow_once` option is denied without a dialog.
- For Claude Code under `auto`, file-write tool requests (`Write`, `Edit`, `MultiEdit`, `NotebookEdit`) are auto-allowed without a dialog only when the target path (and `blocked_path`, when given) canonicalizes with its missing tail kept, lies strictly inside `run.roots`, and has a first segment below every containing root and workspace dir other than `.git`, `.mare`, `.agents`, and `.claude`. Dangling symlinks, escapes, and protected paths reach the approval dialog. Under `read-only`, file-write tool requests are denied without a dialog. Under `read-only` and `auto`, `Read`, `Grep`, and `Glob` permission requests for a path inside `deny_read` are also denied without a dialog.
- For ACP under `read-only` and `auto`, any `session/request_permission` whose visible paths (`locations[].path`, diff `content[].path`, or `rawInput` path fields) fall inside policy `deny_read` is denied without a dialog.
- When mare approves a Claude Code request outside `full-access`, `dangerouslyDisableSandbox` is stripped from `updatedInput`.
- A deny reason is sent back to Codex via `turn/steer` and to Claude Code in the deny message of the `control_response`. ACP v1 has no mid-turn deny-reason channel, so the follow-up reason prompt is skipped for ACP agents. Opaque or unsupported shapes, closed or timed-out prompts, and requests under approval policy `never` fail closed as denials. Unsupported Codex/Claude/ACP server requests fail the run with `external_agent.protocol_error`.
- Non-secret questions (Codex `requestUserInput`, Claude Code `AskUserQuestion`) go through mare's question dialog; secret questions and questions under approval policy `never` or without a UI are declined.
- Under `full-access`, Codex uses `never`, Claude Code uses `bypassPermissions`, and the Gemini preset uses `yolo`.
- The working directory must be inside the workspace, and writable under `auto`.
- Narrowing the mode, or turning the network off, stops a running delegation. Widening it does not change a running one.
- Cancelling the call, switching sessions or unloading the plugin stops the vendor process and everything it started.

### Project `CLAUDE.md` under `--setting-sources user`

The official Claude Agent SDK documentation states: "To load CLAUDE.md project instructions, include `"project"` in `settingSources`." Excluding `project` and `local` therefore skips project-level `CLAUDE.md`, nested `.claude/rules/*.md` (fixed in Claude Code `2.1.211`), and `CLAUDE.local.md`. **Not verified with a live `claude` run here** (specs use a scripted fake CLI).

## Background runs and continuation

Pass `background = true` to run a delegation in the background through mare's `jobs` service (job kind `external`, visible in `/jobs`, the jobs widget, and `/agents`). You receive a completion notice when it ends, with the final answer block written last so it stays in `job_output` and in the notice (including when the run fails or is stopped after producing a partial answer).

- Read progress with `job_output`: while the run works it shows commands and changed files; the agent's text appears only at the end. Retained activity text is bounded to 64 KiB (oldest lines are dropped with a count while the final result is kept intact).
- Steer a live Codex (`turn/steer`) or Claude Code (`stream-json` user message) run with `job_write`. A message that reaches Claude Code after its last step may stay unanswered. ACP agents cannot be steered and omit the `job_write` hint from the start message. `job_write` refuses steers before the turn exists, after the run ends, or after the session sandbox policy changes.
- Narrowing permissions, turning the network off, switching sessions, reloading/unloading the plugin, quitting mare, or calling `job_kill` stops the run and reaps its entire process tree.
- Requires the `jobs` service; if `jobs` is unavailable, `background = true` fails with `external_agent.unsupported`.

Pass `session = "<vendor session id or run id>"` to continue an earlier run of the same agent in the same mare session (the result trailer prints both ids, so `run_id` still works after compaction):

- Session records (`external-agents/run`) store metadata only (`run_id`, `agent`, `owner_session`, `vendor_session`, `cwd`, `description`, `status`, timestamps) — never prompts or answers. Older sessions without records continue to work normally.
- When `cwd` is omitted, a resumed run reuses the recorded working directory (checked under the current policy); an explicit `cwd` overrides it.
- A resumed run always uses the **current** permission mode, sandbox mapping, and working directory check, never the first run's.
- Only the owning mare session can continue a run: a fork (which gets a new session id), another mare session, another agent's run, or an invalid/option-like session id is refused before any vendor process starts. When lookup fails, the error lists the last 3 resumable runs for that agent in this session.
- Drivers resume via Codex `thread/resume`, Claude Code `--resume <id>`, or ACP `session/load` (only when `agentCapabilities.loadSession` is advertised; otherwise `external_agent.unsupported`). Codex and ACP fail closed before sending the prompt if the vendor answers with a different session id. Claude Code reports its session with its first output (which can be after the prompt was sent); a run whose `initialize` response or `system/init`/`result` reports another session is ended immediately.
- A vendor session that is already active cannot be continued a second time (`external_agent.already_running`).

## Limits

- mare's built-in credential deny-read list, including mare's own `auth.json`, is not exposed to plugins and is not passed on to Codex, Claude Code, or ACP agents. For Claude Code, policy `deny_read` entries are forwarded both to `sandbox.filesystem.denyRead` (commands) and as `Read(//...)` / `Read(//.../**)` deny rules (best effort). For ACP agents, policy `deny_read` is checked only on paths the agent exposes in `session/request_permission` (`locations`, diff `content`, and `rawInput` path fields); mare does **not** confine ACP agents with an OS sandbox, so reads performed without asking permission, shell commands whose command string touches denied paths, and tools that omit paths are **not** blocked by mare.
- For the Gemini preset, `--policy` writes user-tier TOML rules. If the host has admin-tier policies under `/etc/gemini-cli/policies` (Linux), `/Library/Application Support/GeminiCli/policies` (macOS), or `C:\ProgramData\gemini-cli\policies` (Windows), Gemini CLI gives those admin-tier precedence over `--policy`. Also, Gemini CLI has no OS sandbox mapping from mare's `roots` or `network` fields.
- ACP `session/prompt` runs without `fs` or `terminal` client capabilities, so the agent uses its own tools. ACP `probe` runs `initialize` (and `--version` for the Gemini preset) only; it does not check sign-in.
- Commands that your own Claude user settings list in `sandbox.excludedCommands` run outside Claude's sandbox, after asking.
- Under `auto`, Codex keeps `.git`, `.agents` and `.codex` read-only but not `.mare`. A change Codex reports there shows up in the result's list of changed files. Claude Code's `auto` mapping explicitly adds `.git`, `.mare`, `.agents`, and `.claude` to `denyWrite`.
- Codex loads its own user configuration, MCP servers included. Claude Code loads your `user` setting source (excluding `project` and `local`) unless `native_settings = true`.
- Tokens are billed to your vendor account and are not part of mare's `/usage`.
