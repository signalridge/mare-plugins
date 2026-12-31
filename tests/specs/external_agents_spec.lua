-- external-agents against a scripted `codex` CLI, in a real plugin host with mare's own tool pipeline,
-- permissions and session sandbox.
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local FAKE = mare.fs.realpath("tests/fixtures/external-agents/fake_codex.py")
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
local orig_register_snapshot = mare.approvals.register_snapshot

local function message(text, phase, turn, thread)
	return {
		method = "item/completed",
		params = {
			threadId = thread or "thread-1",
			turnId = turn or "turn-1",
			item = { type = "agentMessage", id = "item", text = text, phase = phase },
		},
	}
end

local function completed(turn, thread)
	return {
		method = "turn/completed",
		params = { threadId = thread or "thread-1", turn = { id = turn or "turn-1", status = "completed" } },
	}
end

local function run(...)
	local argv = { ... }
	local status = mare.proc.spawn({ cmd = table.remove(argv, 1), args = argv }):wait()
	expect.truthy(status.success, "command failed")
end

local function temp_dir()
	local dir = ("%s/external-agents-%s"):format(mare.env("TMPDIR") or "/tmp", mare.crypto.random_hex(6))
	mare.fs.mkdir(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return mare.fs.realpath(dir)
end

local ASK = {
	id = "ask",
	method = "item/commandExecution/requestApproval",
	params = { threadId = "thread-1", turnId = "turn-1", availableDecisions = { "accept", "decline" } },
}

-- One host with the plugin loaded and the fake CLI configured as `codex`.
local function start(scenario, opts)
	opts = opts or {}
	support.preload_modules("external-agents", MODULES)
	local dir = temp_dir()
	mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenario))
	local env = { FAKE_CODEX_DIR = dir }
	for name, value in pairs(opts.env or {}) do
		env[name] = value
	end
	local host = t.host({ builtins = BUILTINS })
	expect.settled(host)
	local fake = { host = host, dir = dir, session = host:get("session"), asked = 0 }
	fake.session:set_sandbox_mode(opts.mode or READ_ONLY)
	host:load(support.load_lua("plugins/external-agents/init.lua"), {
		agents = {
			codex = { command = opts.command or FAKE, env = env, env_include = opts.env_include },
			claude = { enabled = false },
			gemini = { enabled = false },
			absent = opts.absent,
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
	function fake.frame(method)
		for _, frame in ipairs(fake.log("frame")) do
			if frame.method == method then
				return frame
			end
		end
	end
	-- What mare answered to the server request `id` (defaults to "ask").
	function fake.reply(id)
		local target = id or "ask"
		for _, frame in ipairs(fake.log("frame")) do
			if frame.id == target then
				return frame
			end
		end
	end
	function fake.reply_index(id)
		for i, frame in ipairs(fake.log("frame")) do
			if frame.id == id then
				return i
			end
		end
	end
	function fake.frame_index(method)
		for i, frame in ipairs(fake.log("frame")) do
			if frame.method == method then
				return i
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
			fake.log_when_asked = #fake.log()
			return { decision = "allow" }
		end
		local ended, result = mare.task.timeout(30000, function()
			return host:get("tools"):execute({ id = "call", name = "delegate_codex", arguments = args }, execute_opts)
		end)
		expect.truthy(ended, "the delegation never ended")
		return result
	end
	-- A delegation whose turn is running: mare can only answer `ask` once it knows the turn.
	function fake.start_turn(execute_opts)
		local task = mare.task.spawn(fake.delegate, nil, execute_opts)
		fake.wait_until("the turn never started", fake.reply)
		return task
	end
	function fake.play(next_scenario)
		mare.fs.write(dir .. "/scenario.json", mare.json.encode(next_scenario))
	end
	function fake.status()
		return host:get("commands"):run("/external-agents").result
	end
	-- Every process the CLI logged, itself included.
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

local function answers(scenario, expected, opts)
	local result = start(scenario, opts).delegate()
	expect.falsy(result.is_error, tostring(result.content))
	expect.eq(result.content:match("^(.-)\n\n%["), expected)
end

local function fails(scenario, code, opts)
	local result = start(scenario, opts).delegate()
	expect.truthy(result.is_error)
	expect.eq(result.error_code, "external_agent." .. code)
	return result
end

describe("external-agents", function()
	t.after_each(function()
		mare.ui.approve = orig_ui.approve
		mare.ui.input = orig_ui.input
		mare.ui.questions = orig_ui.questions
		mare.approvals.register_snapshot = orig_register_snapshot
		for _, dir in ipairs(temp_dirs) do
			mare.fs.remove(dir, true)
		end
		temp_dirs = {}
	end)

	-- dsh subagent-codex.spec.ts:736 (sends the fixed handshake, thread, and turn payloads).
	it("hands the task to Codex and returns its answer with what changed", function()
		local fake = start({
			events = {
				{
					method = "item/completed",
					params = {
						threadId = "thread-1",
						turnId = "turn-1",
						item = {
							type = "fileChange",
							status = "completed",
							changes = { { path = mare.cwd .. "/src/a.rs" }, { path = "/elsewhere/b.rs" } },
						},
					},
				},
				message("All done.", "final_answer"),
				completed(),
			},
		})
		local result = fake.delegate({ prompt = "fix the test" })
		expect.match(
			result.content,
			"^All done%.\n\n%[codex finished: completed · run ext%-%x+ · session thread%-1 · changed: src/a%.rs, /elsewhere/b%.rs%]$"
		)
		expect.eq(fake.frame("turn/start").params.input[1].text, "fix the test")
	end)

	-- dsh subagent-codex.spec.ts:800-878 (nullable phase, ranking of final and partial answers).
	it("prefers a final answer, then a partial one, then text without a phase", function()
		answers({
			events = {
				message("final", "final_answer"),
				message("partial", "partial_answer"),
				message("plain"),
				message("thinking", "commentary"),
				completed(),
			},
		}, "final")
		answers({ events = { message("partial", "partial_answer"), message("plain"), completed() } }, "partial")
		answers({ events = { message("first"), message("last"), completed() } }, "last")
	end)

	-- dsh subagent-codex.spec.ts:1008 (fails closed for empty output, malformed messages).
	it("fails a run that ends without an answer or with a malformed message", function()
		fails({ events = { message("only thinking", "commentary"), completed() } }, "process_failed")
		fails({ events = { message(" \n", "final_answer"), completed() } }, "process_failed")
		fails({ events = { message(nil, "final_answer"), completed() } }, "protocol_error")
		fails({ events = { message("text", "future_phase"), completed() } }, "protocol_error")
	end)

	-- dsh subagent-codex.spec.ts:1451; dim codex-driver.test.mjs:1277.
	it("keeps messages that overtake the turn/start response and ignores other threads and turns", function()
		answers({
			early = { message("early", "partial_answer"), message("other", "final_answer", "turn-9", "thread-9") },
			events = {
				message("wrong turn", "final_answer", "turn-2"),
				completed("turn-2"),
				completed("turn-1", "thread-2"),
				completed(),
			},
		}, "early")
	end)

	-- dsh subagent-codex.spec.ts:1352, :1403.
	it("fails a run whose early messages name another turn", function()
		fails({ early = { message("wrong", "final_answer", "turn-early") } }, "protocol_error")
	end)

	-- dsh subagent-codex.spec.ts:1303.
	it("answers an unknown or misdirected server request with an error and fails the run", function()
		for _, request in ipairs({
			{ method = "future/request", params = { threadId = "thread-1", turnId = "turn-1" } },
			{
				method = "item/commandExecution/requestApproval",
				params = { threadId = "thread-1", turnId = "turn-1", availableDecisions = { "accept" } },
			},
			{ method = "item/fileChange/requestApproval", params = { threadId = "thread-2", turnId = "turn-1" } },
			{ method = "item/fileChange/requestApproval", params = { threadId = "thread-1", turnId = "turn-2" } },
		}) do
			request.id = "ask"
			local fake = start({ events = { request } })
			expect.eq(fake.delegate().error_code, "external_agent.protocol_error")
			expect.eq(fake.reply().error.code, -32603)
		end
	end)

	it("refuses an approval request without ending the run", function()
		local fake = start({ early = { ASK }, hold = true })
		local task = fake.start_turn()
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(fake.reply().result.decision, "decline")
	end)

	-- dim codex-driver.test.mjs:853.
	it("reports a CLI that is missing, broken, too old or signed out", function()
		local dir = temp_dir()
		run("cp", FAKE, dir .. "/codex")
		local removed = start({}, { command = dir .. "/codex" })
		mare.fs.remove(dir .. "/codex")
		expect.eq(removed.delegate().error_code, "external_agent.not_installed")
		fails({ version_exit = 2 }, "misconfigured")
		fails({ account = { requiresOpenaiAuth = true } }, "auth_required")

		-- It would silently ignore `disableImplicitProjectTrust` and trust the project.
		local old = start({ version = "codex-cli 0.180.0" })
		expect.eq(old.delegate().error_code, "external_agent.unsupported")
		expect.falsy(old.frame("thread/start"))
	end)

	it("finds a relative command from mare's directory, not from the delegation's cwd", function()
		local fake = start({}, { command = "tests/fixtures/external-agents/fake_codex.py" })
		local result = fake.delegate({ cwd = "tests" })
		expect.falsy(result.is_error, tostring(result.content))
	end)

	-- dim codex-driver.test.mjs:1242.
	it("fails the run when Codex stops reading or exits, and can delegate again", function()
		local fake = start({ close_stdin = true })
		local broken = fake.delegate()
		expect.eq(broken.error_code, "external_agent.process_failed")
		expect.match(broken.content, "stopped accepting input")

		fake.play({ exit_on_thread = true })
		local exited = fake.delegate()
		expect.eq(exited.error_code, "external_agent.process_failed")
		expect.match(exited.content, "exited with code 7")

		fake.play({})
		expect.falsy(fake.delegate().is_error)
	end)

	-- The fake writes its log next to its scenario, which mare's read-only sandbox forbids.
	it("starts Codex outside mare's sandbox even from a read-only session", function()
		local fake = start({}, { mode = READ_ONLY })
		expect.falsy(fake.delegate().is_error)
		expect.truthy(fake.frame("account/read"))
	end)

	-- Shape from dim claude-code-driver.test.mjs:1535.
	it("never gives Codex more than a read-only session has", function()
		local fake = start({}, { mode = READ_ONLY })
		fake.delegate()
		local thread = fake.frame("thread/start").params
		expect.eq(thread.sandbox, "read-only")
		expect.eq(thread.approvalPolicy, "on-request")
		expect.eq(thread.approvalsReviewer, "user")
		expect.eq(thread.disableImplicitProjectTrust, true)
		expect.eq(thread.sandboxPolicy, nil)
		local turn = fake.frame("turn/start").params
		expect.eq(turn.sandboxPolicy, { type = "readOnly", networkAccess = false })
		expect.eq(turn.approvalPolicy, "on-request")
		expect.eq(turn.approvalsReviewer, "user")

		local auto = start({}, { mode = AUTO })
		auto.delegate()
		expect.eq(auto.frame("thread/start").params.approvalPolicy, "on-request")
		expect.eq(auto.frame("turn/start").params.approvalPolicy, "on-request")

		local full = start({}, { mode = FULL })
		full.delegate()
		expect.eq(full.frame("thread/start").params.approvalPolicy, "never")
		expect.eq(full.frame("turn/start").params.approvalPolicy, "never")
	end)

	it("tells the user to decide about project trust instead of trusting the project", function()
		local result = fails({
			thread_error = { code = -32600, message = "thread start would implicitly trust the project /repo" },
		}, "misconfigured")
		expect.match(result.content, "has not trusted this project")
	end)

	it("refuses a cwd outside the workspace or protected by mare, before anything starts", function()
		local workspace = temp_dir()
		run("ln", "-s", "/", workspace .. "/out")
		mare.workspace.add(workspace)
		local fake = start({}, { mode = READ_ONLY })
		for _, cwd in ipairs({ "/", "~", workspace .. "/out" }) do
			expect.eq(fake.delegate({ cwd = cwd }).error_code, "invalid_arguments", cwd)
		end
		-- Codex makes its cwd writable under auto, protected or not.
		fake.session:set_sandbox_mode(AUTO)
		expect.eq(fake.delegate({ cwd = mare.cwd .. "/.git" }).error_code, "invalid_arguments")
		expect.eq(#fake.log(), 0)
		expect.falsy(fake.delegate({ cwd = workspace }).is_error)
		mare.workspace.remove(workspace)
	end)

	it("stops a run when permissions narrow, not when they widen", function()
		local fake = start({ events = { ASK } }, { mode = AUTO })
		local task = fake.start_turn()
		fake.session:set_sandbox_mode(READ_ONLY)
		expect.eq(task:wait().error_code, "external_agent.permissions_changed")
		expect.eq(fake.frame("turn/interrupt").params, { threadId = "thread-1", turnId = "turn-1" })

		fake = start({ early = { ASK }, hold = true }, { mode = AUTO })
		task = fake.start_turn()
		fake.session:set_sandbox_mode(FULL)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.falsy(fake.frame("turn/interrupt"))
	end)

	-- dim codex-driver.test.mjs:1044; dsh subagent-acp.spec.ts:596.
	it("interrupts the turn and ends the whole process tree on cancel", function()
		local fake = start({ events = { ASK }, grandchild = true })
		local cancel = mare.task.token()
		local task = fake.start_turn({ cancel = cancel })
		cancel:cancel()
		expect.truthy(task:wait().is_error)
		-- The pipeline may answer a cancelled call before the supervisor has ended Codex.
		fake.wait_until("a delegated process is still alive", fake.no_process)
		expect.truthy(fake.frame("turn/interrupt"))
	end)

	-- dsh subagent-acp.spec.ts:278-304 (EOF, terminate and kill tiers).
	it("ends a CLI that ignores the interrupt, end of input or SIGTERM", function()
		local finished = start({ ignore_eof = true, grandchild = true })
		expect.falsy(finished.delegate().is_error)
		expect.truthy(finished.no_process())

		local stubborn = start(
			{ events = { ASK }, ignore_interrupt = true, ignore_term = true, grandchild = true },
			{ mode = AUTO }
		)
		local task = stubborn.start_turn()
		stubborn.session:set_sandbox_mode(READ_ONLY)
		expect.eq(task:wait().error_code, "external_agent.permissions_changed")
		expect.truthy(stubborn.no_process())
	end)

	it("leaves no process behind when the plugin unloads", function()
		local fake = start({ events = { ASK }, ignore_interrupt = true, ignore_term = true, grandchild = true })
		fake.start_turn()
		fake.host:dispose()
		expect.truthy(fake.no_process())
	end)

	-- dsh subagent-acp.spec.ts:221. tests/run-specs.sh exports the ambient key.
	it("keeps mare's credentials from Codex unless the config passes them", function()
		local key = "EXTERNAL_AGENTS_SPEC_API_KEY"
		local fake = start({ env = { key, "OPENAI_API_KEY" } }, { env = { OPENAI_API_KEY = "explicit" } })
		fake.delegate()
		expect.eq(fake.log("env")[1], { OPENAI_API_KEY = "explicit" })

		fake = start({ env = { key } }, { env_include = { key } })
		fake.delegate()
		expect.eq(fake.log("env")[1], { [key] = "ambient" })
	end)

	-- dim codex-driver.test.mjs:896 (streams progress), :1277 (only of the accepted turn).
	it("shows what Codex is doing while it runs, in few updates", function()
		local function event(method, params, thread)
			params.threadId, params.turnId = thread or "thread-1", "turn-1"
			return { method = method, params = params }
		end
		local function command(method, id, line, exit_code)
			local item = { type = "commandExecution", id = id, command = line, exitCode = exit_code }
			return event(method, { item = item })
		end
		local function text(delta, thread)
			return event("item/agentMessage/delta", { itemId = "message", delta = delta }, thread)
		end
		local change = { type = "fileChange", status = "completed", changes = { { path = mare.cwd .. "/src/a.rs" } } }
		local events = {
			event("item/reasoning/summaryTextDelta", { itemId = "r", summaryIndex = 0, delta = "Looking at " }),
			command("item/started", "c1", "/bin/bash -lc 'cargo test'"),
			event("item/reasoning/summaryTextDelta", { itemId = "r", summaryIndex = 0, delta = "the test" }),
			command("item/started", "c2", "python3 -c 'print(1)'"),
			command("item/completed", "c1", "/bin/bash -lc 'cargo test'", 101),
			event("item/completed", { item = change }),
			text("not this thread", "thread-2"),
			text("Fixed it.\n\nTests "),
		}
		-- Spread over a second: only the interval between updates can merge these.
		local deltas = {}
		for i = 1, 200 do
			deltas[i] = text(".")
		end
		local fake = start({ early = events, paced = deltas, hold = true })
		local updates = {}
		local task = mare.task.spawn(fake.delegate, nil, {
			on_update = function(partial)
				updates[#updates + 1] = partial.output
			end,
		})
		fake.wait_until("the last activity never showed", function()
			return updates[#updates]
				== table.concat({
					"Looking at the test",
					"$ cargo test · exit 101",
					"$ python3 -c 'print(1)'",
					"✎ src/a.rs",
					"Fixed it.",
					"Tests " .. ("."):rep(200),
				}, "\n")
		end)
		expect.truthy(#updates < 100, ("%d updates"):format(#updates))
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
	end)

	it("reports each agent's state, checking a working CLI again only after a failed run", function()
		local fake = start({}, { absent = { driver = "codex", command = "no-such-agent-cli" } })
		local function checks()
			local count = 0
			for _, argv in ipairs(fake.log("argv")) do
				count = count + (argv[1] == "--version" and 1 or 0)
			end
			return count
		end
		expect.match(fake.status(), "absent: Not installed.*Codex: Ready · 0%.181%.0")
		expect.falsy(fake.host:get("tools"):get("delegate_absent"))
		fake.status()
		expect.falsy(fake.delegate().is_error)
		expect.eq(checks(), 1)
		expect.truthy(fake.no_process())

		fake.play({ exit_on_thread = true, account = { requiresOpenaiAuth = true } })
		expect.truthy(fake.delegate().is_error)
		expect.match(fake.status(), "Codex: Sign%-in needed\n  .*codex login")
		expect.eq(checks(), 2)
	end)

	it("asks once under auto, before Codex starts", function()
		local fake = start({}, { mode = AUTO })
		expect.falsy(fake.delegate().is_error)
		expect.eq(fake.asked, 1)
		expect.eq(fake.log_when_asked, 0)
	end)

	-- dim claude-code-driver.test.mjs:1121, gemini-cli-driver.test.mjs:883.
	it("bridges approvals as single-use decisions and never grants session or amendments", function()
		local calls = {}
		local by_cmd = {
			["cargo test 1"] = "allow",
			["cargo test 2"] = "deny",
			["cargo test 4"] = "allow_session",
			["cargo test 5"] = "allow_amend",
		}
		mare.ui.approve = function(opts)
			calls[#calls + 1] = opts
			return by_cmd[opts.approval_arguments.command] or "allow"
		end
		mare.ui.input = function()
			return nil
		end
		local offered = { "accept", "acceptForSession", "acceptWithExecpolicyAmendment", "decline", "cancel" }
		local function cmd_ask(id, command)
			return {
				id = id,
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					command = command,
					cwd = mare.cwd,
					availableDecisions = offered,
				},
			}
		end
		local perm_ask = {
			id = "perm-1",
			method = "item/permissions/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				cwd = mare.cwd,
				permissions = { network = { enabled = true }, fileSystem = { write = { "/tmp/out" } } },
			},
		}
		local fake = start({
			early = {
				cmd_ask("ask-1", "cargo test 1"),
				cmd_ask("ask-2", "cargo test 2"),
				perm_ask,
				cmd_ask("ask-4", "cargo test 4"),
				cmd_ask("ask-5", "cargo test 5"),
			},
			hold = true,
		}, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate, { description = "run tests" })
		fake.wait_until("all approval replies were not sent", function()
			return fake.reply("ask-1")
				and fake.reply("ask-2")
				and fake.reply("perm-1")
				and fake.reply("ask-4")
				and fake.reply("ask-5")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		expect.eq(#calls, 5)
		for _, call in ipairs(calls) do
			expect.eq(call.choices, { "allow", "deny", "abort" })
			expect.eq(call.unconfined, true)
			expect.eq(call.origin, { label = "Codex", task = "run tests" })
		end
		expect.eq(fake.reply("ask-1").result, { decision = "accept" })
		expect.eq(fake.reply("ask-2").result, { decision = "decline" })
		expect.eq(fake.reply("perm-1").result, {
			permissions = { network = { enabled = true }, fileSystem = { write = { "/tmp/out" } } },
			scope = "turn",
		})
		expect.eq(fake.reply("ask-4").result, { decision = "decline" })
		expect.eq(fake.reply("ask-5").result, { decision = "decline" })
	end)

	-- dim codex-driver.test.mjs:967.
	it("forwards a deny reason via turn/steer after declining and skips steer on dismissal", function()
		local asked_reason = 0
		mare.ui.approve = function()
			return "deny"
		end
		mare.ui.input = function()
			asked_reason = asked_reason + 1
			return "do not touch files; remember code BLUE-42"
		end
		local cmd_ask = {
			id = "ask",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "touch blocked.txt",
				availableDecisions = { "accept", "decline", "cancel" },
			},
		}
		local fake = start({ early = { cmd_ask }, hold = true }, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("turn/steer was not sent", function()
			return fake.frame("turn/steer")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		expect.eq(asked_reason, 1)
		expect.eq(fake.reply("ask").result, { decision = "decline" })
		local steer = fake.frame("turn/steer").params
		expect.eq(steer.threadId, "thread-1")
		expect.eq(steer.expectedTurnId, "turn-1")
		expect.match(steer.input[1].text, "BLUE%-42")
		expect.match(steer.input[1].text, "touch blocked%.txt")
		expect.truthy(fake.reply_index("ask") < fake.frame_index("turn/steer"))

		asked_reason = 0
		mare.ui.approve = function()
			return nil
		end
		local dismissed = start({ early = { cmd_ask }, hold = true }, { mode = AUTO })
		task = dismissed.start_turn()
		mare.fs.write(dismissed.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(asked_reason, 0)
		expect.eq(dismissed.reply("ask").result, { decision = "decline" })
		expect.falsy(dismissed.frame("turn/steer"))
	end)

	it("supports abort on v2, permissions and legacy approvals", function()
		mare.ui.approve = function()
			return "abort"
		end
		local cmd_ask = {
			id = "ask",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "rm -rf build",
				availableDecisions = { "accept", "decline", "cancel" },
			},
		}
		local fake = start({ early = { cmd_ask }, hold = true }, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		expect.eq(task:wait().error_code, "external_agent.cancelled")
		expect.eq(fake.reply("ask").result, { decision = "cancel" })

		local perm_ask = {
			id = "ask",
			method = "item/permissions/requestApproval",
			params = { threadId = "thread-1", turnId = "turn-1", permissions = { network = { enabled = true } } },
		}
		fake = start({ early = { perm_ask }, hold = true }, { mode = AUTO })
		task = mare.task.spawn(fake.delegate)
		expect.eq(task:wait().error_code, "external_agent.cancelled")
		expect.eq(fake.reply("ask").result, { permissions = {}, scope = "turn" })
		expect.truthy(fake.frame("turn/interrupt"))

		local function legacy_ask(id, command)
			return {
				id = id,
				method = "execCommandApproval",
				params = { conversationId = "thread-1", callId = id, command = command, cwd = mare.cwd },
			}
		end
		local by_cmd = { ["echo allow"] = "allow", ["rm x"] = "deny", ["rm y"] = "abort" }
		mare.ui.approve = function(opts)
			return by_cmd[opts.approval_arguments.command]
		end
		mare.ui.input = function()
			return "no legacy rm"
		end
		fake = start({
			early = { legacy_ask("leg-1", { "echo", "allow" }), legacy_ask("leg-2", { "rm", "x" }) },
			hold = true,
		})
		task = mare.task.spawn(fake.delegate)
		fake.wait_until("legacy allow/deny replies missing", function()
			return fake.reply("leg-1") and fake.reply("leg-2")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(fake.reply("leg-1").result, { decision = "approved" })
		expect.eq(fake.reply("leg-2").result, { decision = { denied = { rejection = "no legacy rm" } } })
		expect.falsy(fake.frame("turn/steer"))

		fake = start({ early = { legacy_ask("leg-3", { "rm", "y" }) }, hold = true })
		task = mare.task.spawn(fake.delegate)
		expect.eq(task:wait().error_code, "external_agent.cancelled")
		expect.eq(fake.reply("leg-3").result, { decision = "abort" })
		expect.truthy(fake.frame("turn/interrupt"))
	end)

	it("validates its approval snapshot with real mare.ui.approve and denies without a UI", function()
		local cmd_ask = {
			id = "ask",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "cargo check",
				availableDecisions = { "accept", "decline" },
			},
		}
		local fake = start({ early = { cmd_ask }, hold = true }, { mode = AUTO })
		local task = fake.start_turn()
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(fake.reply("ask").result, { decision = "decline" })
		expect.falsy(fake.frame("turn/steer"))
	end)

	-- dim codex-driver.test.mjs:1337, :1009, :1425.
	it("fails closed on opaque or unsupported approvals and secret questions without a dialog", function()
		local seen_approvals, seen_questions = {}, {}
		mare.ui.approve = function(opts)
			seen_approvals[#seen_approvals + 1] = opts
			return "allow"
		end
		mare.ui.questions = function(opts)
			seen_questions[#seen_questions + 1] = opts
			return { answers = { env = { selected = { "Staging" } } } }
		end
		local started_file = {
			method = "item/started",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				item = { type = "fileChange", id = "fc-1", changes = { { path = mare.cwd .. "/a.lua" } } },
			},
		}
		local events = {
			started_file,
			{
				id = "net-ok",
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					kind = "command",
					networkApprovalContext = { host = "api.example.com", protocol = "https" },
					additionalPermissions = {
						network = { enabled = true },
						fileSystem = { write = { "/tmp/codex-out" } },
					},
					availableDecisions = { "accept", "decline" },
				},
			},
			{
				id = "stdin-bad",
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					kind = "writeStdin",
					command = "secret",
					availableDecisions = { "accept", "decline" },
				},
			},
			{
				id = "perm-bad-cmd",
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					command = "echo hi",
					additionalPermissions = { gpu = { enabled = true } },
					availableDecisions = { "accept", "decline" },
				},
			},
			{
				id = "net-bad",
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					networkApprovalContext = { host = "" },
					availableDecisions = { "accept", "decline" },
				},
			},
			{
				id = "no-accept",
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					command = "echo only-refuse",
					availableDecisions = { "decline", "cancel" },
				},
			},
			{
				id = "opaque-cmd",
				method = "item/commandExecution/requestApproval",
				params = { threadId = "thread-1", turnId = "turn-1", availableDecisions = { "accept", "decline" } },
			},
			{
				id = "opaque-fc",
				method = "item/fileChange/requestApproval",
				params = { threadId = "thread-1", turnId = "turn-1", availableDecisions = { "accept", "decline" } },
			},
			{
				id = "ok-fc",
				method = "item/fileChange/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					itemId = "fc-1",
					availableDecisions = { "accept", "decline" },
				},
			},
			{
				id = "empty-perm",
				method = "item/permissions/requestApproval",
				params = { threadId = "thread-1", turnId = "turn-1", permissions = {} },
			},
			{
				id = "q-ok",
				method = "item/tool/requestUserInput",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					questions = {
						{
							id = "env",
							header = "Target",
							question = "Which environment?",
							options = { { label = "Staging" }, { label = "Prod" } },
						},
					},
				},
			},
			{
				id = "q-secret",
				method = "item/tool/requestUserInput",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					questions = {
						{ id = "tok", header = "Token", question = "Enter token", isSecret = true },
					},
				},
			},
		}
		local ids = {
			"net-ok",
			"stdin-bad",
			"perm-bad-cmd",
			"net-bad",
			"no-accept",
			"opaque-cmd",
			"opaque-fc",
			"ok-fc",
			"empty-perm",
			"q-ok",
			"q-secret",
		}
		local fake = start({ early = events, hold = true }, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("not all request replies arrived", function()
			for _, id in ipairs(ids) do
				if not fake.reply(id) then
					return false
				end
			end
			return true
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		expect.eq(#seen_approvals, 2)
		local by_tool = {}
		for _, opt in ipairs(seen_approvals) do
			by_tool[opt.tool] = opt
		end
		local net_opt, fc_opt = by_tool["Codex · command"], by_tool["Codex · file_change"]
		expect.truthy(net_opt)
		expect.truthy(fc_opt)
		expect.match(net_opt.reason, "https")
		expect.match(net_opt.reason, "api%.example%.com")
		expect.match(net_opt.reason, "/tmp/codex%-out")
		expect.eq(net_opt.approval_arguments.command, nil)

		expect.eq(fake.reply("net-ok").result, { decision = "accept" })
		expect.eq(fake.reply("stdin-bad").result, { decision = "decline" })
		expect.eq(fake.reply("perm-bad-cmd").result, { decision = "decline" })
		expect.eq(fake.reply("net-bad").result, { decision = "decline" })
		expect.eq(fake.reply("no-accept").result, { decision = "decline" })
		expect.eq(fake.reply("opaque-cmd").result, { decision = "decline" })
		expect.eq(fake.reply("opaque-fc").result, { decision = "decline" })
		expect.eq(fake.reply("ok-fc").result, { decision = "accept" })
		expect.eq(fake.reply("empty-perm").result, { permissions = {}, scope = "turn" })

		expect.eq(#seen_questions, 1)
		expect.eq(seen_questions[1].questions[1].question_id, "env")
		expect.eq(fake.reply("q-ok").result, { answers = { env = { answers = { "Staging" } } } })
		expect.eq(fake.reply("q-secret").error.code, -32000)

		mare.ui.questions = function()
			return nil, "unavailable"
		end
		local unavail = start({ early = { events[#events - 1] }, hold = true }, { mode = AUTO })
		task = mare.task.spawn(unavail.delegate)
		unavail.wait_until("unavailable question reply missing", function()
			return unavail.reply("q-ok")
		end)
		mare.fs.write(unavail.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(unavail.reply("q-ok").result, { answers = {} })
	end)

	it("denies approvals and declines questions without a UI when approval policy is never", function()
		local dialogs = 0
		mare.ui.approve = function()
			dialogs = dialogs + 1
			return "allow"
		end
		mare.ui.input = function()
			dialogs = dialogs + 1
			return "should not ask"
		end
		mare.ui.questions = function()
			dialogs = dialogs + 1
			return { answers = { env = { selected = { "Prod" } } } }
		end
		local cmd_ask = {
			id = "cmd",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "cargo test",
				availableDecisions = { "accept", "decline" },
			},
		}
		local q_ask = {
			id = "q",
			method = "item/tool/requestUserInput",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				questions = {
					{
						id = "env",
						header = "Target",
						question = "Which environment?",
						options = { { label = "Prod" } },
					},
				},
			},
		}
		local fake = start({ early = { cmd_ask, q_ask }, hold = true }, { mode = AUTO })
		fake.host:get("permissions"):add_rules({ { tool = "delegate_codex", decision = "allow" } })
		fake.host:get("approvals"):set("never")
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("headless replies missing", function()
			return fake.reply("cmd") and fake.reply("q")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		expect.eq(dialogs, 0)
		expect.eq(fake.reply("cmd").result, { decision = "decline" })
		expect.falsy(fake.frame("turn/steer"))
		expect.eq(fake.reply("q").result, { answers = {} })
	end)

	it("closes open dialogs when the turn completes, Codex exits, or serverRequest/resolved arrives", function()
		local function cmd_ask(id, command)
			return {
				id = id,
				method = "item/commandExecution/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					command = command,
					availableDecisions = { "accept", "decline", "cancel" },
				},
			}
		end

		-- (a) turn completes while an approval dialog is open
		local opened, closed = 0, 0
		mare.ui.approve = function(opts)
			opened = opened + 1
			opts.cancel:wait()
			closed = closed + 1
			return nil
		end
		local fake = start({ early = { cmd_ask("a", "echo 1") }, hold = true }, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("approval dialog never opened", function()
			return opened == 1
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		fake.wait_until("approval dialog did not close on turn completion", function()
			return closed == 1
		end)
		expect.falsy(fake.reply("a"))

		-- (b) Codex process is killed while an approval dialog is open
		opened, closed = 0, 0
		fake = start({ early = { cmd_ask("a", "echo 1") }, hold = true }, { mode = AUTO })
		task = mare.task.spawn(fake.delegate)
		fake.wait_until("approval dialog never opened", function()
			return opened == 1
		end)
		local pid
		for line in mare.fs.read(fake.dir .. "/log.jsonl"):gmatch("[^\n]+") do
			pid = mare.json.decode(line).pid or pid
		end
		run("kill", "-KILL", tostring(math.tointeger(pid) or pid))
		expect.eq(task:wait().error_code, "external_agent.process_failed")
		fake.wait_until("approval dialog did not close on Codex exit", function()
			return closed == 1
		end)

		-- (c) serverRequest/resolved closes only that request's dialog and sends no reply for it
		local states = {}
		mare.ui.approve = function(opts)
			local cmd = opts.approval_arguments.command
			states[cmd] = "open"
			opts.cancel:wait()
			states[cmd] = "closed"
			return nil
		end
		local q_state = "none"
		mare.ui.questions = function(opts)
			q_state = "open"
			opts.cancel:wait()
			q_state = "closed"
			return nil, "cancelled"
		end
		local q_ask = {
			id = "q-1",
			method = "item/tool/requestUserInput",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				questions = { { id = "env", question = "Which?", options = { { label = "A" } } } },
			},
		}
		fake = start({ early = { cmd_ask("a", "cmd-a"), cmd_ask("b", "cmd-b"), q_ask }, hold = true }, { mode = AUTO })
		task = mare.task.spawn(fake.delegate)
		fake.wait_until("dialogs did not open", function()
			return states["cmd-a"] == "open" and states["cmd-b"] == "open" and q_state == "open"
		end)
		mare.fs.write(fake.dir .. "/resolve", mare.json.encode({ "a", "q-1" }))
		fake.wait_until("resolved dialogs did not close", function()
			return states["cmd-a"] == "closed" and q_state == "closed"
		end)
		mare.task.sleep(100)
		expect.eq(states["cmd-b"], "open")
		expect.falsy(fake.reply("a"))
		expect.falsy(fake.reply("q-1"))
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		fake.wait_until("remaining dialog did not close on completion", function()
			return states["cmd-b"] == "closed"
		end)

		-- (d) deny-reason input closes when the turn completes
		local input_opened, input_closed = false, false
		mare.ui.approve = function()
			return "deny"
		end
		mare.ui.input = function(opts)
			input_opened = true
			opts.cancel:wait()
			input_closed = true
			return nil
		end
		fake = start({ early = { cmd_ask("d", "echo deny") }, hold = true }, { mode = AUTO })
		task = mare.task.spawn(fake.delegate)
		fake.wait_until("deny-reason input never opened", function()
			return input_opened
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)
		fake.wait_until("deny-reason input did not close", function()
			return input_closed
		end)

		-- (e) a request cancelled before the approvals service calls answer never opens a dialog
		local bridge_mod = require("external_agents.bridge")
		local shown, answered = 0, false
		mare.ui.approve = function()
			shown = shown + 1
			return "allow"
		end
		local token = mare.task.token()
		local bridge = bridge_mod.new({
			request = function(_, _, _, _, answer)
				answered = true
				token:cancel()
				return answer({ owner = "o", turn = "t", request = "r", snapshot = "s" })
			end,
			gate = function()
				return nil
			end,
		})
		local decision = bridge:approve(
			{ label = "Codex" },
			{ kind = "command", summary = "$ echo x", arguments = { command = "echo x" } },
			token
		)
		expect.truthy(answered)
		expect.eq(decision, "deny")
		expect.eq(shown, 0)
	end)

	it("shows command cwd when it differs from the run cwd and shows environmentId", function()
		local snapshots, prompts = {}, {}
		mare.approvals.register_snapshot = function(binding, action)
			snapshots[#snapshots + 1] = action
			return orig_register_snapshot(binding, action)
		end
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			return "allow"
		end
		local same_cwd = {
			id = "same",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "echo same",
				cwd = mare.cwd,
				availableDecisions = { "accept", "decline" },
			},
		}
		local diff_cwd = {
			id = "diff",
			method = "item/commandExecution/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				command = "echo diff",
				cwd = "/other/dir",
				environmentId = "env-docker",
				availableDecisions = { "accept", "decline" },
			},
		}
		local fake = start({ early = { same_cwd, diff_cwd }, hold = true }, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("cwd replies missing", function()
			return fake.reply("same") and fake.reply("diff")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		local by_cmd_snap, by_cmd_prompt = {}, {}
		for _, snap in ipairs(snapshots) do
			local cmd = snap.call and type(snap.call.arguments) == "table" and snap.call.arguments.command
			if cmd then
				by_cmd_snap[cmd] = snap
			end
		end
		for _, p in ipairs(prompts) do
			by_cmd_prompt[p.approval_arguments.command] = p
		end
		expect.eq(by_cmd_snap["echo same"].call.cwd, nil)
		expect.eq(by_cmd_snap["echo diff"].call.cwd, "/other/dir")
		expect.eq(by_cmd_prompt["echo diff"].approval_arguments.environmentId, "env-docker")
		expect.match(by_cmd_prompt["echo diff"].reason, "environment: env%-docker")
	end)

	it("formats known FileSystemPath entries readably and refuses unknown forms", function()
		local prompts = {}
		mare.ui.approve = function(opts)
			prompts[#prompts + 1] = opts
			return "allow"
		end
		local known = {
			id = "fs-ok",
			method = "item/permissions/requestApproval",
			params = {
				threadId = "thread-1",
				turnId = "turn-1",
				permissions = {
					fileSystem = {
						entries = {
							{ access = "write", path = { type = "path", path = "/etc" } },
							{ access = "read", path = { type = "glob_pattern", pattern = "**/*.rs" } },
							{
								access = "read",
								path = { type = "special", value = { kind = "project_roots", subpath = "src" } },
							},
							{ access = "write", path = { type = "special", value = { kind = "tmpdir" } } },
							{ access = "write", path = { type = "special", value = { kind = "slash_tmp" } } },
						},
					},
				},
			},
		}
		local function bad_entry(id, path)
			return {
				id = id,
				method = "item/permissions/requestApproval",
				params = {
					threadId = "thread-1",
					turnId = "turn-1",
					permissions = { fileSystem = { entries = { { access = "write", path = path } } } },
				},
			}
		end
		local fake = start({
			early = {
				known,
				bad_entry("fs-bad-type", { type = "future_type", value = "x" }),
				bad_entry("fs-bad-unknown", { type = "special", value = { kind = "unknown", path = "/x" } }),
				bad_entry("fs-bad-special", { type = "special", value = { kind = "future_kind" } }),
			},
			hold = true,
		}, { mode = AUTO })
		local task = mare.task.spawn(fake.delegate)
		fake.wait_until("fs entry replies missing", function()
			return fake.reply("fs-ok")
				and fake.reply("fs-bad-type")
				and fake.reply("fs-bad-unknown")
				and fake.reply("fs-bad-special")
		end)
		mare.fs.write(fake.dir .. "/release", "")
		expect.falsy(task:wait().is_error)

		expect.eq(#prompts, 1)
		local reason = prompts[1].reason
		expect.match(reason, "write /etc")
		expect.match(reason, "read %*%*/%*%.rs")
		expect.match(reason, "read <project_roots>/src")
		expect.match(reason, "write <tmpdir>")
		expect.match(reason, "write /tmp")
		expect.falsy(reason:find("{", 1, true))
		expect.eq(fake.reply("fs-bad-type").result, { permissions = {}, scope = "turn" })
		expect.eq(fake.reply("fs-bad-unknown").result, { permissions = {}, scope = "turn" })
		expect.eq(fake.reply("fs-bad-special").result, { permissions = {}, scope = "turn" })
	end)

	it("declares target = 'local' on delegate tools only when mare.target exists", function()
		support.preload_modules("external-agents", MODULES)
		local tool_mod = require("external_agents.tool")
		local orig_target = (mare --[[@as { target?: table }]]).target
		local _restore <close> = setmetatable({}, {
			__close = function()
				(mare --[[@as { target?: table }]]).target = orig_target
			end,
		})
		local function register_with(target_val)
			(mare --[[@as { target?: table }]]).target = target_val
			local tools = {}
			tool_mod.register({
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
			}, { id = "stub", label = "Stub", driver = "codex" }, {}, nil)
			return tools
		end

		expect.eq(register_with({}).delegate_stub.target, "local")
		expect.eq(rawget(register_with(nil).delegate_stub, "target"), nil)
	end)
end)
