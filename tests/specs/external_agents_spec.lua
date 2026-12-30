-- external-agents against a scripted `codex` CLI, in a real plugin host with mare's own tool pipeline,
-- permissions and session sandbox.
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local FAKE = mare.fs.realpath("tests/fixtures/external-agents/fake_codex.py")
local BUILTINS = { "llm", "commands", "tools", "agent", "context", "session", "approvals", "permissions" }
local MODULES = {
	"external_agents.activity",
	"external_agents.failure",
	"external_agents.jsonl",
	"external_agents.level",
	"external_agents.config",
	"external_agents.run",
	"external_agents.status",
	"external_agents.supervisor",
	"external_agents.tool",
	"external_agents.drivers.codex",
}
local READ_ONLY, AUTO, FULL = "read-only", "workspace-write", "danger-full-access"
local temp_dirs = {}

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
	-- What mare answered to the server request `ask`.
	function fake.reply()
		for _, frame in ipairs(fake.log("frame")) do
			if frame.id == "ask" then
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
		local fake = start({ events = { ASK, message("done", "final_answer"), completed() } })
		expect.falsy(fake.delegate().is_error)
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
		expect.eq(thread.approvalPolicy, "never")
		expect.eq(thread.approvalsReviewer, "user")
		expect.eq(thread.disableImplicitProjectTrust, true)
		expect.eq(thread.sandboxPolicy, nil)
		local turn = fake.frame("turn/start").params
		expect.eq(turn.sandboxPolicy, { type = "readOnly", networkAccess = false })
		expect.eq(turn.approvalPolicy, "never")
		expect.eq(turn.approvalsReviewer, "user")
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
end)
