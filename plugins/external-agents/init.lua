-- Delegate a task to a coding agent CLI installed on this machine, under its own sandbox mapped from
-- mare's current permission mode.
return {
	name = "external-agents",
	inject = { "tools", "session", "approvals" },
	config_schema = {
		agents = {
			type = "map",
			default = {},
			desc = "Agents by id: `codex` and `claude` adjust built-in presets, any other id adds an agent.",
			values = {
				type = "object",
				fields = {
					driver = {
						type = "enum",
						choices = { "codex", "claude-code" },
						desc = "Protocol the CLI speaks (required for a new id).",
					},
					command = { type = "string", desc = "Executable: a name on PATH, or a path." },
					label = { type = "string", desc = "Display name." },
					description = {
						type = "string",
						desc = "When to use this agent; appended to the tool description.",
					},
					model = { type = "string", desc = "Vendor model id. Omitted: the vendor's own default." },
					env = {
						type = "map",
						values = { type = "string" },
						sensitive = true,
						desc = "Environment variables to set for the CLI.",
					},
					env_include = {
						type = "list",
						items = { type = "string" },
						desc = "Credential variables to pass through; mare removes them otherwise.",
					},
					enabled = { type = "boolean", desc = "Offer this agent (default true)." },
					native_settings = {
						type = "boolean",
						desc = "Let the vendor's own settings apply instead of mare's isolation (default false).",
					},
				},
			},
		},
	},
	apply = function(ctx, cfg)
		local supervisor = require("external_agents.supervisor").new(ctx, {
			codex = require("external_agents.drivers.codex"),
			["claude-code"] = require("external_agents.drivers.claude"),
		})
		local agents = require("external_agents.config").agents(cfg)
		for _, agent in ipairs(agents) do
			if not agent.missing then
				require("external_agents.tool").register(ctx, agent, supervisor)
			end
		end
		ctx:inject({ "commands" }, function(sub)
			require("external_agents.status").register(sub, agents, supervisor)
		end)
	end,
}
