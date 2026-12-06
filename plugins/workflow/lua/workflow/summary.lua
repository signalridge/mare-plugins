local records = require("workflow.records")

local M = {}

local function format_duration(ms)
	local s = math.max(0, math.floor((ms or 0) / 1000))
	if s < 60 then
		return s .. "s"
	elseif s < 3600 then
		return ("%dm%02ds"):format(s // 60, s % 60)
	end
	return ("%dh%02dm"):format(s // 3600, (s % 3600) // 60)
end

local function clean_text(s)
	return tostring(s or ""):gsub("[%c]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
end

local function status_mark(status)
	if status == "completed" then
		return "✓", "MareSuccess"
	elseif status == "running" then
		return "◐", "MareAccent"
	elseif status == "cancelled" then
		return "⊘", "MareWarning"
	elseif status == "interrupted" or status == "stop_unconfirmed" then
		return "⚠", "MareWarning"
	end
	return "✗", "MareError"
end

function M.counts_of(run)
	if type(run.counts) == "table" then
		return run.counts
	end
	return records.count_agents(run.agents or {})
end

function M.compact_text(run)
	local c = M.counts_of(run)
	local sym = status_mark(run.status)
	local dur = format_duration(run.duration_ms or 0)
	local parts = {
		("%s %s"):format(sym, tostring(run.name or "workflow")),
		clean_text(run.description or ""),
		("%d agent%s"):format(c.total, c.total == 1 and "" or "s"),
	}
	local tallies = {}
	if c.completed > 0 then
		tallies[#tallies + 1] = c.completed .. " ✓"
	end
	if c.failed > 0 then
		tallies[#tallies + 1] = c.failed .. " ✗"
	end
	if c.cancelled > 0 then
		tallies[#tallies + 1] = c.cancelled .. " ⊘"
	end
	if c.interrupted > 0 then
		tallies[#tallies + 1] = c.interrupted .. " interrupted"
	end
	if #tallies > 0 then
		parts[#parts + 1] = table.concat(tallies, " ")
	end
	parts[#parts + 1] = dur
	local filtered = {}
	for _, p in ipairs(parts) do
		if p ~= "" then
			filtered[#filtered + 1] = p
		end
	end
	return table.concat(filtered, " · ")
end

local function fmt_tokens(usage)
	if type(usage) ~= "table" then
		return nil
	end
	local total = (tonumber(usage.input) or 0) + (tonumber(usage.output) or 0)
	if total <= 0 then
		return nil
	end
	if total >= 1000 then
		return ("%.1fk tok"):format(total / 1000)
	end
	return tostring(total) .. " tok"
end

function M.render_run(run, expanded)
	if type(run) ~= "table" then
		return nil
	end
	local _, hl = status_mark(run.status)
	local head = mare.ui.Line({ mare.ui.Span(M.compact_text(run)):hl(hl) })
	if not expanded then
		return head
	end

	local nodes = { head }
	local groups = {}
	local group_idx = {}
	for _, a in ipairs(run.agents or {}) do
		local pname = a.phase or "(default)"
		if not group_idx[pname] then
			group_idx[pname] = { title = a.phase, items = {} }
			groups[#groups + 1] = group_idx[pname]
		end
		table.insert(group_idx[pname].items, a)
	end

	for _, g in ipairs(groups) do
		if g.title then
			nodes[#nodes + 1] = mare.ui.Line({ mare.ui.Span("  " .. g.title):hl("MareBold") })
		end
		for _, a in ipairs(g.items) do
			local asym, ahl = status_mark(a.status)
			local dur = format_duration(a.duration_ms or 0)
			local tok = fmt_tokens(a.usage)
			local line_preview = a.status == "interrupted" and "interrupted"
				or clean_text(a.summary or a.error or a.status or "")
			local spans = {
				mare.ui.Span(("    %s %s"):format(asym, tostring(a.label or ("agent-" .. tostring(a.seq))))):hl(ahl),
				mare.ui.Span(("  %s"):format(a.status == "interrupted" and "interrupted" or a.status)):hl(ahl),
				mare.ui.Span(" · " .. dur):hl("MareDim"),
			}
			if tok then
				spans[#spans + 1] = mare.ui.Span(" · " .. tok):hl("MareDim")
			end
			if line_preview ~= "" and line_preview ~= a.status then
				spans[#spans + 1] = mare.ui.Span(" — " .. mare.text.trunc_width(line_preview, 80)):hl("MareMuted")
			end
			nodes[#nodes + 1] = mare.ui.Line(spans)
		end
	end

	if run.error then
		local vm_mod = require("workflow.vm")
		local clean = vm_mod.clean_error and vm_mod.clean_error(run.error) or tostring(run.error)
		nodes[#nodes + 1] = mare.ui.Line({ mare.ui.Span("  error: " .. clean_text(clean)):hl("MareError") })
	end
	return mare.ui.Lines(nodes)
end

function M.create(ctx, svc)
	local S = {}
	local history = {}
	local by_id = {}
	local alias_by_id = {}
	local alias_for_raw = {}
	local ui_ref = nil
	local restored_once = false
	local last_owner_id, last_owner_epoch

	local function current_owner()
		if not (svc.session and require("mare_lib").callable(svc.session.info)) then
			return nil, nil
		end
		local ok, info = pcall(svc.session.info, svc.session)
		if not ok or type(info) ~= "table" then
			return nil, nil
		end
		return info.session_id, info.session_epoch
	end

	local function invalidate_ui()
		if ui_ref and type(ui_ref.invalidate) == "function" then
			pcall(ui_ref.invalidate, ui_ref)
		end
	end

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

	local function bounded_run_id_base(raw_id)
		local hash16 = nil
		if mare and mare.crypto and type(mare.crypto.sha256) == "function" then
			local ok, digest = pcall(mare.crypto.sha256, raw_id)
			if ok and type(digest) == "string" and #digest >= 16 then
				hash16 = digest:sub(1, 16)
			end
		end
		if not hash16 then
			local h1, h2 = 2166136261, 0x9e3779b9
			for i = 1, #raw_id do
				local b = string.byte(raw_id, i)
				h1 = ((h1 ~ b) * 16777619) & 0xffffffff
				h2 = ((h2 * 131) + b + i) & 0xffffffff
			end
			hash16 = string.format("%08x%08x", h1, h2)
		end
		return clip_utf8_bytes(raw_id, 56) .. "#" .. hash16
	end

	local function unique_bounded_run_id(raw_id)
		if type(raw_id) ~= "string" or #raw_id <= 128 then
			return raw_id
		end
		local existing = alias_for_raw[raw_id]
		if existing and not (by_id[existing] and by_id[existing].run_id ~= raw_id) then
			alias_by_id[existing] = raw_id
			return existing
		end
		local base = bounded_run_id_base(raw_id)
		local cand = base
		local n = 0
		while (by_id[cand] and by_id[cand].run_id ~= raw_id) or (alias_by_id[cand] and alias_by_id[cand] ~= raw_id) do
			n = n + 1
			cand = base .. ":" .. tostring(n)
		end
		alias_by_id[cand] = raw_id
		alias_for_raw[raw_id] = cand
		return cand
	end

	local function index_run(run)
		if type(run) ~= "table" or type(run.run_id) ~= "string" then
			return
		end
		if not by_id[run.run_id] then
			history[#history + 1] = run
		else
			for i, existing in ipairs(history) do
				if existing.run_id == run.run_id then
					history[i] = run
					break
				end
			end
		end
		by_id[run.run_id] = run
		local displaced_raw = alias_by_id[run.run_id]
		if displaced_raw and displaced_raw ~= run.run_id then
			alias_by_id[run.run_id] = nil
			alias_for_raw[displaced_raw] = nil
			unique_bounded_run_id(displaced_raw)
		end
		if #run.run_id > 128 then
			unique_bounded_run_id(run.run_id)
		end
	end

	function S.track_run(run)
		index_run(run)
		invalidate_ui()
	end

	function S.record_run(run)
		index_run(run)
		invalidate_ui()
	end

	function S.rebuild()
		local sid, sepoch = current_owner()
		local same_session = restored_once and last_owner_id == sid and last_owner_epoch == sepoch
		if svc.session then
			local runs, err = records.reconstruct(svc.session)
			if not runs then
				if mare and type(mare.log) == "function" then
					pcall(mare.log, "warn", "workflow history restore failed: " .. tostring(err))
				end
				if not same_session then
					history = {}
					by_id = {}
					alias_by_id = {}
					alias_for_raw = {}
					restored_once = true
					last_owner_id, last_owner_epoch = sid, sepoch
				end
				return nil, err
			end
			history = {}
			by_id = {}
			alias_by_id = {}
			alias_for_raw = {}
			for _, run in ipairs(runs) do
				index_run(run)
			end
		else
			history = {}
			by_id = {}
			alias_by_id = {}
			alias_for_raw = {}
		end
		restored_once = true
		last_owner_id, last_owner_epoch = sid, sepoch
		return history
	end

	function S.list()
		return history
	end

	local function json_array(t)
		if mare and mare.json and type(mare.json.array) == "function" then
			return mare.json.array(t or {})
		end
		return t or {}
	end

	local MAX_SNAPSHOT_RUNS = 20
	local MAX_PAYLOAD_BYTES = 512 * 1024
	local MAX_SNAPSHOT_LOG_BYTES = 64 * 1024
	local MAX_INSPECT_LOG_BYTES = 256 * 1024
	local MAX_LOG_ENTRY_BYTES = 4096
	local MAX_SNAPSHOT_AGENTS_PER_RUN = 100
	local MAX_INSPECT_AGENTS_PER_RUN = 500
	local MAX_AGENT_TEXT_BYTES = 2048

	local function estimate_size(val, seen)
		local t = type(val)
		if t == "string" then
			return #val + 2
		elseif t == "number" or t == "boolean" then
			return 8
		elseif t ~= "table" then
			return 4
		end
		seen = seen or {}
		if seen[val] then
			return 4
		end
		seen[val] = true
		local total = 2
		for k, v in pairs(val) do
			total = total + #tostring(k) + 4 + estimate_size(v, seen)
		end
		return total
	end

	local function encoded_size(val)
		if mare and mare.json and type(mare.json.encode_strict) == "function" then
			local ok, encoded = pcall(mare.json.encode_strict, val)
			if ok and type(encoded) == "string" then
				return #encoded
			end
			return MAX_PAYLOAD_BYTES + 1
		end
		return estimate_size(val)
	end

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

	local function project_run(run, max_logs, max_log_bytes, max_agents, max_agent_text_bytes)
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
					provider = optional_string(meta_phase and meta_phase.provider),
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
				entry.provider = entry.provider or optional_string(meta_phase.provider)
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
					clip_utf8_bytes(optional_string(a.summary), max_agent_text_bytes or MAX_AGENT_TEXT_BYTES)
				local err_text, err_clipped =
					clip_utf8_bytes(optional_string(a.error), max_agent_text_bytes or MAX_AGENT_TEXT_BYTES)
				if sum_clipped or err_clipped then
					run_truncated = true
				end
				agents_out[#agents_out + 1] = {
					seq = finite_num(a.seq) or #agents_out + 1,
					label = sanitize_utf8(tostring(a.label or ("agent-" .. tostring(a.seq or (#agents_out + 1))))),
					phase = optional_string(a.phase),
					status = st,
					provider = optional_string(a.provider),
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
			local log_budget = max_log_bytes or MAX_SNAPSHOT_LOG_BYTES
			for i = #run.logs, min_idx, -1 do
				local item = run.logs[i]
				local entry = nil
				local entry_bytes = 0
				if type(item) == "table" then
					local msg, msg_clipped = clip_utf8_bytes(tostring(item.message or ""), MAX_LOG_ENTRY_BYTES)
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
					local msg, msg_clipped = clip_utf8_bytes(item, MAX_LOG_ENTRY_BYTES)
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
					if mare and mare.task and type(mare.task.clock) == "function" then
						local now_c = tonumber(mare.task.clock())
						if now_c and now_c == now_c and now_c ~= math.huge and now_c ~= -math.huge then
							duration_ms = finite_num(math.max(0, math.floor(now_c - sc)))
						end
					end
				end
			end
		end
		local run_err, err_clipped = clip_utf8_bytes(optional_string(run.error), MAX_AGENT_TEXT_BYTES)
		if err_clipped then
			run_truncated = true
		end
		local raw_id = tostring(run.run_id)
		local out_id = raw_id
		if #raw_id > 128 then
			out_id = unique_bounded_run_id(raw_id)
			run_truncated = true
		else
			local clean_id = sanitize_utf8(raw_id)
			if clean_id ~= raw_id then
				out_id = clean_id
				if not by_id[clean_id] and not alias_by_id[clean_id] then
					alias_by_id[clean_id] = raw_id
				end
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

	local function slice_tail(arr, start_idx)
		local out = json_array({})
		for i = start_idx, #arr do
			out[#out + 1] = arr[i]
		end
		return out
	end

	local function shrink_run_to_fit(run_out, max_bytes, container)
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
				if type(p.provider) == "string" and #p.provider > 64 then
					p.provider = clip_utf8_bytes(p.provider, 64)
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
				run_out.run_id = unique_bounded_run_id(run_out.run_id)
			end
			if type(run_out.status) == "string" and #run_out.status > 64 then
				run_out.status = clip_utf8_bytes(run_out.status, 64)
			end
		end

		run_out.logs = slice_tail(orig_logs, log_start)
		run_out.agents = slice_tail(orig_agents, agent_start)
		run_out.phases = slice_tail(orig_phases, phase_start)

		if encoded_size(target) > max_bytes then
			local safe_id = sanitize_utf8(unique_bounded_run_id(tostring(run_out.run_id or "run")))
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

	function S.snapshot(enabled, tool_name)
		local runs_out = json_array({})
		local counts = {
			total = 0,
			running = 0,
			completed = 0,
			failed = 0,
			cancelled = 0,
			interrupted = 0,
		}
		local start_idx = math.max(1, #history - MAX_SNAPSHOT_RUNS + 1)
		local snapshot_truncated = start_idx > 1
		for i, run in ipairs(history) do
			counts.total = counts.total + 1
			local st = tostring(run.status or "completed")
			if st ~= "total" and counts[st] ~= nil then
				counts[st] = counts[st] + 1
			elseif st == "stop_unconfirmed" then
				counts.interrupted = counts.interrupted + 1
			else
				counts.failed = counts.failed + 1
			end
			if i >= start_idx then
				local projected = project_run(run, 50, MAX_SNAPSHOT_LOG_BYTES, MAX_SNAPSHOT_AGENTS_PER_RUN, 512)
				if projected.truncated then
					snapshot_truncated = true
				end
				runs_out[#runs_out + 1] = projected
			end
		end
		local payload = {
			enabled = enabled == true,
			tool_name = sanitize_utf8(tostring(tool_name or "workflow")),
			counts = counts,
			runs = runs_out,
		}
		if snapshot_truncated then
			payload.truncated = true
		end
		if encoded_size(payload) <= MAX_PAYLOAD_BYTES then
			return payload
		end
		payload.truncated = true
		if type(payload.tool_name) == "string" and #payload.tool_name > 128 then
			payload.tool_name = clip_utf8_bytes(payload.tool_name, 128)
		end
		if #runs_out > 0 then
			local run_costs = {}
			for i, r in ipairs(runs_out) do
				run_costs[i] = encoded_size(r) + 1
			end
			payload.runs = json_array({})
			local env_bytes = encoded_size(payload)
			local keep_start = #runs_out + 1
			local acc = env_bytes
			for i = #runs_out, 1, -1 do
				if acc + run_costs[i] <= MAX_PAYLOAD_BYTES or keep_start > #runs_out then
					acc = acc + run_costs[i]
					keep_start = i
				else
					break
				end
			end
			local kept_runs = slice_tail(runs_out, keep_start)
			payload.runs = kept_runs
			if #kept_runs == 1 and acc > MAX_PAYLOAD_BYTES then
				shrink_run_to_fit(kept_runs[1], MAX_PAYLOAD_BYTES, payload)
				if encoded_size(payload) > MAX_PAYLOAD_BYTES then
					payload.runs = json_array({})
				end
			end
		end
		return payload
	end

	function S.inspect(run_id)
		local resolved_id = by_id[run_id] and run_id or alias_by_id[run_id]
		local run = resolved_id and by_id[resolved_id] or nil
		if not run then
			return nil
		end
		local out = project_run(run, 200, MAX_INSPECT_LOG_BYTES, MAX_INSPECT_AGENTS_PER_RUN, MAX_AGENT_TEXT_BYTES)
		shrink_run_to_fit(out, MAX_PAYLOAD_BYTES, out)
		return out
	end

	function S.render_tool(args, result, expanded)
		if not result then
			local name = type(args) == "table" and type(args.meta) == "table" and args.meta.name or "workflow"
			return mare.ui.Spinner({ "workflow " .. tostring(name) .. " · running" })
		end
		local details = type(result.details) == "table" and result.details or nil
		local run = details and details.run
		if type(run) == "table" then
			return M.render_run(run, expanded)
		end
		if details and details.background == true then
			local label = tostring(details.name or "workflow")
			local jid = tostring(details.job_id or "")
			return mare.ui.Line({
				mare.ui.Span(("◐ %s · background job %s"):format(label, jid)):hl("MareAccent"),
			})
		end
		if result.is_error == true then
			local label = type(args) == "table" and type(args.meta) == "table" and args.meta.name or "workflow"
			local raw_err = (type(result.content) == "string" or type(result.content) == "table")
					and require("mare_lib").tool_result_text(result)
				or ""
			local err_txt = raw_err ~= "" and raw_err or "workflow error"
			local first_line = err_txt:match("^([^\r\n]+)") or err_txt
			local head = mare.ui.Line({
				mare.ui.Span(("✗ %s — %s"):format(tostring(label), first_line)):hl("MareToolError"),
			})
			if expanded then
				return mare.ui.Lines({
					head,
					mare.ui.Paragraph(mare.ui.Line({ mare.ui.Span(err_txt):hl("MareError") })),
				})
			end
			return head
		end
		return nil
	end

	local function resolve_entry_run(d)
		local run_id = type(d) == "table" and d.run_id or nil
		if not run_id then
			return nil
		end
		local run = by_id[run_id]
		if not run and svc and svc.session then
			-- /tree branch switches fire ui's session/loaded before workflow's listener runs rebuild().
			S.rebuild()
			run = by_id[run_id]
		end
		return run
	end

	local function render_start_entry(entry, expanded)
		local d = type(entry) == "table" and (entry.data or entry) or {}
		local run = resolve_entry_run(d)
		if run then
			-- Live runs must not freeze a premature 0-agent block at run-start; completed foreground
			-- runs render through render_tool(), and background runs render through workflow/run-end.
			if run.status == "running" or run.status ~= "interrupted" then
				return nil
			end
			return M.render_run(run, expanded)
		end
		return mare.ui.Line({
			mare.ui.Span(("workflow %s"):format(tostring(d.name or d.run_id or ""))):hl("MareDim"),
		})
	end

	local function render_end_entry(entry, expanded)
		local d = type(entry) == "table" and (entry.data or entry) or {}
		local run = resolve_entry_run(d)
		if run and (run.background or d.background) then
			return M.render_run(run, expanded)
		end
		return nil
	end

	local function attach_ui(c)
		if c and c.ui then
			ui_ref = c.ui
		end
		if c and c.ui and type(c.ui.register_entry_renderer) == "function" then
			c.ui:register_entry_renderer("workflow/run-start", {
				compact = function(entry)
					return render_start_entry(entry, false)
				end,
				expanded = function(entry)
					return render_start_entry(entry, true)
				end,
			})
			c.ui:register_entry_renderer("workflow/run-end", {
				compact = function(entry)
					return render_end_entry(entry, false)
				end,
				expanded = function(entry)
					return render_end_entry(entry, true)
				end,
			})
		end
	end

	if type(ctx.inject) == "function" then
		ctx:inject({ "ui" }, attach_ui)
	elseif ctx.ui then
		attach_ui(ctx)
	end

	return S
end

return M
