local records = require("workflow.records")
local projection = require("workflow.projection")

local sanitize_utf8 = projection.sanitize_utf8
local clip_utf8_bytes = projection.clip_utf8_bytes
local json_array = projection.json_array
local encoded_size = projection.encoded_size
local slice_tail = projection.slice_tail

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
	elseif status == "paused" then
		return "⏸", "MareWarning"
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
		run.resume_of and ("resumed from " .. tostring(run.resume_of)) or "",
		clean_text(run.description or ""),
		("%d agent%s"):format(c.total, c.total == 1 and "" or "s"),
	}
	local tallies = {}
	if c.completed > 0 then
		tallies[#tallies + 1] = c.completed .. " ✓"
	end
	if (tonumber(run.reused) or 0) > 0 then
		tallies[#tallies + 1] = tostring(run.reused) .. " reused"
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

	local function bounded_run_id_base(raw_id)
		local hash16 = mare.crypto.sha256(raw_id):sub(1, 16)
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

	local id_hooks = {
		unique_bounded = unique_bounded_run_id,
		record_alias = function(clean_id, raw_id)
			if not by_id[clean_id] and not alias_by_id[clean_id] then
				alias_by_id[clean_id] = raw_id
			end
		end,
	}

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

	function S.rebuild()
		local sid, sepoch = current_owner()
		local same_session = restored_once and last_owner_id == sid and last_owner_epoch == sepoch
		if svc.session then
			local runs, err = records.reconstruct(svc.session)
			if not runs then
				pcall(mare.log, "warn", "workflow history restore failed: " .. tostring(err))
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

	function S.snapshot(enabled, tool_name)
		local runs_out = json_array({})
		local counts = {
			total = 0,
			running = 0,
			completed = 0,
			failed = 0,
			cancelled = 0,
			interrupted = 0,
			paused = 0,
		}
		local start_idx = math.max(1, #history - projection.MAX_SNAPSHOT_RUNS + 1)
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
				local projected = projection.project_run(
					run,
					50,
					projection.MAX_SNAPSHOT_LOG_BYTES,
					projection.MAX_SNAPSHOT_AGENTS_PER_RUN,
					512,
					id_hooks
				)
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
		if encoded_size(payload) <= projection.MAX_PAYLOAD_BYTES then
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
				if acc + run_costs[i] <= projection.MAX_PAYLOAD_BYTES or keep_start > #runs_out then
					acc = acc + run_costs[i]
					keep_start = i
				else
					break
				end
			end
			local kept_runs = slice_tail(runs_out, keep_start)
			payload.runs = kept_runs
			if #kept_runs == 1 and acc > projection.MAX_PAYLOAD_BYTES then
				projection.shrink_run_to_fit(kept_runs[1], projection.MAX_PAYLOAD_BYTES, payload, id_hooks)
				if encoded_size(payload) > projection.MAX_PAYLOAD_BYTES then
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
		local out = projection.project_run(
			run,
			200,
			projection.MAX_INSPECT_LOG_BYTES,
			projection.MAX_INSPECT_AGENTS_PER_RUN,
			projection.MAX_AGENT_TEXT_BYTES,
			id_hooks
		)
		if run.has_result and svc.session then
			local list = records.list(svc.session, "workflow/run-result")
			if type(list) == "table" then
				for _, r in ipairs(list) do
					if r.run_id == run.run_id and type(r.result_text) == "string" then
						out.result_text = sanitize_utf8(r.result_text)
						break
					end
				end
			end
		end
		projection.shrink_run_to_fit(out, projection.MAX_PAYLOAD_BYTES, out, id_hooks)
		return out
	end

	function S.render_tool(args, result, expanded)
		if not result then
			local name = require("workflow.policy").call_label(args) or "workflow"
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
		if
			result.is_error == true
			or result.cancelled == true
			or result._mare_result_status == "denied"
			or result._mare_result_status == "error"
			or result._mare_result_status == "cancelled"
			or result._mare_result_status == "persist_failed"
			or (details and details.denied == true)
		then
			local label = require("workflow.policy").call_label(args) or "workflow"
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
		local resumed = d.resume_of and (" (resumed from " .. tostring(d.resume_of) .. ")") or ""
		return mare.ui.Line({
			mare.ui.Span(("workflow %s%s"):format(tostring(d.name or d.run_id or ""), resumed)):hl("MareDim"),
		})
	end

	local function render_end_entry(entry, expanded)
		local d = type(entry) == "table" and (entry.data or entry) or {}
		local run = resolve_entry_run(d)
		if run and run.status ~= "interrupted" and (run.background or d.background) then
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
