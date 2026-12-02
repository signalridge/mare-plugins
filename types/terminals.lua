---@meta
-- Public LuaLS type annotations for the `terminals` plugin.

---@class mare.TerminalsBackend
---@field open fun(options: table, cancel: mare.Token): mare.Pty Must return the public bounded/policy-fenced transport.
---@field bootstrap? string Input queued before startup readiness.
---@field shell? "bash"|"powershell"|"pwsh" Optional shell dialect for permission analysis.

---@class mare.Ctx
---@field terminals? mare.TerminalsService

---@class mare.TerminalsService
local Terminals = {}

--- Register a backend for terminal_open.type. Registration is withdrawn with caller scope.
---@param name string
---@param backend mare.TerminalsBackend
function Terminals:register(name, backend) end

---@return string[]
function Terminals:list() end

---@class mare.TerminalSessionSnapshot
---@field session_id string
---@field name? string
---@field type string
---@field pid? integer
---@field job_id? string
---@field status "running"|"exited"|"closing"
---@field exit_code? integer
---@field exit_signal? string
---@field command_exit_code? integer
---@field prompt_seq? integer
---@field screen? string
---@field view_truncated? boolean
---@field alternate_screen? boolean
---@field stop_unconfirmed boolean
---@field retired? boolean
---@field cleanup_error? string

---@class mare.TerminalsSnapshot
---@field sessions mare.TerminalSessionSnapshot[]
---@field backends string[]
---@field max_sessions integer
---@field foreground_signals boolean
---@field truncated? boolean

---@return mare.TerminalsSnapshot
function Terminals:snapshot() end

---@param terminal_id string
---@param offset? integer
---@param count? integer
---@return table Raises structured error (`terminals.unknown_terminal`).
function Terminals:inspect(terminal_id, offset, count) end

---@param terminal_id string
---@param signal "SIGINT"|"SIGTERM"|"SIGKILL"|"SIGTSTP"|"SIGHUP"
---@return { session_id: string, signal: string, target_pgid?: integer, delivered: boolean } Raises structured error (`terminals.unknown_terminal`, `terminals.invalid_signal`, `terminals.signal_unsupported`).
function Terminals:signal(terminal_id, signal) end
