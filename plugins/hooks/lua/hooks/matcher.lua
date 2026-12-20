local M = {}

local TOOL_ALIAS_GROUPS = {
	{ "bash", "Bash", "shell", "exec_command", "run_command", "powershell", "PowerShell" },
	{ "read", "Read", "read_file", "view_file" },
	{ "edit", "Edit", "edit_file", "apply_patch", "MultiEdit" },
	{ "write", "Write", "write_file", "create_file" },
	{ "glob", "Glob", "find_by_name", "list_dir", "find" },
	{ "grep", "Grep", "grep_search", "search" },
	{ "web_fetch", "WebFetch", "fetch" },
	{ "web_search", "WebSearch", "search_web" },
}

local TOOL_ALIASES = {}
local CLAUDE_TOOL_NAMES = {}
for _, group in ipairs(TOOL_ALIAS_GROUPS) do
	local canonical = group[2]
	for _, name in ipairs(group) do
		TOOL_ALIASES[name] = group
		if name ~= "MultiEdit" then
			CLAUDE_TOOL_NAMES[name] = canonical
		end
	end
end
-- Shell matchers cover Windows powershell, but Claude Code names that tool PowerShell, not Bash.
CLAUDE_TOOL_NAMES.powershell = "PowerShell"

local TOOL_EVENTS = {
	PreToolUse = true,
	PostToolUse = true,
	PermissionRequest = true,
}

M.CLAUDE_TOOL_NAMES = CLAUDE_TOOL_NAMES

function M.compile(matcher, event)
	local match_all = matcher == nil or matcher == "" or matcher == "*"
	-- In every dialect: empty or "*" matches everything; a pattern of only [A-Za-z0-9_|] is exact
	-- alternatives; anything else is a Rust regex (unanchored is_match) compiled at config load.
	local literal = (not match_all) and matcher:match("^[A-Za-z0-9_|]+$") or nil
	local literal_set, matched_tools, regex = nil, nil, nil
	if literal then
		literal_set = {}
		-- exact alternatives split on "|", empty ones included
		for alternative in (matcher .. "|"):gmatch("([^|]*)|") do
			literal_set[alternative] = true
		end
		if TOOL_EVENTS[event] then
			matched_tools = {}
			for alternative in pairs(literal_set) do
				matched_tools[alternative] = true
				local aliases = TOOL_ALIASES[alternative]
				if aliases then
					for _, alias in ipairs(aliases) do
						matched_tools[alias] = true
					end
				end
			end
		end
	elseif not match_all then
		local re, err = mare.text.regex(matcher)
		if not re then
			error(
				("hooks: %s matcher %q is not a supported regex (%s); lookaround and backreferences are not supported"):format(
					event,
					matcher,
					tostring(err)
				),
				0
			)
		end
		regex = re
	end
	return {
		matcher = matcher,
		literal = literal,
		regex = regex,
		match_all = match_all,
		literal_set = literal_set,
		matched_tools = matched_tools,
	}
end

local function matches_single(command, target)
	if command.literal_set then
		return command.literal_set[target] == true
	elseif command.literal then
		for alternative in (command.matcher .. "|"):gmatch("([^|]*)|") do
			if alternative == target then
				return true
			end
		end
		return false
	elseif command.regex then
		return command.regex:is_match(target)
	end
	return true
end

function M.matches(command, event, subject)
	if command.match_all or command.matcher == nil or command.matcher == "" or command.matcher == "*" then
		return true
	end
	if command.matched_tools then
		return command.matched_tools[subject] == true
	end
	if matches_single(command, subject) then
		return true
	end
	if TOOL_EVENTS[event] then
		local aliases = TOOL_ALIASES[subject]
		if aliases then
			for _, alias in ipairs(aliases) do
				if alias ~= subject and matches_single(command, alias) then
					return true
				end
			end
		end
	end
	return false
end

return M
