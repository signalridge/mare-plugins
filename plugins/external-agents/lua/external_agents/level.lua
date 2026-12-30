-- What a run inherits from mare's sandbox: the policy snapshot taken when it starts, the working
-- directory check, and the mapping onto each vendor's own sandbox.
local M = {}

local LEVELS = {
	["read-only"] = "read-only",
	["workspace-write"] = "auto",
	["danger-full-access"] = "full-access",
	["full-access"] = "full-access",
}
local RANK = { ["read-only"] = 1, auto = 2, ["full-access"] = 3 }

local CLAUDE_WRITE_TOOLS = { "Write", "Edit", "MultiEdit", "NotebookEdit" }
local CLAUDE_PROTECTED_SEGMENTS = { ".git", ".mare", ".agents", ".claude" }

local function canonical_or_raw(path)
	local ok, real = pcall(mare.fs.realpath, path)
	return ok and real or path
end

local function add_unique(list, seen, path)
	if type(path) == "string" and path ~= "" and not seen[path] then
		seen[path] = true
		list[#list + 1] = path
	end
end

local function claude_dirs(run)
	local dirs, seen = {}, {}
	add_unique(dirs, seen, run.cwd)
	for _, dir in ipairs(run.workspace_dirs or {}) do
		add_unique(dirs, seen, canonical_or_raw(dir))
	end
	for _, dir in ipairs(run.roots or {}) do
		add_unique(dirs, seen, canonical_or_raw(dir))
	end
	return dirs
end

---@param policy mare.SandboxPolicy? nil: mare does not confine this session
---@return external_agents.Confinement
function M.from_policy(policy)
	local workspace_dirs = mare.workspace.dirs()
	if not policy then
		return {
			level = "full-access",
			roots = {},
			workspace_dirs = workspace_dirs,
			network = true,
			deny_read = {},
		}
	end
	return {
		level = LEVELS[policy.level],
		roots = policy.roots or {},
		workspace_dirs = workspace_dirs,
		-- A host-filter table has no vendor counterpart, so only a fully open network counts as open.
		network = policy.network == true,
		deny_read = policy.deny_read or {},
		exclude_tmpdir_env_var = policy.exclude_tmpdir_env_var == true,
		exclude_slash_tmp = policy.exclude_slash_tmp == true,
	}
end

---@return external_agents.Confinement
function M.current()
	return M.from_policy(mare.proc.sandbox.current())
end

--- Whether `now` grants less than a run that started under `before`.
---@param before external_agents.Confinement
---@param now external_agents.Confinement
---@return boolean
function M.narrowed(before, now)
	return RANK[now.level] < RANK[before.level] or (before.network and not now.network)
end

--- The canonical working directory of a run, or why it is refused. The model picks `cwd`, and the
--- vendor makes it writable under `auto`, so it must be a place mare itself would let the model write.
---@param cwd string
---@param confinement external_agents.Confinement
---@return string? path, string? err
function M.cwd(cwd, confinement)
	local path = mare.fs.realpath(cwd)
	if confinement.level ~= "full-access" and not mare.workspace.contains(path) then
		return nil, "cwd must be inside the workspace"
	end
	-- Asked about an entry in it: a writable root itself is not something mare may replace.
	if confinement.level == "auto" and not mare.proc.sandbox.check("write", path .. "/_") then
		return nil, "cwd must be writable under the current permission mode"
	end
	local stat = mare.fs.stat(path)
	if not stat or stat.kind ~= "dir" then
		return nil, "cwd must be an existing directory"
	end
	return path
end

--- Codex: the `sandbox` mode of `thread/start`, the `sandboxPolicy` of `turn/start`, and
--- `approvalPolicy` (`on-request` under `read-only` and `auto`, `never` under `full-access`).
---@param run external_agents.Run
---@return string sandbox, table sandbox_policy, string approval_policy
function M.codex(run)
	if run.level == "full-access" then
		return "danger-full-access", { type = "dangerFullAccess" }, "never"
	elseif run.level == "auto" then
		return "workspace-write",
			{
				type = "workspaceWrite",
				writableRoots = mare.json.array(run.roots),
				networkAccess = run.network,
				excludeTmpdirEnvVar = run.exclude_tmpdir_env_var,
				excludeSlashTmp = run.exclude_slash_tmp,
			},
			"on-request"
	end
	return "read-only", { type = "readOnly", networkAccess = false }, "on-request"
end

local function claude_read_deny_rules(deny_read)
	local rules, seen = {}, {}
	for _, raw in ipairs(deny_read or {}) do
		local candidates = { raw, canonical_or_raw(raw) }
		for _, path in ipairs(candidates) do
			if type(path) == "string" and path ~= "" then
				local clean = path:gsub("/+$", "")
				if clean == "" then
					clean = "/"
				end
				-- Gitignore-style pattern characters in literal deny_read paths must be escaped;
				-- parentheses are literal per Claude Code's settings docs.
				local escaped = clean:gsub("([\\*?%[%]])", "\\%1")
				local root_pat = escaped:sub(1, 1) == "/" and ("/" .. escaped) or ("//" .. escaped)
				local sub_pat = clean == "/" and "//**" or (root_pat .. "/**")
				add_unique(rules, seen, ("Read(%s)"):format(root_pat))
				add_unique(rules, seen, ("Read(%s)"):format(sub_pat))
			end
		end
	end
	return rules
end

--- Claude Code: `--permission-mode`, `--allow-dangerously-skip-permissions`, `--settings` table,
--- and extra directories to pass with `--add-dir`.
---@param run external_agents.Run
---@return string permission_mode, boolean allow_skip, table? settings, string[] add_dirs
function M.claude(run)
	local add_dirs, add_seen = {}, {}
	for _, dir in ipairs(run.workspace_dirs or {}) do
		local real = canonical_or_raw(dir)
		if real ~= run.cwd then
			add_unique(add_dirs, add_seen, real)
		end
	end
	if run.level == "full-access" then
		return "bypassPermissions", true, nil, add_dirs
	end
	local deny_write, seen_dw = {}, {}
	local filesystem = {}
	local read_deny = claude_read_deny_rules(run.deny_read)
	if run.level == "read-only" then
		-- Include both configured and canonical paths so symlinked workspace roots stay covered.
		add_unique(deny_write, seen_dw, run.cwd)
		for _, dir in ipairs(run.workspace_dirs or {}) do
			add_unique(deny_write, seen_dw, dir)
			add_unique(deny_write, seen_dw, canonical_or_raw(dir))
		end
		filesystem.denyWrite = mare.json.array(deny_write)
		filesystem.denyRead = mare.json.array(run.deny_read)
		local deny_rules = {}
		for _, tool in ipairs(CLAUDE_WRITE_TOOLS) do
			deny_rules[#deny_rules + 1] = tool
		end
		for _, rule in ipairs(read_deny) do
			deny_rules[#deny_rules + 1] = rule
		end
		return "default",
			false,
			{
				permissions = {
					defaultMode = "default",
					deny = mare.json.array(deny_rules),
				},
				sandbox = {
					enabled = true,
					autoAllowBashIfSandboxed = false,
					allowUnsandboxedCommands = false,
					failIfUnavailable = true,
					filesystem = filesystem,
				},
			},
			add_dirs
	end
	-- `auto`: sandboxed commands run without prompting; protected project segments stay read-only.
	for _, dir in ipairs(claude_dirs(run)) do
		for _, seg in ipairs(CLAUDE_PROTECTED_SEGMENTS) do
			add_unique(deny_write, seen_dw, dir .. "/" .. seg)
		end
	end
	filesystem.denyWrite = mare.json.array(deny_write)
	filesystem.denyRead = mare.json.array(run.deny_read)
	local permissions = { defaultMode = "default" }
	if #read_deny > 0 then
		permissions.deny = mare.json.array(read_deny)
	end
	return "default",
		false,
		{
			permissions = permissions,
			sandbox = {
				enabled = true,
				autoAllowBashIfSandboxed = true,
				allowUnsandboxedCommands = false,
				failIfUnavailable = true,
				filesystem = filesystem,
			},
		},
		add_dirs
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
	return r == t or rel_below(r, t) ~= nil
end

--- Whether any candidate path lies inside `run.deny_read` (lexically or after resolving symlinks).
---@param run external_agents.Run
---@param candidates string[]
---@return boolean
function M.is_path_denied(run, candidates)
	local deny_read = run.deny_read or {}
	if #deny_read == 0 or not candidates or #candidates == 0 then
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
		if type(raw) == "string" and raw ~= "" then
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
	end
	return false
end

return M
