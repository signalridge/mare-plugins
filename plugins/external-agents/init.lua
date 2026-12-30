-- Delegate a task to a coding agent CLI installed on this machine, under its own sandbox mapped from
-- mare's current permission mode.
return {
	name = "external-agents",
	inject = { "tools", "session", "approvals" },
	config_schema = {
		agents = {
			type = "map",
			default = {},
			desc = "Agents by id: `codex`, `claude`, and `gemini` adjust built-in presets, any other id adds an agent.",
			values = {
				type = "object",
				fields = {
					driver = {
						type = "enum",
						choices = { "codex", "claude-code", "acp" },
						desc = "Protocol the CLI speaks (required for a new id).",
					},
					command = { type = "string", desc = "Executable: a name on PATH, or a path." },
					args = {
						type = "list",
						items = { type = "string" },
						desc = 'Arguments for an ACP agent (only used with driver = "acp").',
					},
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
					modes = {
						type = "object",
						desc = 'ACP mode ids by mare permission mode (only used with driver = "acp").',
						fields = {
							read_only = { type = "string", desc = "Mode id for read-only sessions." },
							auto = { type = "string", desc = "Mode id for auto sessions." },
							full_access = { type = "string", desc = "Mode id for full-access sessions." },
						},
					},
					native_settings = {
						type = "boolean",
						desc = "Let the vendor's own settings apply instead of mare's isolation (default false).",
					},
				},
			},
		},
	},
	apply = function(ctx, cfg)
		-- Follow optional jobs before registering tools so background runs work whenever jobs is up.
		local jobs_of = require("mare_lib").follow(ctx, "jobs")
		local supervisor = require("external_agents.supervisor").new(ctx, {
			codex = require("external_agents.drivers.codex"),
			["claude-code"] = require("external_agents.drivers.claude"),
			acp = require("external_agents.drivers.acp"),
		})
		local agents = require("external_agents.config").agents(cfg)
		for _, agent in ipairs(agents) do
			if not agent.missing then
				require("external_agents.tool").register(ctx, agent, supervisor, jobs_of)
			end
		end
		ctx:inject({ "commands" }, function(sub)
			require("external_agents.status").register(sub, agents, supervisor)
		end)
	end,
}
