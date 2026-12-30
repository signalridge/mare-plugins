-- The agents a user can delegate to: built-in presets merged with `agents` from the plugin config.
local M = {}

local PRESETS = {
	codex = { driver = "codex", command = "codex", label = "Codex" },
	claude = { driver = "claude-code", command = "claude", label = "Claude Code" },
	gemini = { driver = "acp", command = "gemini", label = "Gemini CLI", is_gemini = true },
}

local MODE_KEYS = { "read_only", "auto", "full_access" }

local function non_blank(value)
	return type(value) == "string" and value:find("%S") ~= nil
end

--- The enabled agents in id order; one whose command was not found is marked `missing`. `command`
--- becomes the absolute path: a delegation runs in its own cwd, and on Windows a bare name does not
--- start an npm `.cmd` shim.
---@param cfg {agents: table<string, table>}
---@return external_agents.Agent[]
function M.agents(cfg)
	local merged = {}
	for id, preset in pairs(PRESETS) do
		merged[id] = {
			id = id,
			driver = preset.driver,
			command = preset.command,
			label = preset.label,
			is_gemini = preset.is_gemini,
		}
	end
	for id, overrides in pairs(cfg.agents) do
		merged[id] = merged[id] or { id = id, label = id }
		local agent = merged[id]
		for field, value in pairs(overrides) do
			agent[field] = value
		end
		if overrides.args ~= nil or agent.driver ~= "acp" then
			agent.is_gemini = false
		end
		if not non_blank(agent.driver) then
			error(("agents.%s.driver is required"):format(id), 0)
		end
		if not non_blank(agent.command) then
			error(("agents.%s.command is required"):format(id), 0)
		end
		if overrides.args ~= nil and agent.driver ~= "acp" then
			error(('agents.%s.args is only supported for driver "acp"'):format(id), 0)
		end
		if overrides.modes ~= nil and agent.driver ~= "acp" then
			error(('agents.%s.modes is only supported for driver "acp"'):format(id), 0)
		end
		if agent.modes ~= nil then
			for _, key in ipairs(MODE_KEYS) do
				if agent.modes[key] ~= nil and not non_blank(agent.modes[key]) then
					error(("agents.%s.modes.%s must be a non-empty string"):format(id, key), 0)
				end
			end
		end
	end
	local agents = {}
	for _, agent in pairs(merged) do
		if agent.enabled ~= false then
			local path = mare.proc.which(agent.command)
			if path then
				agent.command = path
			else
				agent.missing = true
				mare.log("info", ("external-agents: %s is not offered: command not found"):format(agent.id))
			end
			agents[#agents + 1] = agent
		end
	end
	table.sort(agents, function(a, b)
		return a.id < b.id
	end)
	return agents
end

return M
