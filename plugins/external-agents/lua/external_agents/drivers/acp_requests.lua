-- Validates and maps ACP `session/request_permission` requests, `session/update` tool payloads,
-- usage totals, error classifications, and the Gemini CLI read-only TOML policy.
local SUMMARY_CELLS = 80

local TOOL_KINDS = {
	read = true,
	edit = true,
	delete = true,
	move = true,
	search = true,
	execute = true,
	think = true,
	fetch = true,
	switch_mode = true,
	other = true,
}

local READ_ONLY_DENIED_KINDS = {
	edit = true,
	delete = true,
	move = true,
	switch_mode = true,
}

local WRITE_TOOL_NAMES = {
	write_file = true,
	replace = true,
	edit = true,
	write = true,
	delete = true,
	delete_file = true,
	move = true,
	move_file = true,
}

-- Gemini CLI built-in tool names (from dim runtime/plugins/gemini-cli/protocol.mts:28-78).
local KNOWN_TOOL_PREFIXES = {
	"run_shell_command",
	"write_file",
	"replace",
	"read_file",
	"read_many_files",
	"list_directory",
	"glob",
	"grep_search",
	"web_fetch",
	"google_web_search",
	"get_internal_docs",
	"write_todos",
	"tracker_create_task",
	"tracker_update_task",
	"tracker_get_task",
	"tracker_list_tasks",
	"tracker_add_dependency",
	"tracker_visualize",
	"update_topic",
	"complete_task",
	"take_snapshot",
}

-- Policy TOML format: google-gemini/gemini-cli Policy Engine (`[[rule]]`, `decision = "allow" |
-- "deny" | "ask_user"`, `priority`, `denyMessage`), rules ported from dim gemini-cli/protocol.mts:290-333.
local GEMINI_READ_ONLY_POLICY = table.concat({
	"[[rule]]",
	'toolName = "*"',
	'decision = "ask_user"',
	"priority = 800",
	"",
	"[[rule]]",
	'toolName = ["read_file", "read_many_files", "list_directory", "glob", "grep_search", '
		.. '"google_web_search", "get_internal_docs", "write_todos", "tracker_create_task", '
		.. '"tracker_update_task", "tracker_get_task", "tracker_list_tasks", "tracker_add_dependency", '
		.. '"tracker_visualize", "update_topic", "complete_task"]',
	'decision = "allow"',
	"priority = 850",
	"",
	"[[rule]]",
	'toolName = "run_shell_command"',
	'argsPattern = ".*"',
	'decision = "ask_user"',
	"priority = 950",
	"",
	"[[rule]]",
	'toolName = "web_fetch"',
	'decision = "ask_user"',
	"priority = 950",
	"",
	"[[rule]]",
	'toolName = ["write_file", "replace"]',
	'decision = "deny"',
	"priority = 950",
	'denyMessage = "File writes are not allowed in read-only mode."',
	"",
	"[[rule]]",
	'toolName = ["enter_plan_mode", "exit_plan_mode", "invoke_agent", "activate_skill", "ask_user"]',
	'decision = "deny"',
	"priority = 950",
	"",
	"[[rule]]",
	'toolName = "*"',
	'mcpName = "*"',
	'decision = "deny"',
	"priority = 950",
	"",
}, "\n")

local AUTH_PATTERNS = {
	"401",
	"unauthorized",
	"unauthenticated",
	"auth required",
	"authentication required",
	"authentication failed",
	"auth failed",
	"not logged in",
	"sign in",
	"missing api key",
	"missing gemini api key",
	"api key is missing",
	"invalid api key",
	"token expired",
	"please set an auth method",
}

local M = {}

M.GEMINI_READ_ONLY_POLICY = GEMINI_READ_ONLY_POLICY

local function is_object(value)
	return type(value) == "table" and not mare.json.is_array(value)
end

local function is_array(value)
	return type(value) == "table" and mare.json.is_array(value)
end

local function trimmed(value)
	if type(value) ~= "string" then
		return nil
	end
	local s = value:match("^%s*(.-)%s*$")
	return s ~= "" and s or nil
end

local function add_unique(list, seen, value)
	local s = trimmed(value)
	if s and not seen[s] then
		seen[s] = true
		list[#list + 1] = s
	end
end

local function is_auth_text(text)
	if type(text) ~= "string" then
		return false
	end
	local lower = text:lower()
	for _, pat in ipairs(AUTH_PATTERNS) do
		if lower:find(pat, 1, true) then
			return true
		end
	end
	return false
end

---@param err? table JSON-RPC error object
---@return boolean
function M.is_auth_error(err)
	if not is_object(err) then
		return false
	end
	---@cast err -?
	return is_auth_text(err.message)
end

---@param tool_call table
---@return string
function M.extract_tool_name(tool_call)
	local meta = is_object(tool_call._meta) and tool_call._meta or nil
	local gemini = meta and is_object(meta["gemini-cli"]) and meta["gemini-cli"] or nil
	local mcp = gemini and is_object(gemini.mcp) and gemini.mcp or nil
	local mcp_tool = mcp and trimmed(mcp.tool_name)
	if mcp_tool then
		local server = mcp and trimmed(mcp.server_name)
		return server and ("mcp:%s:%s"):format(server, mcp_tool) or ("mcp:" .. mcp_tool)
	end
	local call_id = trimmed(tool_call.toolCallId)
	if call_id then
		local prefix = call_id:match("^(.-)__")
		prefix = prefix and trimmed(prefix)
		if prefix then
			return prefix
		end
		for _, known in ipairs(KNOWN_TOOL_PREFIXES) do
			if call_id == known or call_id:sub(1, #known + 1) == known .. "_" then
				return known
			end
		end
	end
	local kind = trimmed(tool_call.kind)
	local lower = kind and kind:lower()
	if lower == "execute" then
		return "run_shell_command"
	elseif lower == "edit" then
		return "write_file"
	elseif lower == "read" then
		return "read_file"
	elseif lower == "search" then
		return "grep_search"
	elseif lower == "fetch" then
		return "web_fetch"
	elseif lower == "delete" then
		return "delete_file"
	elseif lower == "move" then
		return "move_file"
	end
	return trimmed(tool_call.title) or "tool"
end

---@param tool_name? string
---@param tool_kind? string
---@return boolean
function M.is_read_only_denied(tool_name, tool_kind)
	if tool_kind and READ_ONLY_DENIED_KINDS[tool_kind:lower()] then
		return true
	end
	return tool_name ~= nil and WRITE_TOOL_NAMES[tool_name:lower()] == true
end

---@param tool_call table
---@return string[]
function M.extract_paths(tool_call)
	local paths, seen = {}, {}
	if is_array(tool_call.locations) then
		for _, loc in ipairs(tool_call.locations) do
			if is_object(loc) then
				add_unique(paths, seen, loc.path)
			end
		end
	end
	if is_array(tool_call.content) then
		for _, block in ipairs(tool_call.content) do
			if is_object(block) and block.type == "diff" then
				add_unique(paths, seen, block.path)
			end
		end
	end
	if is_object(tool_call.rawInput) then
		local raw = tool_call.rawInput
		for _, key in ipairs({ "file_path", "path", "target", "source", "destination", "cwd" }) do
			add_unique(paths, seen, raw[key])
		end
		if is_array(raw.paths) then
			for _, item in ipairs(raw.paths) do
				add_unique(paths, seen, item)
			end
		end
	end
	return paths
end

---@param content any
---@return string
function M.extract_content_text(content)
	if type(content) == "string" then
		return content
	end
	if not is_array(content) then
		return ""
	end
	local parts = {}
	for _, item in ipairs(content) do
		if type(item) == "string" and item ~= "" then
			parts[#parts + 1] = item
		elseif is_object(item) then
			if item.type == "content" and is_object(item.content) then
				if item.content.type == "text" and type(item.content.text) == "string" and item.content.text ~= "" then
					parts[#parts + 1] = item.content.text
				end
			elseif item.type == "diff" then
				local target = trimmed(item.path) or "file"
				parts[#parts + 1] = "diff: " .. target
			elseif type(item.text) == "string" and item.text ~= "" then
				parts[#parts + 1] = item.text
			end
		end
	end
	return table.concat(parts, "\n")
end

--- Extract text from an ACP `agent_message_chunk` or `agent_thought_chunk` update.
---@param update table
---@return string
function M.extract_update_text(update)
	if is_object(update.content) and update.content.type == "text" and type(update.content.text) == "string" then
		return update.content.text
	end
	return ""
end

--- Select strictly single-use permission options: `allow_once` and `reject_once` only.
---@param raw_options any
---@return string? allow_once_id, string? reject_once_id
function M.select_permission_options(raw_options)
	if not is_array(raw_options) then
		return nil, nil
	end
	local allow_id, reject_id
	for _, opt in ipairs(raw_options) do
		if is_object(opt) then
			local id = trimmed(opt.optionId)
			if id then
				if opt.optionId == "proceed_once" and opt.kind == "allow_once" then
					allow_id = id
				elseif not allow_id and opt.kind == "allow_once" then
					allow_id = id
				end
				if opt.optionId == "cancel" and opt.kind == "reject_once" then
					reject_id = id
				elseif not reject_id and opt.kind == "reject_once" then
					reject_id = id
				end
			end
		end
	end
	return allow_id, reject_id
end

---@param reject_once_id? string
---@return table
function M.reject_outcome(reject_once_id)
	if reject_once_id then
		return { outcome = { outcome = "selected", optionId = reject_once_id } }
	end
	return { outcome = { outcome = "cancelled" } }
end

local function clone_arguments(tool_call, tool_name, tool_kind, paths)
	local args = {}
	if is_object(tool_call.rawInput) then
		for k, v in pairs(tool_call.rawInput) do
			args[k] = v
		end
	end
	local title = trimmed(tool_call.title)
	if tool_kind == "execute" and args.command == nil and title then
		args.command = title
	elseif title and args.title == nil then
		args.title = title
	end
	if tool_kind and args.kind == nil then
		args.kind = tool_kind
	end
	if #paths > 0 and args.locations == nil then
		args.locations = mare.json.array(paths)
	end
	if #paths == 1 and args.file_path == nil and M.is_read_only_denied(tool_name, tool_kind) then
		args.file_path = paths[1]
	end
	return args
end

local function ask_kind(tool_kind, tool_name)
	if tool_kind == "execute" then
		return "command"
	elseif tool_kind == "edit" or tool_kind == "delete" or tool_kind == "move" or M.is_read_only_denied(tool_name) then
		return "file_change"
	end
	return "tool"
end

---@class external_agents.AcpTrackedTool
---@field name string
---@field kind? string
---@field title? string
---@field paths string[]
---@field content? any
---@field raw_input? table
---@field meta? table

local function merge_tool_call(raw_tc, tracked)
	if not tracked then
		return raw_tc
	end
	local merged = {}
	if tracked.kind then
		merged.kind = tracked.kind
	end
	if tracked.title then
		merged.title = tracked.title
	end
	if tracked.content ~= nil then
		merged.content = tracked.content
	end
	if tracked.raw_input ~= nil then
		merged.rawInput = tracked.raw_input
	end
	if tracked.meta ~= nil then
		merged._meta = tracked.meta
	end
	if #tracked.paths > 0 then
		local locs = {}
		for _, p in ipairs(tracked.paths) do
			locs[#locs + 1] = { path = p }
		end
		merged.locations = locs
	end
	for k, v in pairs(raw_tc) do
		if v ~= nil and v ~= mare.json.null then
			merged[k] = v
		end
	end
	return merged
end

---@param params any
---@param tracked? external_agents.AcpTrackedTool
---@return {kind: "prompt"|"decline", tool_call_id?: string, tool_name?: string, tool_kind?: string, paths?: string[], allow_once_id?: string, reject_once_id?: string, ask?: external_agents.Ask, reason?: string}
function M.map_permission(params, tracked)
	if not is_object(params) then
		return { kind = "decline", reason = "malformed permission request" }
	end
	local allow_id, reject_id = M.select_permission_options(params.options)
	if not is_array(params.options) then
		return { kind = "decline", reject_once_id = reject_id, reason = "missing permission options" }
	end
	if not is_object(params.toolCall) then
		return { kind = "decline", reject_once_id = reject_id, reason = "missing toolCall metadata" }
	end
	local raw_tc = params.toolCall
	local tool_call_id = trimmed(raw_tc.toolCallId)
	if not tool_call_id then
		return { kind = "decline", reject_once_id = reject_id, reason = "missing toolCallId" }
	end
	local tc = merge_tool_call(raw_tc, tracked)
	local raw_kind = tc.kind
	local tool_kind
	if raw_kind ~= nil and raw_kind ~= mare.json.null then
		tool_kind = trimmed(raw_kind)
		if not tool_kind or not TOOL_KINDS[tool_kind:lower()] then
			return {
				kind = "decline",
				tool_call_id = tool_call_id,
				reject_once_id = reject_id,
				reason = "unknown tool kind",
			}
		end
		tool_kind = tool_kind:lower()
	end

	local tool_name = M.extract_tool_name(tc)
	local paths = M.extract_paths(tc)
	local title = trimmed(tc.title)
	local content_text = M.extract_content_text(tc.content)
	local args = clone_arguments(tc, tool_name, tool_kind, paths)

	if not title and #paths == 0 and content_text == "" and not trimmed(args.command) and not trimmed(args.url) then
		return {
			kind = "decline",
			tool_call_id = tool_call_id,
			tool_name = tool_name,
			tool_kind = tool_kind,
			paths = paths,
			reject_once_id = reject_id,
			reason = "missing action details",
		}
	end

	local command = tool_kind == "execute" and (trimmed(args.command) or title) or nil
	if tool_kind == "execute" and not command then
		return {
			kind = "decline",
			tool_call_id = tool_call_id,
			tool_name = tool_name,
			tool_kind = tool_kind,
			paths = paths,
			reject_once_id = reject_id,
			reason = "missing command text",
		}
	end

	local kind = ask_kind(tool_kind, tool_name)
	local target = command or title or (#paths > 0 and table.concat(paths, ", ") or tool_name)
	local summary = command and ("$ " .. mare.text.trunc_width(command:gsub("%s+", " "), SUMMARY_CELLS))
		or mare.text.trunc_width(("%s (%s)"):format(tool_name, target), SUMMARY_CELLS)
	local reason = command and ("Approve command: " .. command)
		or (
			#paths > 0 and ("Approve %s on %s"):format(tool_name, table.concat(paths, ", "))
			or ("Approve %s: %s"):format(tool_name, target)
		)
	local meta_reason = is_object(tc._meta) and trimmed(tc._meta.reason)
	if meta_reason then
		reason = reason .. " (" .. meta_reason .. ")"
	end

	return {
		kind = "prompt",
		tool_call_id = tool_call_id,
		tool_name = tool_name,
		tool_kind = tool_kind,
		paths = paths,
		allow_once_id = allow_id,
		reject_once_id = reject_id,
		ask = {
			kind = kind,
			summary = summary,
			arguments = args,
			command = command,
			reason = reason,
			supports_reason = false,
		},
	}
end

local function non_negative_int(value)
	if type(value) == "number" and value == value and value >= 0 and value < math.huge then
		return math.floor(value)
	end
	return 0
end

---@param raw_usage any
---@return {input: integer, output: integer, cached: integer}?
function M.map_usage(raw_usage)
	if not is_object(raw_usage) then
		return nil
	end
	local input = non_negative_int(raw_usage.inputTokens)
	local output = non_negative_int(raw_usage.outputTokens) + non_negative_int(raw_usage.thoughtTokens)
	local cached = non_negative_int(raw_usage.cachedReadTokens)
	if input == 0 and output == 0 and cached == 0 then
		return nil
	end
	return { input = input, output = output, cached = cached }
end

M.is_object = is_object
M.is_array = is_array
M.trimmed = trimmed

return M
