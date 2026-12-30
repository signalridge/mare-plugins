-- Claude Code through `-p --input-format/--output-format stream-json --permission-prompt-tool stdio`:
-- one process, one turn, with bridged single-use approvals, canonical workspace write auto-allow,
-- and AskUserQuestion bridging.
local failure = require("external_agents.failure")
local level = require("external_agents.level")
local requests = require("external_agents.drivers.claude_requests")

-- 2.1.314 fixes excluded `--setting-sources` files still supplying auto-mode rules and saved
-- permission consents (and includes 2.1.83 `failIfUnavailable`, 2.1.223 `denyWrite` on cwd, and
-- 2.1.246 `--setting-sources` for sandbox filesystem config).
local MIN_VERSION = { 2, 1, 314 }
local INIT_TIMEOUT_MS = 30000
local EXIT_FACT_MS = 500
local LOG_LINE_BYTES = 200
local ABORTED_REASONS = { aborted_streaming = true, aborted_tools = true, interrupted = true }

---@class external_agents.ClaudeConnection: external_agents.Connection
---@field agent external_agents.Agent
---@field label string
---@field spawn fun(args: string[]): mare.Process
---@field proc? mare.Process
---@field reader? mare.Task
---@field reaper? mare.Task
---@field run? external_agents.Run
---@field sink? external_agents.Sink
---@field session_id? string
---@field aborted? boolean
---@field turn_ended? boolean
---@field next_seq integer
---@field waiting table<external_agents.Waiter, true>
---@field pending_controls table<string, external_agents.Waiter>
---@field active_requests table<string, mare.Token>
---@field completion? external_agents.Waiter
---@field failure? external_agents.Failure
---@field seen_uuids table<string, true>
---@field seen_tools table<string, true>
---@field pending_tools table<string, {name: string, input: table}>
---@field stream_blocks table<number, string>
---@field stream_seq integer
---@field result_text? string
---@field last_assistant_text? string
---@field last_api_status? integer
local Connection = {}
Connection.__index = Connection

---@class external_agents.Driver
local M = { can_steer = true }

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

local function build_args(agent, run)
	local mode, allow_skip, settings, add_dirs = level.claude(run)
	local args = {
		"-p",
		"--verbose",
		"--input-format",
		"stream-json",
		"--output-format",
		"stream-json",
		"--include-partial-messages",
		"--permission-prompt-tool",
		"stdio",
		"--permission-mode",
		mode,
	}
	if agent.native_settings ~= true then
		args[#args + 1] = "--setting-sources"
		args[#args + 1] = "user"
		args[#args + 1] = "--strict-mcp-config"
	end
	args[#args + 1] = "--disable-slash-commands"
	if settings then
		args[#args + 1] = "--settings"
		args[#args + 1] = mare.json.encode(settings)
	end
	if allow_skip then
		args[#args + 1] = "--allow-dangerously-skip-permissions"
	end
	for _, dir in ipairs(add_dirs) do
		args[#args + 1] = "--add-dir"
		args[#args + 1] = dir
	end
	if run.model then
		args[#args + 1] = "--model"
		args[#args + 1] = run.model
	end
	if run.resume_session then
		args[#args + 1] = "--resume"
		args[#args + 1] = run.resume_session
	end
	return args
end

local function auth_failure_in(res)
	if res.api_error_status == 401 or res.subtype == "error_auth" then
		return true
	end
	local candidates = {}
	if type(res.result) == "string" then
		candidates[#candidates + 1] = res.result
	end
	if type(res.errors) == "table" then
		for _, entry in ipairs(res.errors) do
			if type(entry) == "string" then
				candidates[#candidates + 1] = entry
			end
		end
	end
	for _, text in ipairs(candidates) do
		local lower = text:lower()
		if
			lower:find("not logged in", 1, true)
			or lower:find("unauthorized", 1, true)
			or lower:find("invalid api key", 1, true)
			or lower:find("invalid x%-api%-key")
			or lower:find("authentication failed", 1, true)
			or lower:find("authentication required", 1, true)
			or lower:find("claude auth login", 1, true)
			or lower:find("token expired", 1, true)
		then
			return true
		end
	end
	return false
end

function Connection:waiter()
	local tx, rx = mare.task.channel()
	local waiter = {
		settle = function(w, outcome)
			self.waiting[w] = nil
			tx:send(outcome)
		end,
		wait = function()
			local outcome = rx:recv()
			if outcome.failure then
				error(outcome.failure, 0)
			end
			return outcome
		end,
	}
	self.waiting[waiter] = true
	if self.failure then
		waiter:settle({ failure = self.failure })
	end
	return waiter
end

function Connection:cancel_request(id)
	local token = self.active_requests[id]
	if token then
		self.active_requests[id] = nil
		token:cancel()
	end
end

function Connection:cancel_all()
	for id, token in pairs(self.active_requests) do
		self.active_requests[id] = nil
		token:cancel()
	end
end

function Connection:fail(cause)
	if self.failure then
		return
	end
	self.failure = cause
	self:cancel_all()
	for waiter in pairs(self.waiting) do
		waiter:settle({ failure = cause })
	end
end

function Connection:send(frame)
	local ok, err = pcall(self.proc.write, self.proc, mare.json.encode(frame) .. "\n")
	if not ok then
		mare.log("debug", ("external-agents: %s: write failed: %s"):format(self.label, tostring(err)))
		self:fail({
			code = "external_agent.process_failed",
			message = self.label .. " stopped accepting input before the task finished.",
		})
	end
end

function Connection:send_control_success(request_id, response)
	self:send({
		type = "control_response",
		response = { subtype = "success", request_id = request_id, response = response },
	})
end

function Connection:send_control_error(request_id, message)
	self:send({
		type = "control_response",
		response = { subtype = "error", request_id = request_id, error = message },
	})
end

function Connection:control_request(request, timeout_ms)
	self.next_seq = self.next_seq + 1
	local id = "mare-ctrl-" .. tostring(self.next_seq)
	local waiter = self:waiter()
	self.pending_controls[id] = waiter
	self:send({ type = "control_request", request_id = id, request = request })
	local in_time, ok, outcome = mare.task.timeout(timeout_ms, pcall, waiter.wait, waiter)
	self.pending_controls[id] = nil
	self.waiting[waiter] = nil
	if not in_time then
		failure.raise(
			"process_failed",
			("%s did not answer the handshake within %d s."):format(self.label, timeout_ms // 1000)
		)
	elseif not ok then
		error(outcome, 0)
	end
	return outcome.response
end

function Connection:read()
	while true do
		local line = self.proc:read_line()
		if not line then
			break
		end
		local ok, frame = pcall(mare.json.decode, line)
		if ok and requests.is_object(frame) then
			local handled, err = pcall(self.receive, self, frame)
			if not handled then
				self:fail(failure.from(err, self.label))
			end
		elseif line:find("%S") then
			mare.log(
				"debug",
				("external-agents: %s: skipped output line: %s"):format(self.label, line:sub(1, LOG_LINE_BYTES))
			)
		end
	end
	if self.aborted then
		self:fail({
			code = "external_agent.cancelled",
			message = self.label .. " interrupted the task before it finished.",
		})
		return
	end
	local exited, status = mare.task.timeout(EXIT_FACT_MS, function()
		return self.proc:wait()
	end)
	local fact = "closed its connection"
	if exited then
		fact = status.signal and ("was ended by signal %d"):format(status.signal)
			or ("exited with code %s"):format(tostring(status.code))
	end
	self:fail({
		code = "external_agent.process_failed",
		message = ("%s %s before the task finished."):format(self.label, fact),
	})
end

function Connection:handle_control_request(request_id, req, req_cancel)
	if not self.completion or not self.sink or not self.run then
		return nil, "Turn is not active."
	end
	local subtype = requests.trimmed(req.subtype)
	if subtype ~= "can_use_tool" then
		return nil,
			"Unsupported control request subtype.",
			{
				code = "external_agent.protocol_error",
				message = self.label .. " sent a control request mare does not support.",
			}
	end
	local mapped = requests.map_permission(req)
	if mapped.kind == "decline" then
		return { behavior = "deny", message = mapped.reason }
	end
	if mapped.kind == "question" then
		if requests.has_secret_question(mapped.raw_questions) then
			return { behavior = "deny", message = "Secret user input questions are not supported." }
		end
		local items, text_by_id = requests.map_questions(mapped.raw_questions)
		if #items == 0 then
			return { behavior = "deny", message = "AskUserQuestion request contained no valid questions." }
		end
		local answers = self.sink.question(items, req_cancel)
		if req_cancel:is_cancelled() or self.failure then
			return
		end
		if not answers then
			return { behavior = "deny", message = "User declined to answer the question." }
		end
		local updated = requests.clone_object(mapped.raw_input)
		updated.answers = requests.map_answers(answers, text_by_id)
		return { behavior = "allow", updatedInput = updated }
	end

	local tool_name = mapped.tool_name
	local raw_input = mapped.raw_input
	local ask = mapped.ask
	---@cast tool_name -?
	---@cast raw_input -?
	---@cast ask -?
	if mapped.tool_use_id and not self.pending_tools[mapped.tool_use_id] then
		self.pending_tools[mapped.tool_use_id] = { name = tool_name, input = raw_input }
	end
	if self.run.level == "read-only" and requests.is_file_write_tool(tool_name) then
		return { behavior = "deny", message = "File writes are not allowed in read-only mode." }
	end
	if
		self.run.level ~= "full-access" and requests.is_denied_read(self.run, tool_name, raw_input, mapped.blocked_path)
	then
		return { behavior = "deny", message = "Reading this path is not allowed by the current permission mode." }
	end
	if
		self.run.level == "auto"
		and requests.is_file_write_tool(tool_name)
		and requests.can_auto_allow(self.run, tool_name, raw_input, mapped.blocked_path)
	then
		return { behavior = "allow", updatedInput = requests.sanitize_input(self.run, raw_input) }
	end
	local decision, reason = self.sink.approval(ask, req_cancel)
	if req_cancel:is_cancelled() or self.failure then
		return
	end
	if decision == "allow" then
		return { behavior = "allow", updatedInput = requests.sanitize_input(self.run, raw_input) }
	elseif decision == "abort" then
		self.aborted = true
		return { behavior = "deny", message = "Turn was aborted by the user.", interrupt = true },
			nil,
			nil,
			function()
				self:interrupt()
			end
	end
	return { behavior = "deny", message = requests.format_denial(tool_name, reason) }
end

function Connection:receive(frame)
	local kind = frame.type
	if kind == "keep_alive" then
		return
	elseif kind == "control_response" and requests.is_object(frame.response) then
		local resp = frame.response
		local id = requests.trimmed(resp.request_id)
		local pending = id and self.pending_controls[id]
		if id and pending then
			self.pending_controls[id] = nil
			pending:settle({ response = resp })
		end
		return
	elseif kind == "control_cancel_request" then
		local id = requests.trimmed(frame.request_id)
		if id then
			self:cancel_request(id)
		end
		return
	elseif kind == "control_request" then
		local id = requests.trimmed(frame.request_id)
		if not id or not requests.is_object(frame.request) then
			error("invalid control request", 0)
		end
		if self.failure then
			return
		end
		local req_cancel = mare.task.token()
		self.active_requests[id] = req_cancel
		mare.task.spawn(function()
			local ok, result, ctrl_err, fatal, after =
				pcall(self.handle_control_request, self, id, frame.request, req_cancel)
			local still_active = self.active_requests[id] == req_cancel
			if still_active then
				self.active_requests[id] = nil
			end
			if not still_active or req_cancel:is_cancelled() or self.failure then
				return
			end
			if ok then
				if ctrl_err then
					self:send_control_error(id, ctrl_err)
					if fatal then
						self:fail(fatal)
					end
				elseif result then
					self:send_control_success(id, result)
				end
				if after then
					after()
				end
				return
			end
			local cause = failure.from(result, self.label)
			self:send_control_error(id, "mare cannot answer this request.")
			self:fail(cause)
		end)
		return
	end

	if
		kind == "conversation_reset"
		or (kind == "system" and (frame.subtype == "conversation_reset" or frame.subtype == "session_reset"))
	then
		failure.raise("unsupported", self.label .. " tried to reset the delegated session.")
	end

	local sid = requests.trimmed(frame.session_id)
	if sid then
		if self.run and self.run.resume_session and sid ~= self.run.resume_session then
			failure.raise("process_failed", self.label .. " resumed a different session than requested.")
		end
		if not self.session_id then
			self.session_id = sid
			if self.run then
				self.run.vendor_session = sid
			end
		elseif sid ~= self.session_id then
			if kind == "result" or (kind == "system" and frame.subtype == "init") then
				failure.raise("process_failed", self.label .. " switched session identity before the task finished.")
			end
			return
		end
	end

	if not self.completion or not self.sink then
		return
	end
	if kind == "system" then
		if frame.subtype == "api_retry" and type(frame.error_status) == "number" then
			self.last_api_status = math.floor(frame.error_status)
		end
		return
	end
	if requests.trimmed(frame.parent_tool_use_id) then
		return
	end

	if kind == "stream_event" and requests.is_object(frame.event) then
		local event = frame.event
		if event.type == "message_start" then
			self.stream_seq = self.stream_seq + 1
			self.stream_blocks = {}
		elseif event.type == "content_block_start" and type(event.index) == "number" then
			local block = requests.is_object(event.content_block) and event.content_block or {}
			local btype = block.type
			if btype == "thinking" or btype == "text" then
				self.stream_blocks[event.index] = ("%s-%d-%d"):format(btype, self.stream_seq, event.index)
			end
		elseif
			event.type == "content_block_delta"
			and type(event.index) == "number"
			and requests.is_object(event.delta)
		then
			local delta = event.delta
			local part_id = self.stream_blocks[event.index] or ("part-%d-%d"):format(self.stream_seq, event.index)
			if delta.type == "thinking_delta" and type(delta.thinking) == "string" and delta.thinking ~= "" then
				self.sink.progress("thinking", delta.thinking, part_id)
			elseif delta.type == "text_delta" and type(delta.text) == "string" and delta.text ~= "" then
				self.sink.progress("text", delta.text, part_id)
			end
		end
	elseif kind == "assistant" and requests.is_object(frame.message) then
		local uuid = requests.trimmed(frame.uuid)
		if uuid then
			if self.seen_uuids[uuid] then
				return
			end
			self.seen_uuids[uuid] = true
		end
		local content = frame.message.content
		if type(content) == "table" and mare.json.is_array(content) then
			local text_parts = {}
			for _, block in ipairs(content) do
				if requests.is_object(block) then
					if block.type == "text" and type(block.text) == "string" and block.text:find("%S") then
						text_parts[#text_parts + 1] = block.text
					elseif block.type == "tool_use" then
						local id = requests.trimmed(block.id)
						local name = requests.trimmed(block.name)
						if id and name and not self.seen_tools[id] then
							self.seen_tools[id] = true
							local input = requests.is_object(block.input) and block.input or {}
							self.pending_tools[id] = { name = name, input = input }
							local lower = name:lower()
							if (lower == "bash" or lower == "powershell") and requests.trimmed(input.command) then
								self.sink.progress("command", input.command, id)
							end
						end
					end
				end
			end
			if #text_parts > 0 then
				self.last_assistant_text = table.concat(text_parts, "\n")
			end
		end
	elseif kind == "user" and requests.is_object(frame.message) then
		local content = frame.message.content
		if type(content) == "table" and mare.json.is_array(content) then
			for _, block in ipairs(content) do
				if requests.is_object(block) and block.type == "tool_result" then
					local id = requests.trimmed(block.tool_use_id)
					local tracked = id and self.pending_tools[id]
					if id and tracked then
						self.pending_tools[id] = nil
						local lower = tracked.name:lower()
						if (lower == "bash" or lower == "powershell") and requests.trimmed(tracked.input.command) then
							self.sink.progress(
								"command",
								tracked.input.command,
								id,
								block.is_error == true and "error" or "done"
							)
						elseif requests.is_file_write_tool(tracked.name) and block.is_error ~= true then
							local target = requests.write_target_path(tracked.name, tracked.input)
							if target then
								self.sink.changed(target)
							end
						end
					end
				end
			end
		end
	elseif kind == "result" then
		self.turn_ended = true
		local usage = requests.extract_usage(frame)
		if usage then
			self.sink.usage(usage)
		end
		if frame.is_error ~= true and type(frame.result) == "string" and frame.result:find("%S") then
			self.result_text = frame.result
		end
		self:cancel_all()
		self.completion:settle({ result = frame })
	end
end

---@param run external_agents.Run
function Connection:start_thread(run)
	self.run = run
	local proc = self.spawn(build_args(self.agent, run))
	self.proc = proc
	self.reaper = mare.task.spawn(function()
		proc:wait()
		proc:kill("KILL")
	end)
	self.reader = mare.task.spawn(function()
		self:read()
	end)
	local resp = self:control_request({ subtype = "initialize" }, INIT_TIMEOUT_MS)
	if resp.subtype == "error" then
		failure.raise(
			"unsupported",
			self.label .. " refused the stream-json handshake. Update the Claude Code CLI, then try again."
		)
	end
	if run.resume_session then
		local init_sid = requests.is_object(resp.response) and requests.trimmed(resp.response.session_id)
			or requests.trimmed(resp.session_id)
		if init_sid and init_sid ~= run.resume_session then
			failure.raise("process_failed", self.label .. " resumed a different session than requested.")
		end
		self.session_id = run.resume_session
		run.vendor_session = run.resume_session
	end
end

---@return string?
function Connection:answer()
	if self.result_text and self.result_text:find("%S") then
		return self.result_text
	end
	if self.last_assistant_text and self.last_assistant_text:find("%S") then
		return self.last_assistant_text
	end
	return nil
end

---@param run external_agents.Run
---@param prompt string
---@param sink external_agents.Sink
function Connection:turn(run, prompt, sink)
	self.run = run
	self.sink = sink
	if self.failure then
		error(self.failure, 0)
	end
	self.completion = self:waiter()
	self:send({
		type = "user",
		message = {
			role = "user",
			content = { { type = "text", text = prompt } },
		},
	})
	local res = self.completion:wait().result
	self.turn_ended = true
	local reason = requests.trimmed(res.terminal_reason)
	if self.aborted or (reason and ABORTED_REASONS[reason]) then
		failure.raise("cancelled", self.label .. " interrupted the task before it finished.")
	elseif res.is_error == true then
		if self.last_api_status == 401 or auth_failure_in(res) then
			failure.raise(
				"auth_required",
				("%s is not signed in. Run `claude auth login`, then try again."):format(self.label)
			)
		end
		local detail = type(res.api_error_status) == "number" and ("HTTP %d"):format(math.floor(res.api_error_status))
			or (requests.trimmed(res.subtype) and res.subtype:match("^[%w_]+$") or "error")
		failure.raise("process_failed", ("%s could not finish the task (%s)."):format(self.label, detail))
	elseif not self:answer() then
		failure.raise("process_failed", self.label .. " finished without an answer.")
	end
end

--- Send follow-up instructions to the active Claude Code turn as a stream-json user message.
---@param text string
function Connection:steer(text)
	if self.turn_ended or self.aborted or self.failure then
		error(self.label .. " run has already ended", 0)
	end
	if not self.proc or not self.completion then
		error(self.label .. " has not started the turn yet; try again in a moment", 0)
	end
	self:send({
		type = "user",
		message = {
			role = "user",
			content = { { type = "text", text = text } },
		},
	})
	if self.failure then
		error(self.failure.message, 0)
	end
end

---@return boolean whether a turn was running
function Connection:interrupt()
	self.turn_ended = true
	self:cancel_all()
	if not self.proc or not self.completion then
		return false
	end
	self.next_seq = self.next_seq + 1
	local id = "mare-ctrl-" .. tostring(self.next_seq)
	pcall(
		self.proc.write,
		self.proc,
		mare.json.encode({ type = "control_request", request_id = id, request = { subtype = "interrupt" } }) .. "\n"
	)
	return true
end

function Connection:close()
	self.turn_ended = true
	self:cancel_all()
	if self.reader then
		self.reader:abort()
	end
	if self.reaper then
		self.reaper:abort()
	end
end

--- Check that Claude Code is installed, new enough, and signed in.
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
			("`%s --version` failed. Reinstall the Claude Code CLI, then try again."):format(agent.command)
		)
	end
	if older(version, MIN_VERSION) then
		failure.raise(
			"unsupported",
			("%s %s is too old: mare needs %s or later. Update the Claude Code CLI, then try again."):format(
				label,
				table.concat(version, "."),
				table.concat(MIN_VERSION, ".")
			)
		)
	end
	local auth_proc = spawn({ "auth", "status", "--json" })
	local lines = {}
	while true do
		local line = auth_proc:read_line()
		if not line then
			break
		end
		lines[#lines + 1] = line
	end
	local status = auth_proc:wait()
	local text = table.concat(lines, "\n")
	local ok, parsed = pcall(mare.json.decode, text)
	if ok and requests.is_object(parsed) and type(parsed.loggedIn) == "boolean" then
		if not parsed.loggedIn then
			failure.raise(
				"auth_required",
				("%s is not signed in. Run `claude auth login`, then try again."):format(label)
			)
		end
		return table.concat(version, ".")
	end
	if not status.success then
		failure.raise(
			"misconfigured",
			label .. " could not read its sign-in status. Check its configuration, then try again."
		)
	end
	failure.raise(
		"misconfigured",
		label .. " returned an unexpected sign-in status. Check its configuration, then try again."
	)
end

--- Create a connection; the process is spawned in `start_thread` once the run's mode is known.
---@param agent external_agents.Agent
---@param spawn fun(args: string[]): mare.Process
---@return external_agents.ClaudeConnection
function M.open(agent, spawn)
	return setmetatable({
		agent = agent,
		label = agent.label,
		spawn = spawn,
		next_seq = 0,
		waiting = {},
		pending_controls = {},
		active_requests = {},
		seen_uuids = {},
		seen_tools = {},
		pending_tools = {},
		stream_blocks = {},
		stream_seq = 0,
	}, Connection)
end

return M
