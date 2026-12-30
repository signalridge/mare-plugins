-- Codex through `codex app-server --stdio`: one connection, one thread, one turn with bridged
-- single-use approvals and user-input questions.
local failure = require("external_agents.failure")
local jsonl = require("external_agents.jsonl")
local level = require("external_agents.level")
local requests = require("external_agents.drivers.codex_requests")

-- The first release line whose app-server knows `disableImplicitProjectTrust`. An older one ignores
-- the field without an error and records the project as trusted in the user's Codex config.
local MIN_VERSION = { 0, 181, 0 }
local TRUST_REFUSAL = "would implicitly trust the project"
local TERMINAL_STATUS = { completed = true, interrupted = true, failed = true }
local STEER_TIMEOUT_MS = 5000
local LEGACY_METHODS = { execCommandApproval = true, applyPatchApproval = true }
local V2_APPROVAL_METHODS = {
	["item/commandExecution/requestApproval"] = true,
	["item/fileChange/requestApproval"] = true,
	["item/permissions/requestApproval"] = true,
}

---@class external_agents.CodexConnection: external_agents.Connection
---@field label string
---@field peer external_agents.Peer
---@field thread_id? string
---@field turn_id? string
---@field run_cwd? string
---@field pending_turn? string
---@field early {method: string, params: table}[]
---@field items table<string, table>
---@field answers table<string, string> latest text by phase
---@field completion? external_agents.Waiter
---@field turn_ready? mare.Token
---@field turn_ended? boolean
---@field sink external_agents.Sink
local Connection = {}
Connection.__index = Connection

---@class external_agents.Driver
local M = { can_steer = true }

local function text_field(value, what)
	if type(value) ~= "string" or value == "" then
		error("invalid " .. what, 0)
	end
	return value
end

--- A connected app-server that has completed the handshake.
---@param agent external_agents.Agent
---@param spawn fun(args: string[]): mare.Process
---@return external_agents.CodexConnection
local function connect(agent, spawn)
	local label = agent.label
	local proc = spawn({ "app-server", "--stdio" })
	---@type external_agents.CodexConnection
	local self = setmetatable({ label = label, early = {}, items = {}, answers = {} }, Connection)
	self.peer = jsonl.open(proc, label, {
		request = function(method, params, req_cancel)
			return self:answer_request(method, params, req_cancel)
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
	self.turn_ended = true
	if self.turn_ready then
		self.turn_ready:cancel()
	end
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
	if self.turn_ready then
		self.turn_ready:cancel()
	end
end

function Connection:steer_denial(summary, reason)
	if not reason or reason == "" or self.turn_ended or not self.thread_id or not self.turn_id or self.peer.failure then
		return
	end
	local text = ("User denied approval for %s. Reason: %s"):format(summary, reason)
	mare.task.timeout(STEER_TIMEOUT_MS, function()
		pcall(self.peer.request, self.peer, "turn/steer", {
			threadId = self.thread_id,
			expectedTurnId = self.turn_id,
			input = { { type = "text", text = text, text_elements = mare.json.array() } },
		})
	end)
end

--- Send follow-up instructions to the active Codex turn.
---@param text string
function Connection:steer(text)
	if self.turn_ended or self.peer.failure or not self.completion then
		error(self.label .. " run has already ended", 0)
	end
	if not self.thread_id or not self.turn_id then
		error(self.label .. " has not started the turn yet; try again in a moment", 0)
	end
	local in_time, ok, res, err =
		mare.task.timeout(STEER_TIMEOUT_MS, pcall, self.peer.request, self.peer, "turn/steer", {
			threadId = self.thread_id,
			expectedTurnId = self.turn_id,
			input = { { type = "text", text = text, text_elements = mare.json.array() } },
		})
	if not in_time then
		error(("%s did not acknowledge the steer message within %d s"):format(self.label, STEER_TIMEOUT_MS // 1000), 0)
	elseif not ok then
		local msg = type(res) == "table" and res.message or tostring(res)
		error(msg, 0)
	elseif err then
		error(("%s refused the steer message (error %s)"):format(self.label, tostring(err.code)), 0)
	end
end

function Connection:answer_request(method, params, req_cancel)
	if not self.completion then
		error("unsupported server request " .. method, 0)
	end
	local is_legacy = LEGACY_METHODS[method] == true
	if is_legacy then
		if params.conversationId ~= self.thread_id then
			error("server request for another thread", 0)
		end
	elseif method == "mcpServer/elicitation/request" then
		if params.threadId ~= self.thread_id then
			error("unsupported server request " .. method, 0)
		end
		if params.turnId ~= nil then
			local turn_id = text_field(params.turnId, "turn id")
			if not self.turn_id then
				self:provisional(turn_id)
			elseif turn_id ~= self.turn_id then
				error("server request for another turn", 0)
			end
		end
		return { action = "decline", content = mare.json.null, _meta = mare.json.null }
	elseif V2_APPROVAL_METHODS[method] or method == "item/tool/requestUserInput" then
		if params.threadId ~= self.thread_id then
			error("unsupported server request " .. method, 0)
		end
		local turn_id = text_field(params.turnId, "turn id")
		if not self.turn_id then
			self:provisional(turn_id)
		elseif turn_id ~= self.turn_id then
			error("server request for another turn", 0)
		end
	else
		error("unsupported server request " .. method, 0)
	end

	-- Wait until `commit_turn` has replayed early notifications (such as `item/started` for a
	-- `fileChange` approval) and confirmed `self.turn_id` for follow-up `turn/steer` or `turn/interrupt`.
	if not self.turn_id and self.turn_ready then
		mare.task.select(function()
			self.turn_ready:wait()
		end, function()
			req_cancel:wait()
		end)
	end
	if req_cancel:is_cancelled() or self.peer.failure or not self.turn_id then
		return nil, { code = -32000, message = "turn is not active" }
	end

	if method == "item/tool/requestUserInput" then
		local raw = params.questions
		if type(raw) ~= "table" or not mare.json.is_array(raw) then
			return { answers = {} }
		end
		if requests.has_secret_question(raw) then
			return nil, { code = -32000, message = "Secret user input questions are not supported." }
		end
		local items = requests.map_questions(raw)
		if #items == 0 then
			return { answers = {} }
		end
		local answers = self.sink.question(items, req_cancel)
		return { answers = answers and requests.map_answers(answers) or {} }
	end

	local available = params.availableDecisions
	local has_refusal = is_legacy or method == "item/permissions/requestApproval"
	if not has_refusal and not requests.pick_decision(available, { "decline", "cancel" }) then
		error("no refusal decision offered", 0)
	end

	local item_id = requests.trimmed(params.itemId)
	local ask = requests.map_approval(method, params, item_id and self.items[item_id] or nil, self.run_cwd)
	local can_accept = is_legacy
		or method == "item/permissions/requestApproval"
		or requests.pick_decision(available, { "accept" }) == "accept"
	if not ask or not can_accept then
		if method == "item/permissions/requestApproval" then
			return { permissions = {}, scope = "turn" }
		elseif is_legacy then
			return { decision = { denied = { rejection = "unsupported or opaque approval request" } } }
		end
		return { decision = requests.pick_decision(available, { "decline", "cancel" }) }
	end

	local decision, reason = self.sink.approval(ask, req_cancel)
	if method == "item/permissions/requestApproval" then
		if decision == "allow" then
			return { permissions = requests.granted_permissions(params.permissions), scope = "turn" }
		elseif decision == "abort" then
			return { permissions = {}, scope = "turn" }, nil, function()
				self:interrupt()
			end
		end
		return { permissions = {}, scope = "turn" },
			nil,
			reason and function()
				self:steer_denial(ask.summary, reason)
			end or nil
	elseif is_legacy then
		if decision == "allow" then
			return { decision = "approved" }
		elseif decision == "abort" then
			return { decision = "abort" }, nil, function()
				self:interrupt()
			end
		end
		return { decision = { denied = { rejection = reason or "Denied by user" } } }
	end

	if decision == "allow" then
		return { decision = "accept" }
	elseif decision == "abort" then
		local picked = requests.pick_decision(available, { "cancel", "decline" })
		return { decision = picked }, nil, picked ~= "cancel" and function()
			self:interrupt()
		end or nil
	end
	return { decision = requests.pick_decision(available, { "decline", "cancel" }) },
		nil,
		reason and function()
			self:steer_denial(ask.summary, reason)
		end or nil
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
		elseif item.type == "fileChange" and type(item.id) == "string" then
			self.items[item.id] = item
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
		self.turn_ended = true
		self.peer:cancel_all()
		self.completion:settle({ turn = params.turn })
	end,
}

-- Only this thread's one turn counts. Codex may announce other threads (sub-agents) on the same
-- connection, and an earlier or later turn is not the delegated task.
function Connection:observe(method, params)
	if method == "serverRequest/resolved" then
		if params.threadId == self.thread_id and params.requestId ~= nil then
			self.peer:cancel_request(params.requestId)
		end
		return
	end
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
	local sandbox, _, approval_policy = level.codex(run)
	if run.resume_session then
		local result, err = self.peer:request("thread/resume", {
			threadId = run.resume_session,
			cwd = run.cwd,
			model = run.model,
			approvalPolicy = approval_policy,
			approvalsReviewer = "user",
			sandbox = sandbox,
		})
		if err then
			failure.raise(
				"misconfigured",
				("%s could not resume session %s (error %s)."):format(
					self.label,
					run.resume_session,
					tostring(err.code)
				)
			)
		end
		---@cast result -?
		local returned_id = text_field(result.thread.id, "thread id")
		if returned_id ~= run.resume_session then
			failure.raise("process_failed", self.label .. " resumed a different session than requested.")
		end
		self.thread_id = returned_id
		run.vendor_session = returned_id
		return
	end
	local result, err = self.peer:request("thread/start", {
		cwd = run.cwd,
		model = run.model,
		approvalPolicy = approval_policy,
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
	local _, sandbox_policy, approval_policy = level.codex(run)
	self.run_cwd = run.cwd
	self.sink = sink
	self.completion = self.peer:waiter()
	self.turn_ready = mare.task.token()
	local _, err = self.peer:request("turn/start", {
		threadId = self.thread_id,
		input = { { type = "text", text = prompt } },
		approvalPolicy = approval_policy,
		approvalsReviewer = "user",
		sandboxPolicy = sandbox_policy,
	}, function(result)
		self:commit_turn(text_field(result.turn.id, "turn id"))
	end)
	if err then
		self.turn_ready:cancel()
		failure.raise("process_failed", ("%s refused the task (error %s)."):format(self.label, tostring(err.code)))
	end
	local turn = self.completion:wait().turn
	self.turn_ended = true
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
	self.turn_ended = true
	self.peer:cancel_all()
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
