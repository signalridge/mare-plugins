local M = {}

M.ALLOWED_AGENT_OPTS = {
	label = true,
	type = true,
	phase = true,
	model = true,
	effort = true,
	schema = true,
	tools = true,
	system = true,
	cwd = true,
}

M.AGENT_OPT_ALIASES = {
	subagent_type = "type",
	agent_type = "type",
	output_schema = "schema",
	name = "label",
}

M.ALLOWED_AGENT_OPTS_LIST = "cwd, effort, label, model, phase, schema, system, tools, type"

M.EFFORT_ENUM = {
	off = true,
	minimal = true,
	low = true,
	medium = true,
	high = true,
	xhigh = true,
	max = true,
}

M.FALLBACK_AGENT_TYPES = {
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

local READ_ONLY_AGENT_TYPES = {
	explore = true,
	plan = true,
}

function M.normalize_optional_string(v)
	if type(v) ~= "string" then
		return nil
	end
	if not v:find("%S") then
		return nil
	end
	return v
end

function M.is_read_only_type(type_name, type_def)
	if READ_ONLY_AGENT_TYPES[type_name] then
		return true
	end
	return type_def ~= nil and type_def.read_only == true
end

--- How result texts name a run, e.g. `run wf-new, resumed from wf-old`.
function M.run_ref(run_id, resume_of)
	return "run " .. run_id .. (resume_of and (", resumed from " .. resume_of) or "")
end

--- What a workflow tool call starts, from its raw arguments; nil when they name nothing.
function M.call_label(args)
	if type(args) ~= "table" then
		return nil
	end
	if args.resume then
		return "resume " .. tostring(args.resume)
	end
	if type(args.name) == "string" and args.name ~= "" then
		return args.name
	end
	return type(args.meta) == "table" and args.meta.name or nil
end

function M.now_ms()
	return math.floor(mare.task.now())
end

function M.is_plain_object(v)
	return type(v) == "table" and not mare.json.is_array(v)
end

function M.copy_value(v, seen)
	if type(v) ~= "table" then
		return v
	end
	seen = seen or {}
	if seen[v] then
		return seen[v]
	end
	local is_arr = mare.json.is_array(v)
	local out = is_arr and mare.json.array({}) or {}
	seen[v] = out
	for k, val in pairs(v) do
		out[k] = M.copy_value(val, seen)
	end
	return out
end

function M.to_json_array(list)
	local out = mare.json.array({})
	for i = 1, #list do
		out[i] = list[i]
	end
	return out
end

function M.path_within(path, roots, _cwd)
	if type(path) ~= "string" or type(roots) ~= "table" or #roots == 0 then
		return false
	end
	local ok, res = pcall(mare.proc.sandbox.within, path, roots)
	if ok then
		return res == true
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

function M.effective_read_roots(sb, cwd)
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
		if not M.path_within(p, allowed, cwd) then
			return false
		end
	end
	return true
end

function M.current_live_sandbox()
	local ok, cur = pcall(mare.proc.sandbox.current)
	if ok then
		return cur
	end
	return nil
end

--- Verify whether the live sandbox policy preserves a restricted originating read ceiling.
function M.preserves_read_ceiling(origin_sb, origin_perms, live_sb, cwd)
	local has_restriction = false
	local require_pinned = false
	local allowed = nil
	if type(origin_sb) == "table" then
		if origin_sb.reads_pinned == true then
			require_pinned = true
		end
		if origin_sb.restrict_read == true then
			has_restriction = true
			allowed = M.effective_read_roots(origin_sb, cwd) or {}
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
					if M.path_within(p, origin_perms.read, cwd) then
						narrowed[#narrowed + 1] = p
					end
				end
				for _, p in ipairs(origin_perms.read) do
					if M.path_within(p, allowed, cwd) then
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
	local cur_roots = M.effective_read_roots(live_sb, cwd) or {}
	return all_paths_within(cur_roots, allowed or {}, cwd)
end

local function project_value_safe(val)
	if val == nil then
		return nil
	end
	local ok, projected = pcall(mare.projection.project, val, { lossy = true })
	if ok then
		return projected
	end
	return "[workflow error suppressed: projection failed]"
end

function M.project_text_safe(val)
	if val == nil then
		return nil
	end
	local projected = project_value_safe(val)
	if type(projected) == "string" then
		return projected
	end
	return tostring(projected)
end

function M.truncate_chars(text, max_chars)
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
	local cut = mare.text.cut(text, max_chars, { unit = "chars" })
	local kept_len = utf8.len(cut) or #cut
	local total_len = len or #text
	return cut, math.max(0, total_len - kept_len)
end

function M.first_nonempty_line(text)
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

function M.resolve_agent_cwd(raw_cwd, base_cwd)
	if raw_cwd == nil then
		return base_cwd, nil
	end
	if type(raw_cwd) ~= "string" or not raw_cwd:find("%S") then
		return nil, "agent() opts.cwd must be a non-empty path"
	end
	if raw_cwd == "~" or raw_cwd:match("^~[/\\]") then
		local ok, resolved = pcall(mare.fs.resolve, raw_cwd)
		if ok and type(resolved) == "string" and resolved ~= "" then
			return resolved, nil
		end
		return nil, ("agent() opts.cwd %q could not be resolved"):format(raw_cwd)
	end
	if is_abs_path(raw_cwd) then
		local ok, rp = pcall(mare.fs.resolve_path, raw_cwd)
		if ok and type(rp) == "table" and type(rp.logical) == "string" and rp.logical ~= "" then
			return rp.logical, nil
		end
		return raw_cwd, nil
	end
	local base = type(base_cwd) == "string" and base_cwd:find("%S") and base_cwd or nil
	if base and not is_abs_path(base) then
		local ok_b, abs_base = pcall(mare.fs.resolve, base)
		if ok_b and type(abs_base) == "string" and abs_base ~= "" then
			base = abs_base
		end
	end
	if not base or not is_abs_path(base) then
		return nil, ("agent() opts.cwd %q is relative and cannot be resolved against workflow cwd"):format(raw_cwd)
	end
	local ok_rp, rp = pcall(mare.fs.resolve_path, raw_cwd, base)
	if ok_rp and type(rp) == "table" and type(rp.logical) == "string" and rp.logical ~= "" then
		return rp.logical, nil
	end
	return normalize_lexical_join(base, raw_cwd), nil
end

function M.resolve_effective_stop_grace(cfg, exec_opts)
	local raw_grace = math.max(1, math.floor(tonumber(cfg and cfg.stop_grace_ms) or 3000))
	if exec_opts and exec_opts.background then
		return raw_grace
	end
	local tools_cfg = mare.o.plugins and mare.o.plugins.tools
	local core_grace = tonumber(exec_opts and exec_opts.core_cancel_grace_ms)
		or (type(tools_cfg) == "table" and tonumber(tools_cfg.cancel_grace_ms))
		or 2000
	local fg_cap = math.max(50, math.min(1200, math.floor(core_grace * 0.5)))
	return math.min(raw_grace, fg_cap)
end

function M.task_terminal_status(status)
	if status == "completed" or status == "failed" or status == "cancelled" or status == "interrupted" then
		return status
	end
	if status == "paused" then
		return "cancelled"
	end
	if status == "stop_unconfirmed" then
		return "interrupted"
	end
	return "failed"
end

--- Validate workflow run parameters: exactly one of `script`, `name`, or `resume`.
--- `name` takes its script and meta from the saved workflow library, and `resume` takes its
--- script, args, and meta from the recorded run.
function M.validate_run_params(params)
	if mare.mode == "child" then
		return "subagents cannot start nested workflows (depth limit 1)"
	end
	if type(params) ~= "table" then
		return "arguments must be an object"
	end
	local modes = 0
	if params.script ~= nil then
		modes = modes + 1
	end
	if params.name ~= nil then
		modes = modes + 1
	end
	if params.resume ~= nil then
		modes = modes + 1
	end
	if modes > 1 then
		return "pass only one of script, name or resume"
	end
	if modes == 0 then
		return "script, name or resume is required"
	end
	if params.resume ~= nil then
		if type(params.resume) ~= "string" or not params.resume:find("%S") then
			return "resume must be the run_id of a recorded run"
		end
		for _, key in ipairs({ "meta", "args" }) do
			if params[key] ~= nil then
				return ("resume uses the recorded script, meta and args; do not pass %s"):format(key)
			end
		end
		return nil
	end
	if params.name ~= nil then
		if type(params.name) ~= "string" or not params.name:find("%S") then
			return "name must be a non-empty saved workflow identifier"
		end
		if params.meta ~= nil then
			return "name uses the meta from the saved workflow header; do not pass meta"
		end
		if params.args ~= nil and not M.is_plain_object(params.args) then
			return "args must be a JSON object"
		end
		return nil
	end
	if type(params.script) ~= "string" or not params.script:find("%S") then
		return "script must be a non-empty string (or pass name or resume)"
	end
	local ok_meta, meta_err = require("workflow.schema").validate_meta(params.meta)
	if not ok_meta then
		return tostring(meta_err)
	end
	if params.args ~= nil and not M.is_plain_object(params.args) then
		return "args must be a JSON object"
	end
end

return M
