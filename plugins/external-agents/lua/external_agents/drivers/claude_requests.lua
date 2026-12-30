-- Validates and maps Claude Code `can_use_tool` control requests, enforces workspace write
-- auto-allow boundaries, sanitizes approved inputs, and extracts usage totals.
local SUMMARY_CELLS = 80
local PROTECTED_SEGMENTS = { [".git"] = true, [".mare"] = true, [".agents"] = true, [".claude"] = true }
local FILE_WRITE_TOOLS = { write = true, edit = true, multiedit = true, notebookedit = true }
local FILE_READ_TOOLS = { read = true, grep = true, glob = true }

local M = {}

local function is_object(value)
	return type(value) == "table" and not mare.json.is_array(value)
end

local function trimmed(value)
	if type(value) ~= "string" then
		return nil
	end
	local s = value:match("^%s*(.-)%s*$")
	return s ~= "" and s or nil
end

local function append_detail(base, detail)
	return base and ("%s (%s)"):format(base, detail) or detail
end

local function is_absolute(path)
	return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil or path:sub(1, 2) == "\\\\"
end

local function rel_below(root, target)
	local r = root:gsub("[/\\]+$", "")
	if r == "" then
		r = "/"
	end
	if r == "/" then
		return target:sub(1, 1) == "/" and target ~= "/" and target:sub(2) or nil
	end
	if target:sub(1, #r) ~= r then
		return nil
	end
	local sep = target:sub(#r + 1, #r + 1)
	if sep ~= "/" and sep ~= "\\" then
		return nil
	end
	local rel = target:sub(#r + 2)
	return rel ~= "" and rel or nil
end

---@param tool_name string
---@return boolean
function M.is_file_write_tool(tool_name)
	return FILE_WRITE_TOOLS[tool_name:lower()] == true
end

---@param tool_name string
---@param raw_input table
---@return string?
function M.write_target_path(tool_name, raw_input)
	local lower = tool_name:lower()
	if lower == "notebookedit" then
		return trimmed(raw_input.notebook_path) or trimmed(raw_input.file_path)
	elseif FILE_WRITE_TOOLS[lower] then
		return trimmed(raw_input.file_path) or trimmed(raw_input.path)
	end
	return nil
end

local function canonical_target(cwd, raw_target)
	if type(raw_target) ~= "string" or raw_target == "" or raw_target:find("\0", 1, true) then
		return nil
	end
	local full = is_absolute(raw_target) and raw_target or (cwd .. "/" .. raw_target)
	local ok, real = pcall(mare.fs.realpath, full)
	if not ok or type(real) ~= "string" or real == "" then
		return nil
	end
	return real
end

local function is_within_writable_roots(run, canonical)
	local roots = run.roots or {}
	if #roots == 0 or not mare.proc.sandbox.within(canonical, roots) then
		return false
	end
	local inside_any = false
	for _, root in ipairs(roots) do
		local ok, real_root = pcall(mare.fs.realpath, root)
		if ok and type(real_root) == "string" then
			local rel = rel_below(real_root, canonical)
			if rel then
				inside_any = true
				local first = rel:match("^([^/\\]+)")
				if not first or PROTECTED_SEGMENTS[first:lower()] then
					return false
				end
			end
		end
	end
	if not inside_any then
		return false
	end
	for _, dir in ipairs(run.workspace_dirs or {}) do
		local ok, real_dir = pcall(mare.fs.realpath, dir)
		if ok and type(real_dir) == "string" then
			local rel = rel_below(real_dir, canonical)
			if rel then
				local first = rel:match("^([^/\\]+)")
				if not first or PROTECTED_SEGMENTS[first:lower()] then
					return false
				end
			end
		end
	end
	return true
end

local function normalize_posix(path)
	local parts = {}
	for seg in path:gmatch("[^/]+") do
		if seg == ".." then
			if #parts > 0 then
				parts[#parts] = nil
			end
		elseif seg ~= "." then
			parts[#parts + 1] = seg
		end
	end
	return "/" .. table.concat(parts, "/")
end

local function path_matches_root(root, target)
	local r = root:gsub("[/\\]+$", "")
	if r == "" then
		r = "/"
	end
	local t = target:gsub("[/\\]+$", "")
	if t == "" then
		t = "/"
	end
	if r == t then
		return true
	end
	return rel_below(r, t) ~= nil
end

--- Whether a Read, Grep or Glob permission request targets a path inside `run.deny_read`.
---@param run external_agents.Run
---@param tool_name string
---@param raw_input table
---@param blocked_path? string
---@return boolean
function M.is_denied_read(run, tool_name, raw_input, blocked_path)
	local deny_read = run.deny_read or {}
	if #deny_read == 0 or not FILE_READ_TOOLS[tool_name:lower()] then
		return false
	end
	local candidates = {}
	local target = trimmed(raw_input.file_path) or trimmed(raw_input.path)
	if target then
		candidates[#candidates + 1] = target
	end
	if blocked_path then
		candidates[#candidates + 1] = blocked_path
	end
	if #candidates == 0 then
		return false
	end
	local roots = {}
	for _, entry in ipairs(deny_read) do
		if type(entry) == "string" and entry ~= "" then
			roots[#roots + 1] = normalize_posix(entry)
			local ok, real = pcall(mare.fs.realpath, entry)
			if ok and type(real) == "string" and real ~= "" then
				roots[#roots + 1] = normalize_posix(real)
			end
		end
	end
	for _, raw in ipairs(candidates) do
		local full = is_absolute(raw) and raw or (run.cwd .. "/" .. raw)
		local lexical = normalize_posix(full)
		for _, root in ipairs(roots) do
			if path_matches_root(root, lexical) then
				return true
			end
		end
		local ok, real = pcall(mare.fs.realpath, full)
		if ok and type(real) == "string" and real ~= "" then
			local norm = normalize_posix(real)
			for _, root in ipairs(roots) do
				if path_matches_root(root, norm) then
					return true
				end
			end
		elseif not ok and tostring(real):find("path metadata is denied", 1, true) then
			return true
		end
	end
	return false
end

--- Whether a file-write tool call stays strictly inside `run.roots` and outside protected segments.
---@param run external_agents.Run
---@param tool_name string
---@param raw_input table
---@param blocked_path? string
---@return boolean
function M.can_auto_allow(run, tool_name, raw_input, blocked_path)
	if not M.is_file_write_tool(tool_name) then
		return false
	end
	local target = M.write_target_path(tool_name, raw_input)
	if not target then
		return false
	end
	local real_target = canonical_target(run.cwd, target)
	if not real_target or not is_within_writable_roots(run, real_target) then
		return false
	end
	if blocked_path then
		local real_blocked = canonical_target(run.cwd, blocked_path)
		if not real_blocked or not is_within_writable_roots(run, real_blocked) then
			return false
		end
	end
	return true
end

--- Shallow copy of approved input, stripping `dangerouslyDisableSandbox` outside `full-access`.
---@param run external_agents.Run
---@param raw_input table
---@return table
function M.sanitize_input(run, raw_input)
	local out = {}
	for k, v in pairs(raw_input) do
		if run.level == "full-access" or k ~= "dangerouslyDisableSandbox" then
			out[k] = v
		end
	end
	return out
end

local function clone_object(raw)
	local out = {}
	for k, v in pairs(raw) do
		out[k] = v
	end
	return out
end

---@param request table
---@return {kind: "question"|"prompt"|"decline", tool_name?: string, tool_use_id?: string, blocked_path?: string, raw_input?: table, raw_questions?: table, ask?: external_agents.Ask, reason?: string}
function M.map_permission(request)
	local tool_use_id = trimmed(request.tool_use_id)
	local tool_name = trimmed(request.tool_name)
	if not tool_name then
		return { kind = "decline", tool_use_id = tool_use_id, reason = "Permission request is missing tool_name." }
	end
	if not is_object(request.input) then
		return {
			kind = "decline",
			tool_use_id = tool_use_id,
			reason = ("Permission request for `%s` is missing structured input."):format(tool_name),
		}
	end
	local raw_input = request.input
	if tool_name == "AskUserQuestion" then
		if
			type(raw_input.questions) ~= "table"
			or not mare.json.is_array(raw_input.questions)
			or #raw_input.questions == 0
		then
			return {
				kind = "decline",
				tool_use_id = tool_use_id,
				reason = "AskUserQuestion request is missing questions.",
			}
		end
		return {
			kind = "question",
			tool_use_id = tool_use_id,
			raw_input = raw_input,
			raw_questions = raw_input.questions,
		}
	end

	local blocked_path = trimmed(request.blocked_path)
	local decision_reason = trimmed(request.decision_reason)
	local description = trimmed(request.description)
	local args = clone_object(raw_input)
	if blocked_path and args.blockedPath == nil then
		args.blockedPath = blocked_path
	end
	local lower = tool_name:lower()

	if lower == "bash" or lower == "powershell" then
		local command = trimmed(raw_input.command)
		if not command then
			return {
				kind = "decline",
				tool_use_id = tool_use_id,
				reason = ("Permission request for `%s` is missing command."):format(tool_name),
			}
		end
		local reason = decision_reason or ("Approve %s command: %s"):format(tool_name, command)
		if blocked_path and not reason:find(blocked_path, 1, true) then
			reason = append_detail(reason, "path: " .. blocked_path)
		end
		return {
			kind = "prompt",
			tool_name = tool_name,
			tool_use_id = tool_use_id,
			blocked_path = blocked_path,
			raw_input = raw_input,
			ask = {
				kind = "command",
				summary = "$ " .. mare.text.trunc_width(command:gsub("%s+", " "), SUMMARY_CELLS),
				arguments = args,
				command = command,
				reason = reason,
			},
		}
	elseif FILE_WRITE_TOOLS[lower] then
		local target = M.write_target_path(tool_name, raw_input)
		if not target then
			return {
				kind = "decline",
				tool_use_id = tool_use_id,
				reason = ("Permission request for `%s` is missing target file path."):format(tool_name),
			}
		end
		local reason = decision_reason or ("Approve %s on %s"):format(tool_name, target)
		if blocked_path and blocked_path ~= target and not reason:find(blocked_path, 1, true) then
			reason = append_detail(reason, "blocked path: " .. blocked_path)
		end
		return {
			kind = "prompt",
			tool_name = tool_name,
			tool_use_id = tool_use_id,
			blocked_path = blocked_path,
			raw_input = raw_input,
			ask = {
				kind = "file_change",
				summary = mare.text.trunc_width(("%s %s"):format(tool_name, target), SUMMARY_CELLS),
				arguments = args,
				reason = reason,
			},
		}
	elseif lower == "webfetch" then
		local url = trimmed(raw_input.url)
		if not url then
			return {
				kind = "decline",
				tool_use_id = tool_use_id,
				reason = "Permission request for `WebFetch` is missing url.",
			}
		end
		return {
			kind = "prompt",
			tool_name = tool_name,
			tool_use_id = tool_use_id,
			blocked_path = blocked_path,
			raw_input = raw_input,
			ask = {
				kind = "tool",
				summary = mare.text.trunc_width("WebFetch " .. url, SUMMARY_CELLS),
				arguments = args,
				reason = decision_reason or ("Approve WebFetch for " .. url),
			},
		}
	elseif lower == "websearch" then
		local query = trimmed(raw_input.query)
		if not query then
			return {
				kind = "decline",
				tool_use_id = tool_use_id,
				reason = "Permission request for `WebSearch` is missing query.",
			}
		end
		return {
			kind = "prompt",
			tool_name = tool_name,
			tool_use_id = tool_use_id,
			blocked_path = blocked_path,
			raw_input = raw_input,
			ask = {
				kind = "tool",
				summary = mare.text.trunc_width("WebSearch " .. query, SUMMARY_CELLS),
				arguments = args,
				reason = decision_reason or ("Approve WebSearch for " .. query),
			},
		}
	end

	if next(raw_input) == nil and not description and not decision_reason and not blocked_path then
		return {
			kind = "decline",
			tool_use_id = tool_use_id,
			reason = ("Opaque permission request for `%s` without input or scope details."):format(tool_name),
		}
	end
	local reason = decision_reason
		or (description and ("Approve %s: %s"):format(tool_name, description) or ("Approve tool " .. tool_name))
	if blocked_path and not reason:find(blocked_path, 1, true) then
		reason = append_detail(reason, "path: " .. blocked_path)
	end
	return {
		kind = "prompt",
		tool_name = tool_name,
		tool_use_id = tool_use_id,
		blocked_path = blocked_path,
		raw_input = raw_input,
		ask = {
			kind = "tool",
			summary = mare.text.trunc_width(tool_name, SUMMARY_CELLS),
			arguments = args,
			reason = reason,
		},
	}
end

---@param tool_name string
---@param reason? string
---@return string
function M.format_denial(tool_name, reason)
	local text = trimmed(reason)
	if text then
		return ("User denied tool %s: %s"):format(tool_name, text)
	end
	return ("User denied tool %s."):format(tool_name)
end

---@param raw_questions table
---@return boolean
function M.has_secret_question(raw_questions)
	for _, raw in ipairs(raw_questions) do
		if is_object(raw) then
			if
				raw.isSecret == true
				or raw.secret == true
				or raw.sensitive == true
				or raw.mask == true
				or raw.isPassword == true
				or raw.type == "password"
				or raw.inputType == "password"
			then
				return true
			end
		end
	end
	return false
end

---@param raw_questions table
---@return mare.UiQuestionItem[], table<string, string>
function M.map_questions(raw_questions)
	local mapped, text_by_id, seen_ids = {}, {}, {}
	for _, raw in ipairs(raw_questions) do
		local text = is_object(raw) and trimmed(raw.question)
		if text then
			local id = trimmed(raw.id) or tostring(#mapped + 1)
			if seen_ids[id] then
				id = ("%s-%d"):format(id, #mapped + 1)
			end
			seen_ids[id] = true
			text_by_id[id] = text
			local options, seen_labels = {}, {}
			if type(raw.options) == "table" and mare.json.is_array(raw.options) then
				for _, opt in ipairs(raw.options) do
					local label = is_object(opt) and trimmed(opt.label)
					local folded = label and label:lower()
					if label and folded and not seen_labels[folded] then
						seen_labels[folded] = true
						options[#options + 1] = { label = label, description = trimmed(opt.description) }
					end
				end
			end
			mapped[#mapped + 1] = {
				question_id = id,
				header = trimmed(raw.header),
				question = text,
				options = options,
				multi_select = raw.multiSelect == true,
				allow_custom = raw.allowCustom ~= false and raw.isOther ~= false,
				allow_skip = true,
			}
		end
	end
	return mapped, text_by_id
end

---@param answers table<string, mare.UiQuestionAnswer>
---@param text_by_id table<string, string>
---@return table<string, string>
function M.map_answers(answers, text_by_id)
	local out = {}
	for id, ans in pairs(answers) do
		local values = {}
		if type(ans.selected) == "table" then
			for _, item in ipairs(ans.selected) do
				local text = trimmed(item)
				if text then
					values[#values + 1] = text
				end
			end
		end
		local custom = trimmed(ans.custom)
		if custom then
			values[#values + 1] = custom
		end
		if #values > 0 then
			out[text_by_id[id] or id] = table.concat(values, ", ")
		end
	end
	return out
end

local function non_negative_int(value)
	if type(value) == "number" and value == value and value >= 0 and value < math.huge then
		return math.floor(value)
	end
	return 0
end

local function usage_from_model_map(raw_map)
	if not is_object(raw_map) then
		return nil
	end
	local input, output, cached, found = 0, 0, 0, false
	for _, entry in pairs(raw_map) do
		if is_object(entry) then
			found = true
			input = input + non_negative_int(entry.inputTokens or entry.input_tokens)
			output = output + non_negative_int(entry.outputTokens or entry.output_tokens)
			cached = cached + non_negative_int(entry.cacheReadInputTokens or entry.cache_read_input_tokens)
		end
	end
	if not found or (input == 0 and output == 0 and cached == 0) then
		return nil
	end
	return { input = input, output = output, cached = cached }
end

---@param msg table
---@return {input: integer, output: integer, cached: integer}?
function M.extract_usage(msg)
	local since = usage_from_model_map(msg.model_usage_since_last_result)
	if since then
		return since
	end
	if is_object(msg.usage) then
		local u = msg.usage
		local input = non_negative_int(u.input_tokens or u.inputTokens)
		local output = non_negative_int(u.output_tokens or u.outputTokens)
		local cached = non_negative_int(u.cache_read_input_tokens or u.cacheReadInputTokens)
		if input > 0 or output > 0 or cached > 0 then
			return { input = input, output = output, cached = cached }
		end
	end
	return usage_from_model_map(msg.modelUsage)
end

M.clone_object = clone_object
M.is_object = is_object
M.trimmed = trimmed

return M
