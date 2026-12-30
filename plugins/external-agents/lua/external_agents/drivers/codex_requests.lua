-- Validates and maps Codex approval and user-input server requests. Opaque or unsupported shapes
-- return nil (or a JSON-RPC error for secret questions) so they fail closed without a dialog.
local SUMMARY_CELLS = 80

local M = {}

local function present(value)
	return value ~= nil and value ~= mare.json.null
end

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

local function append_reason(base, detail)
	return base and ("%s (%s)"):format(base, detail) or detail
end

local function string_list(raw)
	if type(raw) ~= "table" or not mare.json.is_array(raw) then
		return nil
	end
	local out = {}
	for _, entry in ipairs(raw) do
		local value = trimmed(entry)
		if not value then
			return nil
		end
		out[#out + 1] = value
	end
	return out
end

local function command_text(raw)
	if type(raw) == "string" then
		return trimmed(raw)
	elseif type(raw) == "table" and mare.json.is_array(raw) then
		local parts = {}
		for _, part in ipairs(raw) do
			if type(part) ~= "string" then
				return nil
			end
			parts[#parts + 1] = part
		end
		return trimmed(table.concat(parts, " "))
	end
	return nil
end

local SPECIAL_PATHS = {
	root = "<root>",
	minimal = "<minimal>",
	tmpdir = "<tmpdir>",
	slash_tmp = "/tmp",
}

local function format_fs_path(raw)
	if type(raw) == "string" then
		return trimmed(raw)
	end
	if not is_object(raw) then
		return nil
	end
	if raw.type == "path" then
		return trimmed(raw.path)
	elseif raw.type == "glob_pattern" then
		return trimmed(raw.pattern)
	elseif raw.type == "special" and is_object(raw.value) then
		local value = raw.value
		local kind = value.kind
		if kind == "project_roots" or kind == "current_working_directory" then
			local subpath = trimmed(value.subpath)
			return subpath and ("<project_roots>/" .. subpath) or "<project_roots>"
		end
		return SPECIAL_PATHS[kind]
	end
	return nil
end

local function inspect_permissions(raw)
	if not present(raw) then
		return "empty"
	end
	if not is_object(raw) then
		return "unsupported"
	end
	for key, value in pairs(raw) do
		if present(value) and key ~= "network" and key ~= "fileSystem" then
			return "unsupported"
		end
	end
	local normalized, descriptions = {}, {}
	if present(raw.network) then
		if not is_object(raw.network) then
			return "unsupported"
		end
		for key, value in pairs(raw.network) do
			if present(value) and (key ~= "enabled" or type(value) ~= "boolean") then
				return "unsupported"
			end
		end
		if raw.network.enabled == true then
			normalized.network = { enabled = true }
			descriptions[#descriptions + 1] = "network access"
		end
	end
	if present(raw.fileSystem) then
		local fs = raw.fileSystem
		if not is_object(fs) then
			return "unsupported"
		end
		for key, value in pairs(fs) do
			if
				present(value)
				and key ~= "read"
				and key ~= "write"
				and key ~= "globScanMaxDepth"
				and key ~= "entries"
			then
				return "unsupported"
			end
		end
		local fs_desc = {}
		for _, field in ipairs({ "read", "write" }) do
			if present(fs[field]) then
				local paths = string_list(fs[field])
				if not paths then
					return "unsupported"
				end
				if #paths > 0 then
					fs_desc[#fs_desc + 1] = ("%s %s"):format(field, table.concat(paths, ", "))
				end
			end
		end
		if present(fs.entries) then
			if type(fs.entries) ~= "table" or not mare.json.is_array(fs.entries) then
				return "unsupported"
			end
			local labels = {}
			for _, entry in ipairs(fs.entries) do
				local access = is_object(entry) and trimmed(entry.access)
				local path = is_object(entry) and format_fs_path(entry.path)
				if not access or not path then
					return "unsupported"
				end
				labels[#labels + 1] = access .. " " .. path
			end
			if #labels > 0 then
				fs_desc[#fs_desc + 1] = table.concat(labels, ", ")
			end
		end
		if present(fs.globScanMaxDepth) then
			local depth = fs.globScanMaxDepth
			if type(depth) ~= "number" or depth ~= depth or depth == math.huge or depth == -math.huge then
				return "unsupported"
			end
			if #fs_desc == 0 then
				fs_desc[#fs_desc + 1] = "globScanMaxDepth=" .. tostring(depth)
			end
		end
		if #fs_desc > 0 then
			normalized.fileSystem = fs
			for _, desc in ipairs(fs_desc) do
				descriptions[#descriptions + 1] = desc
			end
		end
	end
	if #descriptions == 0 then
		return "empty"
	end
	return "ok", normalized, descriptions
end

local function parse_network_context(raw)
	if not present(raw) then
		return "absent"
	end
	if not is_object(raw) then
		return "invalid"
	end
	local host, proto = trimmed(raw.host), trimmed(raw.protocol)
	if not host or not proto then
		return "invalid"
	end
	return "ok", host, proto
end

---@param raw any
---@return table
function M.granted_permissions(raw)
	local granted = {}
	if is_object(raw) then
		if present(raw.network) then
			granted.network = raw.network
		end
		if present(raw.fileSystem) then
			granted.fileSystem = raw.fileSystem
		end
	end
	return granted
end

---@param available any
---@param wanted string[]
---@return string?
function M.pick_decision(available, wanted)
	if not present(available) then
		return wanted[1]
	end
	if type(available) ~= "table" or not mare.json.is_array(available) then
		error("invalid availableDecisions", 0)
	end
	for _, candidate in ipairs(wanted) do
		for _, offered in ipairs(available) do
			if offered == candidate then
				return candidate
			end
		end
	end
	return nil
end

---@param method string
---@param params table
---@param started_item? table
---@param run_cwd? string
---@return external_agents.Ask?
function M.map_approval(method, params, started_item, run_cwd)
	local base_reason = trimmed(params.reason)
	local env_id = trimmed(params.environmentId)
	local function finish(ask)
		if env_id then
			ask.arguments.environmentId = env_id
			ask.reason = append_reason(ask.reason, "environment: " .. env_id)
		end
		return ask
	end
	if method == "item/commandExecution/requestApproval" or method == "execCommandApproval" then
		if
			method == "item/commandExecution/requestApproval"
			and present(params.kind)
			and params.kind ~= "command"
			and params.kind ~= "humanCommand"
		then
			return nil
		end
		local perm_status, perm_norm, perm_desc = inspect_permissions(params.additionalPermissions)
		if perm_status == "unsupported" then
			return nil
		end
		local net_status, host, proto = parse_network_context(params.networkApprovalContext)
		if net_status == "invalid" then
			return nil
		end
		local cmd = command_text(params.command)
		local cwd = trimmed(params.cwd)
		local diff_cwd = (cwd and cwd ~= run_cwd) and cwd or nil
		local args = {}
		if net_status == "ok" then
			args.networkApprovalContext = { host = host, protocol = proto }
		end
		if cmd then
			args.command = cmd
		end
		if cwd then
			args.cwd = cwd
		end
		if present(params.kind) then
			args.kind = params.kind
		end
		if
			type(params.commandActions) == "table"
			and mare.json.is_array(params.commandActions)
			and #params.commandActions > 0
		then
			args.commandActions = params.commandActions
		end
		if perm_status == "ok" then
			args.additionalPermissions = perm_norm
		end
		local perm_text = perm_status == "ok"
				and perm_desc
				and ("additional permissions: " .. table.concat(perm_desc, "; "))
			or nil
		if net_status == "ok" then
			local target = ("%s access to %s"):format(proto, host)
			local detail = perm_text and (target .. "; " .. perm_text) or target
			return finish({
				kind = "command",
				summary = ("network access (%s %s)"):format(proto, host),
				arguments = args,
				command = cmd,
				cwd = diff_cwd,
				reason = base_reason and append_reason(base_reason, detail) or ("Approve " .. detail),
			})
		elseif cmd then
			local reason = base_reason or ("Approve command execution: " .. cmd)
			return finish({
				kind = "command",
				summary = "$ " .. mare.text.trunc_width(cmd:gsub("%s+", " "), SUMMARY_CELLS),
				arguments = args,
				command = cmd,
				cwd = diff_cwd,
				reason = perm_text and append_reason(reason, perm_text) or reason,
			})
		elseif perm_status == "ok" and perm_desc then
			return finish({
				kind = "permissions",
				summary = "additional permissions (" .. table.concat(perm_desc, ", ") .. ")",
				arguments = args,
				cwd = diff_cwd,
				reason = base_reason and append_reason(base_reason, perm_text) or ("Approve " .. perm_text),
			})
		end
		return nil
	elseif method == "item/fileChange/requestApproval" or method == "applyPatchApproval" then
		local item_id = trimmed(params.itemId)
		local grant_root = trimmed(params.grantRoot)
		local args = {}
		if item_id then
			args.itemId = item_id
		end
		if grant_root then
			args.grantRoot = grant_root
		end
		local has_changes = false
		if
			started_item
			and type(started_item.changes) == "table"
			and mare.json.is_array(started_item.changes)
			and #started_item.changes > 0
		then
			args.changes = started_item.changes
			has_changes = true
		elseif is_object(params.fileChanges) and next(params.fileChanges) ~= nil then
			args.changes = params.fileChanges
			has_changes = true
		end
		if not has_changes and not grant_root then
			return nil
		end
		local reason = base_reason or "Approve file changes"
		if grant_root then
			reason = append_reason(reason, "grant write root: " .. grant_root)
		end
		return finish({
			kind = "file_change",
			summary = grant_root and ("file change (grantRoot: " .. grant_root .. ")") or "file change",
			arguments = args,
			reason = reason,
		})
	elseif method == "item/permissions/requestApproval" then
		local status, norm, desc = inspect_permissions(params.permissions)
		if status ~= "ok" or not desc then
			return nil
		end
		local cwd = trimmed(params.cwd)
		local args = { permissions = norm, cwd = cwd }
		local detail = "permissions: " .. table.concat(desc, "; ")
		return finish({
			kind = "permissions",
			summary = "permissions (" .. table.concat(desc, ", ") .. ")",
			arguments = args,
			cwd = (cwd and cwd ~= run_cwd) and cwd or nil,
			reason = base_reason and append_reason(base_reason, detail) or ("Approve requested " .. detail),
		})
	end
	return nil
end

---@param raw_questions table
---@return boolean
function M.has_secret_question(raw_questions)
	for _, raw in ipairs(raw_questions) do
		if is_object(raw) and raw.isSecret == true then
			return true
		end
	end
	return false
end

---@param raw_questions table
---@return mare.UiQuestionItem[]
function M.map_questions(raw_questions)
	local mapped, seen_ids = {}, {}
	for _, raw in ipairs(raw_questions) do
		local text = is_object(raw) and trimmed(raw.question)
		if text then
			local id = trimmed(raw.id) or tostring(#mapped + 1)
			if seen_ids[id] then
				id = ("%s-%d"):format(id, #mapped + 1)
			end
			seen_ids[id] = true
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
				multi_select = false,
				allow_custom = raw.isOther ~= false,
				allow_skip = true,
			}
		end
	end
	return mapped
end

---@param answers table<string, mare.UiQuestionAnswer>
---@return table<string, {answers: string[]}>
function M.map_answers(answers)
	local out = {}
	for id, ans in pairs(answers) do
		local values = mare.json.array()
		if type(ans.selected) == "table" then
			for _, item in ipairs(ans.selected) do
				if type(item) == "string" and item ~= "" then
					values[#values + 1] = item
				end
			end
		end
		local custom = trimmed(ans.custom)
		if custom then
			values[#values + 1] = custom
		end
		out[id] = { answers = values }
	end
	return out
end

M.trimmed = trimmed

return M
