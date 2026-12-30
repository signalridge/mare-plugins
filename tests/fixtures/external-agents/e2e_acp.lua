-- Spec 23: E2E against real `mare acp` with a faux script (run via tests/e2e-external-agents-acp.py).
-- Not named *_spec.lua because pinned release builds omit provider-faux.
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local BUILTINS = { "llm", "commands", "tools", "agent", "context", "session", "approvals", "permissions" }
local MODULES = {
	"external_agents.activity",
	"external_agents.bridge",
	"external_agents.failure",
	"external_agents.job",
	"external_agents.jsonl",
	"external_agents.level",
	"external_agents.config",
	"external_agents.records",
	"external_agents.run",
	"external_agents.status",
	"external_agents.supervisor",
	"external_agents.tool",
	"external_agents.drivers.codex",
	"external_agents.drivers.codex_requests",
	"external_agents.drivers.claude",
	"external_agents.drivers.claude_requests",
	"external_agents.drivers.acp",
	"external_agents.drivers.acp_requests",
}

describe("external-agents (acp e2e)", function()
	it("delegates end-to-end to real mare acp with a faux script and denies the child write ask", function()
		local mare_bin = mare.env("MARE_E2E_BIN") or mare.env("MARE_BIN") or mare.proc.which("mare")
		expect.truthy(mare_bin, "mare binary not found for ACP e2e")
		local child_home = ("%s/mare-acp-child-%s"):format(mare.env("TMPDIR") or "/tmp", mare.crypto.random_hex(6))
		local config_dir = child_home .. "/config"
		mare.fs.mkdir(config_dir)
		mare.fs.write(
			config_dir .. "/init.lua",
			table.concat({
				'mare.plugin("permissions", { preset = "read-only" })',
				'mare.plugin("approvals", { policy = "ask" })',
				"",
			}, "\n")
		)
		local script_path = child_home .. "/faux.json"
		mare.fs.write(
			script_path,
			mare.json.encode({
				{
					tool_calls = {
						{ name = "write", arguments = { path = "blocked.txt", content = "should not exist" } },
					},
				},
				{ text = "Child finished after denial." },
			})
		)
		support.preload_modules("external-agents", MODULES)
		local host = t.host({ builtins = BUILTINS })
		expect.settled(host)
		local approvals = host:get("approvals")
		local seen_asks = {}
		local orig_request = approvals.request
		approvals.request = function(self, category, action, ...)
			if category == "external_agent" then
				seen_asks[#seen_asks + 1] = action
			end
			return orig_request(self, category, action, ...)
		end
		host:get("session"):set_sandbox_mode("workspace-write")
		host:load(support.load_lua("plugins/external-agents/init.lua"), {
			agents = {
				codex = { enabled = false },
				claude = { enabled = false },
				gemini = { enabled = false },
				mare_acp = {
					driver = "acp",
					command = mare_bin,
					args = { "--model", "faux/echo", "--permission", "read-only", "--approval-policy", "ask", "acp" },
					label = "Mare ACP",
					env = {
						MARE_HOME = child_home,
						MARE_FAUX_SCRIPT = script_path,
					},
				},
			},
		})
		expect.settled(host)
		local orig_approve = mare.ui.approve
		local dialogs = 0
		mare.ui.approve = function()
			dialogs = dialogs + 1
			return "allow"
		end
		host:get("permissions"):add_rules({ { tool = "delegate_mare_acp", decision = "allow" } })
		approvals:set("never")
		local ended, result = mare.task.timeout(30000, function()
			return host:get("tools"):execute({
				id = "call",
				name = "delegate_mare_acp",
				arguments = { prompt = "try writing blocked.txt" },
			}, {})
		end)
		mare.ui.approve = orig_approve
		mare.fs.remove(child_home, true)
		expect.truthy(ended, "the delegation never ended")
		expect.falsy(result.is_error, tostring(result.content))
		expect.match(result.content, "Child finished after denial%.")
		expect.eq(#seen_asks, 1)
		expect.eq(seen_asks[1].call.arguments.kind, "edit")
		expect.eq(dialogs, 0)
		expect.falsy(mare.fs.exists(mare.cwd .. "/blocked.txt"))
	end)
end)
