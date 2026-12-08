---@meta
--- Public terminals plugin service contract, declared independently in init.lua.
---@class mare.TerminalsBackend
---@field open fun(options: table, cancel: mare.Token): mare.Pty Must return the public bounded/policy-fenced transport. The pending callback is cancelled and joined when its owner unloads or the tool is cancelled. Shell startup must emit OSC 133;D;<status> followed by the controlled mare> prompt.
---@field bootstrap? string Input queued before startup readiness (for shells unable to configure a prompt from environment).
---@field shell? "bash"|"powershell"|"pwsh" Optional shell dialect for permission analysis.
---@class mare.Ctx
---@field terminals? mare.TerminalsService
---@class mare.TerminalsService
local terminals = {}
--- Register a backend for terminal_open.type. Registration is withdrawn with caller scope;
--- live transports from that backend are killed and asynchronously stopped; closing and cleanup_error remain visible if stop cannot be confirmed.
---@param name string
---@param backend mare.TerminalsBackend
function terminals:register(name, backend) end
---@return string[]
function terminals:list() end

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
function terminals:snapshot() end

---@param terminal_id string
---@param offset? integer
---@param count? integer
---@return table Raises structured error (`terminals.unknown_terminal`).
function terminals:inspect(terminal_id, offset, count) end

---@param terminal_id string
---@param signal "SIGINT"|"SIGTERM"|"SIGKILL"|"SIGTSTP"|"SIGHUP"
---@return { session_id: string, signal: string, target_pgid?: integer, delivered: boolean } Raises structured error (`terminals.unknown_terminal`, `terminals.invalid_signal`, `terminals.signal_unsupported`).
function terminals:signal(terminal_id, signal) end
