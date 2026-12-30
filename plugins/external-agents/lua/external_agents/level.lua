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

---@param policy mare.SandboxPolicy? nil: mare does not confine this session
---@return external_agents.Confinement
function M.from_policy(policy)
	if not policy then
		return { level = "full-access", roots = {}, network = true, deny_read = {} }
	end
	return {
		level = LEVELS[policy.level],
		roots = policy.roots or {},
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

return M
