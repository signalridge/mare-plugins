-- Saved workflow library: discovers workflow scripts from user, trusted project, and package
-- directories, parses their long-bracket JSON metadata header, and formats/writes saved scripts.
local policy = require("workflow.policy")
local schema = require("workflow.schema")

local M = {}

local MAX_SCRIPT_BYTES = 256 * 1024
local MAX_HEADER_BYTES = 64 * 1024
local MAX_FILE_BYTES = MAX_SCRIPT_BYTES + MAX_HEADER_BYTES
local MAX_GUIDANCE_ENTRIES = 20
local WINDOW_LINES = 64

local SCOPE_RANK = {
	user = 1,
	project = 2,
	package = 3,
}

local function sanitize_line(s)
	local clean = mare.text.sanitize(tostring(s or ""))
	return (clean:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$"))
end

local function is_valid_name(s)
	return type(s) == "string"
		and s ~= ""
		and #s <= 64
		and s:match("^[a-z][a-z0-9-]*$") ~= nil
		and not s:find("--", 1, true)
		and s:sub(-1) ~= "-"
end

local function find_header_bounds(text)
	if type(text) ~= "string" then
		return nil
	end
	local _, open_end, eq = text:find("^%-%-%[(=*)%[workflow[%s]")
	if not open_end then
		return nil
	end
	local close = "]" .. eq .. "]"
	local close_start, close_end = text:find(close, open_end + 1, true)
	if not close_start then
		return nil, nil, "workflow header is missing closing " .. close
	end
	return open_end + 1, close_start - 1, close_end
end

--- Parse a leading `--[=[workflow {json} ]=]` header of any long-bracket level.
--- Returns `meta, close_end` on success, or `nil, nil, err` when invalid or absent.
function M.parse_header(text)
	if type(text) ~= "string" then
		return nil, nil, "workflow script must be a string"
	end
	local _, open_end, eq = text:find("^%-%-%[(=*)%[workflow[%s]")
	if not open_end then
		return nil, nil, "missing workflow header (--[=[workflow {...} ]=])"
	end
	local json_start, json_end, third = find_header_bounds(text)
	if not json_start then
		return nil, nil, third or ("workflow header is missing closing ]" .. eq .. "]")
	end
	local close_end = third
	local raw_json = text:sub(json_start, json_end)
	local meta, decode_err = mare.json.decode_unique(raw_json)
	if meta == nil then
		return nil, nil, "invalid workflow header JSON: " .. tostring(decode_err or "parse error")
	end
	local ok_meta, meta_err = schema.validate_meta(meta)
	if not ok_meta then
		return nil, nil, tostring(meta_err)
	end
	return meta, close_end
end

--- Remove a complete leading workflow header comment (and one trailing newline, if any).
function M.strip_header(text)
	if type(text) ~= "string" then
		return ""
	end
	local json_start, _, close_end = find_header_bounds(text)
	if not json_start then
		return text
	end
	local after = close_end + 1
	if text:sub(after, after + 1) == "\r\n" then
		after = after + 2
	elseif text:sub(after, after) == "\n" then
		after = after + 1
	end
	return text:sub(after)
end

--- Choose the lowest long-bracket level whose closing delimiter does not appear in `json_str`.
function M.pick_bracket_eq(json_str)
	local eq = ""
	while json_str:find("]" .. eq .. "]", 1, true) do
		eq = eq .. "="
	end
	return eq
end

--- Format a workflow metadata header at the lowest safe long-bracket level.
function M.format_header(meta)
	local ok_meta, meta_err = schema.validate_meta(meta)
	if not ok_meta then
		return nil, tostring(meta_err)
	end
	local ok_enc, encoded = pcall(mare.json.encode_strict, meta)
	if not ok_enc or type(encoded) ~= "string" then
		return nil, "failed to encode workflow header JSON: " .. tostring(encoded)
	end
	local eq = M.pick_bracket_eq(encoded)
	return "--[" .. eq .. "[workflow\n" .. encoded .. "\n]" .. eq .. "]\n"
end

--- Parse a saved workflow reference: optional `user:`, `project:`, or `package:` qualifier.
function M.parse_ref(raw)
	if type(raw) ~= "string" or not raw:find("%S") or raw:find("%s") then
		return nil,
			nil,
			"workflow name must be a non-empty identifier (optionally user:, project:, or package: qualified)"
	end
	local scope, name = raw:match("^([^:]+):(.*)$")
	if scope ~= nil then
		if not SCOPE_RANK[scope] then
			return nil, nil, ("unknown workflow scope %q (expected user, project, or package)"):format(scope)
		end
	else
		name = raw
	end
	if not is_valid_name(name) then
		return nil, nil, "workflow name must be a short kebab-case identifier (^[a-z][a-z0-9-]*$)"
	end
	return scope, name
end

local function read_header_from_file(path, stem)
	local st, st_err, st_kind = mare.fs.stat(path, { strict = true })
	if not st then
		return nil, st_err or st_kind or "cannot stat file"
	end
	if st.kind ~= "file" then
		return nil, "not a regular file"
	end
	if st.size > MAX_FILE_BYTES then
		return nil, ("file exceeds %d bytes"):format(MAX_FILE_BYTES)
	end
	local collected = {}
	local collected_bytes = 0
	local offset = 1
	local eq = nil
	local close = nil
	while true do
		local win, read_err = mare.fs.read_window(path, {
			offset = offset,
			limit = WINDOW_LINES,
			max_bytes = MAX_FILE_BYTES,
			max_output_bytes = MAX_HEADER_BYTES,
			max_line_bytes = MAX_HEADER_BYTES,
		})
		if not win then
			return nil, tostring(read_err or "cannot read workflow header")
		end
		if #win.lines == 0 then
			return nil,
				eq and ("workflow header is missing closing " .. close)
					or "missing workflow header (--[=[workflow {...} ]=])"
		end
		for i = 1, #win.lines do
			local line = win.lines[i]
			collected[#collected + 1] = line
			collected_bytes = collected_bytes + #line + 1
		end
		local joined = table.concat(collected, "\n")
		if eq == nil then
			local _, open_end, matched_eq = joined:find("^%-%-%[(=*)%[workflow[%s]")
			if not open_end then
				if #win.lines >= 2 or offset + #win.lines > win.total then
					return nil, "missing workflow header (--[=[workflow {...} ]=])"
				end
			else
				eq = matched_eq
				close = "]" .. eq .. "]"
			end
		end
		if eq ~= nil and close ~= nil then
			local _, open_end = joined:find("^%-%-%[(=*)%[workflow[%s]")
			if open_end and joined:find(close, open_end + 1, true) then
				local meta, _, parse_err = M.parse_header(joined)
				if not meta then
					return nil, parse_err
				end
				if meta.name ~= stem then
					return nil, ("meta.name %q does not match file name %q"):format(meta.name, stem)
				end
				return meta
			end
		end
		if
			win.truncated
			or (win.truncated_lines and #win.truncated_lines > 0)
			or collected_bytes >= MAX_HEADER_BYTES
		then
			return nil, ("workflow header exceeds %d bytes"):format(MAX_HEADER_BYTES)
		end
		offset = offset + #win.lines
		if offset > win.total then
			return nil,
				eq and ("workflow header is missing closing " .. close)
					or "missing workflow header (--[=[workflow {...} ]=])"
		end
	end
end

local function normalize_meta_for_save(name, meta)
	local out = {
		name = name,
		description = meta.description,
	}
	if meta.when_to_use ~= nil then
		out.when_to_use = meta.when_to_use
	end
	if meta.phases ~= nil then
		out.phases = policy.copy_value(meta.phases)
	end
	return out
end

--- Create a saved-workflow library instance with mtime/size header caching.
function M.new()
	local L = {}
	local cache = {} -- path -> { mtime, size, name, scope, path, meta?, problem? }
	local cached_entries = {}
	local last_stamp = nil

	local function project_root_for_read()
		if type(mare.project) == "table" and type(mare.project.root) == "string" and mare.project.root ~= "" then
			return mare.project.root
		end
		if type(mare.cwd) == "string" and mare.cwd ~= "" then
			return mare.cwd
		end
		return nil
	end

	local function source_dirs()
		local dirs = {}
		if type(mare.paths) == "table" and type(mare.paths.config) == "string" and mare.paths.config ~= "" then
			dirs[#dirs + 1] = { scope = "user", dir = mare.paths.config .. "/workflows" }
		end
		if mare.trusted == true then
			local root = project_root_for_read()
			if root then
				dirs[#dirs + 1] = { scope = "project", dir = root .. "/.mare/workflows" }
			end
		end
		if not mare.no_user_plugins and type(mare.plugins) == "table" and type(mare.plugins.dirs) == "function" then
			local ok, pkg_dirs = pcall(mare.plugins.dirs)
			if ok and type(pkg_dirs) == "table" then
				for _, pkg in ipairs(pkg_dirs) do
					if type(pkg) == "table" and type(pkg.dir) == "string" and pkg.dir ~= "" then
						dirs[#dirs + 1] = { scope = "package", dir = pkg.dir .. "/workflows" }
					end
				end
			end
		end
		return dirs
	end

	local function scan(force)
		local dirs = source_dirs()
		local stamp_parts = { mare.trusted == true and "T" or "U" }
		local files = {}
		local present = {}
		for _, src in ipairs(dirs) do
			stamp_parts[#stamp_parts + 1] = src.scope .. ":" .. src.dir
			local entries = mare.fs.list(src.dir)
			if type(entries) == "table" then
				for _, entry in ipairs(entries) do
					if entry.kind == "file" then
						local stem = entry.name:match("^(.+)%.lua$")
						if stem then
							local path = src.dir .. "/" .. entry.name
							local st = mare.fs.stat(path)
							if st and st.kind == "file" then
								present[path] = true
								files[#files + 1] = {
									scope = src.scope,
									name = stem,
									path = path,
									mtime = st.mtime,
									size = st.size,
								}
								stamp_parts[#stamp_parts + 1] = ("%s=%s:%s"):format(
									entry.name,
									tostring(st.mtime),
									tostring(st.size)
								)
							end
						end
					end
				end
			end
		end
		local stamp = table.concat(stamp_parts, "\0")
		if not force and stamp == last_stamp then
			return cached_entries
		end
		for path in pairs(cache) do
			if not present[path] then
				cache[path] = nil
			end
		end

		local seen = {}
		local entries = {}
		for _, f in ipairs(files) do
			local rec = cache[f.path]
			if not rec or rec.mtime ~= f.mtime or rec.size ~= f.size or rec.scope ~= f.scope or rec.name ~= f.name then
				local meta, problem
				if not is_valid_name(f.name) then
					problem = "file name must be a short kebab-case identifier (^[a-z][a-z0-9-]*$)"
				else
					meta, problem = read_header_from_file(f.path, f.name)
				end
				rec = {
					mtime = f.mtime,
					size = f.size,
					name = f.name,
					scope = f.scope,
					path = f.path,
					meta = meta,
					problem = problem,
				}
				cache[f.path] = rec
			end
			local shadowed = seen[rec.name] == true
			if not shadowed then
				seen[rec.name] = true
			end
			entries[#entries + 1] = {
				name = rec.name,
				scope = rec.scope,
				path = rec.path,
				description = rec.meta and rec.meta.description or "",
				when_to_use = rec.meta and rec.meta.when_to_use or nil,
				meta = rec.meta,
				problem = rec.problem,
				shadowed = shadowed or nil,
			}
		end
		table.sort(entries, function(a, b)
			if a.name ~= b.name then
				return a.name < b.name
			end
			local ra = SCOPE_RANK[a.scope] or 9
			local rb = SCOPE_RANK[b.scope] or 9
			if ra ~= rb then
				return ra < rb
			end
			return a.path < b.path
		end)
		last_stamp = stamp
		cached_entries = entries
		return entries
	end

	--- Force the next query to re-read directory contents and file headers.
	function L.invalidate()
		last_stamp = nil
	end

	--- Return discovered saved workflow entries (including shadowed and invalid ones).
	function L.list()
		return scan(false)
	end

	--- Return detached service DTOs matching the `workflows.list_saved` contract.
	function L.list_saved()
		local out = mare.json.array({})
		for _, e in ipairs(scan(false)) do
			local item = {
				name = e.name,
				scope = e.scope,
				description = e.description,
			}
			if e.when_to_use ~= nil then
				item.when_to_use = e.when_to_use
			end
			if e.problem ~= nil then
				item.problem = e.problem
			end
			if e.shadowed == true then
				item.shadowed = true
			end
			out[#out + 1] = item
		end
		return out
	end

	--- Format the `Saved workflows` prompt guidance block, or nil when none are runnable.
	function L.guidance_text()
		local valid = {}
		for _, e in ipairs(scan(false)) do
			if not e.shadowed and not e.problem then
				valid[#valid + 1] = e
			end
		end
		if #valid == 0 then
			return nil
		end
		local lines = { "Saved workflows (run with name = <name>):" }
		local shown = math.min(#valid, MAX_GUIDANCE_ENTRIES)
		for i = 1, shown do
			local e = valid[i]
			local desc = sanitize_line(e.description)
			local suffix = ""
			if type(e.when_to_use) == "string" and e.when_to_use:find("%S") then
				suffix = " [" .. sanitize_line(e.when_to_use) .. "]"
			end
			lines[#lines + 1] = ("- %s: %s%s"):format(e.name, desc, suffix)
		end
		if #valid > shown then
			lines[#lines + 1] = ("… and %d more (/workflow list)"):format(#valid - shown)
		end
		return table.concat(lines, "\n")
	end

	--- Resolve a saved workflow by name (optionally `user:`, `project:`, or `package:` qualified).
	function L.resolve(raw_ref)
		local scope, name, ref_err = M.parse_ref(raw_ref)
		if not name then
			return nil, ref_err
		end
		if scope == "project" and mare.trusted ~= true then
			return nil, "project workflows are unavailable in an untrusted workspace"
		end
		local entries = scan(false)
		local match = nil
		for _, e in ipairs(entries) do
			if e.name == name then
				if scope == nil then
					if not e.shadowed then
						match = e
						break
					end
				elseif e.scope == scope then
					match = e
					break
				end
			end
		end
		if not match then
			return nil, ("saved workflow %q not found"):format(raw_ref)
		end
		if match.problem then
			return nil, ("saved workflow %q is invalid: %s"):format(raw_ref, match.problem)
		end
		local text, read_err = mare.fs.read(match.path, { max_bytes = MAX_FILE_BYTES })
		if not text then
			return nil, ("cannot read saved workflow %q: %s"):format(raw_ref, tostring(read_err or "read failed"))
		end
		local meta, _, parse_err = M.parse_header(text)
		if not meta then
			return nil, ("saved workflow %q is invalid: %s"):format(raw_ref, tostring(parse_err))
		end
		if meta.name ~= match.name then
			return nil,
				("saved workflow %q is invalid: meta.name %q does not match file name %q"):format(
					raw_ref,
					meta.name,
					match.name
				)
		end
		local body = M.strip_header(text)
		if #body > MAX_SCRIPT_BYTES then
			return nil, ("saved workflow %q exceeds %d bytes (excluding header)"):format(raw_ref, MAX_SCRIPT_BYTES)
		end
		return {
			name = match.name,
			scope = match.scope,
			path = match.path,
			meta = meta,
			script = text,
			source = { kind = "saved", name = match.name, scope = match.scope },
		}
	end

	--- Save a workflow script to the user or trusted project workflow directory.
	--- Strips any existing workflow header and writes a generated one at the lowest safe bracket
	--- level using an atomic, anchored write (`create_new = not force`) that never follows symlinks.
	function L.save(opts)
		local name = opts and opts.name
		if not is_valid_name(name) then
			return nil, "workflow name must be a short kebab-case identifier (^[a-z][a-z0-9-]*$)"
		end
		local meta = opts and opts.meta
		if type(meta) ~= "table" then
			return nil, "workflow metadata is missing"
		end
		local script = opts and opts.script
		if type(script) ~= "string" or not script:find("%S") then
			return nil, "workflow script is missing"
		end
		local body = M.strip_header(script)
		if #body > MAX_SCRIPT_BYTES then
			return nil, ("workflow script exceeds %d bytes (excluding header)"):format(MAX_SCRIPT_BYTES)
		end
		local save_meta = normalize_meta_for_save(name, meta)
		local header, hdr_err = M.format_header(save_meta)
		if not header then
			return nil, hdr_err
		end
		local content = header .. body

		local project = opts.project == true
		local force = opts.force == true
		local raw_root ---@type string
		local rel_path, scope
		if project then
			if mare.trusted ~= true then
				return nil, "saving a project workflow requires a trusted workspace"
			end
			local proj_root = type(mare.project) == "table" and mare.project.root or nil
			if type(proj_root) ~= "string" or proj_root == "" then
				return nil, "saving a project workflow requires a project root"
			end
			raw_root = proj_root
			rel_path = ".mare/workflows/" .. name .. ".lua"
			scope = "project"
		else
			local cfg_root = type(mare.paths) == "table" and mare.paths.config or nil
			if type(cfg_root) ~= "string" or cfg_root == "" then
				return nil, "config directory is unavailable"
			end
			raw_root = cfg_root
			rel_path = "workflows/" .. name .. ".lua"
			scope = "user"
		end
		local base_root = mare.fs.realpath(raw_root)
		local target_path = base_root:gsub("/+$", "") .. "/" .. rel_path
		local ok, write_err, kind = mare.fs.write(target_path, content, {
			atomic = true,
			create_new = not force,
			root = base_root,
		})
		if not ok then
			if kind == "already_exists" then
				return nil, ("%s:%s is already saved; use --force to replace"):format(scope, name)
			end
			return nil,
				("failed to save workflow %s:%s: %s"):format(scope, name, tostring(write_err or kind or "write failed"))
		end
		L.invalidate()
		return {
			name = name,
			scope = scope,
			path = target_path,
		}
	end

	return L
end

M.MAX_SCRIPT_BYTES = MAX_SCRIPT_BYTES
M.MAX_HEADER_BYTES = MAX_HEADER_BYTES
M.MAX_FILE_BYTES = MAX_FILE_BYTES
M.MAX_GUIDANCE_ENTRIES = MAX_GUIDANCE_ENTRIES
M.is_valid_name = is_valid_name
M.normalize_meta_for_save = normalize_meta_for_save

return M
