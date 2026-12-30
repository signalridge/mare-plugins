-- Jobs adapter for a background external-agent run: a bounded activity buffer with absolute byte
-- offsets, the final result appended last so it appears in the completion notice, and `write` routed
-- to the driver's steer method.
local MAX_ACTIVITY_BYTES = 64 * 1024
local DEFAULT_READ_BYTES = 50 * 1024
local DEFAULT_GRACE_MS = 3000

local M = {}

local function is_utf8_cont(byte)
	return byte ~= nil and (byte & 0xC0) == 0x80
end

local function utf8_ceil(text, pos)
	while pos <= #text and is_utf8_cont(text:byte(pos)) do
		pos = pos + 1
	end
	return pos
end

local function utf8_floor(text, pos)
	if pos >= #text then
		return #text
	end
	local orig = pos
	while pos > 0 and is_utf8_cont(text:byte(pos + 1)) do
		pos = pos - 1
	end
	return pos > 0 and pos or orig
end

---@class external_agents.OutputBuffer
---@field base_offset integer absolute byte offset of `buf:sub(1, 1)`
---@field total_bytes integer total bytes appended since creation
---@field read_cursor integer absolute byte offset of the next consuming `read`
---@field buf string retained bytes
---@field finalized boolean whether the final result block has been appended
local Buffer = {}
Buffer.__index = Buffer

---@return external_agents.OutputBuffer
function M.buffer()
	return setmetatable({
		base_offset = 0,
		total_bytes = 0,
		read_cursor = 0,
		buf = "",
		finalized = false,
	}, Buffer)
end

--- Append live activity text, dropping the oldest bytes past `MAX_ACTIVITY_BYTES`.
---@param chunk string
function Buffer:append(chunk)
	if self.finalized or type(chunk) ~= "string" or chunk == "" then
		return
	end
	self.buf = self.buf .. chunk
	self.total_bytes = self.total_bytes + #chunk
	if #self.buf > MAX_ACTIVITY_BYTES then
		local cut = #self.buf - MAX_ACTIVITY_BYTES + 1
		local nl = self.buf:find("\n", cut, true)
		if nl and nl < #self.buf then
			cut = nl + 1
		else
			cut = utf8_ceil(self.buf, cut)
		end
		if cut > 1 then
			self.base_offset = self.base_offset + (cut - 1)
			self.buf = self.buf:sub(cut)
		end
	end
end

--- Append the terminal result block intact after any activity text.
---@param text string
function Buffer:finish(text)
	if self.finalized then
		return
	end
	self.finalized = true
	if type(text) ~= "string" or text == "" then
		return
	end
	local sep = ""
	if #self.buf > 0 then
		if self.buf:sub(-2) == "\n\n" then
			sep = ""
		elseif self.buf:sub(-1) == "\n" then
			sep = "\n"
		else
			sep = "\n\n"
		end
	end
	local piece = sep .. text
	self.buf = self.buf .. piece
	self.total_bytes = self.total_bytes + #piece
end

---@param start_offset integer
---@param max_bytes integer
---@return string text, integer dropped, integer next_offset
function Buffer:slice(start_offset, max_bytes)
	local pos = math.max(0, math.floor(tonumber(start_offset) or 0))
	local dropped = 0
	if pos < self.base_offset then
		dropped = self.base_offset - pos
		pos = self.base_offset
	end
	local rel = pos - self.base_offset + 1
	local avail = #self.buf - (rel - 1)
	if avail <= 0 then
		return "", dropped, pos
	end
	local limit = math.max(1, math.floor(tonumber(max_bytes) or DEFAULT_READ_BYTES))
	local take = math.min(avail, limit)
	if take < avail then
		local chunk = self.buf:sub(rel, rel + take - 1)
		local safe = utf8_floor(self.buf:sub(rel, math.min(#self.buf, rel + take + 2)), take)
		take = safe
		return chunk:sub(1, take), dropped, pos + take
	end
	local text = self.buf:sub(rel, rel + take - 1)
	return text, dropped, pos + take
end

---@param max_bytes? integer
---@return {text: string, dropped: integer, done: boolean}
function Buffer:read(max_bytes, exited)
	local text, dropped, next_pos = self:slice(self.read_cursor, max_bytes or DEFAULT_READ_BYTES)
	self.read_cursor = next_pos
	return {
		text = text,
		dropped = dropped,
		done = exited and self.read_cursor >= self.total_bytes or false,
	}
end

---@param offset integer
---@param max_bytes? integer
---@return {text: string, dropped: integer, next: integer}
function Buffer:read_at(offset, max_bytes)
	local text, dropped, next_pos = self:slice(offset, max_bytes or DEFAULT_READ_BYTES)
	return { text = text, dropped = dropped, next = next_pos }
end

---@param max_bytes? integer
---@return string
function Buffer:tail(max_bytes)
	local n = tonumber(max_bytes) or #self.buf
	if n <= 0 or #self.buf == 0 then
		return ""
	end
	if n >= #self.buf then
		return self.buf
	end
	local start = utf8_ceil(self.buf, #self.buf - math.floor(n) + 1)
	return self.buf:sub(start)
end

---@return integer
function Buffer:unread()
	return math.max(0, self.total_bytes - self.read_cursor)
end

local function exit_code(run)
	if run.status == "completed" then
		return 0
	elseif run.status == "cancelled" then
		return 130
	end
	return 1
end

---@class external_agents.JobSlot
---@field live? external_agents.Job
---@field finished mare.Token
---@field stopped boolean
---@field stop_opts? {grace_ms?: integer, immediate?: boolean}
---@field attach fun(self: external_agents.JobSlot, live: external_agents.Job)
---@field close fun(self: external_agents.JobSlot)

--- Create a `mare.Job` handle backed by a slot that is attached only once `jobs:track` accepts
--- the job, so a refused job never spawns a vendor process.
---@param run external_agents.Run
---@param buf external_agents.OutputBuffer
---@param can_steer boolean
---@param initial_live? external_agents.Job
---@return table handle, external_agents.JobSlot slot
function M.handle(run, buf, can_steer, initial_live)
	---@type external_agents.JobSlot
	local slot
	slot = {
		live = initial_live,
		finished = initial_live and initial_live.closed or mare.task.token(),
		stopped = false,
		stop_opts = nil,
		attach = function(self, live)
			self.live = live
			if self.stopped then
				live:stop("cancelled", self.stop_opts)
			end
		end,
		close = function(self)
			self.finished:cancel()
		end,
	}

	local handle = {}

	function handle:status()
		local exited = slot.finished:is_cancelled() or (slot.live ~= nil and slot.live.closed:is_cancelled())
		return {
			state = exited and "exited" or "running",
			code = exited and exit_code(run) or nil,
			elapsed_ms = math.max(0, math.floor((run.ended_at_ms or mare.task.now()) - run.started_at_ms)),
			unread = buf:unread(),
			bytes = buf.total_bytes,
		}
	end

	function handle:read(opts)
		local exited = slot.finished:is_cancelled() or (slot.live ~= nil and slot.live.closed:is_cancelled())
		return buf:read(opts and opts.max_bytes, exited)
	end

	function handle:read_at(offset, opts)
		return buf:read_at(offset, opts and opts.max_bytes)
	end

	function handle:tail(max_bytes)
		return buf:tail(max_bytes)
	end

	function handle:wait(opts)
		local exited = slot.finished:is_cancelled() or (slot.live ~= nil and slot.live.closed:is_cancelled())
		if not exited then
			local timeout_ms = opts and tonumber(opts.timeout_ms)
			local cancel = opts and opts.cancel
			local function wait_done()
				if cancel then
					mare.task.select(function()
						slot.finished:wait()
					end, function()
						cancel:wait()
					end)
				else
					slot.finished:wait()
				end
			end
			if timeout_ms then
				mare.task.timeout(math.max(0, math.floor(timeout_ms)), wait_done)
			else
				wait_done()
			end
		end
		return handle:status()
	end

	function handle:kill(sig)
		local opts = sig == "KILL" and { immediate = true } or nil
		slot.stopped = true
		slot.stop_opts = opts
		if slot.live then
			if not slot.live.closed:is_cancelled() then
				slot.live:stop("cancelled", opts)
			end
		else
			slot.finished:cancel()
		end
	end

	function handle:stop(opts)
		if slot.finished:is_cancelled() or (slot.live ~= nil and slot.live.closed:is_cancelled()) then
			return { stop_unconfirmed = false }
		end
		local grace_ms = (opts and tonumber(opts.grace_ms)) or DEFAULT_GRACE_MS
		local stop_opts = { grace_ms = math.max(0, math.floor(grace_ms)) }
		slot.stopped = true
		slot.stop_opts = stop_opts
		if not slot.live then
			slot.finished:cancel()
			return { stop_unconfirmed = false }
		end
		slot.live:stop("cancelled", stop_opts)
		local ended = mare.task.timeout(math.max(1000, grace_ms * 2 + 2000), function()
			slot.finished:wait()
		end)
		return { stop_unconfirmed = not ended }
	end

	function handle:write(data)
		local live = slot.live
		if slot.finished:is_cancelled() or (live ~= nil and (live.closed:is_cancelled() or live.turn_ended)) then
			error(("%s run has already ended"):format(run.label), 0)
		end
		if not can_steer then
			error("this agent cannot be steered", 0)
		end
		if not live or not live.connection then
			error(("%s has not started the session yet; try again in a moment"):format(run.label), 0)
		end
		live.connection:steer(data)
	end

	return handle, slot
end

---@param label string
---@param job_id string
---@param can_steer boolean
---@return string
function M.start_text(label, job_id, can_steer)
	local text = ("Started %s run %s in the background; you will get a notice when it finishes. Read progress with job_output"):format(
		label,
		job_id
	)
	if can_steer then
		return text .. "; send follow-up instructions with job_write."
	end
	return text .. "."
end

M.MAX_ACTIVITY_BYTES = MAX_ACTIVITY_BYTES

return M
