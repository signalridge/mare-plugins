local M = {}

function M.is_valid_tool_name(name)
	return type(name) == "string" and #name >= 1 and #name <= 64 and name:match("^[a-zA-Z_][a-zA-Z0-9_%-]*$") ~= nil
end

function M.normalize(raw, warn_fn)
	local cfg = {}
	if type(raw) == "table" then
		for k, v in pairs(raw) do
			cfg[k] = v
		end
	end
	if not M.is_valid_tool_name(cfg.tool_name) then
		local invalid = cfg.tool_name
		cfg.tool_name = "workflow"
		if invalid ~= nil then
			local msg = string.format(
				"workflow: invalid tool_name %q (must match ^[a-zA-Z_][a-zA-Z0-9_-]*$, max 64 chars); falling back to %q",
				tostring(invalid),
				cfg.tool_name
			)
			if type(warn_fn) == "function" then
				warn_fn(msg)
			elseif mare and type(mare.log) == "function" then
				mare.log("warn", msg)
			end
		end
	end
	return cfg
end

function M.detect_cpus()
	if mare and mare.fs and mare.fs.read then
		local ok, cpuinfo = pcall(mare.fs.read, "/proc/cpuinfo")
		if ok and type(cpuinfo) == "string" and cpuinfo ~= "" then
			local count = 0
			for _ in cpuinfo:gmatch("processor%s*:") do
				count = count + 1
			end
			if count > 0 then
				return count
			end
		end
	end
	return 4
end

function M.resolve_concurrency(cfg)
	local n = tonumber(cfg and cfg.max_concurrent_agents) or 0
	if n > 0 then
		return math.floor(n)
	end
	local cpus = M.detect_cpus()
	return math.min(16, math.max(1, cpus - 2))
end

function M.load_enabled(cfg)
	local fallback = false
	if type(cfg) == "table" then
		if type(cfg.tool_enabled) == "boolean" then
			fallback = cfg.tool_enabled
		elseif type(cfg.enabled) == "boolean" then
			fallback = cfg.enabled
		end
	end
	if not (mare and mare.state and type(mare.state.read) == "function") then
		return fallback
	end
	local ok, st = pcall(mare.state.read)
	if ok and type(st) == "table" and type(st.workflow_enabled) == "boolean" then
		return st.workflow_enabled
	end
	return fallback
end

function M.save_enabled(enabled)
	if not (mare and mare.state and type(mare.state.set) == "function") then
		return false, "state storage is unavailable"
	end
	local ok, err = pcall(mare.state.set, "workflow_enabled", enabled == true)
	if not ok then
		return false, tostring(err)
	end
	return true
end

return M
