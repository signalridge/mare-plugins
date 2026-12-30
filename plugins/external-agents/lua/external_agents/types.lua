---@meta
--- Internal types of the external-agents plugin. It provides no service.

---@alias external_agents.Level "read-only"|"auto"|"full-access"

---@class external_agents.Modes
---@field read_only? string
---@field auto? string
---@field full_access? string

---@class external_agents.Agent one enabled entry of `agents`, merged with its preset
---@field id string
---@field driver "codex"|"claude-code"|"acp"
---@field command string
---@field args? string[]
---@field modes? external_agents.Modes
---@field is_gemini? boolean
---@field label string
---@field description? string
---@field model? string
---@field env? table<string, string>
---@field env_include? string[]
---@field native_settings? boolean
---@field missing? boolean its command was not found, so it has no tool

---@class external_agents.Failure
---@field code string `external_agent.*`
---@field message string

--- What a run inherits from mare's sandbox policy at its start.
---@class external_agents.Confinement
---@field level external_agents.Level
---@field roots string[] writable roots under `auto`
---@field workspace_dirs string[] workspace dirs (primary first)
---@field network boolean fully open network only
---@field deny_read string[]
---@field exclude_tmpdir_env_var? boolean
---@field exclude_slash_tmp? boolean

---@class external_agents.Run: external_agents.Confinement
---@field run_id string
---@field agent string config id
---@field label string
---@field driver "codex"|"claude-code"|"acp"
---@field status "starting"|"running"|"completed"|"failed"|"cancelled"
---@field owner_session string id of the session that started the run
---@field resume_session? string vendor session id to resume for this run
---@field cwd string canonical
---@field description? string
---@field model? string
---@field vendor_session? string Codex thread id or Claude session id
---@field final? string answer text; partial when the run did not complete
---@field changed string[] paths the vendor reported as changed
---@field usage? {input: integer, output: integer, cached: integer}
---@field error? external_agents.Failure
---@field started_at_ms number
---@field ended_at_ms? number

---@class external_agents.Ask
---@field kind "command"|"file_change"|"permissions"|"tool"
---@field summary string
---@field arguments table
---@field command? string
---@field cwd? string
---@field reason? string
---@field supports_reason? boolean false skips the follow-up deny reason input (default true)

--- `progress` feeds the live card. `text` and `thinking` are streamed pieces of item `id`; a `command`
--- is reported whole, once when it starts and once with its `outcome`.
---@class external_agents.Sink
---@field progress fun(kind: "text"|"thinking"|"command", text: string, id: string, outcome?: string)
---@field approval fun(ask: external_agents.Ask, cancel: mare.Token): ("allow"|"deny"|"abort"), string?
---@field question fun(items: mare.UiQuestionItem[], cancel: mare.Token): table<string, mare.UiQuestionAnswer>?
---@field changed fun(path: string)
---@field usage fun(usage: {input: integer, output: integer, cached: integer})
---@field session? fun(session_id: string)

--- One vendor protocol. Drivers run in the supervisor and start processes only through `spawn`; they
--- raise `external_agents.Failure`.
---@class external_agents.Driver
---@field can_steer? boolean whether live runs accept follow-up instructions via `steer`
---@field probe async fun(agent: external_agents.Agent, spawn: fun(args: string[], extra_env?: table<string, string>): mare.Process): string? the CLI's version
---@field open async fun(agent: external_agents.Agent, spawn: fun(args: string[], extra_env?: table<string, string>): mare.Process): external_agents.Connection

---@class external_agents.Connection
---@field start_thread async fun(self: external_agents.Connection, run: external_agents.Run)
---@field turn async fun(self: external_agents.Connection, run: external_agents.Run, prompt: string, sink: external_agents.Sink)
---@field steer? async fun(self: external_agents.Connection, text: string)
---@field interrupt fun(self: external_agents.Connection): boolean whether a turn was running
---@field answer fun(self: external_agents.Connection): string?
---@field close fun(self: external_agents.Connection)

---@class external_agents.PeerHandlers
---@field request fun(method: string, params: table, cancel: mare.Token): table?, table?, (fun())?
---@field notification fun(method: string, params: table)

---@class external_agents.Waiter
---@field settle fun(self: external_agents.Waiter, outcome: table)
---@field wait async fun(self: external_agents.Waiter): table raises the peer's failure

--- One piece of supervised work: a delegation, or a check of the agent when it has no `run`.
---@class external_agents.Job
---@field agent external_agents.Agent
---@field cwd string
---@field cancel mare.Token
---@field run? external_agents.Run
---@field prompt? string
---@field activity? external_agents.Activity
---@field procs mare.Process[]
---@field connection? external_agents.Connection
---@field stopping mare.Token
---@field stop_code? "permissions_changed"|"cancelled"
---@field stop_grace_ms? integer
---@field stop_immediate? boolean
---@field turn_ended? boolean
---@field reserved_session_key? string
---@field start_recorded? boolean
---@field on_activity? fun(line: string)
---@field on_finish? fun(run: external_agents.Run)
---@field stop fun(self: external_agents.Job, code: "permissions_changed"|"cancelled", opts?: {grace_ms?: integer, immediate?: boolean})
---@field failure? external_agents.Failure
---@field closed mare.Token

--- One row of `/external-agents`.
---@class external_agents.Status
---@field agent external_agents.Agent
---@field state string
---@field version? string
---@field problem? string why it is not ready and what to do
