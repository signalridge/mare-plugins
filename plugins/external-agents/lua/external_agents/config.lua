-- The agents a user can delegate to: built-in presets merged with `agents` from the plugin config.
local M = {}

local PRESETS = {
	codex = { driver = "codex", command = "codex", label = "Codex" },
	claude = { driver = "claude-code", command = "claude", label = "Claude Code" },
}

--- The enabled agents in id order; one whose command was not found is marked `missing`. `command`
--- becomes the absolute path: a delegation runs in its own cwd, and on Windows a bare name does not
--- start an npm `.cmd` shim.
---@param cfg {agents: table<string, table>}
---@return external_agents.Agent[]
function M.agents(cfg)
	local merged = {}
	for id, preset in pairs(PRESETS) do
		merged[id] = { id = id, driver = preset.driver, command = preset.command, label = preset.label }
	end
	for id, overrides in pairs(cfg.agents) do
		merged[id] = merged[id] or { id = id, label = id }
		for field, value in pairs(overrides) do
			merged[id][field] = value
		end
		if not merged[id].driver or not merged[id].command then
			error(("agents.%s needs a `driver` and a `command`"):format(id), 0)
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
