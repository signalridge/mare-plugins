-- Read-only snapshot and inspect projections for workflow runs, keeping payloads bounded.
local M = {}

M.MAX_SNAPSHOT_RUNS = 20
M.MAX_PAYLOAD_BYTES = 512 * 1024
M.MAX_SNAPSHOT_LOG_BYTES = 64 * 1024
M.MAX_INSPECT_LOG_BYTES = 256 * 1024
M.MAX_LOG_ENTRY_BYTES = 4096
M.MAX_SNAPSHOT_AGENTS_PER_RUN = 100
M.MAX_INSPECT_AGENTS_PER_RUN = 500
M.MAX_AGENT_TEXT_BYTES = 2048

local function json_array(t)
	return mare.json.array(t or {})
end
M.json_array = json_array

local function sanitize_utf8(s)
	if type(s) ~= "string" then
		return s
	end
	if utf8 and type(utf8.len) == "function" then
		if utf8.len(s) ~= nil then
			return s
		end
	end
	local out = {}
	local i = 1
	local len = #s
	while i <= len do
		local b1 = string.byte(s, i)
		local seq_len = 0
		if b1 < 0x80 then
			seq_len = 1
		elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
			local b2 = string.byte(s, i + 1)
			if b2 >= 0x80 and b2 <= 0xBF then
				seq_len = 2
			end
		elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
			local b2, b3 = string.byte(s, i + 1, i + 2)
			local valid_b2 = (b1 == 0xE0 and b2 >= 0xA0 and b2 <= 0xBF)
				or (b1 == 0xED and b2 >= 0x80 and b2 <= 0x9F)
				or (b1 ~= 0xE0 and b1 ~= 0xED and b2 >= 0x80 and b2 <= 0xBF)
			if valid_b2 and b3 >= 0x80 and b3 <= 0xBF then
				seq_len = 3
			end
		elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
			local b2, b3, b4 = string.byte(s, i + 1, i + 3)
			local valid_b2 = (b1 == 0xF0 and b2 >= 0x90 and b2 <= 0xBF)
				or (b1 == 0xF4 and b2 >= 0x80 and b2 <= 0x8F)
				or (b1 >= 0xF1 and b1 <= 0xF3 and b2 >= 0x80 and b2 <= 0xBF)
			if valid_b2 and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
				seq_len = 4
			end
		end
		if seq_len > 0 then
			out[#out + 1] = s:sub(i, i + seq_len - 1)
			i = i + seq_len
		else
			out[#out + 1] = "?"
			i = i + 1
		end
	end
	return table.concat(out)
end
M.sanitize_utf8 = sanitize_utf8

local function clip_utf8_bytes(s, max_bytes)
	if type(s) ~= "string" then
		return s, false
	end
	s = sanitize_utf8(s)
	if #s <= max_bytes then
		return s, false
	end
	local limit = math.max(0, max_bytes - 3)
	while limit > 0 do
		local b = string.byte(s, limit + 1)
		if b and b >= 0x80 and b < 0xC0 then
			limit = limit - 1
		else
			break
		end
	end
	return s:sub(1, limit) .. "...", true
end
M.clip_utf8_bytes = clip_utf8_bytes

local function finite_num(v)
	local n = type(v) == "number" and v or tonumber(v)
	if n and n == n and n ~= math.huge and n ~= -math.huge then
		return math.floor(n)
	end
	return nil
end

local function optional_string(v)
	if type(v) == "string" then
		return sanitize_utf8(v)
	end
	return nil
end

local function encoded_size(val)
	local ok, encoded = pcall(mare.json.encode_strict, val)
	if ok and type(encoded) == "string" then
		return #encoded
	end
	return M.MAX_PAYLOAD_BYTES + 1
end
M.encoded_size = encoded_size

local function copy_usage(u)
	if type(u) ~= "table" then
		return nil
	end
	return {
		input = finite_num(u.input) or 0,
		output = finite_num(u.output) or 0,
		reasoning = finite_num(u.reasoning) or 0,
		cache_read = finite_num(u.cache_read) or 0,
		cache_write = finite_num(u.cache_write) or 0,
	}
end

local function slice_tail(arr, start_idx)
	local out = json_array({})
	for i = start_idx, #arr do
		out[#out + 1] = arr[i]
	end
	return out
end
M.slice_tail = slice_tail

function M.project_run(run, max_logs, max_log_bytes, max_agents, max_agent_text_bytes, id_hooks)
	local agents_out = json_array({})
	local run_truncated = false
	local running_count, queued_count, completed_count, failed_count, cancelled_count, interrupted_count =
		0, 0, 0, 0, 0, 0
	local phase_order = {}
	local phase_map = {}
	local function ensure_phase(title, meta_phase)
		local key = (type(title) == "string" and title ~= "") and sanitize_utf8(title) or "(default)"
		local entry = phase_map[key]
		if not entry then
			entry = {
				title = key,
				detail = optional_string(meta_phase and meta_phase.detail),
				model = optional_string(meta_phase and meta_phase.model),
				total = 0,
				running = 0,
				queued = 0,
				completed = 0,
				failed = 0,
				cancelled = 0,
				interrupted = 0,
				status = "pending",
			}
			phase_map[key] = entry
			phase_order[#phase_order + 1] = entry
		elseif meta_phase then
			entry.detail = entry.detail or optional_string(meta_phase.detail)
			entry.model = entry.model or optional_string(meta_phase.model)
		end
		return entry
	end
	if type(run.meta) == "table" and type(run.meta.phases) == "table" then
		for _, mp in ipairs(run.meta.phases) do
			if type(mp) == "table" and type(mp.title) == "string" and mp.title ~= "" then
				ensure_phase(mp.title, mp)
			end
		end
	end
	if type(run.phase_order) == "table" then
		for _, title in ipairs(run.phase_order) do
			if type(title) == "string" and title ~= "" then
				ensure_phase(title)
			end
		end
	end
	local agents_list = type(run.agents) == "table" and run.agents or {}
	local total_agents = #agents_list
	local agent_start = (max_agents and total_agents > max_agents) and (total_agents - max_agents + 1) or 1
	if agent_start > 1 then
		run_truncated = true
	end
	for idx, a in ipairs(agents_list) do
		local st = sanitize_utf8(tostring(a.status or "queued"))
		if st == "running" then
			running_count = running_count + 1
		elseif st == "queued" then
			queued_count = queued_count + 1
		elseif st == "completed" then
			completed_count = completed_count + 1
		elseif st == "cancelled" then
			cancelled_count = cancelled_count + 1
		elseif st == "interrupted" or st == "stop_unconfirmed" then
			interrupted_count = interrupted_count + 1
		else
			failed_count = failed_count + 1
		end
		local p_entry = ensure_phase(a.phase)
		p_entry.total = p_entry.total + 1
		if st == "running" then
			p_entry.running = p_entry.running + 1
		elseif st == "queued" then
			p_entry.queued = p_entry.queued + 1
		elseif st == "completed" then
			p_entry.completed = p_entry.completed + 1
		elseif st == "cancelled" then
			p_entry.cancelled = p_entry.cancelled + 1
		elseif st == "interrupted" or st == "stop_unconfirmed" then
			p_entry.interrupted = p_entry.interrupted + 1
		else
			p_entry.failed = p_entry.failed + 1
		end
		if idx >= agent_start then
			local sum_text, sum_clipped =
				clip_utf8_bytes(optional_string(a.summary), max_agent_text_bytes or M.MAX_AGENT_TEXT_BYTES)
			local err_text, err_clipped =
				clip_utf8_bytes(optional_string(a.error), max_agent_text_bytes or M.MAX_AGENT_TEXT_BYTES)
			if sum_clipped or err_clipped then
				run_truncated = true
			end
			agents_out[#agents_out + 1] = {
				seq = finite_num(a.seq) or #agents_out + 1,
				label = sanitize_utf8(tostring(a.label or ("agent-" .. tostring(a.seq or (#agents_out + 1))))),
				phase = optional_string(a.phase),
				status = st,
				model = optional_string(a.model),
				duration_ms = finite_num(a.duration_ms),
				started_at_ms = finite_num(a.started_at_ms),
				ended_at_ms = finite_num(a.ended_at_ms),
				tool_calls = finite_num(a.tool_calls) or 0,
				summary = sum_text,
				error = err_text,
				usage = copy_usage(a.usage),
			}
		end
	end
	local clean_current_phase = optional_string(run.current_phase)
	local phases_out = json_array({})
	for _, p in ipairs(phase_order) do
		if p.running > 0 then
			p.status = "running"
		elseif p.failed > 0 then
			p.status = "failed"
		elseif p.interrupted > 0 then
			p.status = "interrupted"
		elseif p.cancelled > 0 and p.completed == 0 then
			p.status = "cancelled"
		elseif p.total > 0 and p.completed + p.cancelled == p.total then
			p.status = "completed"
		elseif clean_current_phase == p.title and run.status == "running" then
			p.status = "running"
		elseif p.queued > 0 then
			p.status = "queued"
		else
			p.status = "pending"
		end
		phases_out[#phases_out + 1] = p
	end
	local logs_out = json_array({})
	if type(run.logs) == "table" and max_logs > 0 then
		local min_idx = math.max(1, #run.logs - max_logs + 1)
		if min_idx > 1 then
			run_truncated = true
		end
		local reversed = {}
		local used_bytes = 0
		local log_budget = max_log_bytes or M.MAX_SNAPSHOT_LOG_BYTES
		for i = #run.logs, min_idx, -1 do
			local item = run.logs[i]
			local entry = nil
			local entry_bytes = 0
			if type(item) == "table" then
				local msg, msg_clipped = clip_utf8_bytes(tostring(item.message or ""), M.MAX_LOG_ENTRY_BYTES)
				if msg_clipped then
					run_truncated = true
				end
				entry = {
					ts_ms = finite_num(item.ts_ms or item.timestamp),
					phase = optional_string(item.phase),
					message = msg,
				}
				entry_bytes = #msg + #(tostring(item.phase or "")) + 48
			elseif type(item) == "string" then
				local msg, msg_clipped = clip_utf8_bytes(item, M.MAX_LOG_ENTRY_BYTES)
				if msg_clipped then
					run_truncated = true
				end
				entry = { message = msg }
				entry_bytes = #msg + 24
			end
			if entry then
				if #reversed > 0 and used_bytes + entry_bytes > log_budget then
					run_truncated = true
					break
				end
				used_bytes = used_bytes + entry_bytes
				reversed[#reversed + 1] = entry
			end
		end
		for i = #reversed, 1, -1 do
			logs_out[#logs_out + 1] = reversed[i]
		end
	end
	local started_at_ms = finite_num(run.started_at_ms)
	local ended_at_ms = finite_num(run.ended_at_ms)
	local duration_ms = finite_num(run.duration_ms)
	if duration_ms == nil then
		if ended_at_ms and started_at_ms then
			local diff = finite_num(ended_at_ms - started_at_ms)
			if diff then
				duration_ms = math.max(0, diff)
			end
		else
			local sc = tonumber(run.started_clock)
			if sc and sc == sc and sc ~= math.huge and sc ~= -math.huge then
				local now_c = tonumber(mare.task.clock())
				if now_c and now_c == now_c and now_c ~= math.huge and now_c ~= -math.huge then
					duration_ms = finite_num(math.max(0, math.floor(now_c - sc)))
				end
			end
		end
	end
	local run_err, err_clipped = clip_utf8_bytes(optional_string(run.error), M.MAX_AGENT_TEXT_BYTES)
	if err_clipped then
		run_truncated = true
	end
	local raw_id = tostring(run.run_id)
	local out_id = raw_id
	if #raw_id > 128 then
		out_id = id_hooks.unique_bounded(raw_id)
		run_truncated = true
	else
		local clean_id = sanitize_utf8(raw_id)
		if clean_id ~= raw_id then
			out_id = clean_id
			id_hooks.record_alias(clean_id, raw_id)
		end
	end
	local out_status, status_clipped = clip_utf8_bytes(tostring(run.status or "completed"), 64)
	if status_clipped then
		run_truncated = true
	end
	local out = {
		run_id = out_id,
		name = sanitize_utf8(tostring(run.name or out_id)),
		description = sanitize_utf8(tostring(run.description or "")),
		status = out_status,
		background = run.background == true,
		current_phase = clean_current_phase,
		started_at_ms = started_at_ms,
		ended_at_ms = ended_at_ms,
		duration_ms = duration_ms,
		error = run_err,
		stop_unconfirmed = run.stop_unconfirmed == true,
		resumable = run.resumable == true,
		resume_of = optional_string(run.resume_of),
		reused = finite_num(run.reused),
		counts = {
			total = total_agents,
			running = running_count,
			queued = queued_count,
			completed = completed_count,
			failed = failed_count,
			cancelled = cancelled_count,
			interrupted = interrupted_count,
		},
		phases = phases_out,
		agents = agents_out,
		logs = logs_out,
	}
	if run_truncated then
		out.truncated = true
	end
	return out
end

function M.shrink_run_to_fit(run_out, max_bytes, container, id_hooks)
	local target = container or run_out
	if encoded_size(target) <= max_bytes then
		return
	end

	run_out.truncated = true
	if container and container ~= run_out then
		container.truncated = true
	end

	local orig_logs = run_out.logs
	local orig_agents = run_out.agents
	local orig_phases = run_out.phases

	local log_costs, logs_bytes = {}, 0
	for i, item in ipairs(orig_logs) do
		local c = encoded_size(item) + 1
		log_costs[i] = c
		logs_bytes = logs_bytes + c
	end
	local agent_costs, agents_bytes = {}, 0
	for i, item in ipairs(orig_agents) do
		local c = encoded_size(item) + 1
		agent_costs[i] = c
		agents_bytes = agents_bytes + c
	end
	local phase_costs, phases_bytes = {}, 0
	for i, item in ipairs(orig_phases) do
		local c = encoded_size(item) + 1
		phase_costs[i] = c
		phases_bytes = phases_bytes + c
	end

	run_out.logs = json_array({})
	run_out.agents = json_array({})
	run_out.phases = json_array({})
	local skeleton_bytes = encoded_size(target)
	local est_total = skeleton_bytes + logs_bytes + agents_bytes + phases_bytes

	local log_start = 1
	while log_start <= #orig_logs and est_total > max_bytes do
		est_total = est_total - log_costs[log_start]
		log_start = log_start + 1
	end

	local agent_start = 1
	while agent_start <= #orig_agents and est_total > max_bytes do
		est_total = est_total - agent_costs[agent_start]
		agent_start = agent_start + 1
	end

	local phase_start = 1
	if est_total > max_bytes and #orig_phases > 0 then
		local new_phases_bytes = 0
		for i, p in ipairs(orig_phases) do
			if type(p.detail) == "string" and #p.detail > 128 then
				p.detail = clip_utf8_bytes(p.detail, 128)
			end
			if type(p.title) == "string" and #p.title > 128 then
				p.title = clip_utf8_bytes(p.title, 128)
			end
			if type(p.model) == "string" and #p.model > 64 then
				p.model = clip_utf8_bytes(p.model, 64)
			end
			local c = encoded_size(p) + 1
			phase_costs[i] = c
			new_phases_bytes = new_phases_bytes + c
		end
		est_total = est_total - phases_bytes + new_phases_bytes
		while phase_start <= #orig_phases and est_total > max_bytes do
			est_total = est_total - phase_costs[phase_start]
			phase_start = phase_start + 1
		end
	end

	if est_total > max_bytes then
		if type(run_out.result_text) == "string" then
			local old_len = #run_out.result_text
			local avail = math.max(0, max_bytes - (est_total - old_len))
			if avail < 64 then
				run_out.result_text = nil
				est_total = est_total - old_len
			else
				run_out.result_text = clip_utf8_bytes(run_out.result_text, avail)
				est_total = est_total - old_len + #run_out.result_text
			end
		end
		if type(run_out.description) == "string" and #run_out.description > 128 then
			run_out.description = clip_utf8_bytes(run_out.description, 128)
		end
		if type(run_out.error) == "string" and #run_out.error > 128 then
			run_out.error = clip_utf8_bytes(run_out.error, 128)
		end
		if type(run_out.name) == "string" and #run_out.name > 128 then
			run_out.name = clip_utf8_bytes(run_out.name, 128)
		end
		if type(run_out.current_phase) == "string" and #run_out.current_phase > 128 then
			run_out.current_phase = clip_utf8_bytes(run_out.current_phase, 128)
		end
		if type(run_out.run_id) == "string" and #run_out.run_id > 128 then
			run_out.run_id = id_hooks.unique_bounded(run_out.run_id)
		end
		if type(run_out.status) == "string" and #run_out.status > 64 then
			run_out.status = clip_utf8_bytes(run_out.status, 64)
		end
	end

	run_out.logs = slice_tail(orig_logs, log_start)
	run_out.agents = slice_tail(orig_agents, agent_start)
	run_out.phases = slice_tail(orig_phases, phase_start)

	if encoded_size(target) > max_bytes then
		local safe_id = sanitize_utf8(id_hooks.unique_bounded(tostring(run_out.run_id or "run")))
		if #safe_id > 128 then
			safe_id = clip_utf8_bytes(safe_id, 128)
		end
		local safe_name = clip_utf8_bytes(tostring(run_out.name or "workflow"), 64)
		local safe_status = clip_utf8_bytes(tostring(run_out.status or "completed"), 64)
		local safe_counts = type(run_out.counts) == "table" and run_out.counts
			or {
				total = 0,
				running = 0,
				queued = 0,
				completed = 0,
				failed = 0,
				cancelled = 0,
				interrupted = 0,
			}
		local safe_stop_unconfirmed = run_out.stop_unconfirmed == true
		local safe_background = run_out.background == true
		for k in pairs(run_out) do
			run_out[k] = nil
		end
		run_out.run_id = safe_id
		run_out.name = safe_name
		run_out.description = ""
		run_out.status = safe_status
		run_out.background = safe_background
		run_out.stop_unconfirmed = safe_stop_unconfirmed
		run_out.counts = safe_counts
		run_out.phases = json_array({})
		run_out.agents = json_array({})
		run_out.logs = json_array({})
		run_out.truncated = true
	end
end

return M
