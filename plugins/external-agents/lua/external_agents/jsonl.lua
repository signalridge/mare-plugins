-- One line-delimited JSON-RPC 2.0 peer over a `mare.Process`: correlates requests, answers the
-- server's own requests, and turns a broken pipe, an exit or a handler error into one failure that
-- ends everything still waiting.
local failure = require("external_agents.failure")

local EXIT_FACT_MS = 500
local LOG_LINE_BYTES = 200

---@class external_agents.Peer
---@field proc mare.Process
---@field label string
---@field handlers external_agents.PeerHandlers
---@field waiting table<external_agents.Waiter, true>
---@field requests table<integer, {waiter: external_agents.Waiter, on_result?: fun(result: table)}>
---@field active_requests table<any, mare.Token>
---@field next_id integer
---@field failure? external_agents.Failure
---@field reader mare.Task
---@field reaper mare.Task
local Peer = {}
Peer.__index = Peer

local M = {}

---@param proc mare.Process
---@param label string
---@param handlers external_agents.PeerHandlers
---@return external_agents.Peer
function M.open(proc, label, handlers)
	---@type external_agents.Peer
	local self = setmetatable({
		proc = proc,
		label = label,
		handlers = handlers,
		waiting = {},
		requests = {},
		active_requests = {},
		next_id = 0,
	}, Peer)
	-- A leader that exits can leave a descendant holding its stdout open; ending the tree is what lets
	-- the reader reach EOF after it has drained every line.
	self.reaper = mare.task.spawn(function()
		proc:wait()
		proc:kill("KILL")
	end)
	self.reader = mare.task.spawn(function()
		self:read()
	end)
	return self
end

function Peer:read()
	while true do
		local line = self.proc:read_line()
		if not line then
			break
		end
		local ok, frame = pcall(mare.json.decode, line)
		if ok and type(frame) == "table" and not mare.json.is_array(frame) then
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

---@param frame table
function Peer:receive(frame)
	if frame.method and frame.id ~= nil then
		-- Run server requests off the reader fiber so a blocking UI dialog or a follow-up request
		-- (such as `turn/steer` after a deny reply) never stalls reading from the vendor process.
		if self.failure then
			return
		end
		local id = frame.id
		local req_cancel = mare.task.token()
		self.active_requests[id] = req_cancel
		mare.task.spawn(function()
			local ok, result, rpc_err, after =
				pcall(self.handlers.request, frame.method, frame.params or {}, req_cancel)
			local still_active = self.active_requests[id] == req_cancel
			if still_active then
				self.active_requests[id] = nil
			end
			if not still_active or req_cancel:is_cancelled() or self.failure then
				return
			end
			if ok then
				if rpc_err then
					self:send({ id = id, error = rpc_err })
				else
					self:send({ id = id, result = result })
				end
				if after then
					after()
				end
				return
			end
			local cause = failure.from(result, self.label)
			self:send({ id = id, error = { code = -32603, message = "mare cannot answer this request" } })
			self:fail(cause)
		end)
	elseif frame.method then
		self.handlers.notification(frame.method, frame.params or {})
	else
		local pending = self.requests[frame.id]
		if pending then
			self.requests[frame.id] = nil
			if frame.result and pending.on_result then
				pending.on_result(frame.result)
			end
			pending.waiter:settle({ response = frame })
		end
	end
end

---@param frame table
function Peer:send(frame)
	frame.jsonrpc = "2.0"
	local ok, err = pcall(self.proc.write, self.proc, mare.json.encode(frame) .. "\n")
	if not ok then
		mare.log("debug", ("external-agents: %s: write failed: %s"):format(self.label, tostring(err)))
		self:fail({
			code = "external_agent.process_failed",
			message = self.label .. " stopped accepting input before the task finished.",
		})
	end
end

--- Something to wait for that also ends when the connection fails.
---@return external_agents.Waiter
function Peer:waiter()
	local tx, rx = mare.task.channel()
	---@type external_agents.Waiter
	local waiter = {
		settle = function(waiter, outcome)
			self.waiting[waiter] = nil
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

--- Cancel one in-flight server request; its token is cancelled and no reply will be sent.
---@param id any
function Peer:cancel_request(id)
	local token = self.active_requests[id]
	if token then
		self.active_requests[id] = nil
		token:cancel()
	end
end

--- Cancel every in-flight server request.
function Peer:cancel_all()
	for id, token in pairs(self.active_requests) do
		self.active_requests[id] = nil
		token:cancel()
	end
end

--- The first failure wins: later ones are its consequences.
---@param cause external_agents.Failure
function Peer:fail(cause)
	if self.failure then
		return
	end
	self.failure = cause
	self:cancel_all()
	for waiter in pairs(self.waiting) do
		waiter:settle({ failure = cause })
	end
end

---@param method string
---@param params table
---@param on_result? fun(result: table) runs before the next frame is handled
---@return table? result, table? err the JSON-RPC error object
function Peer:request(method, params, on_result)
	self.next_id = self.next_id + 1
	local id = self.next_id
	local waiter = self:waiter()
	self.requests[id] = { waiter = waiter, on_result = on_result }
	self:send({ id = id, method = method, params = params })
	local response = waiter:wait().response
	if response.error then
		return nil, response.error
	end
	return response.result
end

---@param method string
---@param params? table
function Peer:notify(method, params)
	self:send({ method = method, params = params })
end

function Peer:close()
	self:cancel_all()
	self.reader:abort()
	self.reaper:abort()
end

return M
