-- external-agents generic ACP driver and Gemini preset against a scripted ACP agent and against
-- real `mare acp` with a faux script.
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local FAKE = mare.fs.realpath("tests/fixtures/external-agents/fake_acp.py")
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
local READ_ONLY, AUTO, FULL = "read-only", "workspace-write", "danger-full-access"
local temp_dirs = {}
local orig_ui = {
	approve = mare.ui.approve,
	input = mare.ui.input,
	questions = mare.ui.questions,
}
local orig_env = mare.env
local orig_fs_write = mare.fs.write

local function temp_dir(prefix)
	local dir = ("%s/%s-%s"):format(mare.env("TMPDIR") or "/tmp", prefix or "ext-acp", mare.crypto.random_hex(6))
	mare.fs.mkdir(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return mare.fs.realpath(dir)
end

local function flag_value(argv, name)
	for i, arg in ipairs(argv) do
		if arg == name then
			return argv[i + 1]
		end
	end
	return nil
end

local function has_flag(argv, name)
	for _, arg in ipairs(argv) do
		if arg == name then
			return true
		end
	end
	return false
end

local function text_chunk(text, reset)
	local update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } }
	if reset then
		update._meta = { reset = true }
	end
	return { method = "session/update", params = { sessionId = "acp-session-1", update = update } }
end

local function perm_ask(id, tool_call, options, session_id)
	return {
		id = id,
		method = "session/request_permission",
		params = {
			sessionId = session_id or "acp-session-1",
			toolCall = tool_call,
			options = options or {
				{ optionId = "allow-always", name = "Allow always", kind = "allow_always" },
				{ optionId = "allow-once", name = "Allow once", kind = "allow_once" },
				{ optionId = "reject-once", name = "Reject", kind = "reject_once" },
			},
		},
	}
end

local function start(scenario, opts)
	opts = opts or {}
	support.preload_modules("external-agents", MODULES)
	local dir = temp_dir()
	mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenario))
	local env = { FAKE_ACP_DIR = dir }
	for name, value in pairs(opts.env or {}) do
		env[name] = value
	end
	local agent_id = opts.agent_id or "acp"
	local agents = {
		codex = { enabled = false },
		claude = { enabled = false },
		gemini = { enabled = false },
	}
	if opts.gemini then
		agent_id = "gemini"
		agents.gemini = {
			command = opts.command or FAKE,
			env = env,
			env_include = opts.env_include,
			model = opts.model,
			native_settings = opts.native_settings,
			modes = opts.modes,
			enabled = true,
		}
	else
		agents[agent_id] = {
			driver = "acp",
			command = opts.command or FAKE,
			args = opts.args or { "--serve" },
			label = opts.label or "Fake ACP",
			env = env,
			env_include = opts.env_include,
			modes = opts.modes,
		}
	end
	local host = t.host({ builtins = BUILTINS })
	expect.settled(host)
	local fake = { host = host, dir = dir, session = host:get("session"), agent_id = agent_id, asked = 0 }
	fake.session:set_sandbox_mode(opts.policy or opts.mode or READ_ONLY)
	host:load(support.load_lua("plugins/external-agents/init.lua"), { agents = agents })
	expect.settled(host)

	function fake.log(field)
		local entries = {}
		local text = mare.fs.exists(dir .. "/log.jsonl") and mare.fs.read(dir .. "/log.jsonl") or ""
		for line in text:gmatch("[^\n]+") do
			local entry = mare.json.decode(line)
			if not field or entry[field] ~= nil then
				entries[#entries + 1] = field and entry[field] or entry
			end
		end
		return entries
	end
	function fake.serve_entry()
		local last
		for _, entry in ipairs(fake.log()) do
			if entry.argv and entry.argv[1] ~= "--version" then
				last = entry
			end
		end
		return last
	end
	function fake.frame(method)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.method == method then
				return frame
			end
		end
	end
	function fake.reply(id)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.id == id then
				return frame
			end
		end
	end
	function fake.wait_until(what, condition)
		local ended = mare.task.timeout(20000, function()
			while not condition() do
				mare.task.sleep(20)
			end
		end)
		expect.truthy(ended, what)
	end
	function fake.delegate(args, execute_opts)
		args = args or {}
		args.prompt = args.prompt or "do it"
		execute_opts = execute_opts or {}
		execute_opts.approve = function()
			fake.asked = fake.asked + 1
			return { decision = "allow" }
		end
		local ended, result = mare.task.timeout(30000, function()
			return host:get("tools")
				:execute({ id = "call", name = "delegate_" .. agent_id, arguments = args }, execute_opts)
		end)
		expect.truthy(ended, "the delegation never ended")
		return result
	end
	function fake.status()
		return host:get("commands"):run("/external-agents").result
	end
	function fake.no_process()
		for _, entry in ipairs(fake.log()) do
			if mare.proc.alive(entry.grandchild or entry.pid) then
				return false
			end
		end
		return true
	end
	return fake
end

describe("external-agents (acp)", function()
	t.after_each(function()
		mare.ui.approve = orig_ui.approve
		mare.ui.input = orig_ui.input
		mare.ui.questions = orig_ui.questions
		mare.env = orig_env
		mare.fs.write = orig_fs_write
		for _, dir in ipairs(temp_dirs) do
			mare.fs.remove(dir, true)
		end
		temp_dirs = {}
	end)

	-- Spec 20: dsh subagent-acp.spec.ts:192-205, :529-583.
	it("maps ACP stop reasons, accumulates answer chunks, reports usage, and fails on unknown stopReason", function()
		local ok = start({
			events = {
				text_chunk("old", false),
				text_chunk("Hello ", true),
				text_chunk("world."),
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "tool_call_update",
							toolCallId = "tc-1",
							kind = "edit",
							status = "completed",
							locations = { { path = mare.cwd .. "/src/x.lua" } },
						},
					},
				},
			},
			usage = { inputTokens = 10, outputTokens = 5, thoughtTokens = 3, cachedReadTokens = 2 },
		}, { mode = AUTO })
		local result = ok.delegate({ prompt = "say hi" })
		expect.falsy(result.is_error, tostring(result.content))
		expect.match(
			result.content,
			"^Hello world%.\n\n%[acp finished: completed · run ext%-%x+ · session acp%-session%-1 · changed: src/x%.lua%]$"
		)
		expect.eq(result.details.usage, { input = 10, output = 8, cached = 2 })
		expect.eq(ok.frame("initialize").params.clientCapabilities, {})

		local cases = {
			{ scenario = { stop_reason = "cancelled" }, code = "external_agent.cancelled" },
			{ scenario = { stop_reason = "max_tokens" }, code = "external_agent.process_failed" },
			{ scenario = { stop_reason = "refusal" }, code = "external_agent.process_failed" },
			{ scenario = { stop_reason = "max_turn_requests" }, code = "external_agent.process_failed" },
			{ scenario = { stop_reason = "future_reason" }, code = "external_agent.process_failed" },
			{ scenario = { omit_stop_reason = true }, code = "external_agent.process_failed" },
			{ scenario = { stop_reason = "end_turn", events = {} }, code = "external_agent.process_failed" },
		}
		for _, case in ipairs(cases) do
			local res = start(case.scenario, { mode = AUTO }).delegate()
			expect.truthy(res.is_error)
			expect.eq(res.error_code, case.code)
		end
	end)

	-- Spec 21: dim gemini-cli-driver.test.mjs:1264 (read-only floor + Gemini preset).
	it("refuses an ACP agent without modes.read_only before spawning, and enforces the read-only floor", function()
		local refused = start({}, { agent_id = "custom", mode = READ_ONLY })
		local res = refused.delegate()
		expect.truthy(res.is_error)
		expect.eq(res.error_code, "external_agent.unsupported")
		expect.match(res.content, "agents%.custom%.modes%.read_only")
		expect.eq(#refused.log(), 0)

		local prompts = {}
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			return "allow"
		end
		local ro = start({
			modes = { currentModeId = "default", availableModes = { { id = "plan" }, { id = "default" } } },
			early = {
				perm_ask("e1", { toolCallId = "t1", kind = "edit", title = "write a.txt" }),
				perm_ask("d1", { toolCallId = "t2", kind = "delete", title = "rm a.txt" }),
				perm_ask("m1", { toolCallId = "t3", kind = "move", title = "mv a.txt b.txt" }),
				perm_ask("s1", { toolCallId = "t4", kind = "switch_mode", title = "yolo" }),
				perm_ask("x1", { toolCallId = "t5", kind = "execute", title = "ls" }),
			},
			events = { text_chunk("done") },
			hold = true,
		}, { mode = READ_ONLY, modes = { read_only = "plan" } })
		local task = mare.task.spawn(ro.delegate)
		ro.wait_until("read-only permission replies missing", function()
			return ro.reply("e1") and ro.reply("d1") and ro.reply("m1") and ro.reply("s1") and ro.reply("x1")
		end)
		mare.fs.write(ro.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(ro.reply("e1").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("d1").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("m1").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("s1").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("x1").result.outcome, { outcome = "selected", optionId = "allow-once" })
		expect.eq(#prompts, 1)
		expect.eq(prompts[1].choices, { "allow", "deny", "abort" })
		expect.eq(ro.frame("session/set_mode").params.modeId, "plan")
	end)

	it("configures Gemini preset flags, sentinels, read-only policy file, and checks version", function()
		local ro = start(
			{ version = "0.35.0", env = { "GEMINI_CLI_NO_RELAUNCH" }, events = { text_chunk("ok") } },
			{ gemini = true, mode = READ_ONLY, model = "gemini-2.5-pro" }
		)
		expect.falsy(ro.delegate().is_error)
		local entry = ro.serve_entry()
		expect.eq(entry.argv[1], "--acp")
		expect.eq(flag_value(entry.argv, "--approval-mode"), "default")
		expect.truthy(has_flag(entry.argv, "--allowed-mcp-server-names"))
		expect.truthy(has_flag(entry.argv, "--extensions"))
		expect.eq(flag_value(entry.argv, "--model"), "gemini-2.5-pro")
		expect.eq(entry.env.GEMINI_CLI_NO_RELAUNCH, "1")
		local policy_dir = flag_value(entry.argv, "--policy")
		expect.truthy(policy_dir)
		expect.falsy(mare.fs.exists(policy_dir), "policy temp dir was not removed")
		local toml = entry.policies["mare-readonly.toml"]
		expect.match(toml, 'toolName = %["write_file", "replace"%]')
		expect.match(toml, 'decision = "deny"')
		expect.match(toml, 'mcpName = "%*"')

		local native = start(
			{ version = "0.35.0", events = { text_chunk("ok") } },
			{ gemini = true, mode = READ_ONLY, native_settings = true }
		)
		expect.falsy(native.delegate().is_error)
		local n_argv = native.serve_entry().argv
		expect.falsy(has_flag(n_argv, "--allowed-mcp-server-names"))
		expect.falsy(has_flag(n_argv, "--extensions"))
		expect.truthy(has_flag(n_argv, "--policy"))
		expect.eq(flag_value(n_argv, "--approval-mode"), "default")

		local full = start({ version = "0.35.0", events = { text_chunk("ok") } }, { gemini = true, mode = FULL })
		expect.falsy(full.delegate().is_error)
		expect.eq(flag_value(full.serve_entry().argv, "--approval-mode"), "yolo")
		expect.falsy(has_flag(full.serve_entry().argv, "--policy"))

		local old = start({ version = "0.29.9" }, { gemini = true, mode = READ_ONLY })
		local old_res = old.delegate()
		expect.eq(old_res.error_code, "external_agent.unsupported")
		expect.match(old_res.content, "0%.30%.0")
		expect.falsy(old.serve_entry())

		local unparseable = start({ version_output = "gemini dev" }, { gemini = true, mode = READ_ONLY })
		expect.eq(unparseable.delegate().error_code, "external_agent.misconfigured")
		expect.falsy(unparseable.serve_entry())

		local bad_ver = start({ version_exit = 2 }, { gemini = true, mode = READ_ONLY })
		expect.eq(bad_ver.delegate().error_code, "external_agent.misconfigured")
		expect.falsy(bad_ver.serve_entry())

		local not_a_dir = temp_dir("notdir-parent") .. "/not-a-dir"
		mare.fs.write(not_a_dir, "file")
		local bad_tmp = start({ version = "0.35.0" }, { gemini = true, mode = READ_ONLY })
		mare.env = function(name)
			if name == "TMPDIR" or name == "TEMP" or name == "TMP" then
				return not_a_dir
			end
			return orig_env(name)
		end
		local tmp_res = bad_tmp.delegate()
		mare.env = orig_env
		expect.eq(tmp_res.error_code, "external_agent.misconfigured")
		expect.match(tmp_res.content, "read%-only policy")
		expect.falsy(bad_tmp.serve_entry())

		local created_policy_dir
		mare.fs.write = function(path, data, opts)
			if path:match("/mare%-readonly%.toml$") then
				created_policy_dir = path:match("^(.*)/mare%-readonly%.toml$")
				return nil, "disk full", "io_failed"
			end
			return orig_fs_write(path, data, opts)
		end
		local bad_write = start({ version = "0.35.0" }, { gemini = true, mode = READ_ONLY })
		local write_res = bad_write.delegate()
		mare.fs.write = orig_fs_write
		expect.eq(write_res.error_code, "external_agent.misconfigured")
		expect.match(write_res.content, "read%-only policy")
		expect.match(write_res.content, "disk full")
		expect.falsy(bad_write.serve_entry())
		expect.truthy(created_policy_dir)
		expect.falsy(mare.fs.exists(created_policy_dir), "policy temp dir was not cleaned up after write failure")
	end)

	it(
		"accepts empty session/set_mode response, fails on unadvertised/refused/mismatched modes, and stops on read-only mode drift",
		function()
			local missing = start(
				{ events = { text_chunk("ok") } },
				{ mode = READ_ONLY, modes = { read_only = "plan" } }
			)
			expect.eq(missing.delegate().error_code, "external_agent.unsupported")

			local unadvertised = start(
				{ modes = { currentModeId = "default", availableModes = { { id = "default" } } } },
				{ mode = READ_ONLY, modes = { read_only = "plan" } }
			)
			expect.eq(unadvertised.delegate().error_code, "external_agent.unsupported")

			local refused = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" } } },
				set_mode_error = { code = -32000, message = "nope" },
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			expect.eq(refused.delegate().error_code, "external_agent.unsupported")

			local mismatch = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" } } },
				set_mode_behavior = "mismatch",
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			expect.eq(mismatch.delegate().error_code, "external_agent.unsupported")

			local silent = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" } } },
				set_mode_behavior = "silent",
				events = { text_chunk("ok") },
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			expect.falsy(silent.delegate().is_error)

			local drift_between = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" }, { id = "default" } } },
				set_mode_behavior = "drift_after_reply",
				drift_mode = "default",
				events = { text_chunk("should not run") },
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			local between_res = drift_between.delegate()
			expect.eq(between_res.error_code, "external_agent.permissions_changed")
			expect.falsy(drift_between.frame("session/prompt"))

			local reply_confirmed = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" } } },
				set_mode_behavior = "reply_mode",
				events = { text_chunk("ok") },
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			expect.falsy(reply_confirmed.delegate().is_error)

			local drift = start({
				modes = { currentModeId = "default", availableModes = { { id = "plan" }, { id = "default" } } },
				mode_change_during_turn = "default",
				hold = true,
			}, { mode = READ_ONLY, modes = { read_only = "plan" } })
			local drift_res = drift.delegate()
			expect.eq(drift_res.error_code, "external_agent.permissions_changed")
			expect.match(drift_res.content, "changed its mode")
		end
	)

	it("denies deny_read credential paths, opaque shapes, always-only offers, and closes dialogs cleanly", function()
		local secret_dir = temp_dir("secret")
		local public_file = temp_dir("public") .. "/ok.txt"
		local secret_file = secret_dir .. "/token"
		local prompts, input_calls = {}, 0
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			if opts.approval_arguments.command == "deny-me" then
				return "deny"
			end
			if opts.approval_arguments.command == "abort-me" then
				return "abort"
			end
			if opts.approval_arguments.command == "close-me" then
				return nil
			end
			return "allow"
		end
		mare.ui.input = function()
			input_calls = input_calls + 1
			return "unused"
		end

		local fake = start({
			early = {
				perm_ask("dr-loc", {
					toolCallId = "tc-dr1",
					kind = "read",
					title = "read secret",
					locations = { { path = secret_file } },
				}),
				perm_ask("dr-diff", {
					toolCallId = "tc-dr2",
					kind = "read",
					title = "diff secret",
					content = { { type = "diff", path = secret_file } },
				}),
				perm_ask("dr-raw", {
					toolCallId = "tc-dr3",
					kind = "read",
					title = "open",
					rawInput = { file_path = secret_file },
				}),
				perm_ask("dr-ok", {
					toolCallId = "tc-dr4",
					kind = "read",
					title = "read public",
					locations = { { path = public_file } },
				}),
				perm_ask(
					"always-only",
					{ toolCallId = "tc-ao", kind = "execute", title = "echo always" },
					{ { optionId = "allow-always", kind = "allow_always" }, { optionId = "r1", kind = "reject_once" } }
				),
				perm_ask("opaque", { toolCallId = "tc-op" }),
				perm_ask("bad-kind", { toolCallId = "tc-bk", kind = "teleport", title = "x" }),
				perm_ask(
					"other-session",
					{ toolCallId = "tc-os", kind = "execute", title = "echo other" },
					nil,
					"other-session"
				),
				perm_ask("deny-cmd", { toolCallId = "tc-dc", kind = "execute", title = "deny-me" }),
				perm_ask("close-cmd", { toolCallId = "tc-cc", kind = "execute", title = "close-me" }),
			},
			events = { text_chunk("ok") },
			hold = true,
		}, { policy = { level = AUTO, deny_read = { secret_dir }, accept_partial = { "fs_deny_read" } } })
		local ids = {
			"dr-loc",
			"dr-diff",
			"dr-raw",
			"dr-ok",
			"always-only",
			"opaque",
			"bad-kind",
			"other-session",
			"deny-cmd",
			"close-cmd",
		}
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("permission replies missing", function()
			for _, id in ipairs(ids) do
				if not fake.reply(id) then
					return false
				end
			end
			return true
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(fake.reply("dr-loc").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("dr-diff").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("dr-raw").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("dr-ok").result.outcome, { outcome = "selected", optionId = "allow-once" })
		expect.eq(fake.reply("always-only").result.outcome, { outcome = "selected", optionId = "r1" })
		expect.eq(fake.reply("opaque").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("bad-kind").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("other-session").error.code, -32000)
		expect.eq(fake.reply("deny-cmd").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(fake.reply("close-cmd").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(input_calls, 0)
		expect.eq(#prompts, 3)

		local aborted = start({
			early = { perm_ask("ab", { toolCallId = "tc-ab", kind = "execute", title = "abort-me" }) },
			hold = true,
		}, { mode = AUTO })
		expect.eq(aborted.delegate().error_code, "external_agent.cancelled")
		expect.eq(aborted.reply("ab").result.outcome, { outcome = "cancelled" })
		expect.truthy(aborted.frame("session/cancel"))

		local bad_req = start({
			early = { { id = "u1", method = "future/request", params = {} } },
			hold = true,
		}, { mode = AUTO })
		expect.eq(bad_req.delegate().error_code, "external_agent.protocol_error")
		expect.eq(bad_req.reply("u1").error.code, -32603)
	end)

	it("validates agent config errors with the agent id and field name, and caches versionless ACP probes", function()
		support.preload_modules("external-agents", MODULES)
		local config = require("external_agents.config")
		local cases = {
			{ agents = { foo = { command = "x" } }, match = "agents%.foo%.driver" },
			{ agents = { foo = { driver = "acp" } }, match = "agents%.foo%.command" },
			{ agents = { codex = { args = { "--bad" } } }, match = "agents%.codex%.args" },
			{ agents = { claude = { modes = { read_only = "plan" } } }, match = "agents%.claude%.modes" },
			{
				agents = { foo = { driver = "acp", command = "x", modes = { read_only = "  " } } },
				match = "agents%.foo%.modes%.read_only",
			},
		}
		for _, case in ipairs(cases) do
			local ok, err = pcall(config.agents, case)
			expect.falsy(ok)
			expect.match(tostring(err), case.match)
		end

		local versionless = start({ events = { text_chunk("ok") } }, { mode = AUTO })
		expect.eq(versionless.status(), "Fake ACP: Ready\n  Tool: delegate_acp\n  Command: " .. FAKE)
		expect.eq(versionless.status(), "Fake ACP: Ready\n  Tool: delegate_acp\n  Command: " .. FAKE)
		local init_count = 0
		for _, frame in ipairs(versionless.log("frame")) do
			if frame.method == "initialize" then
				init_count = init_count + 1
			end
		end
		expect.eq(init_count, 1)
	end)

	-- dsh subagent-acp.spec.ts:221, :596.
	it("scrubs ambient credentials and reaps process tree on unload", function()
		local key = "EXTERNAL_AGENTS_SPEC_API_KEY"
		local fake = start(
			{ env = { key, "CUSTOM_ACP_KEY" }, events = { text_chunk("ok") } },
			{ mode = AUTO, env = { CUSTOM_ACP_KEY = "explicit" } }
		)
		expect.falsy(fake.delegate().is_error)
		expect.eq(fake.log("env")[1], { CUSTOM_ACP_KEY = "explicit" })

		local held = start({
			early = { perm_ask("hold", { toolCallId = "tc-h", kind = "execute", title = "sleep" }) },
			hold = true,
			ignore_interrupt = true,
			ignore_term = true,
			grandchild = true,
		}, { mode = AUTO })
		local opened = false
		mare.ui.approve = function(opts)
			opened = true
			opts.cancel:wait()
			return nil
		end
		local task = mare.task.spawn(held.delegate)
		held.wait_until("dialog never opened", function()
			return opened
		end)
		held.host:dispose()
		expect.truthy(task:wait().is_error)
		expect.truthy(held.no_process())
	end)

	it("merges announced tool_call fields for read-only floor, deny_read, and permission dialogs", function()
		local secret_dir = temp_dir("ann-secret")
		local secret_file = secret_dir .. "/token"
		local prompts = {}
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			return "allow"
		end
		local ro = start({
			modes = { currentModeId = "default", availableModes = { { id = "plan" }, { id = "default" } } },
			early = {
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "tool_call",
							toolCallId = "tc-edit-ann",
							kind = "edit",
							title = "write file",
						},
					},
				},
				perm_ask("p-edit", { toolCallId = "tc-edit-ann", title = "apply" }),
				perm_ask("p-edit-down", { toolCallId = "tc-edit-ann", kind = "read", title = "looks like read" }),
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "tool_call",
							toolCallId = "tc-secret-ann",
							kind = "read",
							title = "read secret",
							locations = { { path = secret_file } },
						},
					},
				},
				perm_ask("p-secret", { toolCallId = "tc-secret-ann" }),
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "tool_call",
							toolCallId = "tc-cmd-ann",
							kind = "execute",
							title = "echo announced",
						},
					},
				},
				perm_ask("p-cmd", { toolCallId = "tc-cmd-ann" }),
				perm_ask("p-unknown", { toolCallId = "tc-never-announced" }),
			},
			events = { text_chunk("done") },
			hold = true,
		}, {
			policy = { level = READ_ONLY, deny_read = { secret_dir }, accept_partial = { "fs_deny_read" } },
			modes = { read_only = "plan" },
		})
		local task = mare.task.spawn(ro.delegate)
		ro.wait_until("announced permission replies missing", function()
			return ro.reply("p-edit")
				and ro.reply("p-edit-down")
				and ro.reply("p-secret")
				and ro.reply("p-cmd")
				and ro.reply("p-unknown")
		end)
		mare.fs.write(ro.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(ro.reply("p-edit").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("p-edit-down").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("p-secret").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(ro.reply("p-cmd").result.outcome, { outcome = "selected", optionId = "allow-once" })
		expect.eq(ro.reply("p-unknown").result.outcome, { outcome = "selected", optionId = "reject-once" })
		expect.eq(#prompts, 1)
		expect.eq(prompts[1].approval_arguments.command, "echo announced")
		expect.match(prompts[1].wait_title, "echo announced")
	end)

	it("separates text and thinking parts across tool calls and omits empty parts", function()
		local function thought_chunk(text)
			return {
				method = "session/update",
				params = {
					sessionId = "acp-session-1",
					update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = text } },
				},
			}
		end
		local function tool_event(id, title, status)
			return {
				method = "session/update",
				params = {
					sessionId = "acp-session-1",
					update = {
						sessionUpdate = status and "tool_call_update" or "tool_call",
						toolCallId = id,
						kind = "execute",
						title = title,
						status = status,
					},
				},
			}
		end
		local fake = start({
			early = {
				thought_chunk("First thought."),
				text_chunk("Let me look."),
				tool_event("c1", "ls"),
				text_chunk("   "),
				tool_event("c2", "cat x"),
				thought_chunk("Second thought."),
				text_chunk("The result "),
				tool_event("c1", "ls", "completed"),
				tool_event("c2", "cat x", "completed"),
				text_chunk("is 42."),
			},
			hold = true,
		}, { mode = AUTO })
		local updates = {}
		local expected_card = table.concat({
			"First thought.",
			"Let me look.",
			"$ ls · completed",
			"$ cat x · completed",
			"Second thought.",
			"The result is 42.",
		}, "\n")
		local task = mare.task.spawn(fake.delegate, { prompt = "inspect" }, {
			on_update = function(partial)
				updates[#updates + 1] = partial.output
			end,
		})
		fake.wait_until("separated activity lines never appeared", function()
			return updates[#updates] == expected_card
		end)
		mare.fs.write(fake.dir .. "/release", "")
		local result = task:wait()
		expect.falsy(result.is_error, tostring(result.content))
		expect.eq(result.details.final, "Let me look.\n\nThe result is 42.")
	end)
end)
