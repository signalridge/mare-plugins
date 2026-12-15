local schema = require("workflow.schema")
local vm = require("workflow.vm")

local M = {}

M.MAX_RUN_LOGS = 500
M.MAX_LOG_CHARS = 4096

function M.extract_subagent_id(handle)
	if type(handle) ~= "table" and type(handle) ~= "userdata" then
		return nil
	end
	local fn = handle.subagent_id
	if type(fn) == "function" then
		local ok, sid = pcall(fn, handle)
		if ok and type(sid) == "string" and sid ~= "" then
			return sid
		end
	elseif type(fn) == "string" and fn ~= "" then
		return fn
	end
	return nil
end

function M.make_semaphore(limit)
	local active = 0
	local unconfirmed = 0
	local exhausted = false
	local waiters = {}

	local function wake_next()
		while #waiters > 0 do
			local entry = table.remove(waiters, 1)
			if not entry.cancelled and entry.tx:send(true) then
				return true
			end
		end
		return false
	end

	local function acquire(cancel)
		while active >= limit do
			if exhausted then
				return false, "exhausted"
			end
			if cancel and cancel:is_cancelled() then
				return false
			end
			local tx, rx = mare.task.channel(1)
			local entry = { tx = tx, cancelled = false, rejected = false }
			waiters[#waiters + 1] = entry
			local idx = mare.task.select(function()
				rx:recv()
				return true
			end, function()
				cancel:wait()
				return false
			end)
			if exhausted or entry.rejected then
				return false, "exhausted"
			end
			if idx == 2 or (cancel and cancel:is_cancelled()) then
				entry.cancelled = true
				for i = #waiters, 1, -1 do
					if waiters[i] == entry then
						table.remove(waiters, i)
						break
					end
				end
				if (idx == 1 or (rx.try_recv and rx:try_recv() ~= nil)) and active < limit then
					wake_next()
				end
				return false
			end
		end
		if exhausted then
			return false, "exhausted"
		end
		active = active + 1
		return true
	end

	local function release()
		if active > 0 then
			active = active - 1
		end
		if not exhausted and active < limit then
			wake_next()
		end
	end

	-- When a child times out without stop confirmation, it retains its occupied
	-- semaphore slot permanently. Once all slots are occupied by unconfirmed
	-- children, wake and reject all queued waiters instead of hanging forever.
	local function mark_unconfirmed()
		unconfirmed = unconfirmed + 1
		if unconfirmed >= limit then
			exhausted = true
			while #waiters > 0 do
				local entry = table.remove(waiters, 1)
				if not entry.cancelled then
					entry.rejected = true
					entry.tx:send(true)
				end
			end
		end
	end

	return { acquire = acquire, release = release, mark_unconfirmed = mark_unconfirmed }
end

function M.make_job_buffer(max_bytes)
	local chunks = {}
	local head = 1
	local tail_idx = 0
	local total = 0
	local retained = 0
	local dropped = 0
	local read_pos = 0
	local limit = math.max(0, math.floor(tonumber(max_bytes) or (512 * 1024)))

	local function full_text()
		if head > tail_idx then
			return ""
		end
		if head == tail_idx then
			return chunks[head]
		end
		local text = table.concat(chunks, "", head, tail_idx)
		chunks = { text }
		head = 1
		tail_idx = 1
		return text
	end

	local function utf8_cut_bytes(text, bytes, keep)
		if bytes <= 0 or text == "" then
			return ""
		end
		return mare.text.cut(text, bytes, { keep = keep, unit = "bytes" })
	end

	local function utf8_next_char_start(text, idx)
		local len = #text
		while idx <= len do
			local b = text:byte(idx)
			if b < 0x80 or b >= 0xC0 then
				return idx
			end
			idx = idx + 1
		end
		return len + 1
	end

	local function append(line)
		local s = tostring(line)
		if not s:match("\n$") then
			s = s .. "\n"
		end
		tail_idx = tail_idx + 1
		chunks[tail_idx] = s
		total = total + #s
		retained = retained + #s
		if retained > limit then
			while head <= tail_idx and (retained - #chunks[head]) >= limit do
				local len = #chunks[head]
				chunks[head] = nil
				head = head + 1
				retained = retained - len
				dropped = dropped + len
			end
			if head <= tail_idx and retained > limit then
				local chunk = chunks[head]
				local keep = #chunk - (retained - limit)
				local trimmed = utf8_cut_bytes(chunk, keep, "tail")
				local diff = #chunk - #trimmed
				retained = retained - diff
				dropped = dropped + diff
				if #trimmed == 0 then
					chunks[head] = nil
					head = head + 1
				else
					chunks[head] = trimmed
				end
			end
			if head > tail_idx then
				chunks = {}
				head = 1
				tail_idx = 0
			elseif head > 256 and (head - 1) * 2 >= tail_idx then
				local shifted = {}
				for i = head, tail_idx do
					shifted[#shifted + 1] = chunks[i]
				end
				chunks = shifted
				head = 1
				tail_idx = #shifted
			end
		end
	end

	local function read_at(offset, opts)
		local text = full_text()
		local base = total - #text
		local req = math.max(0, math.floor(tonumber(offset) or 0))
		local req_dropped = base > req and (base - req) or 0
		local start_abs = math.max(base, req)
		local rel = utf8_next_char_start(text, start_abs - base + 1)
		start_abs = base + rel - 1
		local slice = rel <= #text and text:sub(rel) or ""
		local cap = opts and tonumber(opts.max_bytes)
		if cap ~= nil then
			cap = math.max(0, math.floor(cap))
			if cap == 0 then
				slice = ""
			elseif #slice > cap then
				slice = utf8_cut_bytes(slice, cap, "head")
			end
		end
		return {
			text = slice,
			next = start_abs + #slice,
			dropped = req_dropped,
		}
	end

	local function read_consuming(opts)
		local r = read_at(read_pos, opts)
		read_pos = r.next
		return {
			text = r.text,
			dropped = r.dropped,
			done = false,
		}
	end

	local function tail(n)
		local text = full_text()
		local bytes = tonumber(n) or 4096
		if #text <= bytes then
			return text
		end
		return utf8_cut_bytes(text, bytes, "tail")
	end

	return {
		append = append,
		read_at = read_at,
		read_consuming = read_consuming,
		tail = tail,
		stats = function()
			return total, math.max(0, total - read_pos)
		end,
	}
end

function M.parse_structured_output(res, compiled_schema, max_chars)
	local value = nil
	if type(res.text) == "string" and res.text ~= "" then
		local ok, decoded = pcall(mare.json.decode_lossless, res.text)
		if ok and type(decoded) == "table" then
			value = decoded
		end
	end
	if value == nil then
		value = res.structured
	end
	if value == nil then
		return nil, "subagent did not produce structured JSON matching schema"
	end
	local ok_val, err = schema.validate_value(compiled_schema, value)
	if not ok_val then
		return nil, "schema validation failed: " .. tostring(err)
	end
	if max_chars and max_chars > 0 then
		local ok_enc, encoded = pcall(mare.json.encode, value)
		if ok_enc and type(encoded) == "string" then
			local clen = utf8.len(encoded) or #encoded
			if clen > max_chars then
				return nil, ("structured output exceeds child_result_chars limit (%d > %d)"):format(clen, max_chars)
			end
		end
	end
	return value
end

function M.classify_wait_outcome(wait_ok, res)
	if not wait_ok then
		local mare_lib = require("mare_lib")
		local raw = mare_lib.error_message(res) or tostring(res)
		local msg = vm.clean_error(raw)
		if msg == "" then
			msg = tostring(raw)
		end
		local explicit_code = nil
		if type(res) == "table" then
			local code = res.code
			if code == nil or code == "" then
				code = res.error_kind
			end
			if code ~= nil and code ~= "" then
				explicit_code = code
			end
		end
		local is_cancelled = explicit_code == "cancelled"
			or explicit_code == "aborted"
			or (explicit_code == nil and (msg == "cancelled" or msg == "aborted"))
		local st = is_cancelled and "cancelled" or "failed"
		return { ok = false, status = st, error = msg }
	end
	if type(res) ~= "table" then
		return { ok = false, status = "failed", error = "unexpected subagent result" }
	end
	if res.error or res.ok == false then
		local is_unconfirmed = res.stop_unconfirmed == true or res.status == "stop_unconfirmed"
		local is_cancelled = res.error_kind == "cancelled"
			or res.error_kind == "aborted"
			or (res.error_kind == nil and res.status == "cancelled")
		local st = is_unconfirmed and "stop_unconfirmed" or (is_cancelled and "cancelled" or "failed")
		return {
			ok = false,
			status = st,
			stop_unconfirmed = is_unconfirmed or nil,
			error = tostring(require("mare_lib").error_message(res.error) or res.error or st),
			usage = res.usage,
		}
	end
	return {
		ok = true,
		status = "completed",
		text = res.text or "",
		structured = res.structured,
		usage = res.usage,
	}
end

function M.default_spawn_runner(spawn_opts, opts)
	local ok, handle_or_err = pcall(mare.subagent.start, spawn_opts)
	if not ok then
		return { ok = false, status = "failed", error = tostring(handle_or_err) }
	end
	local handle = handle_or_err
	local active = true
	if opts.on_handle then
		opts.on_handle(handle)
	end

	local ev_task = nil
	if type(handle.next_event) == "function" and opts.on_event then
		ev_task = mare.task.spawn(function()
			while active do
				local ok_ev, ev = pcall(handle.next_event, handle)
				if not ok_ev or not ev then
					break
				end
				opts.on_event(ev)
			end
		end)
	end

	local wait_settled = false
	local wait_ok, res = nil, nil
	local wait_task = mare.task.spawn(function()
		local wok, wres = pcall(handle.wait, handle)
		wait_ok, res = wok, wres
		wait_settled = true
	end)
	local _spawn_tasks_guard <close> = setmetatable({}, {
		__close = function()
			active = false
			if ev_task then
				pcall(ev_task.abort, ev_task)
			end
			if wait_task and not wait_settled then
				pcall(wait_task.abort, wait_task)
			end
		end,
	})

	local timeout_ms = opts.timeout_ms
	local cancel = opts.cancel
	local done

	if timeout_ms and timeout_ms > 0 then
		local finished, idx = mare.task.timeout(timeout_ms, function()
			return mare.task.select(function()
				wait_task:wait()
				return true
			end, function()
				cancel:wait()
				return false
			end)
		end)
		if not finished then
			done = "timed_out"
		elseif idx == 2 then
			done = "cancelled"
		else
			done = "settled"
		end
	else
		local idx = mare.task.select(function()
			wait_task:wait()
			return true
		end, function()
			cancel:wait()
			return false
		end)
		if idx == 2 then
			done = "cancelled"
		else
			done = "settled"
		end
	end

	local stop_unconfirmed = false
	if done == "timed_out" or done == "cancelled" then
		pcall(handle.cancel, handle)
		if not wait_settled then
			local rem_ms = opts.stop_grace_ms or 3000
			if opts.get_stop_deadline then
				rem_ms = math.max(0, math.floor(opts.get_stop_deadline() - mare.task.clock()))
			end
			if rem_ms > 0 then
				mare.task.timeout(rem_ms, function()
					pcall(wait_task.wait, wait_task)
				end)
			end
		end
		if not wait_settled then
			stop_unconfirmed = true
			pcall(wait_task.abort, wait_task)
		end
	end

	active = false
	if ev_task then
		pcall(ev_task.abort, ev_task)
	end

	if stop_unconfirmed then
		return {
			ok = false,
			status = "stop_unconfirmed",
			stop_unconfirmed = true,
			error = done == "timed_out" and ("subagent timed out and stop_unconfirmed after %dms"):format(timeout_ms)
				or "stop_unconfirmed",
		}
	end
	if done == "timed_out" then
		return { ok = false, status = "failed", error = ("subagent timed out after %dms"):format(timeout_ms) }
	end
	local wait_outcome = wait_settled and M.classify_wait_outcome(wait_ok, res) or nil
	if done == "settled" and wait_outcome then
		return wait_outcome
	end
	if wait_outcome and wait_outcome.status == "failed" then
		return wait_outcome
	end
	if done == "cancelled" or (cancel and cancel:is_cancelled()) then
		return wait_outcome and wait_outcome.status == "cancelled" and wait_outcome
			or { ok = false, status = "cancelled", error = "cancelled" }
	end
	return wait_outcome or { ok = false, status = "failed", error = "unexpected subagent result" }
end

return M
