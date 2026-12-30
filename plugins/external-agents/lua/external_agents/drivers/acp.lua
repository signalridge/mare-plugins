-- Generic Agent Client Protocol (ACP v1) driver over stdio JSON-RPC 2.0, plus the Gemini CLI
-- preset (`--acp`, `--approval-mode`, MCP/extension sentinels, and read-only policy file).
-- One process, one session, one turn, with a read-only floor and single-use approval bridging.
local failure = require("external_agents.failure")
local jsonl = require("external_agents.jsonl")
local level = require("external_agents.level")
local requests = require("external_agents.drivers.acp_requests")

-- Gemini CLI added `--policy` (TOML policy engine) in v0.30.0 (PR #18500, 2026-02-25).
local GEMINI_MIN_VERSION = { 0, 30, 0 }
local DISABLED_SENTINEL = "__mare_disabled__"
local INIT_TIMEOUT_MS = 30000
local SESSION_TIMEOUT_MS = 30000
local MODE_TIMEOUT_MS = 10000
local MODE_CONFIRM_TIMEOUT_MS = 1000

local STOP_ERRORS = {
	max_tokens = "stopped at its token limit.",
	refusal = "refused to complete the task.",
	max_turn_requests = "stopped at its turn request limit.",
}

---@class external_agents.AcpConnection: external_agents.Connection
---@field agent external_agents.Agent
---@field label string
---@field spawn fun(args: string[], extra_env?: table<string, string>): mare.Process
---@field peer? external_agents.Peer
---@field policy_dir? string
---@field session_id? string
---@field agent_version? string
---@field run? external_agents.Run
---@field sink? external_agents.Sink
---@field turn_active? boolean
---@field current_mode? string
---@field expected_mode? string
---@field mode_settled? boolean
---@field mode_waiter? mare.Token
---@field text_parts string[]
---@field text_seq integer
---@field thinking_seq integer
---@field tracked_tools table<string, {name: string, kind?: string, title?: string, paths: string[]}>
---@field seen_changed table<string, true>
local Connection = {}
Connection.__index = Connection

---@class external_agents.Driver
local M = {}

local function version_of(text)
	local major, minor, patch = text:match("(%d+)%.(%d+)%.(%d+)")
	return major and { tonumber(major), tonumber(minor), tonumber(patch) }
end

local function older(a, b)
	for i = 1, 3 do
		if a[i] ~= b[i] then
			return a[i] < b[i]
		end
	end
	return false
end

local function create_gemini_policy_dir()
	local base = mare.env("TMPDIR") or "/tmp"
	local dir = ("%s/mare-gemini-policy-%s"):format(base, mare.crypto.random_hex(8))
	mare.fs.mkdir(dir)
	mare.fs.write(dir .. "/mare-readonly.toml", requests.GEMINI_READ_ONLY_POLICY)
	return dir
end

local function cleanup_dir(dir)
	if dir then
		pcall(mare.fs.remove, dir, true)
	end
end

local function build_args(agent, run_level, model, policy_dir)
	if not agent.is_gemini then
		local args = {}
		for _, arg in ipairs(agent.args or {}) do
			args[#args + 1] = arg
		end
		return args
	end
	local approval_mode = run_level == "full-access" and "yolo" or "default"
	local args = { "--acp", "--approval-mode", approval_mode }
	if agent.native_settings ~= true then
		args[#args + 1] = "--allowed-mcp-server-names"
		args[#args + 1] = DISABLED_SENTINEL
		args[#args + 1] = "--extensions"
		args[#args + 1] = DISABLED_SENTINEL
	end
	if policy_dir then
		args[#args + 1] = "--policy"
		args[#args + 1] = policy_dir
	end
	if model then
		args[#args + 1] = "--model"
		args[#args + 1] = model
	end
	return args
end

local function mapped_mode_for(agent, run_level)
	local modes = agent.modes
	if not requests.is_object(modes) then
		return nil
	end
	if run_level == "read-only" then
		return requests.trimmed(modes.read_only)
	elseif run_level == "auto" then
		return requests.trimmed(modes.auto)
	elseif run_level == "full-access" then
		return requests.trimmed(modes.full_access)
	end
	return nil
end

local function has_available_mode(modes_info, target)
	if not requests.is_object(modes_info) or not requests.is_array(modes_info.availableModes) then
		return false
	end
	for _, entry in ipairs(modes_info.availableModes) do
		if requests.is_object(entry) and entry.id == target then
			return true
		end
	end
	return false
end

local function request_with_timeout(peer, method, params, timeout_ms, label, what)
	local in_time, ok, result, err = mare.task.timeout(timeout_ms, pcall, peer.request, peer, method, params)
	if not in_time then
		failure.raise("process_failed", ("%s did not answer %s within %d s."):format(label, what, timeout_ms // 1000))
	elseif not ok then
		error(result, 0)
	end
	return result, err
end

function Connection:connect(run_level, model)
	local policy_dir
	if self.agent.is_gemini and run_level == "read-only" then
		policy_dir = create_gemini_policy_dir()
		self.policy_dir = policy_dir
	end
	local extra_env = self.agent.is_gemini and { GEMINI_CLI_NO_RELAUNCH = "1" } or nil
	local args = build_args(self.agent, run_level, model, policy_dir)
	local ok_spawn, proc = pcall(self.spawn, args, extra_env)
	if not ok_spawn then
		cleanup_dir(self.policy_dir)
		self.policy_dir = nil
		error(proc, 0)
	end
	self.peer = jsonl.open(proc, self.label, {
		request = function(method, params, req_cancel)
			return self:answer_request(method, params, req_cancel)
		end,
		notification = function(method, params)
			self:observe(method, params)
		end,
	})
	local init_res, err = request_with_timeout(self.peer, "initialize", {
		protocolVersion = 1,
		clientCapabilities = {},
		clientInfo = { name = "mare", version = mare.version },
	}, INIT_TIMEOUT_MS, self.label, "the ACP handshake")
	if err then
		if requests.is_auth_error(err) then
			failure.raise("auth_required", self.label .. " requires sign-in. Sign in to it, then try again.")
		end
		failure.raise(
			"unsupported",
			("%s refused the ACP handshake (error %s)."):format(self.label, tostring(err.code))
		)
	end
	if not requests.is_object(init_res) then
		failure.raise("protocol_error", self.label .. " returned an invalid ACP initialize response.")
	end
	if init_res.protocolVersion ~= nil and init_res.protocolVersion ~= 1 then
		failure.raise(
			"unsupported",
			("%s speaks ACP protocol version %s; mare supports version 1."):format(
				self.label,
				tostring(init_res.protocolVersion)
			)
		)
	end
	local info = requests.is_object(init_res.agentInfo) and init_res.agentInfo or nil
	self.agent_version = info and requests.trimmed(info.version) or nil
end

function Connection:answer_request(method, params, req_cancel)
	if not self.turn_active or not self.sink or not self.run then
		if method == "session/request_permission" then
			return { outcome = { outcome = "cancelled" } }
		end
		error("unsupported server request " .. method, 0)
	end
	if method ~= "session/request_permission" then
		error("unsupported server request " .. method, 0)
	end
	if not requests.is_object(params) then
		return requests.reject_outcome(nil)
	end
	if params.sessionId ~= nil and params.sessionId ~= self.session_id then
		return nil, { code = -32000, message = "request is for another session" }
	end

	local mapped = requests.map_permission(params)
	if mapped.kind == "decline" then
		return requests.reject_outcome(mapped.reject_once_id)
	end

	-- Read-only floor: deny edits, deletes, moves and mode switches without a dialog.
	if self.run.level == "read-only" and requests.is_read_only_denied(mapped.tool_name, mapped.tool_kind) then
		return requests.reject_outcome(mapped.reject_once_id)
	end

	-- Credential deny_read: deny any request whose visible path matches policy deny_read.
	if self.run.level ~= "full-access" and level.is_path_denied(self.run, mapped.paths) then
		return requests.reject_outcome(mapped.reject_once_id)
	end

	-- Single-use only: if the agent offered no `allow_once` option, deny without a dialog.
	if not mapped.allow_once_id then
		return requests.reject_outcome(mapped.reject_once_id)
	end

	local decision = self.sink.approval(mapped.ask, req_cancel)
	if req_cancel:is_cancelled() or (self.peer and self.peer.failure) then
		return
	end
	if decision == "allow" then
		return { outcome = { outcome = "selected", optionId = mapped.allow_once_id } }
	elseif decision == "abort" then
		return { outcome = { outcome = "cancelled" } }, nil, function()
			self:interrupt()
		end
	end
	return requests.reject_outcome(mapped.reject_once_id)
end

function Connection:record_changed(paths)
	for _, path in ipairs(paths) do
		if not self.seen_changed[path] then
			self.seen_changed[path] = true
			self.sink.changed(path)
		end
	end
end

function Connection:handle_mode_update(update)
	local new_mode = requests.trimmed(update.currentModeId)
	self.current_mode = new_mode
	if self.mode_waiter and self.expected_mode and new_mode == self.expected_mode then
		self.mode_waiter:cancel()
		return
	end
	if self.run and self.run.level == "read-only" and self.mode_settled then
		if self.expected_mode then
			if new_mode ~= self.expected_mode then
				self.peer:fail({
					code = "external_agent.permissions_changed",
					message = ("%s changed its mode from `%s` to `%s` during a read-only run, so the run was stopped."):format(
						self.label,
						self.expected_mode,
						new_mode or "unknown"
					),
				})
			end
		elseif new_mode ~= "default" then
			self.peer:fail({
				code = "external_agent.permissions_changed",
				message = ("%s changed its mode to `%s` during a read-only run, so the run was stopped."):format(
					self.label,
					new_mode or "unknown"
				),
			})
		end
	end
end

function Connection:observe(method, params)
	if method ~= "session/update" or not requests.is_object(params) then
		return
	end
	if params.sessionId ~= nil and self.session_id and params.sessionId ~= self.session_id then
		return
	end
	local update = params.update
	if not requests.is_object(update) then
		return
	end
	local kind = requests.trimmed(update.sessionUpdate)
	if not kind then
		return
	end
	if kind == "current_mode_update" then
		self:handle_mode_update(update)
		return
	end
	if kind == "session_reset" or kind == "conversation_reset" then
		if self.peer then
			self.peer:fail({
				code = "external_agent.unsupported",
				message = self.label .. " tried to reset the delegated session.",
			})
		end
		return
	end
	if not self.turn_active or not self.sink then
		return
	end
	if kind == "agent_thought_chunk" then
		local text = requests.extract_update_text(update)
		if text ~= "" then
			self.sink.progress("thinking", text, "thinking-" .. tostring(self.thinking_seq))
		end
	elseif kind == "agent_message_chunk" then
		local meta = requests.is_object(update._meta) and update._meta or nil
		if meta and meta.reset == true then
			self.text_parts = {}
			self.text_seq = self.text_seq + 1
		end
		local text = requests.extract_update_text(update)
		if text ~= "" then
			self.text_parts[#self.text_parts + 1] = text
			self.sink.progress("text", text, "text-" .. tostring(self.text_seq))
		end
	elseif kind == "tool_call" or kind == "tool_call_update" then
		local id = requests.trimmed(update.toolCallId)
		if not id then
			return
		end
		local existing = self.tracked_tools[id]
		local tool_kind = requests.trimmed(update.kind)
		local tool_title = requests.trimmed(update.title)
		local tool_name = requests.extract_tool_name(update)
		local paths = requests.extract_paths(update)
		if not existing then
			existing = {
				name = tool_name,
				kind = tool_kind and tool_kind:lower() or nil,
				title = tool_title,
				paths = paths,
			}
			self.tracked_tools[id] = existing
		else
			if tool_kind then
				existing.kind = tool_kind:lower()
			end
			if tool_title then
				existing.title = tool_title
			end
			if #paths > 0 then
				existing.paths = paths
			end
		end
		local status = requests.trimmed(update.status)
		if existing.kind == "execute" then
			local cmd_label = existing.title or existing.name
			local outcome = (status == "completed" or status == "failed") and status or nil
			self.sink.progress("command", cmd_label, id, outcome)
		end
		if status == "completed" then
			if requests.is_read_only_denied(existing.name, existing.kind) then
				self:record_changed(existing.paths)
			end
			self.tracked_tools[id] = nil
		elseif status == "failed" then
			self.tracked_tools[id] = nil
		end
	end
end

function Connection:apply_mode(run, modes_info)
	local target = mapped_mode_for(self.agent, run.level)
	if not target then
		if run.level == "read-only" and requests.is_object(modes_info) then
			self.expected_mode = requests.trimmed(modes_info.currentModeId)
		end
		self.mode_settled = true
		return
	end
	if not has_available_mode(modes_info, target) then
		failure.raise(
			"unsupported",
			("%s did not advertise mode `%s` required for %s. Check `agents.%s.modes`."):format(
				self.label,
				target,
				run.level,
				self.agent.id
			)
		)
	end
	local initial_mode = requests.is_object(modes_info) and requests.trimmed(modes_info.currentModeId) or nil
	self.expected_mode = target
	self.current_mode = initial_mode
	self.mode_waiter = mare.task.token()
	local res, err = request_with_timeout(
		self.peer,
		"session/set_mode",
		{ sessionId = self.session_id, modeId = target },
		MODE_TIMEOUT_MS,
		self.label,
		"session/set_mode"
	)
	if err then
		self.mode_waiter = nil
		failure.raise(
			"unsupported",
			("%s refused mode `%s` for %s (error %s)."):format(self.label, target, run.level, tostring(err.code))
		)
	end
	if not requests.is_object(res) then
		self.mode_waiter = nil
		failure.raise(
			"protocol_error",
			("%s returned an invalid response to session/set_mode for `%s`."):format(self.label, target)
		)
	end
	local resp_mode = requests.trimmed(res.currentModeId) or requests.trimmed(res.modeId)
	if resp_mode then
		if resp_mode ~= target then
			self.mode_waiter = nil
			failure.raise(
				"unsupported",
				("%s switched to mode `%s` instead of `%s`."):format(self.label, resp_mode, target)
			)
		end
		self.current_mode = resp_mode
	elseif self.current_mode ~= target then
		-- Standard ACP v1 `session/set_mode` returns `{}` and confirms via `current_mode_update`.
		local waiter = self.mode_waiter
		---@cast waiter -?
		mare.task.timeout(MODE_CONFIRM_TIMEOUT_MS, function()
			waiter:wait()
		end)
		if self.current_mode ~= target then
			self.mode_waiter = nil
			failure.raise("unsupported", ("%s did not confirm switching to mode `%s`."):format(self.label, target))
		end
	end
	self.mode_waiter = nil
	self.mode_settled = true
end

---@param run external_agents.Run
function Connection:start_thread(run)
	self.run = run
	self:connect(run.level, run.model)
	local result, err = request_with_timeout(
		self.peer,
		"session/new",
		{ cwd = run.cwd, mcpServers = mare.json.array() },
		SESSION_TIMEOUT_MS,
		self.label,
		"session/new"
	)
	if err then
		if requests.is_auth_error(err) then
			failure.raise("auth_required", self.label .. " requires sign-in. Sign in to it, then try again.")
		end
		failure.raise(
			"misconfigured",
			("%s refused to start a session (error %s)."):format(self.label, tostring(err.code))
		)
	end
	if not requests.is_object(result) then
		failure.raise("protocol_error", self.label .. " returned an invalid session/new response.")
	end
	local sid = requests.trimmed(result.sessionId)
	if not sid then
		failure.raise("protocol_error", self.label .. " did not return a sessionId.")
	end
	self.session_id = sid
	run.vendor_session = sid
	self:apply_mode(run, result.modes)
end

---@return string?
function Connection:answer()
	local text = table.concat(self.text_parts)
	return text:find("%S") and text or nil
end

---@param run external_agents.Run
---@param prompt string
---@param sink external_agents.Sink
function Connection:turn(run, prompt, sink)
	self.run = run
	self.sink = sink
	self.turn_active = true
	local result, err = self.peer:request("session/prompt", {
		sessionId = self.session_id,
		prompt = { { type = "text", text = prompt } },
	})
	self.turn_active = false
	self.peer:cancel_all()
	if err then
		if requests.is_auth_error(err) then
			failure.raise("auth_required", self.label .. " requires sign-in. Sign in to it, then try again.")
		end
		failure.raise(
			"process_failed",
			("%s could not finish the task (error %s)."):format(self.label, tostring(err.code))
		)
	end
	if not requests.is_object(result) then
		failure.raise("protocol_error", self.label .. " returned an invalid session/prompt response.")
	end
	---@cast result -?
	local returned_sid = requests.trimmed(result.sessionId)
	if returned_sid and returned_sid ~= self.session_id then
		failure.raise("process_failed", self.label .. " switched session identity before the task finished.")
	end
	local usage = requests.map_usage(result.usage)
	if usage then
		sink.usage(usage)
	end
	local stop = requests.trimmed(result.stopReason)
	if stop == "cancelled" then
		failure.raise("cancelled", self.label .. " interrupted the task before it finished.")
	elseif stop ~= "end_turn" then
		local detail = stop and STOP_ERRORS[stop] or "stopped for an unknown reason."
		failure.raise("process_failed", ("%s %s"):format(self.label, detail))
	elseif not self:answer() then
		failure.raise("process_failed", self.label .. " finished without an answer.")
	end
end

---@return boolean whether a turn was running
function Connection:interrupt()
	if self.peer then
		self.peer:cancel_all()
	end
	if not self.peer or not self.turn_active or not self.session_id then
		return false
	end
	self.peer:notify("session/cancel", { sessionId = self.session_id })
	return true
end

function Connection:close()
	self.turn_active = false
	if self.mode_waiter then
		self.mode_waiter:cancel()
		self.mode_waiter = nil
	end
	if self.peer then
		self.peer:close()
	end
	cleanup_dir(self.policy_dir)
	self.policy_dir = nil
end

--- Create a connection; the process is spawned in `start_thread` once the run's mode is known.
---@param agent external_agents.Agent
---@param spawn fun(args: string[], extra_env?: table<string, string>): mare.Process
---@return external_agents.AcpConnection
local function open_connection(agent, spawn)
	return setmetatable({
		agent = agent,
		label = agent.label,
		spawn = spawn,
		text_parts = {},
		text_seq = 1,
		thinking_seq = 1,
		tracked_tools = {},
		seen_changed = {},
	}, Connection)
end

M.open = open_connection

--- Check that the ACP agent is usable. For Gemini CLI, check `--version` (>= 0.30.0 for `--policy`)
--- first; then run the ACP `initialize` handshake (no `session/new` or prompt).
---@param agent external_agents.Agent
---@param spawn fun(args: string[], extra_env?: table<string, string>): mare.Process
---@return string? version
function M.probe(agent, spawn)
	local version_text
	if agent.is_gemini then
		local proc = spawn({ "--version" }, { GEMINI_CLI_NO_RELAUNCH = "1" })
		local line = proc:read_line() or ""
		local status = proc:wait()
		local version = version_of(line)
		if not status.success then
			failure.raise(
				"misconfigured",
				("`%s --version` failed. Reinstall the Gemini CLI, then try again."):format(agent.command)
			)
		end
		if not version then
			failure.raise(
				"misconfigured",
				("Could not determine the %s version from `%s --version`. Check its installation, then try again."):format(
					agent.label,
					agent.command
				)
			)
		end
		if older(version, GEMINI_MIN_VERSION) then
			failure.raise(
				"unsupported",
				("%s %s is too old: mare needs %s or later (for `--policy`). Update the Gemini CLI, then try again."):format(
					agent.label,
					table.concat(version, "."),
					table.concat(GEMINI_MIN_VERSION, ".")
				)
			)
		end
		version_text = table.concat(version, ".")
	end
	local connection = open_connection(agent, spawn)
	local ok, err = pcall(connection.connect, connection, "read-only", nil)
	local agent_version = connection.agent_version
	connection:close()
	if not ok then
		error(err, 0)
	end
	return version_text or agent_version
end

return M
