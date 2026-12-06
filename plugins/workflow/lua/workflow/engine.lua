local config = require("workflow.config")
local schema = require("workflow.schema")
local events = require("workflow.events")
local records = require("workflow.records")
local vm = require("workflow.vm")

local M = {}

local ALLOWED_AGENT_OPTS = {
	label = true,
	type = true,
	phase = true,
	provider = true,
	model = true,
	effort = true,
	schema = true,
	tools = true,
	system = true,
	cwd = true,
}

local AGENT_OPT_ALIASES = {
	subagent_type = "type",
	agent_type = "type",
	output_schema = "schema",
	name = "label",
}

local ALLOWED_AGENT_OPTS_LIST = "cwd, effort, label, model, phase, provider, schema, system, tools, type"

local EFFORT_ENUM = {
	off = true,
	minimal = true,
	low = true,
	medium = true,
	high = true,
	xhigh = true,
	max = true,
}

local FALLBACK_AGENT_TYPES = {
	general = { name = "general" },
	explore = {
		name = "explore",
		read_only = true,
		system = "Inspect the repository without modifying it. Return the relevant evidence and file locations.",
		tools = { "read", "ls", "bash" },
	},
	plan = {
		name = "plan",
		read_only = true,
		system = "Do not change files. Return an actionable plan grounded in the inspected code.",
		tools = { "read", "ls", "bash" },
	},
}

local function normalize_optional_string(v)
	if type(v) ~= "string" then
		return nil
	end
	if not v:find("%S") then
		return nil
	end
	return v
end

local READ_ONLY_AGENT_TYPES = {
	explore = true,
	plan = true,
}

local function is_read_only_type(type_name, type_def)
	if READ_ONLY_AGENT_TYPES[type_name] then
		return true
	end
	return type_def ~= nil and type_def.read_only == true
end

local function now_ms()
	return mare and mare.task and mare.task.now and math.floor(mare.task.now()) or 0
end

local function is_plain_object(v)
	return type(v) == "table" and not (mare and mare.json and mare.json.is_array and mare.json.is_array(v))
end

local function copy_value(v, seen)
	if type(v) ~= "table" then
		return v
	end
	seen = seen or {}
	if seen[v] then
		return seen[v]
	end
	local is_arr = mare and mare.json and mare.json.is_array and mare.json.is_array(v)
	local out = is_arr and mare.json.array({}) or {}
	seen[v] = out
	for k, val in pairs(v) do
		out[k] = copy_value(val, seen)
	end
	return out
end

local function to_json_array(list)
	local out = mare and mare.json and mare.json.array and mare.json.array({}) or {}
	for i = 1, #list do
		out[i] = list[i]
	end
	return out
end

local function path_within(path, roots, cwd)
	if type(path) ~= "string" or type(roots) ~= "table" or #roots == 0 then
		return false
	end
	if mare and mare.proc and mare.proc.sandbox and type(mare.proc.sandbox.within) == "function" then
		local ok, res = pcall(mare.proc.sandbox.within, path, roots)
		if ok then
			return res == true
		end
	end
	local p = path:gsub("/+$", "")
	if p == "" and path:sub(1, 1) == "/" then
		p = "/"
	end
	for _, root in ipairs(roots) do
		if type(root) == "string" and root ~= "" then
			local r = root:gsub("/+$", "")
			if r == "" and root:sub(1, 1) == "/" then
				r = "/"
			end
			if p == r or r == "/" or p:sub(1, #r + 1) == (r .. "/") then
				return true
			end
		end
	end
	return false
end

local function effective_read_roots(sb, cwd)
	if type(sb) ~= "table" or sb.restrict_read ~= true then
		return nil
	end
	local out = {}
	if type(sb.readable) == "table" then
		for _, p in ipairs(sb.readable) do
			if type(p) == "string" and p ~= "" then
				out[#out + 1] = p
			end
		end
	end
	if sb.reads_pinned ~= true then
		local write_roots = type(sb.roots) == "table" and sb.roots
			or (type(sb.write) == "table" and sb.write or sb.writable)
		if type(write_roots) == "table" then
			for _, p in ipairs(write_roots) do
				if type(p) == "string" and p ~= "" then
					out[#out + 1] = p
				end
			end
		elseif sb.level == "workspace-write" and type(cwd) == "string" and cwd ~= "" then
			out[#out + 1] = cwd
		end
	end
	return out
end

local function all_paths_within(paths, allowed, cwd)
	for _, p in ipairs(paths) do
		if not path_within(p, allowed, cwd) then
			return false
		end
	end
	return true
end

local function current_live_sandbox()
	if mare and mare.proc and mare.proc.sandbox and type(mare.proc.sandbox.current) == "function" then
		local ok, cur = pcall(mare.proc.sandbox.current)
		if ok then
			return cur
		end
	end
	return nil
end

--- Verify whether the live sandbox policy preserves a restricted originating read ceiling.
local function preserves_read_ceiling(origin_sb, origin_perms, live_sb, cwd)
	local has_restriction = false
	local require_pinned = false
	local allowed = nil
	if type(origin_sb) == "table" then
		if origin_sb.reads_pinned == true then
			require_pinned = true
		end
		if origin_sb.restrict_read == true then
			has_restriction = true
			allowed = effective_read_roots(origin_sb, cwd) or {}
		end
	end
	if type(origin_perms) == "table" then
		if origin_perms.read == false then
			has_restriction = true
			allowed = {}
		elseif type(origin_perms.read) == "table" then
			has_restriction = true
			if allowed == nil then
				allowed = origin_perms.read
			else
				local narrowed = {}
				for _, p in ipairs(allowed) do
					if path_within(p, origin_perms.read, cwd) then
						narrowed[#narrowed + 1] = p
					end
				end
				for _, p in ipairs(origin_perms.read) do
					if path_within(p, allowed, cwd) then
						narrowed[#narrowed + 1] = p
					end
				end
				allowed = narrowed
			end
		end
	end
	if not has_restriction and not require_pinned then
		return true
	end
	if type(live_sb) ~= "table" then
		return false
	end
	if require_pinned and live_sb.reads_pinned ~= true then
		return false
	end
	if not has_restriction then
		return true
	end
	if live_sb.restrict_read ~= true then
		return false
	end
	local cur_roots = effective_read_roots(live_sb, cwd) or {}
	return all_paths_within(cur_roots, allowed or {}, cwd)
end

local function project_value_safe(val)
	if val == nil then
		return nil
	end
	if mare and mare.projection and type(mare.projection.project) == "function" then
		local ok, projected = pcall(mare.projection.project, val, { lossy = true })
		if ok then
			return projected
		end
		return "[workflow error suppressed: projection failed]"
	end
	return val
end

local function project_text_safe(val)
	if val == nil then
		return nil
	end
	local projected = project_value_safe(val)
	if type(projected) == "string" then
		return projected
	end
	local text = tostring(projected)
	if projected ~= val and mare and mare.projection and type(mare.projection.project) == "function" then
		return text
	end
	local re_projected = project_value_safe(text)
	return type(re_projected) == "string" and re_projected or "[workflow error suppressed: projection failed]"
end

local function truncate_chars(text, max_chars)
	if type(text) ~= "string" then
		return "", 0
	end
	local len = utf8.len(text)
	if len and len <= max_chars then
		return text, 0
	end
	if not len and #text <= max_chars then
		return text, 0
	end
	local cut = mare and mare.text and mare.text.cut and mare.text.cut(text, max_chars, { unit = "chars" })
		or text:sub(1, max_chars)
	local kept_len = utf8.len(cut) or #cut
	local total_len = len or #text
	return cut, math.max(0, total_len - kept_len)
end

local function first_nonempty_line(text)
	if type(text) ~= "string" then
		return nil
	end
	for line in text:gmatch("[^\r\n]+") do
		local trimmed = line:match("^%s*(.-)%s*$")
		if trimmed ~= "" then
			return trimmed
		end
	end
	return nil
end

local function is_abs_path(p)
	if type(p) ~= "string" or p == "" then
		return false
	end
	if p:sub(1, 1) == "/" then
		return true
	end
	if p:match("^[%a]:[/\\]") or p:match("^[/\\][/\\]") then
		return true
	end
	if p == "~" or p:match("^~[/\\]") then
		return true
	end
	return false
end

local function normalize_lexical_join(base, rel)
	local drive = base:match("^([%a]:)[/\\]") or ""
	local rest = drive ~= "" and base:sub(#drive + 1) or base
	local is_posix_abs = rest:sub(1, 1) == "/" or rest:sub(1, 1) == "\\"
	local parts = {}
	local function push_segments(s)
		for seg in tostring(s):gmatch("[^/\\]+") do
			if seg == ".." then
				if #parts > 0 and parts[#parts] ~= ".." then
					table.remove(parts)
				elseif not is_posix_abs and drive == "" then
					parts[#parts + 1] = ".."
				end
			elseif seg ~= "." and seg ~= "" then
				parts[#parts + 1] = seg
			end
		end
	end
	push_segments(rest)
	push_segments(rel)
	local sep = base:find("\\", 1, true) and "\\" or "/"
	local joined = table.concat(parts, sep)
	if drive ~= "" then
		return drive .. sep .. joined
	end
	if is_posix_abs then
		return "/" .. joined
	end
	return joined
end

local function resolve_agent_cwd(raw_cwd, base_cwd)
	if raw_cwd == nil then
		return base_cwd, nil
	end
	if type(raw_cwd) ~= "string" or not raw_cwd:find("%S") then
		return nil, "agent() opts.cwd must be a non-empty path"
	end
	if raw_cwd == "~" or raw_cwd:match("^~[/\\]") then
		if mare and mare.fs and type(mare.fs.resolve) == "function" then
			local ok, resolved = pcall(mare.fs.resolve, raw_cwd)
			if ok and type(resolved) == "string" and resolved ~= "" then
				return resolved, nil
			end
		end
		return nil, ("agent() opts.cwd %q could not be resolved"):format(raw_cwd)
	end
	if is_abs_path(raw_cwd) then
		if mare and mare.fs and type(mare.fs.resolve_path) == "function" then
			local ok, rp = pcall(mare.fs.resolve_path, raw_cwd)
			if ok and type(rp) == "table" and type(rp.logical) == "string" and rp.logical ~= "" then
				return rp.logical, nil
			end
		end
		return raw_cwd, nil
	end
	local base = type(base_cwd) == "string" and base_cwd:find("%S") and base_cwd or nil
	if base and not is_abs_path(base) and mare and mare.fs and type(mare.fs.resolve) == "function" then
		local ok_b, abs_base = pcall(mare.fs.resolve, base)
		if ok_b and type(abs_base) == "string" and abs_base ~= "" then
			base = abs_base
		end
	end
	if not base or not is_abs_path(base) then
		return nil, ("agent() opts.cwd %q is relative and cannot be resolved against workflow cwd"):format(raw_cwd)
	end
	if mare and mare.fs and type(mare.fs.resolve_path) == "function" then
		local ok_rp, rp = pcall(mare.fs.resolve_path, raw_cwd, base)
		if ok_rp and type(rp) == "table" and type(rp.logical) == "string" and rp.logical ~= "" then
			return rp.logical, nil
		end
	end
	return normalize_lexical_join(base, raw_cwd), nil
end

local function resolve_effective_stop_grace(cfg, exec_opts)
	local raw_grace = math.max(1, math.floor(tonumber(cfg and cfg.stop_grace_ms) or 3000))
	if exec_opts and exec_opts.background then
		return raw_grace
	end
	local tools_cfg = mare and mare.o and mare.o.plugins and mare.o.plugins.tools
	local core_grace = tonumber(exec_opts and exec_opts.core_cancel_grace_ms)
		or (type(tools_cfg) == "table" and tonumber(tools_cfg.cancel_grace_ms))
		or 2000
	local fg_cap = math.max(50, math.min(1200, math.floor(core_grace * 0.5)))
	return math.min(raw_grace, fg_cap)
end

local function task_terminal_status(status)
	if status == "completed" or status == "failed" or status == "cancelled" or status == "interrupted" then
		return status
	end
	if status == "stop_unconfirmed" then
		return "interrupted"
	end
	return "failed"
end

local function extract_subagent_id(handle)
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

local MAX_RUN_LOGS = 500
local MAX_LOG_CHARS = 4096

local function make_semaphore(limit)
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

local function make_job_buffer(max_bytes)
	local chunks = {}
	local total = 0
	local dropped = 0
	local read_pos = 0
	local limit = max_bytes or (512 * 1024)

	local function full_text()
		return table.concat(chunks)
	end

	local function utf8_cut_bytes(text, bytes, keep)
		if bytes <= 0 or text == "" then
			return ""
		end
		if mare and mare.text and type(mare.text.cut) == "function" then
			return mare.text.cut(text, bytes, { keep = keep, unit = "bytes" })
		end
		if #text <= bytes then
			return text
		end
		if keep == "tail" then
			return text:sub(#text - bytes + 1)
		end
		return text:sub(1, bytes)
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
		chunks[#chunks + 1] = s
		total = total + #s
		local joined = full_text()
		if #joined > limit then
			local before_len = #joined
			joined = utf8_cut_bytes(joined, limit, "tail")
			dropped = dropped + (before_len - #joined)
			chunks = { joined }
		end
	end

	local function read_at(offset, opts)
		local text = full_text()
		local base = total - #text
		local req = math.max(0, math.floor(tonumber(offset) or 0))
		local dropped = base > req and (base - req) or 0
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
			dropped = dropped,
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

local function parse_structured_output(res, compiled_schema, max_chars)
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
	if max_chars and max_chars > 0 and mare and mare.json and type(mare.json.encode) == "function" then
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

local function classify_wait_outcome(wait_ok, res)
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

local function default_spawn_runner(spawn_opts, opts)
	local spawn_fn = mare and mare.subagent and mare.subagent.start
	if type(spawn_fn) ~= "function" then
		return { ok = false, status = "failed", error = "mare.subagent.start is unavailable" }
	end
	local ok, handle_or_err = pcall(spawn_fn, spawn_opts)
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
	local wait_outcome = wait_settled and classify_wait_outcome(wait_ok, res) or nil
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

function M.new(deps)
	local ctx = deps.ctx
	local get_cfg = deps.get_cfg
	local svc = deps.svc
	local summary = deps.summary
	local custom_runner = deps.runner

	local E = {}
	local active_runs = {}
	local pending_bg = {}
	local next_bg_seq = 0
	local bg_tx, bg_rx = mare.task.channel()
	local bg_disposed = false
	local bg_spawn_err = nil

	if ctx and type(ctx.spawn) == "function" then
		-- Spawn the background dispatcher at apply() time (outside any foreground tool exec_ctx)
		-- so queued workflow jobs do not inherit the originating tool call's exec_ctx lifetime.
		local ok_disp, disp_err = pcall(ctx.spawn, ctx, function()
			while not bg_disposed do
				local task_fn = bg_rx:recv()
				if not task_fn or bg_disposed then
					break
				end
				local ok_w, w_err = pcall(ctx.spawn, ctx, task_fn)
				if not ok_w then
					pcall(task_fn, w_err or "background spawn error")
				end
			end
		end)
		if not ok_disp then
			bg_spawn_err = tostring(disp_err)
		end
	else
		bg_spawn_err = "ctx.spawn is unavailable"
	end

	if ctx and type(ctx.effect) == "function" then
		ctx:effect(function()
			return function()
				bg_disposed = true
				pcall(bg_rx.close, bg_rx)
				for _, entry in pairs(pending_bg) do
					entry.session_switched = true
					entry.cancel:cancel()
				end
				for _, entry in pairs(active_runs) do
					entry.cancel:cancel()
				end
			end
		end)
	end

	local function current_session_info()
		local sess = svc.session
		if not sess or type(sess.info) ~= "function" then
			return {}
		end
		local ok, info = pcall(sess.info, sess)
		return ok and type(info) == "table" and info or {}
	end

	local function current_session_owner()
		local sess = svc.session
		if not (sess and require("mare_lib").callable(sess.identity)) then
			return nil
		end
		local ok, owner = pcall(sess.identity, sess)
		return ok and type(owner) == "string" and owner ~= "" and owner or nil
	end

	local function session_matches_origin(origin, cur, cur_owner)
		if not origin then
			return true
		end
		if origin.owner ~= nil and cur_owner ~= nil and cur_owner ~= origin.owner then
			return false
		end
		if origin.id ~= nil or origin.generation ~= nil then
			cur = cur or current_session_info()
			if cur.session_id ~= origin.id or cur.session_epoch ~= origin.generation then
				return false
			end
		end
		return true
	end

	function E.on_session_changed()
		local cur = current_session_info()
		local cur_owner = current_session_owner()
		for _, entry in pairs(pending_bg) do
			if not session_matches_origin(entry.origin, cur, cur_owner) then
				entry.session_switched = true
				entry.cancel:cancel()
			end
		end
		for _, entry in pairs(active_runs) do
			if not session_matches_origin(entry.origin, cur, cur_owner) then
				entry.session_switched = true
				entry.cancel:cancel()
			end
		end
	end

	local DISALLOWED_CHILD_TOOLS = {
		subagent = true,
		subagent_wait = true,
		subagent_steer = true,
		subagent_cancel = true,
		subagent_list = true,
	}

	local function to_string_set(list)
		if type(list) ~= "table" then
			return nil
		end
		local set = {}
		for _, v in ipairs(list) do
			if type(v) == "string" then
				set[v] = true
			end
		end
		return set
	end

	local function resolve_tool_ceiling(tctx)
		local declared_list = nil
		local declared_set = nil
		if tctx and type(tctx.declared_tools) == "table" then
			declared_list = {}
			declared_set = {}
			for _, tname in ipairs(tctx.declared_tools) do
				if type(tname) == "string" and not declared_set[tname] then
					declared_set[tname] = true
					declared_list[#declared_list + 1] = tname
				end
			end
		end

		local llm = svc and svc.llm or nil
		local tc_model = tctx and tctx.model or nil
		local parent_model = (
			type(tc_model) == "table"
			and type(tc_model.ref) == "string"
			and llm
			and type(llm.resolve) == "function"
			and llm:resolve(tc_model.ref)
		)
			or (llm and type(llm.current) == "function" and llm:current())
			or (type(tc_model) == "table" and tc_model or nil)

		local cli_agent = nil
		local cli_name = mare and mare.args and mare.args.agent or nil
		if
			type(cli_name) == "string"
			and cli_name ~= ""
			and svc.subagent
			and type(svc.subagent.list_types) == "function"
		then
			local ok_defs, defs = pcall(svc.subagent.list_types, svc.subagent)
			local list = ok_defs and type(defs) == "table" and type(defs.data) == "table" and defs.data or nil
			if list then
				for _, def in ipairs(list) do
					if type(def) == "table" and def.name == cli_name then
						cli_agent = def
						break
					end
				end
			end
		end

		local function collect_tool_names(defs)
			local list, set = {}, {}
			for _, td in ipairs(defs or {}) do
				if type(td) == "table" and type(td.name) == "string" and not set[td.name] then
					set[td.name] = true
					list[#list + 1] = td.name
				end
			end
			return list, set
		end

		if declared_list == nil and ctx and ctx.tools and type(ctx.tools.definitions) == "function" then
			local model = parent_model
			if llm and type(llm.constrain_request) == "function" then
				local defs = ctx.tools:definitions(model)
				local request = llm:constrain_request({
					model = model,
					messages = {},
					tools = defs,
					purpose = "agent",
					session_id = svc.session and type(svc.session.info) == "function" and svc.session:info().session_id
						or nil,
				})
				declared_list, declared_set = collect_tool_names(request and request.tools)
			elseif cli_agent and cli_agent.tools == nil and cli_agent.disallowed_tools ~= nil then
				local ok_tools, defs = pcall(ctx.tools.definitions, ctx.tools, model)
				if ok_tools and type(defs) == "table" then
					declared_list, declared_set = collect_tool_names(defs)
				end
			end
		end

		-- Mirror `subagent.lua`: on non-native parent models that invoke deferred tools via
		-- `call_tool`, expand available deferred tools from `ctx.tools:list()` into the declared
		-- candidate pool so `opts.tools` / `type_def.tools` / `disallowed_tools` apply accurately.
		if
			declared_list ~= nil
			and declared_set
			and declared_set.call_tool
			and ctx
			and ctx.tools
			and type(ctx.tools.list) == "function"
		then
			local is_disabled_fn = type(ctx.tools.is_disabled) == "function" and ctx.tools.is_disabled or nil
			for _, td in ipairs(ctx.tools:list()) do
				local td_name = type(td) == "table" and td.name or nil
				if
					type(td) == "table"
					and td.exposure == "deferred"
					and type(td_name) == "string"
					and not declared_set[td_name]
					and not (is_disabled_fn and is_disabled_fn(ctx.tools, td_name))
				then
					declared_set[td_name] = true
					declared_list[#declared_list + 1] = td_name
				end
			end
		end

		return {
			declared_list = declared_list,
			declared_set = declared_set,
			cli_agent = cli_agent,
			parent_model = parent_model,
		}
	end

	local function resolve_child_tool_policy(tools_list, workflow_tool_name, ceiling, type_def)
		ceiling = ceiling or {}
		local declared_set = ceiling.declared_set
		local declared_list = ceiling.declared_list
		local cli_agent = ceiling.cli_agent
		local wanted = type(tools_list) == "table" and tools_list or nil
		local type_tools = type_def and type(type_def.tools) == "table" and type_def.tools or nil
		local cli_tools = mare
				and mare.config
				and type(mare.config.tools_enabled) == "table"
				and mare.config.tools_enabled
			or nil
		local cli_tools_allow = cli_tools and to_string_set(cli_tools) or nil
		local cli_allow = cli_agent and type(cli_agent.tools) == "table" and to_string_set(cli_agent.tools) or nil
		local type_allow = type_tools and to_string_set(type_tools) or nil
		local wanted_allow = wanted and to_string_set(wanted) or nil

		local denied = {}
		local denied_list = {}
		local function add_denied(list)
			if type(list) ~= "table" then
				return
			end
			for _, name in ipairs(list) do
				if type(name) == "string" and name ~= "" and not denied[name] then
					denied[name] = true
					denied_list[#denied_list + 1] = name
				end
			end
		end
		add_denied(cli_agent and cli_agent.disallowed_tools)
		add_denied(type_def and type_def.disallowed_tools)

		local candidate = wanted
		if candidate == nil and declared_list == nil then
			if type_tools ~= nil then
				candidate = type_tools
			elseif cli_agent and type(cli_agent.tools) == "table" then
				candidate = cli_agent.tools
			elseif cli_tools ~= nil then
				candidate = cli_tools
			end
		elseif declared_list ~= nil then
			candidate = declared_list
		end

		local allow = nil
		local allow_set = {}
		if type(candidate) == "table" then
			allow = {}
			for _, tname in ipairs(candidate) do
				if
					type(tname) == "string"
					and not allow_set[tname]
					and not DISALLOWED_CHILD_TOOLS[tname]
					and tname ~= workflow_tool_name
					and not denied[tname]
					and (declared_set == nil or declared_set[tname])
					and (wanted_allow == nil or wanted_allow[tname])
					and (cli_allow == nil or cli_allow[tname])
					and (type_allow == nil or type_allow[tname])
					and (cli_tools_allow == nil or cli_tools_allow[tname])
				then
					allow_set[tname] = true
					allow[#allow + 1] = tname
				end
			end
		end

		local candidates = wanted
			or type_tools
			or (cli_agent and type(cli_agent.tools) == "table" and cli_agent.tools or nil)
			or cli_tools
		local parent_is_native = ceiling.parent_model ~= nil and ceiling.parent_model.tool_update == "addition_only"
		local needs_call_proxy = false
		local discovery_sources = nil
		local discovery_names = nil
		local tools_api = ctx and ctx.tools or nil
		local is_disabled_fn = tools_api and type(tools_api.is_disabled) == "function" and tools_api.is_disabled or nil
		local get_tool_fn = tools_api and type(tools_api.get) == "function" and tools_api.get or nil
		local list_tools_fn = tools_api and type(tools_api.list) == "function" and tools_api.list or nil

		if allow ~= nil and allow_set.tool_search and tools_api and type(tools_api.discovery_sources) == "function" then
			local sources = tools_api:discovery_sources()
			if type(sources) == "table" and #sources > 0 then
				discovery_sources = to_json_array(copy_value(sources))
				if candidates then
					discovery_names = {}
					local discovery_seen = {}
					for _, name in ipairs(candidates) do
						local registered = type(name) == "string" and get_tool_fn and get_tool_fn(tools_api, name)
							or nil
						if
							type(name) == "string"
							and name:match("^mcp__")
							and not discovery_seen[name]
							and not denied[name]
							and not (is_disabled_fn and is_disabled_fn(tools_api, name))
							and (wanted_allow == nil or wanted_allow[name])
							and (cli_tools_allow == nil or cli_tools_allow[name])
							and (type_allow == nil or type_allow[name])
							and (cli_allow == nil or cli_allow[name])
							and (not registered or (registered.exposure == "deferred" and allow_set[name] == true))
						then
							discovery_seen[name] = true
							discovery_names[#discovery_names + 1] = name
							if not registered and not allow_set[name] then
								needs_call_proxy = true
								allow[#allow + 1] = name
								allow_set[name] = true
							elseif not registered then
								needs_call_proxy = true
							end
						end
					end
					discovery_names = to_json_array(discovery_names)
				else
					needs_call_proxy = true
				end
				if list_tools_fn then
					for _, td in ipairs(list_tools_fn(tools_api)) do
						local td_name = type(td) == "table" and td.name or nil
						if
							type(td) == "table"
							and td.exposure == "deferred"
							and type(td_name) == "string"
							and not allow_set[td_name]
							and not denied[td_name]
						then
							denied[td_name] = true
							denied_list[#denied_list + 1] = td_name
						end
					end
				end
			end
		end

		local tool_allowed = mare and mare.subagent and mare.subagent.tool_allowed or nil
		if
			allow ~= nil
			and parent_is_native
			and needs_call_proxy
			and not denied.call_tool
			and not (is_disabled_fn and is_disabled_fn(tools_api, "call_tool"))
			and (cli_tools_allow == nil or cli_tools_allow.call_tool)
			and (not tool_allowed or tool_allowed("call_tool"))
			and get_tool_fn
			and get_tool_fn(tools_api, "call_tool") ~= nil
			and not allow_set.call_tool
		then
			allow[#allow + 1] = "call_tool"
			allow_set.call_tool = true
		end

		local explicit_declarations = nil
		if allow ~= nil and get_tool_fn then
			local decls = {}
			if candidates ~= nil then
				for _, name in ipairs(allow) do
					local td = get_tool_fn(tools_api, name)
					if type(td) == "table" and td.exposure == "deferred" then
						decls[#decls + 1] = name
					end
				end
			end
			explicit_declarations = to_json_array(decls)
		end

		return {
			tools = allow and to_json_array(allow) or nil,
			tool_discovery_sources = discovery_sources,
			tool_discovery_names = discovery_names,
			tool_explicit_declarations = explicit_declarations,
			tool_ceiling_denied = #denied_list > 0 and to_json_array(denied_list) or nil,
		}
	end

	local function resolve_agent_type(raw_type_name)
		local omitted = raw_type_name == nil
		local type_name = raw_type_name or "general"
		if svc and svc.subagent and type(svc.subagent.list_types) == "function" then
			local ok_defs, defs = pcall(svc.subagent.list_types, svc.subagent)
			local list = ok_defs and type(defs) == "table" and type(defs.data) == "table" and defs.data or nil
			if list and #list > 0 then
				local names = {}
				for _, def in ipairs(list) do
					if type(def) == "table" and type(def.name) == "string" then
						if def.name == type_name then
							return def, nil
						end
						names[#names + 1] = def.name
					end
				end
				if omitted and FALLBACK_AGENT_TYPES[type_name] then
					return FALLBACK_AGENT_TYPES[type_name], nil
				end
				return nil, ("agent() unknown type %q (available: %s)"):format(type_name, table.concat(names, ", "))
			end
		end
		local fb = FALLBACK_AGENT_TYPES[type_name]
		if fb then
			return fb, nil
		end
		return nil, ("agent() unknown type %q (available: explore, general, plan)"):format(type_name)
	end

	local function normalize_agent_opts(raw_opts)
		if raw_opts == nil then
			return nil, nil
		end
		local norm = {}
		for k, v in pairs(raw_opts) do
			if type(k) ~= "string" then
				return nil, ("agent() unknown option: %s (allowed: %s)"):format(tostring(k), ALLOWED_AGENT_OPTS_LIST)
			end
			local canonical = ALLOWED_AGENT_OPTS[k] and k or AGENT_OPT_ALIASES[k]
			if not canonical then
				return nil, ("agent() unknown option: %s (allowed: %s)"):format(k, ALLOWED_AGENT_OPTS_LIST)
			end
			if norm[canonical] ~= nil and v ~= nil then
				return nil, ("agent() conflicting options for %s"):format(canonical)
			end
			norm[canonical] = v
		end
		return norm, nil
	end

	local function validate_agent_call(prompt, agent_opts, total_agents, cfg, phase_meta, current_phase)
		if type(prompt) ~= "string" or not prompt:find("%S") then
			return false, "agent() prompt must be a non-empty string"
		end
		local norm_opts = nil
		if agent_opts ~= nil then
			if not is_plain_object(agent_opts) then
				return false, "agent() opts must be an object"
			end
			local norm_err
			norm_opts, norm_err = normalize_agent_opts(agent_opts)
			if norm_err or not norm_opts then
				return false, norm_err
			end
			for _, sk in ipairs({ "label", "type", "phase", "provider", "model", "effort", "system", "cwd" }) do
				if norm_opts[sk] ~= nil and type(norm_opts[sk]) ~= "string" then
					return false, ("agent() opts.%s must be a string"):format(sk)
				end
			end
			if norm_opts.type ~= nil and not norm_opts.type:find("%S") then
				return false, "agent() opts.type must be a non-empty string"
			end
			for _, sk in ipairs({ "model", "effort", "system" }) do
				norm_opts[sk] = normalize_optional_string(norm_opts[sk])
			end
			if norm_opts.effort ~= nil and not EFFORT_ENUM[norm_opts.effort] then
				return false, "agent() opts.effort must be one of: off, minimal, low, medium, high, xhigh, max"
			end
			if norm_opts.tools ~= nil then
				if type(norm_opts.tools) ~= "table" then
					return false, "agent() opts.tools must be a string array"
				end
				for i, tname in ipairs(norm_opts.tools) do
					if type(tname) ~= "string" then
						return false, ("agent() opts.tools[%d] must be a string"):format(i)
					end
				end
			end
			if norm_opts.schema ~= nil then
				local ok_s, err_s = pcall(schema.validate_schema, norm_opts.schema)
				if not ok_s then
					return false, vm.clean_error(err_s)
				end
			end
		end
		if total_agents >= (cfg.max_total_agents or 1000) then
			return false, ("max_total_agents limit exceeded (%d)"):format(cfg.max_total_agents or 1000)
		end
		local phase = (norm_opts and norm_opts.phase) or current_phase
		local pmeta = phase and phase_meta and phase_meta[phase] or nil
		local resolved_provider = (norm_opts and norm_opts.provider)
			or normalize_optional_string(pmeta and pmeta.provider)
			or cfg.provider
			or "spawn"
		if not custom_runner and resolved_provider ~= "spawn" then
			return false,
				('unsupported workflow provider %q (only "spawn" is supported)'):format(tostring(resolved_provider))
		end
		return true, nil, norm_opts
	end

	local function validate_run_params(params)
		if mare and mare.mode == "child" then
			return "Error: workflow run failed: subagents cannot start nested workflows (depth limit 1)"
		end
		if type(params) ~= "table" then
			return "Error: workflow run failed: arguments must be an object"
		end
		if type(params.script) ~= "string" or not params.script:find("%S") then
			return "Error: workflow run failed: script must be a non-empty string"
		end
		local ok_meta, meta_err = schema.validate_meta(params.meta)
		if not ok_meta then
			return "Error: workflow run failed: " .. tostring(meta_err)
		end
		if params.args ~= nil and not is_plain_object(params.args) then
			return "Error: workflow run failed: args must be a JSON object"
		end
	end

	local function execute_run(params, exec_opts)
		exec_opts = exec_opts or {}
		local cfg = get_cfg()
		local validation_error = validate_run_params(params)
		if validation_error then
			return { is_error = true, content = validation_error }
		end

		local meta = params.meta
		local concurrency = config.resolve_concurrency(cfg)
		local sem = make_semaphore(concurrency)
		local cancel = exec_opts.cancel and exec_opts.cancel:child() or mare.task.token()
		local run_id = "wf-" .. mare.crypto.random_hex(6)
		local sess_info = current_session_info()
		local sess_owner = (svc.session and require("mare_lib").callable(svc.session.identity))
				and select(
					2,
					pcall(function()
						return svc.session:identity()
					end)
				)
			or nil
		local origin_session = exec_opts.origin_session
			or {
				id = sess_info.session_id,
				generation = sess_info.session_epoch,
				ephemeral = sess_info.ephemeral == true,
				owner = type(sess_owner) == "string" and sess_owner or nil,
			}
		local run_state = { cancel = cancel, origin = origin_session, session_switched = false }
		active_runs[run_id] = run_state

		local function session_switched()
			if run_state.session_switched then
				return true
			end
			if not session_matches_origin(origin_session, current_session_info(), current_session_owner()) then
				run_state.session_switched = true
				return true
			end
			return false
		end

		if session_switched() then
			active_runs[run_id] = nil
			return {
				content = "Error: workflow run was cancelled",
				is_error = true,
				cancelled = true,
				stop_unconfirmed = false,
			}
		end

		local eff_stop_grace_ms = resolve_effective_stop_grace(cfg, exec_opts)
		local stop_deadline_clock = nil
		local function ensure_stop_deadline()
			if not stop_deadline_clock then
				stop_deadline_clock = mare.task.clock() + eff_stop_grace_ms
			end
			return stop_deadline_clock
		end

		local cancel_watch_stop = mare.task.token()
		local cancel_watcher = nil
		if mare and mare.task and type(mare.task.spawn) == "function" and type(mare.task.select) == "function" then
			cancel_watcher = mare.task.spawn(function()
				mare.task.select(function()
					cancel:wait()
					ensure_stop_deadline()
				end, function()
					cancel_watch_stop:wait()
				end)
			end)
		end
		local function stop_cancel_watcher()
			cancel_watch_stop:cancel()
			if cancel_watcher then
				pcall(cancel_watcher.abort, cancel_watcher)
				cancel_watcher = nil
			end
		end

		local writer = records.new_writer(function()
			return svc.session
		end, origin_session)

		local phase_meta = {}
		for _, p in ipairs(meta.phases or {}) do
			phase_meta[p.title] = p
		end

		local run = {
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			meta = meta,
			cwd = exec_opts.cwd or mare.cwd,
			started_at_ms = now_ms(),
			started_clock = mare.task.clock(),
			ended_at_ms = nil,
			status = "running",
			current_phase = meta.phases and meta.phases[1] and meta.phases[1].title or nil,
			phases = {},
			phase_order = {},
			agents = {},
			by_seq = {},
			logs = {},
			total = 0,
			completed = 0,
			failed = 0,
			cancelled = 0,
			stop_unconfirmed = false,
			background = exec_opts.background == true,
			model = exec_opts.model,
			effort = exec_opts.effort,
		}

		local active_handles = {}
		local inflight_tasks = {}
		local pending_writes = {}
		local task_disposers = { root = nil, members = {} }
		local seq_counter = 0
		local finished_normally = false
		local tool_ceiling = exec_opts.tool_ceiling or {}

		local function track_spawned_write(fn)
			if not (mare and mare.task and type(mare.task.spawn) == "function") then
				local ok, err = pcall(fn)
				if not ok and mare and type(mare.log) == "function" then
					pcall(mare.log, "warn", "workflow write task failed: " .. tostring(err))
				end
				return nil
			end
			local wt
			wt = mare.task.spawn(function()
				local _done <close> = setmetatable({}, {
					__close = function()
						if wt then
							pending_writes[wt] = nil
						end
					end,
				})
				local ok, err = pcall(fn)
				if not ok and mare and type(mare.log) == "function" then
					pcall(mare.log, "warn", "workflow write task failed: " .. tostring(err))
				end
			end)
			if wt ~= nil then
				pending_writes[wt] = wt
			end
			return wt
		end

		local function await_pending_writes()
			while next(pending_writes) ~= nil do
				local list = {}
				for _, wt in pairs(pending_writes) do
					list[#list + 1] = wt
				end
				for _, wt in ipairs(list) do
					pcall(wt.wait, wt)
				end
			end
		end

		local function tasks_call(method, ...)
			local t = svc and svc.tasks
			if type(t) ~= "table" or type(t[method]) ~= "function" then
				return false, nil
			end
			return pcall(t[method], t, ...)
		end

		local function release_task_disposer(disp)
			if type(disp) == "function" then
				pcall(disp)
			elseif type(disp) == "table" and type(disp.dispose) == "function" then
				pcall(disp.dispose, disp)
			end
		end

		local function finish_member_task(seq, m)
			local member_id = ("%s#%d"):format(run_id, seq)
			if m then
				local safe_err = project_text_safe(m.error)
				local safe_summary = project_text_safe(m.summary)
				local safe_action = project_text_safe(m.preview) or m.status
				tasks_call("finish", member_id, task_terminal_status(m.status), {
					ended_at_ms = m.ended_at_ms,
					error = safe_err,
					last_action = safe_action,
					summary = safe_summary,
					tool_count = m.tool_calls,
				})
			end
			release_task_disposer(task_disposers.members[seq])
			task_disposers.members[seq] = nil
			local done_count = (run.completed or 0) + (run.failed or 0) + (run.cancelled or 0)
			if run.total > 0 then
				tasks_call("update", {
					task_id = run_id,
					last_action = ("%d/%d agents finished"):format(done_count, run.total),
				})
			end
		end

		local function finish_root_task()
			local done_count = (run.completed or 0) + (run.failed or 0) + (run.cancelled or 0)
			tasks_call("finish", run_id, task_terminal_status(run.status), {
				ended_at_ms = run.ended_at_ms,
				error = project_text_safe(run.error),
				summary = ("%d/%d agents"):format(done_count, run.total),
				last_action = run.status,
			})
			release_task_disposer(task_disposers.root)
			task_disposers.root = nil
		end

		local _run_guard <close> = setmetatable({}, {
			__close = function()
				active_runs[run_id] = nil
				stop_cancel_watcher()
				if not finished_normally then
					cancel:cancel()
					for _, h in pairs(active_handles) do
						if h and type(h.cancel) == "function" then
							pcall(h.cancel, h)
						end
					end
					for k, wt in pairs(pending_writes) do
						if type(wt.abort) == "function" then
							pcall(wt.abort, wt)
						end
						pending_writes[k] = nil
					end
					for seq_key, disp in pairs(task_disposers.members) do
						release_task_disposer(disp)
						task_disposers.members[seq_key] = nil
					end
					release_task_disposer(task_disposers.root)
					task_disposers.root = nil
				end
			end,
		})

		local function ensure_phase(title)
			if not title or title == "" then
				return
			end
			if not run.phases[title] then
				run.phases[title] = { title = title, agents = {} }
				run.phase_order[#run.phase_order + 1] = title
			end
		end

		local function job_log(line)
			if exec_opts.on_log then
				exec_opts.on_log(line)
			end
		end

		local function settle_member(seq, outcome)
			local entry = inflight_tasks[seq]
			if not entry or entry.settled then
				return nil, false, nil, nil
			end
			entry.settled = true
			entry.write_pending = true
			if outcome.stop_unconfirmed then
				entry.sem_acquired = false
				sem.mark_unconfirmed()
			else
				active_handles[seq] = nil
				if entry.sem_acquired then
					entry.sem_acquired = false
					sem.release()
				end
			end

			local member = run.by_seq[seq]
			if not member then
				entry.write_pending = false
				if inflight_tasks[seq] == entry then
					inflight_tasks[seq] = nil
				end
				return nil, outcome.ok == true, outcome.error, outcome.status
			end

			local final_value = nil
			local final_ok = outcome.ok == true
			local final_status = outcome.status or (final_ok and "completed" or "failed")
			---@type any
			local final_err = outcome.error

			if outcome.stop_unconfirmed then
				final_ok = false
				final_status = "stop_unconfirmed"
				member.stop_unconfirmed = true
				run.stop_unconfirmed = true
			end

			if final_ok then
				if entry.schema ~= nil then
					local parsed, p_err =
						parse_structured_output(outcome, entry.schema, cfg.child_result_chars or 12000)
					if parsed ~= nil then
						final_value = parsed
					else
						final_ok = false
						final_status = "failed"
						final_err = p_err
					end
				else
					local text = tostring(outcome.text or "")
					local capped = truncate_chars(text, cfg.child_result_chars or 12000)
					final_value = capped
				end
			end

			member.ended_at_ms = now_ms()
			member.duration_ms = math.max(0, member.ended_at_ms - member.started_at_ms)
			member.ok = final_ok
			member.status = final_status
			member.error = final_err
			member.usage = outcome.usage
			member.summary = final_ok
					and (type(final_value) == "string" and first_nonempty_line(final_value) or "structured result")
				or final_err
			member.preview = member.summary or final_status

			if final_ok then
				run.completed = run.completed + 1
			elseif final_status == "cancelled" then
				run.cancelled = run.cancelled + 1
			else
				run.failed = run.failed + 1
			end

			local member_id = ("%s#%d"):format(run_id, seq)
			local wt = track_spawned_write(function()
				local _entry_guard <close> = setmetatable({}, {
					__close = function()
						entry.write_pending = false
						if inflight_tasks[seq] == entry then
							inflight_tasks[seq] = nil
						end
					end,
				})
				if entry.start_write then
					pcall(entry.start_write.wait, entry.start_write)
				end
				writer.agent_end(seq, {
					run_id = run_id,
					seq = seq,
					label = member.label,
					phase = member.phase,
					status = final_status,
					ok = final_ok,
					error = final_err,
					duration_ms = member.duration_ms,
					ended_at_ms = member.ended_at_ms,
					usage = outcome.usage,
					summary = member.summary,
				})
				finish_member_task(seq, member)
				events.emit(ctx, "workflow/agent-completed", {
					run_id = run_id,
					member_id = member_id,
					seq = seq,
					label = member.label,
					phase = member.phase,
					total = run.total,
					ok = final_ok,
					status = final_status,
					error = final_err,
					duration_ms = member.duration_ms,
				})
				job_log(
					("[#%d %s] %s%s"):format(
						seq,
						member.label,
						final_status,
						final_err and (" — " .. tostring(final_err)) or ""
					)
				)
			end)
			entry.end_write = wt
			if wt and type(wt.wait) == "function" then
				wt:wait()
			end
			return final_value, final_ok, final_err, final_status
		end

		if summary then
			summary.track_run(run)
		end
		run.recorded_in_session = writer.run_start({
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			meta = meta,
			background = run.background,
			started_at_ms = run.started_at_ms,
		})

		local start_payload = {
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			total = 0,
			parent_session_id = sess_info.session_id,
			parent_session_epoch = sess_info.session_epoch,
			status = "running",
			started_at_ms = run.started_at_ms,
		}
		events.emit(ctx, "workflow/started", start_payload)
		local ok_root_reg, root_disp = tasks_call("register", {
			task_id = run_id,
			kind = "workflow",
			type = "workflow",
			label = meta.name,
			description = meta.description,
			run_id = run_id,
			phase = run.current_phase,
			started_at_ms = run.started_at_ms,
			cancellable = true,
			cancel = function()
				cancel:cancel()
			end,
		})
		if ok_root_reg and root_disp ~= nil then
			task_disposers.root = root_disp
		end
		job_log(("workflow %s started: %s"):format(meta.name, meta.description))

		local callbacks = {
			phase = function(title)
				if type(title) ~= "string" or not title:find("%S") then
					return { fatal = true, error = "phase() title must be a non-empty string" }
				end
				run.current_phase = title
				ensure_phase(title)
				tasks_call("update", { task_id = run_id, phase = title })
				events.emit(ctx, "workflow/phase", { run_id = run_id, phase = title, title = title })
				job_log("[phase] " .. title)
				return true
			end,
			log = function(msg)
				local raw
				if msg == nil then
					raw = "nil"
				elseif type(msg) == "string" then
					raw = msg
				else
					local ok_enc, encoded = pcall(mare.json.encode_strict, msg)
					raw = ok_enc and encoded or tostring(msg)
				end
				local text, omitted = truncate_chars(raw, MAX_LOG_CHARS)
				if omitted > 0 then
					text = text .. (" [+%d chars]"):format(omitted)
				end
				if #run.logs >= (deps.max_run_logs or MAX_RUN_LOGS) then
					table.remove(run.logs, 1)
				end
				run.logs[#run.logs + 1] = { timestamp = now_ms(), message = text, phase = run.current_phase }
				events.emit(ctx, "workflow/log", {
					run_id = run_id,
					message = text,
					phase = run.current_phase,
				})
				job_log("[log] " .. text)
				return true
			end,
			check_items = function(count)
				local max_items = cfg.max_items_per_call or 4096
				if count > max_items then
					return {
						fatal = true,
						error = ("max_items_per_call limit exceeded (%d > %d)"):format(count, max_items),
					}
				end
				return { ok = true }
			end,
			agent = function(prompt, agent_opts)
				local ok_arg, arg_err, norm_opts =
					validate_agent_call(prompt, agent_opts, run.total, cfg, phase_meta, run.current_phase)
				if not ok_arg then
					return { fatal = true, error = arg_err }
				end
				agent_opts = norm_opts or {}
				local resolved_cwd, cwd_err = resolve_agent_cwd(agent_opts.cwd, run.cwd)
				if agent_opts.cwd ~= nil and not resolved_cwd then
					return { fatal = true, error = cwd_err }
				end
				if
					not custom_runner
					and agent_opts.cwd ~= nil
					and type(resolved_cwd) == "string"
					and mare
					and mare.fs
					and type(mare.fs.stat) == "function"
				then
					local st = mare.fs.stat(resolved_cwd)
					if not st or st.kind ~= "dir" then
						return {
							fatal = true,
							error = ("agent() opts.cwd is not an accessible directory: %s"):format(resolved_cwd),
						}
					end
				end
				if session_switched() then
					cancel:cancel()
					return { ok = false, error = "session changed; workflow cancelled" }
				end
				if cancel:is_cancelled() then
					return { ok = false, error = "workflow run was cancelled" }
				end

				local type_name = agent_opts.type or "general"
				local type_def, type_err = resolve_agent_type(agent_opts.type)
				if type_err then
					return { fatal = true, error = type_err }
				end
				if exec_opts.background and exec_opts.origin_policy then
					if
						not preserves_read_ceiling(
							exec_opts.origin_policy.sandbox,
							exec_opts.origin_policy.permissions,
							current_live_sandbox(),
							resolved_cwd or run.cwd
						)
					then
						return {
							fatal = true,
							error = "background workflow child cannot preserve originating restricted read ceiling",
						}
					end
				end
				seq_counter = seq_counter + 1
				local seq = seq_counter
				local member_id = ("%s#%d"):format(run_id, seq)
				local member_cancel = cancel:child()
				local phase = agent_opts.phase or run.current_phase
				if phase then
					ensure_phase(phase)
				end
				local pmeta = phase and phase_meta[phase] or nil
				local label = agent_opts.label or ("agent-" .. seq)
				local model = agent_opts.model
					or normalize_optional_string(pmeta and pmeta.model)
					or normalize_optional_string(type_def and type_def.model)
					or nil
				local effort = agent_opts.effort or normalize_optional_string(type_def and type_def.effort) or nil
				local system = agent_opts.system or normalize_optional_string(type_def and type_def.system) or nil
				local provider = agent_opts.provider
					or normalize_optional_string(pmeta and pmeta.provider)
					or cfg.provider
					or "spawn"
				local member = {
					seq = seq,
					label = label,
					phase = phase,
					provider = provider,
					model = model,
					effort = effort,
					prompt = prompt,
					status = "queued",
					started_at_ms = now_ms(),
					started_clock = mare.task.clock(),
					tool_calls = 0,
					preview = "queued…",
				}
				run.total = run.total + 1
				run.agents[#run.agents + 1] = member
				run.by_seq[seq] = member
				if phase and run.phases[phase] then
					table.insert(run.phases[phase].agents, member)
				end

				local task_entry = {
					seq = seq,
					settled = false,
					sem_acquired = false,
					write_pending = false,
					start_write = nil,
					orphaned = false,
					schema = agent_opts.schema,
				}
				inflight_tasks[seq] = task_entry
				local _agent_guard <close> = setmetatable({}, {
					__close = function()
						if not task_entry.settled then
							task_entry.orphaned = true
						end
					end,
				})

				local ok_mreg, m_disp = tasks_call("register", {
					task_id = member_id,
					kind = "subagent",
					parent_id = run_id,
					type = type_name,
					label = label,
					description = first_nonempty_line(prompt),
					run_id = run_id,
					seq = seq,
					phase = phase,
					started_at_ms = member.started_at_ms,
					last_action = "queued",
					cancellable = true,
					cancel = function()
						member_cancel:cancel()
					end,
				})
				if ok_mreg and m_disp ~= nil then
					task_disposers.members[seq] = m_disp
				end

				task_entry.start_write = track_spawned_write(function()
					writer.agent_start(seq, {
						run_id = run_id,
						seq = seq,
						label = label,
						phase = phase,
						model = model,
						provider = provider,
						started_at_ms = member.started_at_ms,
					})
					events.emit(ctx, "workflow/agent-started", {
						run_id = run_id,
						member_id = member_id,
						seq = seq,
						label = label,
						phase = phase,
						total = run.total,
					})
				end)
				if task_entry.start_write and type(task_entry.start_write.wait) == "function" then
					task_entry.start_write:wait()
				end
				job_log(("[#%d %s] queued"):format(seq, label))

				local acquired, acq_err = sem.acquire(member_cancel)
				task_entry.sem_acquired = acquired == true
				if not acquired or member_cancel:is_cancelled() or cancel:is_cancelled() or session_switched() then
					if session_switched() then
						cancel:cancel()
					end
					local is_exhausted = acq_err == "exhausted"
						and not member_cancel:is_cancelled()
						and not cancel:is_cancelled()
						and not session_switched()
					local pre_err = session_switched() and "session changed; workflow cancelled"
						or (is_exhausted and "concurrency slots exhausted by stop_unconfirmed children" or "cancelled")
					local _, _, final_err, final_status = settle_member(seq, {
						ok = false,
						status = is_exhausted and "failed" or "cancelled",
						error = pre_err,
					})
					return { ok = false, error = final_err or final_status or pre_err }
				end

				member.status = "running"
				member.preview = "running…"
				tasks_call("update", { task_id = member_id, last_action = "running" })
				job_log(("[#%d %s] started"):format(seq, label))

				local child_cwd = resolved_cwd
				local child_plugins_cfg = {
					subagent = { enabled = false },
					workflow = { enabled = false },
				}
				if origin_session.id and not origin_session.ephemeral then
					child_plugins_cfg.team = { session_id = origin_session.id }
				end
				local child_permission, child_permission_ceiling = nil, nil
				if exec_opts.background and exec_opts.origin_policy then
					local op = exec_opts.origin_policy
					local live_sb = current_live_sandbox()
					if not preserves_read_ceiling(op.sandbox, op.permissions, live_sb, child_cwd) then
						local _, _, final_err, final_status = settle_member(seq, {
							ok = false,
							status = "failed",
							error = "background workflow child cannot preserve originating restricted read ceiling",
						})
						return { ok = false, error = final_err or final_status }
					end
					local eff_sb = op.sandbox
					if
						type(eff_sb) == "table"
						and mare
						and mare.proc
						and mare.proc.sandbox
						and type(mare.proc.sandbox.intersect) == "function"
					then
						local ok_int, intersected = pcall(mare.proc.sandbox.intersect, eff_sb, nil, child_cwd)
						if ok_int and type(intersected) == "table" then
							eff_sb = intersected
						end
					elseif eff_sb == nil and type(live_sb) == "table" then
						eff_sb = live_sb
					end

					local perms = op.permissions
					local perm_cfg = {}
					if type(eff_sb) == "table" then
						local preset = eff_sb.level == "read-only" and "read-only"
							or (eff_sb.level == "workspace-write" and "auto" or nil)
						if preset == "auto" then
							if type(eff_sb.write) == "table" then
								local write_roots = eff_sb.roots or eff_sb.write
								if
									#write_roots == 0
									or (child_cwd and not path_within(child_cwd, write_roots, child_cwd))
								then
									preset = "read-only"
								end
							end
							if eff_sb.restrict_read == true then
								local read_roots = eff_sb.reads_pinned == true and (eff_sb.readable or {})
									or (effective_read_roots(eff_sb, child_cwd) or {})
								if
									#read_roots == 0
									or (child_cwd and not path_within(child_cwd, read_roots, child_cwd))
								then
									preset = "read-only"
								end
							end
						end
						if preset and perms then
							if
								perms.write == false
								or (
									type(perms.write) == "table"
									and (
										#perms.write == 0
										or (child_cwd and not path_within(child_cwd, perms.write, child_cwd))
									)
								)
							then
								preset = "read-only"
							end
						end
						if preset then
							child_permission = preset
							child_permission_ceiling = preset
						end
						if eff_sb.network ~= nil then
							perm_cfg.network = copy_value(eff_sb.network)
						end
						if perms and perms.network == false then
							perm_cfg.network = false
						end
						if type(eff_sb.deny_read) == "table" and #eff_sb.deny_read > 0 then
							perm_cfg.deny_read = to_json_array(eff_sb.deny_read)
						end
						if
							type(eff_sb.readable) == "table" and (#eff_sb.readable > 0 or eff_sb.restrict_read == true)
						then
							perm_cfg.readable = to_json_array(eff_sb.readable)
						end
						if child_permission ~= "read-only" then
							local write_roots = type(eff_sb.write) == "table" and eff_sb.write or eff_sb.writable
							if type(write_roots) == "table" and #write_roots > 0 then
								perm_cfg.writable = to_json_array(write_roots)
							end
						end
						if type(eff_sb.unix_sockets) == "table" and #eff_sb.unix_sockets > 0 then
							perm_cfg.unix_sockets = to_json_array(eff_sb.unix_sockets)
						end
						if type(eff_sb.accept_partial) == "table" then
							perm_cfg.accept_partial = to_json_array(eff_sb.accept_partial)
						end
					elseif type(perms) == "table" then
						if
							perms.write == false
							or (
								type(perms.write) == "table"
								and (#perms.write == 0 or not path_within(child_cwd, perms.write, child_cwd))
							)
						then
							child_permission = "read-only"
							child_permission_ceiling = "read-only"
						end
						if perms.network ~= nil then
							perm_cfg.network = copy_value(perms.network)
						end
						if perms.read == false then
							perm_cfg.readable = to_json_array({})
						elseif type(perms.read) == "table" and #perms.read > 0 then
							perm_cfg.readable = to_json_array(perms.read)
						end
						if next(perm_cfg) ~= nil and not child_permission then
							child_permission = "auto"
							child_permission_ceiling = "auto"
						end
					end
					if next(perm_cfg) ~= nil then
						child_plugins_cfg.permissions = perm_cfg
					end
				end
				if is_read_only_type(type_name, type_def) then
					child_permission = "read-only"
					child_permission_ceiling = "read-only"
					local perm_cfg = type(child_plugins_cfg.permissions) == "table" and child_plugins_cfg.permissions
						or {}
					perm_cfg.enabled = true
					perm_cfg.preset = "read-only"
					child_plugins_cfg.permissions = perm_cfg
				end
				local tool_policy = resolve_child_tool_policy(agent_opts.tools, cfg.tool_name, tool_ceiling, type_def)
				local spawn_spec = {
					prompt = prompt,
					type = type_name,
					agent_type = type_name,
					run_id = run_id,
					seq = seq,
					label = label,
					phase = phase,
					task = first_nonempty_line(prompt),
					model = model,
					effort = effort,
					tools = tool_policy.tools,
					tool_discovery_sources = tool_policy.tool_discovery_sources,
					tool_discovery_names = tool_policy.tool_discovery_names,
					tool_explicit_declarations = tool_policy.tool_explicit_declarations,
					tool_ceiling_denied = tool_policy.tool_ceiling_denied,
					system = system,
					cwd = child_cwd,
					output_schema = agent_opts.schema,
					permission = child_permission,
					permission_ceiling = child_permission_ceiling,
					config = {
						plugins = child_plugins_cfg,
					},
				}
				local runner_fn = custom_runner or default_spawn_runner
				local r_ok, r_res = pcall(runner_fn, spawn_spec, {
					provider = provider,
					timeout_ms = cfg.child_timeout_ms,
					stop_grace_ms = eff_stop_grace_ms,
					get_stop_deadline = function()
						if cancel:is_cancelled() then
							return ensure_stop_deadline()
						end
						return mare.task.clock() + eff_stop_grace_ms
					end,
					cancel = member_cancel,
					on_handle = function(h)
						active_handles[seq] = h
						local sid = extract_subagent_id(h)
						if sid then
							member.subagent_id = sid
							tasks_call("update", { task_id = member_id, subagent_id = sid })
						end
					end,
					on_event = function(ev)
						if type(ev) ~= "table" then
							return
						end
						if ev.name == "item/started" and type(ev.payload) == "table" then
							local item = ev.payload.item
							if type(item) == "table" and item.type == "tool_call" then
								member.tool_calls = member.tool_calls + 1
								member.preview = "● " .. tostring(item.name or "tool")
								tasks_call("update", {
									task_id = member_id,
									tool_count = member.tool_calls,
									last_action = member.preview,
								})
							end
						elseif ev.name == "item/delta" and type(ev.payload) == "table" then
							if ev.payload.kind == "text" and type(ev.payload.delta) == "string" then
								local line = first_nonempty_line(ev.payload.delta)
								if line then
									member.preview = line
									tasks_call("update", {
										task_id = member_id,
										last_action = member.preview,
									})
								end
							end
						end
					end,
				})
				local outcome = r_ok and type(r_res) == "table" and r_res
					or { ok = false, status = "failed", error = vm.clean_error(r_res) }
				local final_value, final_ok, final_err, final_status = settle_member(seq, outcome)
				if final_status == nil then
					return { ok = false, error = member.error or member.status or "cancelled" }
				end
				if not final_ok then
					return { ok = false, error = final_err or final_status }
				end
				return { ok = true, value = final_value }
			end,
		}

		local vm_cfg = cfg
		if not run.background and eff_stop_grace_ms ~= cfg.stop_grace_ms then
			vm_cfg = copy_value(cfg)
			vm_cfg.stop_grace_ms = eff_stop_grace_ms
		end

		local vm_res = vm.run({
			script = params.script,
			args = params.args or {},
			cfg = vm_cfg,
			concurrency = concurrency,
			cancel = cancel,
			sandbox_new = deps.sandbox_new,
			callbacks = callbacks,
		})

		-- Cooperative cancellation & grace wait if any child handles/tasks remain open.
		if vm_res.cancelled or session_switched() or next(inflight_tasks) ~= nil or next(active_handles) ~= nil then
			local deadline = ensure_stop_deadline()
			cancel:cancel()
			local wait_helpers = {}
			local cleanup_aborted = false
			local function abort_wait_helpers()
				cleanup_aborted = true
				for k, wt in pairs(wait_helpers) do
					pcall(wt.abort, wt)
					wait_helpers[k] = nil
				end
			end
			local _wait_helpers_guard <close> = setmetatable({}, {
				__close = abort_wait_helpers,
			})
			local function has_unsettled_live_tasks()
				for seq, entry in pairs(inflight_tasks) do
					if not entry.settled and (active_handles[seq] ~= nil or not entry.orphaned) then
						return true
					end
				end
				return false
			end
			for seq, h in pairs(active_handles) do
				if h and type(h.cancel) == "function" then
					pcall(h.cancel, h)
				end
				local entry = inflight_tasks[seq]
				if entry and not entry.settled and h and type(h.wait) == "function" then
					wait_helpers[seq] = mare.task.spawn(function()
						local ok, wait_res = pcall(h.wait, h)
						wait_helpers[seq] = nil
						if not cleanup_aborted and not entry.settled and inflight_tasks[seq] == entry then
							settle_member(seq, classify_wait_outcome(ok, wait_res))
						end
					end)
				end
			end
			while has_unsettled_live_tasks() and mare.task.clock() < deadline do
				mare.task.sleep(20)
			end
			abort_wait_helpers()
			local remaining_seqs = {}
			for seq, entry in pairs(inflight_tasks) do
				if not entry.settled then
					remaining_seqs[#remaining_seqs + 1] = seq
				end
			end
			table.sort(remaining_seqs)
			for _, seq in ipairs(remaining_seqs) do
				local unconfirmed = active_handles[seq] ~= nil
				settle_member(seq, unconfirmed and {
					ok = false,
					status = "stop_unconfirmed",
					stop_unconfirmed = true,
					error = "stop_unconfirmed",
				} or {
					ok = false,
					status = "cancelled",
					error = "cancelled",
				})
			end
		end

		await_pending_writes()
		stop_cancel_watcher()
		active_runs[run_id] = nil
		run.ended_at_ms = now_ms()
		run.duration_ms = math.max(0, run.ended_at_ms - run.started_at_ms)
		if vm_res.cancelled or run_state.session_switched then
			run.status = "cancelled"
		elseif not vm_res.ok then
			run.status = "failed"
			run.error = vm_res.error
		else
			run.status = "completed"
		end
		if vm_res.stop_unconfirmed then
			run.stop_unconfirmed = true
		end

		writer.run_end({
			run_id = run_id,
			name = meta.name,
			background = run.background,
			status = run.status,
			total = run.total,
			completed = run.completed,
			failed = run.failed,
			cancelled = run.cancelled,
			stop_unconfirmed = run.stop_unconfirmed or nil,
			error = run.error,
			duration_ms = run.duration_ms,
			ended_at_ms = run.ended_at_ms,
		})
		finish_root_task()

		local end_payload = {
			run_id = run_id,
			name = meta.name,
			status = run.status,
			total = run.total,
			completed = run.completed,
			failed = run.failed,
			cancelled = run.cancelled,
			stop_unconfirmed = run.stop_unconfirmed or nil,
			duration_ms = run.duration_ms,
		}
		events.emit(ctx, "workflow/completed", end_payload)

		finished_normally = true
		if summary and not session_switched() then
			summary.record_run(run)
		end

		if vm_res.cancelled or run_state.session_switched then
			job_log("workflow cancelled")
			return {
				content = "Error: workflow run was cancelled",
				is_error = true,
				cancelled = true,
				stop_unconfirmed = run.stop_unconfirmed == true,
				details = { run = run },
			}
		end
		if not vm_res.ok then
			job_log("workflow failed: " .. tostring(vm_res.raw_error or vm_res.error))
			return {
				content = "Error: workflow run failed: " .. tostring(vm_res.error),
				is_error = true,
				stop_unconfirmed = run.stop_unconfirmed == true,
				details = { run = run },
			}
		end

		local encoded = mare.json.encode(vm_res.result, { pretty = true })
		local capped, omitted = truncate_chars(encoded, cfg.max_result_chars or 50000)
		if omitted > 0 then
			capped = capped .. ("\n[truncated: omitted %d characters]"):format(omitted)
		end
		local text = ('workflow "%s" completed (%d agents).\n\nReturn value:\n%s'):format(meta.name, run.total, capped)
		job_log(("workflow %s completed (%d agents)"):format(meta.name, run.total))
		return {
			content = text,
			stop_unconfirmed = run.stop_unconfirmed == true,
			details = {
				run = run,
				result = vm_res.result,
			},
		}
	end

	function E.run(params, tctx)
		tctx = tctx or {}
		local cfg = get_cfg()
		local tool_ceiling = resolve_tool_ceiling(tctx)
		if params and params.run_in_background == true then
			local validation_error = validate_run_params(params)
			if validation_error then
				return { is_error = true, content = validation_error }
			end
			local jobs_svc = svc.jobs
			if not jobs_svc or type(jobs_svc.track) ~= "function" then
				return {
					is_error = true,
					content = "Error: workflow run failed: run_in_background requires the jobs service",
				}
			end

			local origin_info = current_session_info()
			local origin_owner = current_session_owner()
			local origin_session = {
				id = origin_info.session_id,
				generation = origin_info.session_epoch,
				ephemeral = origin_info.ephemeral == true,
				owner = origin_owner,
			}
			local origin_exec = mare and mare.exec and type(mare.exec.current) == "function" and mare.exec.current()
				or nil
			local origin_sandbox = type(origin_exec) == "table" and origin_exec.sandbox
			if origin_sandbox == nil and not (type(origin_exec) == "table" and origin_exec.unconfined == true) then
				if mare and mare.proc and mare.proc.sandbox and type(mare.proc.sandbox.current) == "function" then
					local ok_sb, cur_sb = pcall(mare.proc.sandbox.current)
					if ok_sb then
						origin_sandbox = cur_sb
					end
				end
			end
			local origin_policy = {
				sandbox = type(origin_sandbox) == "table" and copy_value(origin_sandbox)
					or (origin_sandbox == false and false or nil),
				permissions = type(tctx.permissions) == "table" and copy_value(tctx.permissions) or nil,
			}
			local live_sb = current_live_sandbox()
			if
				not preserves_read_ceiling(
					origin_policy.sandbox,
					origin_policy.permissions,
					live_sb,
					tctx.cwd or mare.cwd
				)
			then
				return {
					is_error = true,
					content = "Error: workflow run failed: run_in_background cannot preserve the originating call's restricted read ceiling",
				}
			end
			local buf = make_job_buffer()
			local bg_cancel = mare.task.token()
			local state = "running"
			local code = nil
			local final_stop_unconfirmed = false
			local started_clock = mare.task.clock()
			local waiters = {}
			local finalized = false

			local function finalize_job(final_code, err_note, unconfirmed)
				if finalized then
					return
				end
				finalized = true
				if err_note then
					buf.append(err_note)
				end
				if unconfirmed then
					final_stop_unconfirmed = true
				end
				state = "exited"
				code = final_code
				local pending = waiters
				waiters = {}
				for _, w in ipairs(pending) do
					if type(w.try_send) == "function" then
						w:try_send(true)
					else
						w:send(true)
					end
				end
			end

			local handle
			handle = {
				status = function()
					local total, unread = buf.stats()
					return {
						state = state,
						code = code,
						elapsed_ms = mare.task.clock() - started_clock,
						unread = unread,
						bytes = total,
						stop_unconfirmed = final_stop_unconfirmed,
					}
				end,
				read = function(_, ropts)
					local r = buf.read_consuming(ropts)
					local _, unread = buf.stats()
					r.done = (state == "exited") and (unread == 0)
					return r
				end,
				read_at = function(_, offset, ropts)
					return buf.read_at(offset, ropts)
				end,
				tail = function(_, n)
					return buf.tail(n)
				end,
				wait = function(_, wopts)
					if state == "exited" then
						return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
					end
					wopts = wopts or {}
					local wtok = wopts.cancel
					if wtok and wtok:is_cancelled() then
						return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
					end
					local wait_ch_tx, wait_ch_rx = mare.task.channel(1)
					waiters[#waiters + 1] = wait_ch_tx
					local _wait_guard <close> = setmetatable({}, {
						__close = function()
							for i = #waiters, 1, -1 do
								if waiters[i] == wait_ch_tx then
									table.remove(waiters, i)
									break
								end
							end
						end,
					})
					local function await_done()
						if state == "exited" then
							return
						end
						if wtok then
							mare.task.select(function()
								return wait_ch_rx:recv()
							end, function()
								wtok:wait()
								return nil
							end)
						else
							wait_ch_rx:recv()
						end
					end
					if wopts.timeout_ms then
						mare.task.timeout(wopts.timeout_ms, await_done)
					else
						await_done()
					end
					return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
				end,
				stop = function(_, sopts)
					bg_cancel:cancel()
					if state ~= "exited" then
						local opt_grace = type(sopts) == "table" and tonumber(sopts.grace_ms) or nil
						local grace_ms = opt_grace ~= nil and opt_grace or (cfg.stop_grace_ms or 3000)
						grace_ms = math.max(0, grace_ms)
						if grace_ms > 0 then
							handle:wait({ timeout_ms = grace_ms })
						end
					end
					local unconf = final_stop_unconfirmed or (state ~= "exited")
					return { stopped = not unconf, stop_unconfirmed = unconf }
				end,
				kill = function()
					bg_cancel:cancel()
				end,
			}

			local ok_track, job_or_err = pcall(jobs_svc.track, jobs_svc, {
				kind = "workflow",
				label = params.meta.name,
				description = params.meta.description,
				handle = handle,
				background = true,
			})
			if not ok_track or not job_or_err then
				finalize_job(1, "workflow background track failed: " .. tostring(job_or_err), false)
				return {
					is_error = true,
					content = "Error: workflow run failed: could not track background job: " .. tostring(job_or_err),
				}
			end
			local job = job_or_err
			local job_id = job.job_id or job.id
			if job.over_limit then
				bg_cancel:cancel()
				if type(jobs_svc.cancel) == "function" and job_id then
					pcall(jobs_svc.cancel, jobs_svc, job_id, "too many background jobs running", { silent = true })
				end
				finalize_job(1, "too many background jobs running", false)
				return {
					is_error = true,
					content = ("Error: workflow run failed: too many background jobs running (%s); stop one with job_kill first"):format(
						tostring(job.over_limit)
					),
				}
			end

			if bg_spawn_err or bg_disposed then
				local reason = bg_spawn_err or "workflow background dispatcher disposed"
				bg_cancel:cancel()
				finalize_job(1, "Error: workflow background spawn failed: " .. reason, false)
				return {
					is_error = true,
					content = "Error: workflow run failed: background spawn error: " .. reason,
				}
			end

			next_bg_seq = next_bg_seq + 1
			local bg_id = next_bg_seq
			local pending_entry = { cancel = bg_cancel, origin = origin_session, session_switched = false }
			pending_bg[bg_id] = pending_entry
			local origin_cwd = tctx.cwd
			local task_fn = function(spawn_fail_reason)
				local _close_guard <close> = setmetatable({}, {
					__close = function()
						pending_bg[bg_id] = nil
						bg_cancel:cancel()
						finalize_job(1, "workflow background worker terminated", false)
					end,
				})
				if spawn_fail_reason ~= nil then
					finalize_job(1, "Error: workflow background spawn failed: " .. tostring(spawn_fail_reason), false)
					return
				end
				if
					bg_disposed
					or pending_entry.session_switched
					or bg_cancel:is_cancelled()
					or not session_matches_origin(origin_session, current_session_info(), current_session_owner())
				then
					pending_bg[bg_id] = nil
					finalize_job(1, "Error: workflow run failed: workflow run was cancelled", false)
					return
				end
				pending_bg[bg_id] = nil
				local ok_exec, res = pcall(execute_run, params, {
					cancel = bg_cancel,
					cwd = origin_cwd,
					background = true,
					origin_session = origin_session,
					tool_ceiling = tool_ceiling,
					origin_policy = origin_policy,
					on_log = function(line)
						buf.append(line)
					end,
				})
				if not ok_exec then
					finalize_job(1, "Error: workflow background error: " .. vm.clean_error(res), false)
					return
				end
				if res and res.content then
					buf.append(res.content)
				end
				local run_info = res and res.details and res.details.run or nil
				local all_agents_failed = type(run_info) == "table"
					and (run_info.total or 0) > 0
					and (run_info.completed or 0) == 0
					and (
						((run_info.failed or 0) > 0)
						or ((run_info.cancelled or 0) > 0)
						or run_info.stop_unconfirmed == true
					)
				local unconf = res and res.stop_unconfirmed == true
				local failed = not res or res.is_error == true or unconf or all_agents_failed
				local err_note = nil
				if all_agents_failed and not (res and res.is_error) and not unconf then
					err_note = "workflow background job failed: all child agents failed"
				end
				finalize_job(failed and 1 or 0, err_note, unconf)
			end
			local ok_send, sent = pcall(bg_tx.send, bg_tx, task_fn)
			if not ok_send or sent == false then
				pending_bg[bg_id] = nil
				bg_cancel:cancel()
				finalize_job(1, "Error: workflow background spawn failed: dispatcher channel closed", false)
				return {
					is_error = true,
					content = "Error: workflow run failed: background spawn error: dispatcher channel closed",
				}
			end

			return {
				content = ('workflow "%s" started in the background as job %s. Use job_output(%q) to read progress or job_kill(%q) to cancel.'):format(
					params.meta.name,
					tostring(job_id),
					tostring(job_id),
					tostring(job_id)
				),
				details = { job_id = job_id, name = params.meta.name, background = true },
			}
		end

		return execute_run(params, {
			cancel = tctx.cancel,
			cwd = tctx.cwd,
			background = false,
			tool_ceiling = tool_ceiling,
		})
	end

	return E
end

M.make_job_buffer = make_job_buffer

return M
