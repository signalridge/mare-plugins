-- Codex through `codex app-server --stdio`: one connection, one thread, one unattended turn.
local failure = require("external_agents.failure")
local jsonl = require("external_agents.jsonl")
local level = require("external_agents.level")

-- The first release line whose app-server knows `disableImplicitProjectTrust`. An older one ignores
-- the field without an error and records the project as trusted in the user's Codex config.
local MIN_VERSION = { 0, 181, 0 }
local TRUST_REFUSAL = "would implicitly trust the project"
local TERMINAL_STATUS = { completed = true, interrupted = true, failed = true }

---@class external_agents.CodexConnection: external_agents.Connection
---@field label string
---@field peer external_agents.Peer
---@field thread_id? string
---@field turn_id? string
---@field pending_turn? string
---@field early {method: string, params: table}[]
---@field answers table<string, string> latest text by phase
---@field completion? external_agents.Waiter
---@field sink external_agents.Sink
local Connection = {}
Connection.__index = Connection

---@class external_agents.Driver
local M = {}

local function text_field(value, what)
	if type(value) ~= "string" or value == "" then
		error("invalid " .. what, 0)
	end
	return value
end

-- Nobody answers a delegation, so an approval is refused with the strongest refusal Codex offers.
local function refusal(params)
	local available = params.availableDecisions
	if available == nil then
		return "decline"
	end
	for _, wanted in ipairs({ "cancel", "decline" }) do
		for _, decision in ipairs(available) do
			if decision == wanted then
				return wanted
			end
		end
	end
	error("no unattended decision offered", 0)
end

local UNATTENDED = {
	["item/commandExecution/requestApproval"] = function(params)
		return { decision = refusal(params) }
	end,
	["item/fileChange/requestApproval"] = function(params)
		return { decision = refusal(params) }
	end,
	["item/permissions/requestApproval"] = function()
		return { permissions = {}, scope = "turn" }
	end,
	["item/tool/requestUserInput"] = function()
		return { answers = {} }
	end,
	["mcpServer/elicitation/request"] = function()
		return { action = "decline", content = mare.json.null, _meta = mare.json.null }
	end,
}

--- A connected app-server that has completed the handshake.
---@param agent external_agents.Agent
---@param spawn fun(args: string[]): mare.Process
---@return external_agents.CodexConnection
local function connect(agent, spawn)
	local label = agent.label
	local proc = spawn({ "app-server", "--stdio" })
	---@type external_agents.CodexConnection
	local self = setmetatable({ label = label, early = {}, answers = {} }, Connection)
	self.peer = jsonl.open(proc, label, {
		request = function(method, params)
			return self:answer_request(method, params)
		end,
		notification = function(method, params)
			self:observe(method, params)
		end,
	})
	local _, err = self.peer:request("initialize", {
		clientInfo = { name = "mare", version = mare.version },
		capabilities = { experimentalApi = true },
	})
	if err then
		failure.raise(
			"unsupported",
			label .. " refused the app-server handshake. Update the Codex CLI, then try again."
		)
	end
	self.peer:notify("initialized")
	return self
end

function Connection:close()
	self.peer:close()
end

-- `turn/start` can be overtaken by its own turn's messages, so the first turn id seen on this thread
-- is provisional until the response confirms it.
function Connection:provisional(turn_id)
	if self.pending_turn and self.pending_turn ~= turn_id then
		error("conflicting turn ids", 0)
	end
	self.pending_turn = turn_id
end

function Connection:commit_turn(turn_id)
	self:provisional(turn_id)
	self.turn_id = turn_id
	for _, early in ipairs(self.early) do
		self:observe(early.method, early.params)
	end
end

function Connection:answer_request(method, params)
	local answer = UNATTENDED[method]
	if not answer or not self.completion or params.threadId ~= self.thread_id then
		error("unsupported server request " .. method, 0)
	end
	if params.turnId ~= nil or method ~= "mcpServer/elicitation/request" then
		local turn_id = text_field(params.turnId, "turn id")
		if not self.turn_id then
			self:provisional(turn_id)
		elseif turn_id ~= self.turn_id then
			error("server request for another turn", 0)
		end
	end
	return answer(params)
end

-- Codex reports the argv it ran as one quoted line. The shell around a script is noise, and its own
-- UI hides it too.
local function script_of(command)
	local argv = mare.text.shell_split(command)
	if argv and #argv == 3 and argv[1]:find("sh$") and argv[2]:find("^%-l?c$") then
		return argv[3]
	end
	return command
end

local OBSERVED = {
	-- Only its turn id matters, while the response to `turn/start` is outstanding.
	["turn/started"] = function() end,
	["item/agentMessage/delta"] = function(self, params)
		self.sink.progress("text", params.delta, params.itemId)
	end,
	["item/reasoning/summaryTextDelta"] = function(self, params)
		self.sink.progress("thinking", params.delta, ("%s/summary/%s"):format(params.itemId, params.summaryIndex))
	end,
	["item/reasoning/textDelta"] = function(self, params)
		self.sink.progress("thinking", params.delta, ("%s/text/%s"):format(params.itemId, params.contentIndex))
	end,
	["item/started"] = function(self, params)
		local item = params.item
		if item.type == "commandExecution" then
			self.sink.progress("command", script_of(item.command), item.id)
		end
	end,
	["item/completed"] = function(self, params)
		local item = params.item
		if item.type == "commandExecution" then
			local outcome = item.exitCode and ("exit %d"):format(item.exitCode) or item.status
			self.sink.progress("command", script_of(item.command), item.id, outcome)
		elseif item.type == "fileChange" and item.status == "completed" then
			for _, change in ipairs(item.changes) do
				self.sink.changed(change.path)
			end
		elseif item.type == "agentMessage" then
			local phase = item.phase or "unphased"
			if type(item.text) ~= "string" then
				error("invalid agent message", 0)
			elseif phase == "final_answer" or phase == "partial_answer" or phase == "unphased" then
				self.answers[phase] = item.text
			elseif phase ~= "commentary" then
				error("unknown agent message phase", 0)
			end
		end
	end,
	["thread/tokenUsage/updated"] = function(self, params)
		local total = params.tokenUsage.total
		self.sink.usage({ input = total.inputTokens, output = total.outputTokens, cached = total.cachedInputTokens })
	end,
	["turn/completed"] = function(self, params)
		if not TERMINAL_STATUS[params.turn.status] then
			error("invalid terminal turn status", 0)
		end
		self.completion:settle({ turn = params.turn })
	end,
}

-- Only this thread's one turn counts. Codex may announce other threads (sub-agents) on the same
-- connection, and an earlier or later turn is not the delegated task.
function Connection:observe(method, params)
	local handler = OBSERVED[method]
	if not handler or not self.completion or params.threadId ~= self.thread_id then
		return
	end
	local turn_id = text_field(params.turn and params.turn.id or params.turnId, "turn id")
	if not self.turn_id then
		self:provisional(turn_id)
		self.early[#self.early + 1] = { method = method, params = params }
	elseif turn_id == self.turn_id then
		handler(self, params)
	end
end

---@param run external_agents.Run
function Connection:start_thread(run)
	local sandbox = level.codex(run)
	local result, err = self.peer:request("thread/start", {
		cwd = run.cwd,
		model = run.model,
		approvalPolicy = "never",
		approvalsReviewer = "user",
		sandbox = sandbox,
		disableImplicitProjectTrust = true,
	})
	if err then
		if tostring(err.message):find(TRUST_REFUSAL, 1, true) then
			failure.raise(
				"misconfigured",
				("%s has not trusted this project. Open it in %s and choose whether to trust it, then try again."):format(
					self.label,
					self.label
				)
			)
		end
		failure.raise(
			"misconfigured",
			("%s refused to start a session (error %s)."):format(self.label, tostring(err.code))
		)
	end
	---@cast result -?
	self.thread_id = text_field(result.thread.id, "thread id")
	run.vendor_session = self.thread_id
end

--- The best answer seen so far: a final answer, else a partial one, else text without a phase.
---@return string?
function Connection:answer()
	local text = self.answers.final_answer or self.answers.partial_answer or self.answers.unphased
	return text and text:find("%S") and text or nil
end

-- A failed turn names its category as a string, or as the only key of an object.
local function failed_turn(label, turn)
	local info = turn.error and turn.error.codexErrorInfo
	if type(info) == "table" then
		info = next(info)
	end
	if info == "unauthorized" then
		failure.raise("auth_required", ("%s is not signed in. Run `codex login`, then try again."):format(label))
	end
	local category = type(info) == "string" and info:match("^%a+$") or "unknown"
	failure.raise("process_failed", ("%s could not finish the task (%s)."):format(label, category))
end

---@param run external_agents.Run
---@param prompt string
---@param sink external_agents.Sink
function Connection:turn(run, prompt, sink)
	local _, sandbox_policy = level.codex(run)
	self.sink = sink
	self.completion = self.peer:waiter()
	local _, err = self.peer:request("turn/start", {
		threadId = self.thread_id,
		input = { { type = "text", text = prompt } },
		approvalPolicy = "never",
		approvalsReviewer = "user",
		sandboxPolicy = sandbox_policy,
	}, function(result)
		self:commit_turn(text_field(result.turn.id, "turn id"))
	end)
	if err then
		failure.raise("process_failed", ("%s refused the task (error %s)."):format(self.label, tostring(err.code)))
	end
	local turn = self.completion:wait().turn
	if turn.status == "failed" then
		failed_turn(self.label, turn)
	elseif turn.status == "interrupted" then
		failure.raise("cancelled", self.label .. " interrupted the task before it finished.")
	elseif not self:answer() then
		failure.raise("process_failed", self.label .. " finished without an answer.")
	end
end

--- Ask Codex to end the running turn.
---@return boolean whether there was a turn to interrupt
function Connection:interrupt()
	if not self.turn_id then
		return false
	end
	mare.task.spawn(function()
		pcall(self.peer.request, self.peer, "turn/interrupt", { threadId = self.thread_id, turnId = self.turn_id })
	end)
	return true
end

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

--- The version of an installed CLI that can run a delegation; raises the reason when it cannot.
---@param agent external_agents.Agent
---@param spawn fun(args: string[]): mare.Process
---@return string version
function M.probe(agent, spawn)
	local label = agent.label
	local proc = spawn({ "--version" })
	local version = version_of(proc:read_line() or "")
	if not proc:wait().success or not version then
		failure.raise(
			"misconfigured",
			("`%s --version` failed. Reinstall the Codex CLI, then try again."):format(agent.command)
		)
	end
	if older(version, MIN_VERSION) then
		failure.raise(
			"unsupported",
			("%s %s is too old: mare needs %s or later. Update the Codex CLI, then try again."):format(
				label,
				table.concat(version, "."),
				table.concat(MIN_VERSION, ".")
			)
		)
	end
	local connection = connect(agent, spawn)
	local account, err = connection.peer:request("account/read", { refreshToken = false })
	connection:close()
	if err then
		failure.raise(
			"misconfigured",
			label .. " could not read its account settings. Check its configuration, then try again."
		)
	end
	---@cast account -?
	if account.requiresOpenaiAuth and not account.account then
		failure.raise("auth_required", ("%s is not signed in. Run `codex login`, then try again."):format(label))
	end
	return table.concat(version, ".")
end

M.open = connect

return M
