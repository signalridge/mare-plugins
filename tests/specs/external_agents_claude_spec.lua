-- external-agents Claude Code driver against a scripted `claude` CLI, in a real plugin host with
-- mare's own tool pipeline, permissions and session sandbox.
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local FAKE = mare.fs.realpath("tests/fixtures/external-agents/fake_claude.py")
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
local FILE_WRITE_TOOLS = { "Write", "Edit", "MultiEdit", "NotebookEdit" }
local temp_dirs = {}
local orig_ui = {
	approve = mare.ui.approve,
	input = mare.ui.input,
	questions = mare.ui.questions,
}

local function run(...)
	local argv = { ... }
	local status = mare.proc.spawn({ cmd = table.remove(argv, 1), args = argv }):wait()
	expect.truthy(status.success, "command failed")
end

local function temp_dir()
	local dir = ("%s/external-agents-claude-%s"):format(mare.env("TMPDIR") or "/tmp", mare.crypto.random_hex(6))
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

local function flag_values(argv, name)
	local out = {}
	for i, arg in ipairs(argv) do
		if arg == name and argv[i + 1] then
			out[#out + 1] = argv[i + 1]
		end
	end
	return out
end

local function has_flag(argv, name)
	for _, arg in ipairs(argv) do
		if arg == name then
			return true
		end
	end
	return false
end

local function can_use_tool(id, tool_name, input, extra)
	local req = { subtype = "can_use_tool", tool_name = tool_name, tool_use_id = "tu-" .. id, input = input }
	if extra then
		for k, v in pairs(extra) do
			req[k] = v
		end
	end
	return { type = "control_request", request_id = id, request = req }
end

local function start(scenario, opts)
	opts = opts or {}
	support.preload_modules("external-agents", MODULES)
	local dir = temp_dir()
	mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenario))
	local env = { FAKE_CLAUDE_DIR = dir }
	for name, value in pairs(opts.env or {}) do
		env[name] = value
	end
	local host = t.host({ builtins = BUILTINS })
	expect.settled(host)
	local fake = { host = host, dir = dir, session = host:get("session"), asked = 0 }
	fake.session:set_sandbox_mode(opts.policy or opts.mode or READ_ONLY)
	host:load(support.load_lua("plugins/external-agents/init.lua"), {
		agents = {
			codex = { enabled = false },
			gemini = { enabled = false },
			claude = {
				command = opts.command or FAKE,
				env = env,
				env_include = opts.env_include,
				model = opts.model,
				native_settings = opts.native_settings,
			},
		},
	})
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
	function fake.stream_argv()
		for _, argv in ipairs(fake.log("argv")) do
			if argv[1] == "-p" then
				return argv
			end
		end
	end
	function fake.frame(kind)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.type == kind then
				return frame
			end
		end
	end
	function fake.control_req(subtype)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.type == "control_request" and frame.request and frame.request.subtype == subtype then
				return frame
			end
		end
	end
	function fake.reply(id)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.type == "control_response" and frame.response and frame.response.request_id == id then
				return frame.response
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
			return host:get("tools"):execute({ id = "call", name = "delegate_claude", arguments = args }, execute_opts)
		end)
		expect.truthy(ended, "the delegation never ended")
		return result
	end
	function fake.play(next_scenario)
		mare.fs.write(dir .. "/scenario.json", mare.json.encode(next_scenario))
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

describe("external-agents (claude)", function()
	t.after_each(function()
		mare.ui.approve = orig_ui.approve
		mare.ui.input = orig_ui.input
		mare.ui.questions = orig_ui.questions
		for _, dir in ipairs(temp_dirs) do
			mare.fs.remove(dir, true)
		end
		temp_dirs = {}
	end)

	it("hands the task to Claude Code, skips keep_alive, and returns changed files and usage", function()
		local fake = start({
			events = {
				{ type = "keep_alive" },
				{ type = "system", subtype = "init", session_id = "claude-session-1" },
				{
					type = "assistant",
					uuid = "a1",
					session_id = "claude-session-1",
					message = {
						content = {
							{
								type = "tool_use",
								id = "tu-edit",
								name = "Edit",
								input = { file_path = mare.cwd .. "/src/a.lua" },
							},
						},
					},
				},
				{
					type = "user",
					session_id = "claude-session-1",
					message = {
						content = { { type = "tool_result", tool_use_id = "tu-edit", content = "ok" } },
					},
				},
				{
					type = "result",
					subtype = "success",
					is_error = false,
					session_id = "claude-session-1",
					result = "Fixed it.",
					usage = { input_tokens = 120, output_tokens = 30, cache_read_input_tokens = 50 },
				},
			},
		})
		local result = fake.delegate({ prompt = "fix a.lua" })
		expect.falsy(result.is_error, tostring(result.content))
		expect.match(
			result.content,
			"^Fixed it%.\n\n%[claude finished: completed · run ext%-%x+ · session claude%-session%-1 · changed: src/a%.lua%]$"
		)
		expect.eq(result.details.usage, { input = 120, output = 30, cached = 50 })
		expect.eq(fake.frame("user").message.content[1].text, "fix a.lua")
		expect.truthy(fake.control_req("initialize"))
	end)

	-- dim claude-code-driver.test.mjs:1535 (read-only settings, assertions :1658-1662).
	it("maps read-only, auto and full-access onto Claude flags, settings, denyWrite, denyRead and --add-dir", function()
		local extra = temp_dir()
		local secret_base = temp_dir()
		local secret = secret_base .. "/secret dir [v1]"
		mare.fs.mkdir(secret)
		local escaped_secret = "/" .. secret:gsub("([\\*?%[%]])", "\\%1")
		local expected_read_deny = {
			("Read(%s)"):format(escaped_secret),
			("Read(%s/**)"):format(escaped_secret),
		}
		local ro_expected_deny = {
			"Write",
			"Edit",
			"MultiEdit",
			"NotebookEdit",
			expected_read_deny[1],
			expected_read_deny[2],
		}
		mare.workspace.add(extra)
		local read_prompts = {}
		mare.ui.approve = function(opts)
			read_prompts[#read_prompts + 1] = opts
			return "deny"
		end
		local read_reqs = {
			can_use_tool("deny-read", "Read", { file_path = secret .. "/key.pem" }),
			can_use_tool("deny-grep", "Grep", { path = secret, pattern = "token" }),
			can_use_tool("deny-glob", "Glob", { path = secret, pattern = "*" }),
			can_use_tool("ok-read", "Read", { file_path = extra .. "/public.txt" }),
		}
		local ro = start({ early = read_reqs, hold = true }, {
			policy = { level = READ_ONLY, deny_read = { secret }, accept_partial = { "fs_deny_read" } },
			model = "claude-sonnet-4-6",
		})
		local task = mare.task.spawn(ro.delegate)
		ro.wait_until("read deny replies missing", function()
			return ro.reply("deny-read") and ro.reply("deny-grep") and ro.reply("deny-glob") and ro.reply("ok-read")
		end)
		mare.fs.write(ro.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(ro.reply("deny-read").response.behavior, "deny")
		expect.eq(ro.reply("deny-grep").response.behavior, "deny")
		expect.eq(ro.reply("deny-glob").response.behavior, "deny")
		expect.eq(ro.reply("ok-read").response.behavior, "deny")
		expect.eq(#read_prompts, 1)
		expect.eq(read_prompts[1].approval_arguments.file_path, extra .. "/public.txt")
		local ro_argv = ro.stream_argv()
		expect.eq(flag_value(ro_argv, "--setting-sources"), "user")
		expect.truthy(has_flag(ro_argv, "--strict-mcp-config"))
		expect.truthy(has_flag(ro_argv, "--disable-slash-commands"))
		expect.eq(flag_value(ro_argv, "--permission-prompt-tool"), "stdio")
		expect.eq(flag_value(ro_argv, "--permission-mode"), "default")
		expect.eq(flag_value(ro_argv, "--model"), "claude-sonnet-4-6")
		expect.eq(flag_values(ro_argv, "--add-dir"), { extra })
		expect.falsy(has_flag(ro_argv, "--allow-dangerously-skip-permissions"))
		local ro_settings = mare.json.decode(flag_value(ro_argv, "--settings"))
		expect.eq(ro_settings.permissions.deny, ro_expected_deny)
		expect.eq(ro_settings.sandbox.enabled, true)
		expect.eq(ro_settings.sandbox.autoAllowBashIfSandboxed, false)
		expect.eq(ro_settings.sandbox.allowUnsandboxedCommands, false)
		expect.eq(ro_settings.sandbox.failIfUnavailable, true)
		expect.eq(ro_settings.sandbox.filesystem.denyRead, { secret })
		local ro_dw = {}
		for _, path in ipairs(ro_settings.sandbox.filesystem.denyWrite) do
			ro_dw[path] = true
		end
		expect.truthy(ro_dw[mare.fs.realpath(mare.cwd)])
		expect.truthy(ro_dw[extra])

		local ro_plain = start({}, { mode = READ_ONLY })
		expect.falsy(ro_plain.delegate().is_error)
		local ro_plain_settings = mare.json.decode(flag_value(ro_plain.stream_argv(), "--settings"))
		expect.eq(ro_plain_settings.permissions.deny, FILE_WRITE_TOOLS)

		local auto = start({}, {
			policy = {
				level = AUTO,
				writable = { extra },
				deny_read = { secret },
				accept_partial = { "fs_deny_read" },
			},
		})
		expect.falsy(auto.delegate().is_error)
		local auto_argv = auto.stream_argv()
		expect.eq(flag_value(auto_argv, "--permission-mode"), "default")
		expect.eq(flag_values(auto_argv, "--add-dir"), { extra })
		local auto_settings = mare.json.decode(flag_value(auto_argv, "--settings"))
		expect.eq(auto_settings.permissions.deny, expected_read_deny)
		expect.eq(auto_settings.sandbox.enabled, true)
		expect.eq(auto_settings.sandbox.autoAllowBashIfSandboxed, true)
		expect.eq(auto_settings.sandbox.allowUnsandboxedCommands, false)
		expect.eq(auto_settings.sandbox.failIfUnavailable, true)
		expect.eq(auto_settings.sandbox.filesystem.denyRead, { secret })
		local auto_dw = {}
		for _, path in ipairs(auto_settings.sandbox.filesystem.denyWrite) do
			auto_dw[path] = true
		end
		local cwd_real = mare.fs.realpath(mare.cwd)
		for _, dir in ipairs({ cwd_real, extra }) do
			for _, seg in ipairs({ ".git", ".mare", ".agents", ".claude" }) do
				expect.truthy(auto_dw[dir .. "/" .. seg], dir .. "/" .. seg)
			end
		end

		local auto_plain = start({}, { mode = AUTO })
		expect.falsy(auto_plain.delegate().is_error)
		local auto_plain_settings = mare.json.decode(flag_value(auto_plain.stream_argv(), "--settings"))
		expect.eq(auto_plain_settings.permissions.deny, nil)

		local full = start({}, { mode = FULL })
		expect.falsy(full.delegate().is_error)
		local full_argv = full.stream_argv()
		expect.eq(flag_value(full_argv, "--permission-mode"), "bypassPermissions")
		expect.truthy(has_flag(full_argv, "--allow-dangerously-skip-permissions"))
		expect.falsy(has_flag(full_argv, "--settings"))

		local native = start({}, { mode = AUTO, native_settings = true })
		expect.falsy(native.delegate().is_error)
		local native_argv = native.stream_argv()
		expect.falsy(has_flag(native_argv, "--setting-sources"))
		expect.falsy(has_flag(native_argv, "--strict-mcp-config"))
		expect.truthy(has_flag(native_argv, "--settings"))
		mare.workspace.remove(extra)
	end)

	-- dim claude-code-driver.test.mjs:1535 (workspace-write half :1538-1640), plus .mare and .agents.
	it("enforces auto-allow write boundaries and strips dangerouslyDisableSandbox", function()
		local workspace = temp_dir()
		local outside = temp_dir()
		mare.fs.mkdir(workspace .. "/.git")
		mare.fs.mkdir(workspace .. "/.claude")
		mare.fs.mkdir(workspace .. "/.mare")
		mare.fs.mkdir(workspace .. "/.agents")
		mare.fs.write(outside .. "/secret.txt", "secret")
		run("ln", "-s", outside, workspace .. "/link-dir")
		run("ln", "-s", outside .. "/missing-target.txt", workspace .. "/dangling.txt")
		mare.workspace.add(workspace)

		local prompts = {}
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			if opts.tool == "Claude Code · command" then
				return "allow"
			end
			if opts.approval_arguments.file_path == outside .. "/approved.txt" then
				return "allow"
			end
			return "deny"
		end
		mare.ui.input = function()
			return "outside denied"
		end

		local ro_reqs = {
			can_use_tool("ro-write", "Write", { file_path = workspace .. "/inside.txt", content = "no" }),
			can_use_tool("ro-bash", "Bash", { command = "echo hi", dangerouslyDisableSandbox = true }),
		}
		local ro = start({ early = ro_reqs, hold = true }, { mode = READ_ONLY })
		local task = mare.task.spawn(ro.delegate, { cwd = workspace })
		ro.wait_until("read-only replies missing", function()
			return ro.reply("ro-write") and ro.reply("ro-bash")
		end)
		mare.fs.write(ro.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(#prompts, 1)
		expect.eq(ro.reply("ro-write").response.behavior, "deny")
		expect.eq(ro.reply("ro-bash").response.behavior, "allow")
		expect.eq(ro.reply("ro-bash").response.updatedInput.dangerouslyDisableSandbox, nil)
		expect.eq(ro.reply("ro-bash").response.updatedInput.command, "echo hi")

		prompts = {}
		local ws_reqs = {
			can_use_tool("ws-inside", "Write", { file_path = workspace .. "/src/new.txt", content = "ok" }),
			can_use_tool("ws-rel", "Write", { file_path = "rel/new.txt", content = "ok" }),
			can_use_tool("ws-outside", "Write", { file_path = outside .. "/blocked.txt", content = "no" }),
			can_use_tool(
				"ws-dotdot",
				"Write",
				{ file_path = workspace .. "/../" .. outside:match("[^/]+$") .. "/dotdot.txt", content = "no" }
			),
			can_use_tool("ws-symlink", "Write", { file_path = workspace .. "/link-dir/escape.txt", content = "no" }),
			can_use_tool("ws-dangling", "Write", { file_path = workspace .. "/dangling.txt", content = "no" }),
			can_use_tool("ws-git", "Edit", { file_path = workspace .. "/.GIT/config" }),
			can_use_tool("ws-claude", "Write", { file_path = workspace .. "/.claude/settings.json" }),
			can_use_tool("ws-mare", "Write", { file_path = workspace .. "/.mare/init.lua" }),
			can_use_tool("ws-agents", "Write", { file_path = workspace .. "/.agents/skills/x.md" }),
			can_use_tool(
				"ws-blocked",
				"Write",
				{ file_path = workspace .. "/ok.txt" },
				{ blocked_path = workspace .. "/.mare/x" }
			),
			can_use_tool("ws-root", "Write", { file_path = workspace }),
			can_use_tool("ws-approved", "Write", { file_path = outside .. "/approved.txt", content = "yes" }),
			can_use_tool("ws-bash", "Bash", { command = "echo auto", dangerouslyDisableSandbox = true }),
		}
		local ws_ids = {
			"ws-inside",
			"ws-rel",
			"ws-outside",
			"ws-dotdot",
			"ws-symlink",
			"ws-dangling",
			"ws-git",
			"ws-claude",
			"ws-mare",
			"ws-agents",
			"ws-blocked",
			"ws-root",
			"ws-approved",
			"ws-bash",
		}
		local ws = start({ early = ws_reqs, hold = true }, {
			policy = {
				level = AUTO,
				writable = { workspace },
				exclude_tmpdir_env_var = true,
				exclude_slash_tmp = true,
			},
		})
		task = mare.task.spawn(ws.delegate, { cwd = workspace })
		ws.wait_until("workspace-write replies missing", function()
			for _, id in ipairs(ws_ids) do
				if not ws.reply(id) then
					return false
				end
			end
			return true
		end)
		mare.fs.write(ws.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		expect.eq(ws.reply("ws-inside").response.behavior, "allow")
		expect.eq(ws.reply("ws-rel").response.behavior, "allow")
		expect.eq(ws.reply("ws-outside").response.behavior, "deny")
		expect.eq(ws.reply("ws-dotdot").response.behavior, "deny")
		expect.eq(ws.reply("ws-symlink").response.behavior, "deny")
		expect.eq(ws.reply("ws-dangling").response.behavior, "deny")
		expect.eq(ws.reply("ws-git").response.behavior, "deny")
		expect.eq(ws.reply("ws-claude").response.behavior, "deny")
		expect.eq(ws.reply("ws-mare").response.behavior, "deny")
		expect.eq(ws.reply("ws-agents").response.behavior, "deny")
		expect.eq(ws.reply("ws-blocked").response.behavior, "deny")
		expect.eq(ws.reply("ws-root").response.behavior, "deny")
		expect.eq(ws.reply("ws-approved").response.behavior, "allow")
		expect.eq(ws.reply("ws-bash").response.behavior, "allow")
		expect.eq(ws.reply("ws-bash").response.updatedInput.dangerouslyDisableSandbox, nil)
		expect.eq(#prompts, 12)
		mare.workspace.remove(workspace)
	end)

	-- dim claude-code-driver.test.mjs:1490.
	it("isolates subagent frames and other sessions from the answer and fails closed on session switch", function()
		local fake = start({
			session_id = "claude-main-1",
			events = {
				{ type = "system", subtype = "init", session_id = "claude-main-1" },
				{
					type = "assistant",
					uuid = "main-1",
					session_id = "claude-main-1",
					message = { content = { { type = "text", text = "top-level result" } } },
				},
				{
					type = "assistant",
					uuid = "sub-1",
					session_id = "claude-main-1",
					parent_tool_use_id = "tu-sub",
					message = {
						content = {
							{ type = "text", text = "subagent text" },
							{
								type = "tool_use",
								id = "tu-sub-edit",
								name = "Edit",
								input = { file_path = mare.cwd .. "/subagent.lua" },
							},
						},
					},
				},
				{
					type = "user",
					session_id = "claude-main-1",
					parent_tool_use_id = "tu-sub",
					message = {
						content = { { type = "tool_result", tool_use_id = "tu-sub-edit", content = "ok" } },
					},
				},
				{
					type = "assistant",
					uuid = "other-1",
					session_id = "claude-other",
					message = { content = { { type = "text", text = "other session text" } } },
				},
				{
					type = "result",
					subtype = "success",
					is_error = false,
					session_id = "claude-main-1",
					result = "",
				},
			},
		})
		local result = fake.delegate()
		expect.falsy(result.is_error, tostring(result.content))
		expect.eq(result.content:match("^(.-)\n\n%["), "top-level result")
		expect.eq(#result.details.changed, 0)

		local switched = start({
			session_id = "claude-main-1",
			events = {
				{ type = "system", subtype = "init", session_id = "claude-main-1" },
				{
					type = "result",
					subtype = "success",
					is_error = false,
					session_id = "claude-hijack",
					result = "wrong",
				},
			},
		})
		expect.eq(switched.delegate().error_code, "external_agent.process_failed")
	end)

	-- dim claude-code-driver.test.mjs:1121, :1185, :1452.
	it("fails closed on opaque approvals, unsupported control subtypes, secret questions, and broken stdin", function()
		local seen_approvals, seen_questions = {}, {}
		mare.ui.approve = function(opts)
			seen_approvals[#seen_approvals + 1] = opts
			return "allow"
		end
		mare.ui.questions = function(opts)
			seen_questions[#seen_questions + 1] = opts
			return { answers = { env = { selected = { "Staging" } } } }
		end
		local fake = start({
			early = {
				can_use_tool("missing-cmd", "Bash", {}),
				can_use_tool("opaque", "CustomTool", {}),
				can_use_tool("q-secret", "AskUserQuestion", {
					questions = { { id = "tok", question = "API key?", isSecret = true } },
				}),
				can_use_tool("q-ok", "AskUserQuestion", {
					questions = {
						{
							id = "env",
							header = "Env",
							question = "Which env?",
							options = { { label = "Staging" }, { label = "Prod" } },
						},
					},
				}),
			},
			hold = true,
		}, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("replies missing", function()
			return fake.reply("missing-cmd") and fake.reply("opaque") and fake.reply("q-secret") and fake.reply("q-ok")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(#seen_approvals, 0)
		expect.eq(#seen_questions, 1)
		expect.eq(fake.reply("missing-cmd").response.behavior, "deny")
		expect.eq(fake.reply("opaque").response.behavior, "deny")
		expect.eq(fake.reply("q-secret").response.behavior, "deny")
		expect.eq(fake.reply("q-ok").response.behavior, "allow")
		expect.eq(fake.reply("q-ok").response.updatedInput.answers, { ["Which env?"] = "Staging" })

		local bad_ctrl = start({
			early = { { type = "control_request", request_id = "bad", request = { subtype = "future_hook" } } },
			hold = true,
		})
		expect.eq(bad_ctrl.delegate().error_code, "external_agent.protocol_error")
		expect.eq(bad_ctrl.reply("bad").subtype, "error")

		local broken = start({ close_stdin = true })
		expect.eq(broken.delegate().error_code, "external_agent.process_failed")
	end)

	it("supports abort, deny reason, control_cancel_request, and approval_policy never", function()
		mare.ui.approve = function()
			return "deny"
		end
		mare.ui.input = function()
			return "use a safer command"
		end
		local denied = start(
			{ early = { can_use_tool("d1", "Bash", { command = "rm x" }) }, hold = true },
			{ mode = AUTO }
		)
		local task = mare.task.spawn(denied.delegate)
		denied.wait_until("deny reply missing", function()
			return denied.reply("d1")
		end)
		mare.fs.write(denied.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(denied.reply("d1").response.behavior, "deny")
		expect.match(denied.reply("d1").response.message, "use a safer command")

		mare.ui.approve = function()
			return "abort"
		end
		local aborted = start(
			{ early = { can_use_tool("a1", "Bash", { command = "rm y" }) }, hold = true },
			{ mode = AUTO }
		)
		expect.eq(aborted.delegate().error_code, "external_agent.cancelled")
		expect.eq(aborted.reply("a1").response.behavior, "deny")
		expect.eq(aborted.reply("a1").response.interrupt, true)

		local opened, closed = false, false
		mare.ui.approve = function(opts)
			opened = true
			opts.cancel:wait()
			closed = true
			return nil
		end
		local cancelled = start(
			{ early = { can_use_tool("c1", "Bash", { command = "echo wait" }) }, hold = true },
			{ mode = AUTO }
		)
		task = mare.task.spawn(cancelled.delegate)
		cancelled.wait_until("dialog did not open", function()
			return opened
		end)
		mare.fs.write(cancelled.dir .. "/cancel", mare.json.encode({ "c1" }))
		cancelled.wait_until("dialog did not close on control_cancel_request", function()
			return closed
		end)
		expect.falsy(cancelled.reply("c1"))
		mare.fs.write(cancelled.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		local dialogs = 0
		mare.ui.approve = function()
			dialogs = dialogs + 1
			return "allow"
		end
		local headless = start(
			{ early = { can_use_tool("h1", "Bash", { command = "echo no" }) }, hold = true },
			{ mode = AUTO }
		)
		headless.host:get("permissions"):add_rules({ { tool = "delegate_claude", decision = "allow" } })
		headless.host:get("approvals"):set("never")
		task = mare.task.spawn(headless.delegate)
		headless.wait_until("headless reply missing", function()
			return headless.reply("h1")
		end)
		mare.fs.write(headless.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(dialogs, 0)
		expect.eq(headless.reply("h1").response.behavior, "deny")
	end)

	-- dim claude-code-driver.test.mjs:998.
	it("probes version and sign-in status, and reaps the tree on narrowing or unload", function()
		local old = start({ version = "2.1.313 (Claude Code)" })
		expect.eq(old.delegate().error_code, "external_agent.unsupported")
		expect.falsy(old.stream_argv())

		local logged_out = start({ auth = { loggedIn = false } })
		expect.eq(logged_out.delegate().error_code, "external_agent.auth_required")
		expect.falsy(logged_out.stream_argv())

		local bad_ver = start({ version_exit = 2 })
		expect.eq(bad_ver.delegate().error_code, "external_agent.misconfigured")

		local fake = start({
			early = { can_use_tool("hold", "Bash", { command = "sleep 1" }) },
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
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("dialog never opened", function()
			return opened
		end)
		fake.session:set_sandbox_mode(READ_ONLY)
		expect.eq(task:wait().error_code, "external_agent.permissions_changed")
		expect.truthy(fake.control_req("interrupt"))
		expect.truthy(fake.no_process())

		expect.match(fake.status(), "Claude Code: Ready · 2%.1%.352")
	end)
end)
