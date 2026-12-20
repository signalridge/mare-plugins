local M = {}

local function is_windows()
	return mare.os == "windows"
end

local function is_unc_path(p)
	return p:match("^[/\\][/\\][^/\\]+[/\\][^/\\]+") ~= nil
end

local function norm_sep(p)
	if is_windows() then
		return (p:gsub("\\", "/"))
	end
	return p
end

local function trim_trailing_slashes(p)
	if p:match("^/+$") then
		return "/"
	end
	if is_windows() then
		if p:match("^[A-Za-z]:[/\\]+$") then
			return p:sub(1, 3)
		end
		return (p:gsub("[/\\]+$", ""))
	end
	return (p:gsub("/+$", ""))
end

local function is_absolute(p)
	if p:sub(1, 1) == "/" then
		return true
	end
	if is_windows() then
		return p:match("^[A-Za-z]:[/\\]") ~= nil or is_unc_path(p)
	end
	return false
end

local function parent_dir(p)
	local clean = trim_trailing_slashes(p)
	if is_windows() then
		if clean:match("^[/\\][/\\][^/\\]+[/\\][^/\\]+$") then
			return nil
		end
		local dir, sep = clean:match("^(.*)([/\\])[^/\\]+$")
		if dir == "" and sep == "/" then
			return "/"
		end
		if dir and dir:match("^[A-Za-z]:$") then
			return dir .. sep
		end
		return dir
	end
	local dir = clean:match("^(.*)/[^/]+$")
	if dir == "" then
		return "/"
	end
	return dir
end

function M.trim(s)
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.first_lines(s, max_lines)
	local out = {}
	for line in (tostring(s or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
		local trimmed = M.trim(line)
		if trimmed ~= "" then
			out[#out + 1] = trimmed
			if #out >= (max_lines or 4) then
				break
			end
		end
	end
	return table.concat(out, "\n")
end

function M.validate_text_arg(value, field, required)
	if value == nil then
		if required then
			return nil, field .. " is required"
		end
		return nil
	end
	if type(value) ~= "string" then
		return nil, field .. " must be a string"
	end
	if value:find("\0", 1, true) then
		return nil, field .. " contains a NUL byte"
	end
	if required and value == "" then
		return nil, field .. " must not be empty"
	end
	return value
end

function M.validate_nonneg_int(value, field)
	if value == nil then
		return nil
	end
	if type(value) ~= "number" or value % 1 ~= 0 or value < 0 then
		return nil, field .. " must be a non-negative integer"
	end
	return value
end

function M.resolve_root(raw_path, base_cwd)
	local candidate
	if raw_path == nil or raw_path == "" or raw_path == "." then
		candidate = base_cwd or mare.cwd
	else
		if type(raw_path) ~= "string" then
			error("toolbelt: path must be a string", 0)
		end
		if raw_path:find("\0", 1, true) then
			error("toolbelt: path contains a NUL byte", 0)
		end
		if not is_absolute(raw_path) and type(base_cwd) == "string" and base_cwd ~= "" and base_cwd ~= mare.cwd then
			candidate = trim_trailing_slashes(base_cwd) .. "/" .. raw_path
		else
			candidate = raw_path
		end
	end
	if type(candidate) ~= "string" or candidate == "" then
		error("toolbelt: search root could not be resolved", 0)
	end
	local ok, resolved = pcall(mare.fs.resolve, candidate)
	if not ok or type(resolved) ~= "string" or resolved == "" then
		error("toolbelt: search root could not be resolved: " .. tostring(resolved), 0)
	end
	return trim_trailing_slashes(resolved)
end

local function resolve_base_cwd(ctx)
	if ctx and type(ctx.cwd) == "string" and ctx.cwd ~= "" then
		return ctx.cwd
	end
	return mare.cwd
end

function M.access_fn()
	return function(args, ctx)
		local root = M.resolve_root(args and args.path, resolve_base_cwd(ctx))
		return {
			{
				kind = "file",
				op = "read",
				path = root,
				recursive = true,
			},
		}
	end
end

local function path_error_result(err)
	local msg = tostring(err)
	if msg:lower():find("sandbox:", 1, true) then
		return { content = msg, is_error = true, error_code = "sandbox_denied" }
	end
	return { content = "Invalid path: " .. msg, is_error = true }
end

function M.search_target(raw_path, tctx)
	local base_cwd = resolve_base_cwd(tctx)
	local ok, root = pcall(M.resolve_root, raw_path, base_cwd)
	if not ok then
		return nil, path_error_result(root)
	end

	local run_cwd = base_cwd or root
	local base_dir = root
	local ok_stat, stat_res = pcall(mare.fs.stat, root)
	if not ok_stat then
		return nil, path_error_result(stat_res)
	end
	local st = stat_res

	if st then
		if st.kind == "dir" then
			run_cwd = root
			base_dir = root
		else
			local parent = parent_dir(root)
			run_cwd = parent or base_cwd or "/"
			base_dir = parent or base_cwd or "/"
		end
	else
		run_cwd = (type(base_cwd) == "string" and base_cwd ~= "") and trim_trailing_slashes(base_cwd) or root
		base_dir = root
	end

	local real_base_dir
	local ok_real, real = pcall(mare.fs.realpath, base_dir)
	if ok_real and type(real) == "string" and real ~= "" then
		real = trim_trailing_slashes(real)
		if real ~= base_dir then
			real_base_dir = real
		end
	end

	return {
		target = root,
		run_cwd = run_cwd,
		base_dir = base_dir,
		real_base_dir = real_base_dir,
	}
end

function M.rel_path(path, target)
	if type(path) ~= "string" then
		return ""
	end
	local clean = path
	local clean_norm = norm_sep(clean)
	if clean_norm:sub(1, 2) == "./" then
		clean = clean:sub(3)
		clean_norm = clean_norm:sub(3)
	end
	local case_insensitive = mare.os == "windows"
	local clean_cmp = case_insensitive and clean_norm:lower() or clean_norm
	for _, base in ipairs({ target.base_dir, target.real_base_dir }) do
		if type(base) == "string" and base ~= "" then
			local base_norm = trim_trailing_slashes(norm_sep(base))
			local base_cmp = case_insensitive and base_norm:lower() or base_norm
			if clean_cmp == base_cmp then
				return "."
			end
			local prefix_norm = (base_norm == "/" or base_norm:match("^[A-Za-z]:/$")) and base_norm
				or (base_norm .. "/")
			local prefix_cmp = case_insensitive and prefix_norm:lower() or prefix_norm
			if clean_cmp:sub(1, #prefix_cmp) == prefix_cmp then
				return clean_norm:sub(#prefix_norm + 1)
			end
		end
	end
	return clean
end

function M.split_nul(raw)
	local out = {}
	if type(raw) ~= "string" or raw == "" then
		return out
	end
	for item in raw:gmatch("([^\0]+)") do
		if item ~= "" then
			out[#out + 1] = item
		end
	end
	return out
end

function M.sort_by_mtime_desc(paths)
	local items = {}
	for _, p in ipairs(paths) do
		local mtime = 0
		local ok, st = pcall(mare.fs.stat, p)
		if ok and type(st) == "table" and type(st.mtime) == "number" then
			mtime = st.mtime
		end
		items[#items + 1] = { path = p, mtime = mtime }
	end
	table.sort(items, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)
	local sorted = {}
	for i, item in ipairs(items) do
		sorted[i] = item.path
	end
	return sorted
end

function M.map_rel_paths(paths, target)
	local rels = {}
	for i, p in ipairs(paths) do
		rels[i] = M.rel_path(p, target)
	end
	return rels
end

function M.effective_limit(arg_limit, cfg_default)
	if arg_limit == nil then
		return cfg_default
	end
	if arg_limit == 0 then
		return nil
	end
	return arg_limit
end

function M.truncate_before_omission(stdout, is_nul)
	if type(stdout) ~= "string" then
		return ""
	end
	local head = stdout
	local m_start = stdout:find("\n%.%.%. %d+ bytes omitted %.%.%.\n")
	if not m_start then
		m_start = stdout:find("^%.%.%. %d+ bytes omitted %.%.%.\n")
	end
	if m_start then
		head = stdout:sub(1, m_start - 1)
	end
	if is_nul then
		local last_nul = head:match(".*()\0")
		return last_nul and head:sub(1, last_nul) or ""
	end
	local last_nl = head:match(".*()\n")
	return last_nl and head:sub(1, last_nl) or ""
end

function M.truncation_line(omitted, omitted_raw_bytes)
	if omitted and omitted > 0 then
		if omitted_raw_bytes and omitted_raw_bytes > 0 then
			return ("[... %d+ more results truncated; narrow the path, glob or pattern]"):format(omitted)
		end
		return ("[... %d more results truncated; narrow the path, glob or pattern]"):format(omitted)
	end
	if omitted_raw_bytes and omitted_raw_bytes > 0 then
		return ("[... more results truncated (%d raw bytes dropped); narrow the path, glob or pattern]"):format(
			omitted_raw_bytes
		)
	end
	return "[... more results truncated; narrow the path, glob or pattern]"
end

function M.prepare_stdout(res, is_nul)
	local raw = (res and res.stdout) or ""
	local raw_dropped = (res and res.dropped) or 0
	if raw_dropped <= 0 then
		return raw, false, 0
	end
	local head = M.truncate_before_omission(raw, is_nul)
	local omitted_raw_bytes = raw_dropped + math.max(0, #raw - #head)
	return head, true, omitted_raw_bytes
end

function M.empty_result(mode, truncated, omitted_raw_bytes)
	local details = {}
	if mode then
		details.mode = mode
	end
	if mode == "count" and truncated then
		details.files = 0
	end
	details.matches = 0
	if truncated then
		details.truncated = true
		return { content = M.truncation_line(0, omitted_raw_bytes), details = details }
	end
	return { content = "No matches", details = details }
end

function M.join_capped(items, total_available, omitted_before, limit, max_bytes, opts)
	opts = opts or {}
	local start_idx = opts.start_idx or 1
	local trailer_lines = opts.trailer_lines
	local force_truncated = opts.force_truncated == true
	local omitted_raw_bytes = tonumber(opts.omitted_raw_bytes) or 0
	local stop_at = limit and math.min(#items, start_idx - 1 + limit) or #items

	local out = {}
	local kept_count = 0
	local used_bytes = 0
	local byte_omitted = 0
	local single_line_cut = false
	local prev_group
	local reserve = 0
	for _, extra in ipairs(trailer_lines or {}) do
		reserve = reserve + #extra + 1
	end
	local notice_reserve = math.max(
		#M.truncation_line(math.max(1, total_available), omitted_raw_bytes),
		#M.truncation_line(0, omitted_raw_bytes)
	) + 1

	for i = start_idx, stop_at do
		local item = items[i]
		local is_grouped = type(item) == "table"
		local line = is_grouped and item.line or item
		local group = is_grouped and item.group or nil
		local need_blank = prev_group ~= nil and group ~= nil and group ~= prev_group
		local add_bytes = #line + (kept_count > 0 and 1 or 0) + (need_blank and 1 or 0)
		local will_truncate = force_truncated or (total_available - omitted_before - (kept_count + 1)) > 0
		local cap = max_bytes - reserve - (will_truncate and notice_reserve or 0)
		if used_bytes + add_bytes > cap and kept_count > 0 then
			byte_omitted = stop_at - i + 1
			break
		end
		if used_bytes + add_bytes > cap and kept_count == 0 then
			local slice_cap = math.max(1, max_bytes - reserve - notice_reserve)
			local cut = mare.text.cut(line, slice_cap)
			out[1] = cut
			kept_count = 1
			single_line_cut = #cut < #line
			byte_omitted = stop_at - i
			break
		end
		if need_blank then
			out[#out + 1] = ""
		end
		out[#out + 1] = line
		prev_group = group
		kept_count = kept_count + 1
		used_bytes = used_bytes + add_bytes
	end

	for _, extra in ipairs(trailer_lines or {}) do
		out[#out + 1] = extra
	end
	local dropped_entries = math.max(0, total_available - omitted_before - kept_count)
	if dropped_entries == 0 and byte_omitted > 0 then
		dropped_entries = byte_omitted
	elseif dropped_entries == 0 and single_line_cut then
		dropped_entries = 1
	end
	local truncated = dropped_entries > 0 or force_truncated or single_line_cut
	if truncated then
		out[#out + 1] = M.truncation_line(dropped_entries, omitted_raw_bytes)
	end
	return table.concat(out, "\n"), truncated
end

function M.run_proc(bin_path, argv, target, cfg, tctx, is_empty_exit, proc_opts)
	local max_output = cfg.max_output_bytes
	if proc_opts and proc_opts.json_stream then
		-- Intermediate JSON lines are ~6-16x larger than rendered lines; allow larger capture
		-- so formatted results can fill cfg.max_output_bytes without premature HeadTail drops.
		max_output = math.min(math.max(cfg.max_output_bytes * 16, cfg.max_output_bytes), 32 * 1024 * 1024)
	end
	local res = mare.proc.run({
		cmd = bin_path,
		args = argv,
		cwd = target.run_cwd,
		timeout_ms = cfg.timeout_ms,
		max_output = max_output,
		cancel = tctx and tctx.cancel or nil,
	})
	if res.cancelled then
		return nil, { content = "cancelled", is_error = true, cancelled = true }
	end
	if res.timed_out then
		return nil,
			{
				content = ("timed out after %d ms"):format(cfg.timeout_ms),
				is_error = true,
				error_code = "tool_timeout",
			}
	end
	if
		res.sandbox_denied
		or res.sandbox_failed
		or (type(res.sandbox_marker) == "string" and res.sandbox_marker ~= "")
	then
		local marker = res.sandbox_marker or "[sandbox: access denied]"
		local detail = M.first_lines(res.stderr, 3)
		local msg = (detail ~= "" and not detail:find(marker, 1, true)) and (marker .. "\n" .. detail) or marker
		return nil,
			{
				content = msg,
				is_error = true,
				error_code = res.sandbox_denied and "sandbox_denied" or "sandbox_failed",
				details = { sandbox_marker = marker, sandbox_denied = res.sandbox_denied },
			}
	end
	if is_empty_exit and is_empty_exit(res) then
		return { empty = true, res = res }
	end
	if
		proc_opts
		and proc_opts.partial_exit_code ~= nil
		and res.code == proc_opts.partial_exit_code
		and (res.stdout or "") ~= ""
	then
		-- e.g. rg exits 2 when some paths were unreadable but still prints valid matches
		return { empty = false, res = res, partial_warning = M.first_lines(res.stderr, 3) }
	end
	if res.code ~= 0 then
		local err_text = M.first_lines(res.stderr, 5)
		if err_text == "" then
			err_text = M.first_lines(res.stdout, 5)
		end
		if err_text == "" then
			err_text = ("process exited with code %s%s"):format(
				tostring(res.code),
				res.signal and (" (signal " .. tostring(res.signal) .. ")") or ""
			)
		end
		return nil, { content = err_text, is_error = true }
	end
	return { empty = false, res = res }
end

local function parse_rg_content(stdout, target, show_line_numbers)
	local entries = {}
	for line in (stdout or ""):gmatch("[^\r\n]+") do
		local ok, obj = pcall(mare.json.decode, line)
		if ok and type(obj) == "table" and (obj.type == "match" or obj.type == "context") then
			local data = obj.data or {}
			local path_text = data.path and data.path.text or ""
			local rel = M.rel_path(path_text, target)
			local line_num = data.line_number
			local text = ""
			if type(data.lines) == "table" then
				if type(data.lines.text) == "string" then
					text = data.lines.text:gsub("[\r\n]+$", "")
				elseif type(data.lines.bytes) == "string" then
					text = "[binary or non-UTF-8 line]"
				end
			end
			local sep = obj.type == "context" and "-" or ":"
			local formatted
			if show_line_numbers and type(line_num) == "number" then
				formatted = ("%s%s%d%s %s"):format(rel, sep, line_num, sep, text)
			else
				formatted = ("%s%s %s"):format(rel, sep, text)
			end
			entries[#entries + 1] = {
				group = rel,
				line = formatted,
				line_num = type(line_num) == "number" and line_num or 0,
				idx = #entries + 1,
			}
		end
	end
	-- rg walks in parallel, so file order varies between runs; sort by (path, line) so offset
	-- pages are stable. The original index keeps rg's in-file order for equal keys.
	table.sort(entries, function(a, b)
		if a.group ~= b.group then
			return a.group < b.group
		end
		if a.line_num ~= b.line_num then
			return a.line_num < b.line_num
		end
		return a.idx < b.idx
	end)
	return entries
end

local function partial_failure(outcome)
	local warning = outcome.partial_warning
	if warning == "" then
		warning = ("process exited with code %s"):format(tostring(outcome.res.code))
	end
	return { content = warning, is_error = true }
end

local function partial_trailer(outcome, max_output_bytes)
	if not outcome.partial_warning then
		return nil
	end
	-- cap the stderr diagnostic so the trailer cannot crowd matches out of max_output_bytes
	local cap = math.min(256, math.max(64, math.floor((tonumber(max_output_bytes) or 0) / 4)))
	local diag = outcome.partial_warning:gsub("\n", "; ")
	if #diag > cap then
		diag = mare.text.cut(diag, cap - 3) .. "..."
	end
	local detail = diag ~= "" and (": " .. diag) or ""
	return ("[warning: some paths could not be searched (exit %s)%s]"):format(tostring(outcome.res.code), detail)
end

function M.run_rg_like(bin_path, cfg, args, tctx, opts)
	local pattern, perr = M.validate_text_arg(args.pattern, "pattern", true)
	if not pattern then
		return { content = perr, is_error = true }
	end
	local glob_val, gerr = M.validate_text_arg(args.glob, "glob", false)
	if gerr then
		return { content = gerr, is_error = true }
	end
	local type_val, terr = M.validate_text_arg(args.type, "type", false)
	if terr then
		return { content = terr, is_error = true }
	end
	local offset, oerr = M.validate_nonneg_int(args.offset, "offset")
	if oerr then
		return { content = oerr, is_error = true }
	end
	offset = offset or 0
	local head_limit, herr = M.validate_nonneg_int(args.head_limit, "head_limit")
	if herr then
		return { content = herr, is_error = true }
	end
	local limit = M.effective_limit(head_limit, cfg.head_limit_default)

	local mode = args.output_mode or "content"
	local target, target_err_res = M.search_target(args.path, tctx)
	if not target then
		return target_err_res
	end

	local argv = { "--no-config", "--color=never" }
	if mode == "content" then
		argv[#argv + 1] = "--json"
	elseif mode == "files_with_matches" then
		argv[#argv + 1] = "--files-with-matches"
		argv[#argv + 1] = "-0"
	elseif mode == "count" then
		argv[#argv + 1] = "--count-matches"
		argv[#argv + 1] = "--with-filename"
	else
		return { content = "Unsupported output_mode: " .. tostring(mode), is_error = true }
	end

	if glob_val and glob_val ~= "" then
		argv[#argv + 1] = "--glob=" .. glob_val
	end
	if type_val and type_val ~= "" then
		argv[#argv + 1] = "--type=" .. type_val
	end
	if args["-i"] == true then
		argv[#argv + 1] = "--ignore-case"
	end
	if opts.allow_multiline and args.multiline == true then
		argv[#argv + 1] = "-U"
		argv[#argv + 1] = "--multiline-dotall"
	end
	if opts.allow_literal and args.literal == true then
		argv[#argv + 1] = "-F"
	end
	if mode == "content" and opts.allow_context then
		local c_val, cerr = M.validate_nonneg_int(args["-C"], "-C")
		if cerr then
			return { content = cerr, is_error = true }
		end
		local a_val, aerr = M.validate_nonneg_int(args["-A"], "-A")
		if aerr then
			return { content = aerr, is_error = true }
		end
		local b_val, berr = M.validate_nonneg_int(args["-B"], "-B")
		if berr then
			return { content = berr, is_error = true }
		end
		if c_val ~= nil then
			argv[#argv + 1] = "-C"
			argv[#argv + 1] = tostring(c_val)
		else
			if a_val ~= nil then
				argv[#argv + 1] = "-A"
				argv[#argv + 1] = tostring(a_val)
			end
			if b_val ~= nil then
				argv[#argv + 1] = "-B"
				argv[#argv + 1] = tostring(b_val)
			end
		end
	end

	if opts.regexp_flag then
		argv[#argv + 1] = "--regexp=" .. pattern
		argv[#argv + 1] = "--"
		argv[#argv + 1] = target.target
	else
		argv[#argv + 1] = "--"
		argv[#argv + 1] = pattern
		argv[#argv + 1] = target.target
	end

	local function is_empty_exit(res)
		return res.code == 1 and M.trim(res.stderr) == ""
	end
	local proc_opts = { json_stream = mode == "content", partial_exit_code = 2 }
	local outcome, err_res = M.run_proc(bin_path, argv, target, cfg, tctx, is_empty_exit, proc_opts)
	if not outcome then
		return err_res
	end
	-- Parallel rg emits files in a varying order. A complete capture is sorted below, but a
	-- truncated one keeps a different prefix on every call, so offset pages would overlap:
	-- retry once with rg's deterministic (single-threaded) path order.
	if
		(mode == "content" or mode == "count")
		and not outcome.empty
		and ((outcome.res and outcome.res.dropped) or 0) > 0
	then
		local sorted_argv = { "--sort=path" }
		for _, a in ipairs(argv) do
			sorted_argv[#sorted_argv + 1] = a
		end
		outcome, err_res = M.run_proc(bin_path, sorted_argv, target, cfg, tctx, is_empty_exit, proc_opts)
		if not outcome then
			return err_res
		end
	end
	if outcome.empty then
		return { content = "No matches", details = { matches = 0 } }
	end
	local warning = partial_trailer(outcome, cfg.max_output_bytes)
	local trailer = warning and { warning } or nil

	local stdout, proc_dropped, omitted_raw_bytes = M.prepare_stdout(outcome.res, mode == "files_with_matches")

	if mode == "content" then
		local show_nums = args["-n"] ~= false
		local entries = parse_rg_content(stdout, target, show_nums)
		local total = #entries
		if total == 0 and warning then
			return partial_failure(outcome)
		end
		if total == 0 or offset >= total then
			return M.empty_result(mode, proc_dropped, omitted_raw_bytes)
		end
		local content, truncated = M.join_capped(entries, total, offset, limit, cfg.max_output_bytes, {
			start_idx = offset + 1,
			trailer_lines = trailer,
			force_truncated = proc_dropped,
			omitted_raw_bytes = omitted_raw_bytes,
		})
		return {
			content = content,
			details = { mode = mode, matches = total, truncated = truncated, partial = warning and true or nil },
		}
	elseif mode == "files_with_matches" then
		local all_paths = M.split_nul(stdout)
		local total = #all_paths
		if total == 0 and warning then
			return partial_failure(outcome)
		end
		if total == 0 or offset >= total then
			return M.empty_result(mode, proc_dropped, omitted_raw_bytes)
		end
		local sorted = M.sort_by_mtime_desc(all_paths)
		local rels = M.map_rel_paths(sorted, target)
		local content, truncated = M.join_capped(rels, total, offset, limit, cfg.max_output_bytes, {
			start_idx = offset + 1,
			trailer_lines = trailer,
			force_truncated = proc_dropped,
			omitted_raw_bytes = omitted_raw_bytes,
		})
		return {
			content = content,
			details = { mode = mode, matches = total, truncated = truncated, partial = warning and true or nil },
		}
	else
		local counted = {}
		local total_matches = 0
		for line in stdout:gmatch("[^\r\n]+") do
			local path_part, count_str = line:match("^(.*):(%d+)$")
			if path_part and count_str then
				local cnt = tonumber(count_str) or 0
				total_matches = total_matches + cnt
				counted[#counted + 1] = { path = M.rel_path(path_part, target), count = cnt }
			end
		end
		-- Parallel rg output order varies; sort by path so offset pages are stable.
		table.sort(counted, function(a, b)
			return a.path < b.path
		end)
		local entries = {}
		for i, entry in ipairs(counted) do
			entries[i] = entry.path .. ": " .. tostring(entry.count)
		end
		local total_files = #entries
		if total_files == 0 and warning then
			return partial_failure(outcome)
		end
		if total_files == 0 or offset >= total_files then
			return M.empty_result(mode, proc_dropped, omitted_raw_bytes)
		end
		local trailer_lines = { "total: " .. tostring(total_matches) }
		if warning then
			trailer_lines[#trailer_lines + 1] = warning
		end
		local content, truncated = M.join_capped(entries, total_files, offset, limit, cfg.max_output_bytes, {
			start_idx = offset + 1,
			trailer_lines = trailer_lines,
			force_truncated = proc_dropped,
			omitted_raw_bytes = omitted_raw_bytes,
		})
		return {
			content = content,
			details = {
				mode = mode,
				files = total_files,
				matches = total_matches,
				truncated = truncated,
				partial = warning and true or nil,
			},
		}
	end
end

local function extract_content_text(content)
	if type(content) == "string" then
		return content
	end
	if type(content) == "table" then
		local parts = {}
		for _, block in ipairs(content) do
			if type(block) == "table" and type(block.text) == "string" then
				parts[#parts + 1] = block.text
			end
		end
		return table.concat(parts, "\n")
	end
	return ""
end

function M.render_result(label, res, expanded)
	if res and res.is_error then
		return nil
	end
	local text = extract_content_text(res and res.content)
	local count = 0
	for _ in text:gmatch("[^\r\n]+") do
		count = count + 1
	end
	local head = mare.ui.Line({
		mare.ui.Span(label .. ": "):hl("MareToolName"),
		mare.ui.Span(("%d line%s"):format(count, count == 1 and "" or "s")):hl("MareMuted"),
	})
	if expanded and text ~= "" then
		return mare.ui.Lines({ head, mare.ui.Paragraph(mare.ui.Line({ mare.ui.Span(text) })) })
	end
	return head
end

return M
