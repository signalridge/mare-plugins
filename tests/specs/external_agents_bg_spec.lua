-- external-agents P5: background runs via the `jobs` service (start text, completion notice,
-- bounded activity buffer, steering via `job_write`, approvals/questions, narrowing, unload,
-- session switch, and `job_kill` tree reaping).
local t = require("mare.test")
local support = dofile("tests/specs/support.lua")
local describe, it, expect = t.describe, t.it, t.expect

local FAKE_CODEX = mare.fs.realpath("tests/fixtures/external-agents/fake_codex.py")
local FAKE_CLAUDE = mare.fs.realpath("tests/fixtures/external-agents/fake_claude.py")
local FAKE_ACP = mare.fs.realpath("tests/fixtures/external-agents/fake_acp.py")
local BUILTINS = { "llm", "commands", "tools", "agent", "context", "session", "approvals", "permissions", "jobs" }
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
local READ_ONLY, AUTO = "read-only", "workspace-write"
local temp_dirs = {}
local orig_ui = {
	approve = mare.ui.approve,
	input = mare.ui.input,
	questions = mare.ui.questions,
}

local function temp_dir()
	local dir = ("%s/ext-bg-%s"):format(mare.env("TMPDIR") or "/tmp", mare.crypto.random_hex(6))
	mare.fs.mkdir(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return mare.fs.realpath(dir)
end

local function pid_alive(pid)
	local status = mare.proc.spawn({ cmd = "kill", args = { "-0", tostring(pid) } }):wait()
	return status.success
end

local function read_log(dir, field)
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

local function wait_until(what, condition, timeout_ms)
	local ended = mare.task.timeout(timeout_ms or 20000, function()
		while not condition() do
			mare.task.sleep(20)
		end
	end)
	expect.truthy(ended, what)
end

local function plain_has(text, needle)
	return type(text) == "string" and text:find(needle, 1, true) ~= nil
end

local function codex_message(text, phase, turn, thread)
	return {
		method = "item/completed",
		params = {
			threadId = thread or "thread-1",
			turnId = turn or "turn-1",
			item = { type = "agentMessage", id = "item", text = text, phase = phase or "final_answer" },
		},
	}
end

local function codex_completed(turn, thread)
	return {
		method = "turn/completed",
		params = { threadId = thread or "thread-1", turn = { id = turn or "turn-1", status = "completed" } },
	}
end

local function codex_cmd(id, cmd, exit_code)
	return {
		method = "item/completed",
		params = {
			threadId = "thread-1",
			turnId = "turn-1",
			item = {
				type = "commandExecution",
				id = id,
				command = cmd,
				exitCode = exit_code or 0,
				status = "completed",
			},
		},
	}
end

local function setup(driver, scenario, opts)
	opts = opts or {}
	support.preload_modules("external-agents", MODULES)
	local dir = temp_dir()
	mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenario))
	local agents = {
		codex = { enabled = false },
		claude = { enabled = false },
		gemini = { enabled = false },
	}
	local tool_name
	if driver == "codex" then
		agents.codex = { command = FAKE_CODEX, env = { FAKE_CODEX_DIR = dir } }
		tool_name = "delegate_codex"
	elseif driver == "claude" then
		agents.claude = { command = FAKE_CLAUDE, env = { FAKE_CLAUDE_DIR = dir } }
		tool_name = "delegate_claude"
	else
		agents.acp = {
			driver = "acp",
			command = FAKE_ACP,
			args = { "--acp" },
			modes = { read_only = "ask", auto = "code" },
			env = { FAKE_ACP_DIR = dir },
		}
		tool_name = "delegate_acp"
	end
	local builtins = opts.builtins or BUILTINS
	local host = t.host({ builtins = builtins })
	expect.settled(host)
	local session = host:get("session")
	session:set_sandbox_mode(opts.mode or AUTO)
	if opts.network ~= nil then
		session:set_sandbox_mode({ level = opts.mode or AUTO, network = opts.network })
	end
	local notes = {}
	local agent_svc = host:get("agent")
	if agent_svc and agent_svc.notify then
		local orig_notify = agent_svc.notify
		agent_svc.notify = function(self, text, nopts)
			notes[#notes + 1] = { text = text, opts = nopts }
			if orig_notify then
				return pcall(orig_notify, self, text, nopts)
			end
		end
	end
	host:load(support.load_lua("plugins/external-agents/init.lua"), { agents = agents })
	expect.settled(host)
	local tools = host:get("tools")
	local jobs_svc = host:get("jobs")
	local f = {
		host = host,
		dir = dir,
		session = session,
		tools = tools,
		jobs = jobs_svc,
		notes = notes,
		tool_name = tool_name,
	}
	function f.log(field)
		return read_log(dir, field)
	end
	function f.has_frame(method)
		for _, frame in ipairs(f.log("frame")) do
			if frame.method == method then
				return true
			end
		end
		return false
	end
	function f.call(name, args, exec_opts)
		exec_opts = exec_opts or {}
		if exec_opts.approve == nil then
			exec_opts.approve = function()
				return { decision = "allow" }
			end
		end
		return tools:execute({ id = "call-" .. mare.crypto.random_hex(3), name = name, arguments = args }, exec_opts)
	end
	function f.start_bg(args)
		args = args or {}
		args.prompt = args.prompt or "do work"
		args.background = true
		local res = f.call(tool_name, args)
		expect.falsy(res.is_error, tostring(res.content))
		local job_id = res.details and res.details.job_id
		expect.truthy(job_id, "missing job_id in details")
		return job_id, res
	end
	function f.release()
		mare.fs.write(dir .. "/release", "go")
	end
	function f.wait_job_done(job_id)
		wait_until("background job did not finish", function()
			local j = jobs_svc:get(job_id)
			return j and j.status ~= "running"
		end)
		return jobs_svc:get(job_id)
	end
	return f
end

describe("external-agents (background runs)", function()
	t.after_each(function()
		mare.ui.approve = orig_ui.approve
		mare.ui.input = orig_ui.input
		mare.ui.questions = orig_ui.questions
		while #temp_dirs > 0 do
			pcall(mare.fs.remove, table.remove(temp_dirs), true)
		end
	end)

	it(
		"returns start text with job_write hint, completes with a jobs notice containing the final answer, and omits hint for ACP",
		function()
			local f = setup("codex", {
				hold = true,
				events = {
					codex_cmd("c1", "echo hello", 0),
					codex_message("background codex answer"),
					codex_completed(),
				},
			})
			local job_id, start_res = f.start_bg({ description = "bg test" })
			expect.truthy(plain_has(start_res.content, "Started Codex run " .. job_id .. " in the background"))
			expect.truthy(plain_has(start_res.content, "job_output"))
			expect.truthy(plain_has(start_res.content, "job_write"))
			local list = f.jobs:list().data
			expect.eq(#list, 1)
			expect.eq(list[1].kind, "external")
			expect.eq(list[1].label, "Codex: bg test")

			wait_until("codex did not start turn", function()
				return f.has_frame("turn/start")
			end)
			f.release()
			local ended = f.wait_job_done(job_id)
			expect.eq(ended.status, "completed")
			expect.eq(ended.exit_code, 0)
			wait_until("completion notice did not arrive", function()
				return #f.notes > 0
			end)
			expect.match(f.notes[1].text, "background codex answer")
			expect.match(f.notes[1].text, "%[codex finished: completed")

			local fa = setup("acp", {
				modes = { currentModeId = "ask", availableModes = { { id = "ask" }, { id = "code" } } },
				events = {
					{
						method = "session/update",
						params = {
							sessionId = "acp-session-1",
							update = {
								sessionUpdate = "agent_message_chunk",
								content = { type = "text", text = "acp bg ok" },
							},
						},
					},
				},
			})
			local acp_job, acp_res = fa.start_bg({ description = "acp bg" })
			expect.truthy(plain_has(acp_res.content, "Started acp run " .. acp_job .. " in the background"))
			expect.truthy(plain_has(acp_res.content, "job_output"))
			expect.falsy(plain_has(acp_res.content, "job_write"))
			fa.wait_job_done(acp_job)
			wait_until("acp completion notice did not arrive", function()
				return #fa.notes > 0
			end)
			expect.match(fa.notes[1].text, "acp bg ok")
			expect.match(fa.jobs:read(acp_job).text, "acp bg ok")
		end
	)

	it(
		"preserves the final answer in job output and notice even when the vendor stalls on exit after the turn ends",
		function()
			local f = setup("codex", {
				ignore_eof = true,
				events = {
					codex_message("answer before exit stall"),
					codex_completed(),
				},
			})
			local job_id = f.start_bg({ description = "slow exit" })
			local ended = f.wait_job_done(job_id)
			expect.eq(ended.status, "completed")
			expect.eq(ended.exit_code, 0)
			wait_until("completion notice did not arrive", function()
				return #f.notes > 0
			end)
			expect.match(f.notes[1].text, "answer before exit stall")
			-- Steer after completion fails cleanly.
			local w = f.call("job_write", { job_id = job_id, input = "too late" })
			expect.truthy(w.is_error)
			expect.match(w.content, "not running")
		end
	)

	it("steers a running Codex background job via job_write and refuses steer after sandbox mode changes", function()
		local f = setup("codex", { hold = true })
		local job_id = f.start_bg({ description = "steer codex" })
		wait_until("codex did not start turn", function()
			return f.has_frame("turn/start")
		end)
		local w = f.call("job_write", { job_id = job_id, input = "also check edge cases", timeout_ms = 50 })
		expect.falsy(w.is_error, tostring(w.content))
		local steer
		for _, frame in ipairs(f.log("frame")) do
			if frame.method == "turn/steer" then
				steer = frame
			end
		end
		expect.truthy(steer, "turn/steer was not sent")
		expect.eq(steer.params.expectedTurnId, "turn-1")
		expect.eq(steer.params.input[1].text, "also check edge cases")

		-- Widening keeps the run alive, while jobs refuses steering after a sandbox generation change.
		f.session:set_sandbox_mode("danger-full-access")
		local refused = f.call("job_write", { job_id = job_id, input = "after widen", timeout_ms = 50 })
		expect.truthy(refused.is_error)
		expect.match(refused.content, "sandbox policy has changed")
		f.release()
		local ended = f.wait_job_done(job_id)
		expect.eq(ended.status, "completed")
	end)

	it("steers a running Claude background job via job_write and refuses steer on ACP", function()
		local fc = setup("claude", { hold = true })
		local cjob = fc.start_bg({ description = "steer claude" })
		wait_until("claude did not receive prompt", function()
			for _, frame in ipairs(fc.log("frame")) do
				if frame.type == "user" then
					return true
				end
			end
		end)
		local w = fc.call("job_write", { job_id = cjob, input = "follow up for claude", timeout_ms = 50 })
		expect.falsy(w.is_error, tostring(w.content))
		wait_until("claude did not receive steer", function()
			local users = 0
			for _, frame in ipairs(fc.log("frame")) do
				if frame.type == "user" then
					users = users + 1
				end
			end
			return users >= 2
		end)
		fc.release()
		expect.eq(fc.wait_job_done(cjob).status, "completed")

		local fa = setup("acp", {
			hold = true,
			modes = { currentModeId = "ask", availableModes = { { id = "ask" }, { id = "code" } } },
			events = {
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "agent_message_chunk",
							content = { type = "text", text = "acp done" },
						},
					},
				},
			},
		})
		local ajob = fa.start_bg({ description = "no steer acp" })
		wait_until("acp did not start prompt", function()
			return fa.has_frame("session/prompt")
		end)
		local refused = fa.call("job_write", { job_id = ajob, input = "try steering", timeout_ms = 50 })
		expect.truthy(refused.is_error)
		expect.match(refused.content, "cannot be steered")
		fa.release()
		expect.eq(fa.wait_job_done(ajob).status, "completed")
	end)

	it("refuses steer before the thread/turn exists through real job_write", function()
		local f = setup("codex", { hold_thread_start = true, hold = true })
		local job_id, start_res = f.start_bg({ description = "early codex steer" })
		expect.eq(start_res.details.status, "started")
		local rendered = mare.json.encode(f.tools:get("delegate_codex").render({}, start_res, false))
		expect.match(rendered, "Started in background")
		expect.falsy(rendered:find("Running in background", 1, true))
		wait_until("codex did not receive thread/start", function()
			return f.has_frame("thread/start")
		end)
		local early = f.call("job_write", { job_id = job_id, input = "too early", timeout_ms = 50 })
		expect.truthy(early.is_error)
		expect.match(early.content, "has not started the turn yet")
		expect.falsy(early.content:find("already ended", 1, true))
		expect.falsy(early.content:find("not running", 1, true))
		mare.fs.write(f.dir .. "/release_thread", "go")
		f.release()
		expect.eq(f.wait_job_done(job_id).status, "completed")

		local fc = setup("claude", { hold_init = true, hold = true })
		local cjob = fc.start_bg({ description = "early claude steer" })
		wait_until("claude did not receive initialize", function()
			for _, frame in ipairs(fc.log("frame")) do
				if frame.type == "control_request" and frame.request and frame.request.subtype == "initialize" then
					return true
				end
			end
		end)
		local cearly = fc.call("job_write", { job_id = cjob, input = "too early", timeout_ms = 50 })
		expect.truthy(cearly.is_error)
		expect.match(cearly.content, "has not started the turn yet")
		expect.falsy(cearly.content:find("already ended", 1, true))
		mare.fs.write(fc.dir .. "/release_init", "go")
		fc.release()
		expect.eq(fc.wait_job_done(cjob).status, "completed")

		-- After close, handle reports ended.
		local job_mod = require("external_agents.job")
		local live = { closed = mare.task.token(), turn_ended = false, connection = nil }
		local run = { label = "Codex", status = "starting", started_at_ms = mare.task.now() }
		local handle, slot = job_mod.handle(run, job_mod.buffer(), true)
		slot:attach(live)
		live.closed:cancel()
		local ok2, err2 = pcall(handle.write, handle, "late steer")
		expect.falsy(ok2)
		expect.match(tostring(err2), "already ended")
	end)

	it("does not spawn a vendor process or emit a notice when jobs:track refuses or throws", function()
		local f = setup("codex", {})
		local cancelled_opts
		local orig_track = f.jobs.track
		local orig_cancel = f.jobs.cancel
		f.jobs.track = function()
			return { job_id = "ext-over", over_limit = 8 }
		end
		f.jobs.cancel = function(_, id, reason, opts)
			cancelled_opts = { id = id, reason = reason, opts = opts }
			return {}
		end
		local over = f.call("delegate_codex", { prompt = "over limit", background = true })
		expect.truthy(over.is_error)
		expect.eq(over.error_code, "external_agent.unavailable")
		expect.eq(#f.log("argv"), 0, "vendor process must not spawn when over_limit")
		expect.truthy(cancelled_opts and cancelled_opts.opts and cancelled_opts.opts.silent == true)
		expect.eq(#f.notes, 0)

		f.jobs.track = function()
			error("track exploded", 0)
		end
		local boom = f.call("delegate_codex", { prompt = "track throws", background = true })
		expect.truthy(boom.is_error)
		expect.eq(boom.error_code, "external_agent.process_failed")
		expect.eq(#f.log("argv"), 0, "vendor process must not spawn when jobs:track throws")
		f.jobs.track = orig_track
		f.jobs.cancel = orig_cancel
	end)

	it("bounds retained activity text while preserving the final answer block", function()
		local job_mod = require("external_agents.job")
		local buf = job_mod.buffer()
		local big_line = ("$ " .. string.rep("x", 1024) .. "\n")
		for _ = 1, 90 do
			buf:append(big_line)
		end
		buf:finish("FINAL_MARKER\n\n[codex finished: completed]")
		local st_bytes = buf.total_bytes
		expect.truthy(st_bytes > job_mod.MAX_ACTIVITY_BYTES)
		local r1 = buf:read(50 * 1024, true)
		expect.truthy(r1.dropped > 0)
		expect.falsy(r1.done)
		local r2 = buf:read(50 * 1024, true)
		expect.truthy(r2.done)
		expect.match(r2.text, "FINAL_MARKER")
	end)

	it("bridges approvals in background runs with delegation origin and denies when nobody can answer", function()
		local f = setup("codex", {
			hold = true,
			early = {
				{
					id = "ask-bg",
					method = "item/commandExecution/requestApproval",
					params = {
						threadId = "thread-1",
						turnId = "turn-1",
						command = "echo hi",
						availableDecisions = { "accept", "decline" },
					},
				},
			},
		})
		local seen_opts
		mare.ui.approve = function(opts)
			seen_opts = opts
			return "allow"
		end
		local job_id = f.start_bg({ description = "approve bg" })
		wait_until("approval dialog was not shown", function()
			return seen_opts ~= nil
		end)
		expect.eq(seen_opts.origin.label, "Codex")
		expect.eq(seen_opts.origin.task, "approve bg")
		f.release()
		expect.eq(f.wait_job_done(job_id).status, "completed")

		-- When approvals policy is `never`, ask is declined without a dialog.
		local fn = setup("codex", {
			hold = true,
			early = {
				{
					id = "ask-never",
					method = "item/commandExecution/requestApproval",
					params = {
						threadId = "thread-1",
						turnId = "turn-1",
						command = "echo hi",
						availableDecisions = { "accept", "decline" },
					},
				},
			},
		})
		local dialogs = 0
		mare.ui.approve = function()
			dialogs = dialogs + 1
			return "allow"
		end
		fn.host:get("permissions"):add_rules({ { tool = "delegate_codex", decision = "allow" } })
		fn.host:get("approvals"):set("never")
		local j2 = fn.start_bg({ description = "never bg" })
		wait_until("codex did not receive decline reply", function()
			for _, frame in ipairs(fn.log("frame")) do
				if frame.id == "ask-never" then
					return true
				end
			end
		end)
		expect.eq(dialogs, 0)
		local reply
		for _, frame in ipairs(fn.log("frame")) do
			if frame.id == "ask-never" then
				reply = frame
			end
		end
		expect.eq(reply.result.decision, "decline")
		fn.release()
		expect.eq(fn.wait_job_done(j2).status, "completed")
	end)

	it("stops background run and reaps process tree on job_kill, narrowing, and unload", function()
		-- 1. job_kill reaps grandchild
		local f1 = setup("codex", { hold = true, grandchild = true, ignore_interrupt = true, ignore_term = true })
		local j1 = f1.start_bg({ description = "kill tree" })
		wait_until("grandchild not spawned", function()
			return #f1.log("grandchild") > 0
		end)
		local gc1 = f1.log("grandchild")[1]
		expect.truthy(pid_alive(gc1))
		local k = f1.call("job_kill", { job_id = j1 })
		expect.falsy(k.is_error, tostring(k.content))
		expect.eq(f1.wait_job_done(j1).status, "cancelled")
		expect.falsy(pid_alive(gc1))

		-- 2. narrowing stops run with partial answer in notice
		local f2 = setup("codex", {
			hold = true,
			early = { codex_message("partial before narrow", "partial_answer") },
		})
		local j2 = f2.start_bg({ description = "narrow bg" })
		wait_until("codex did not start turn", function()
			return f2.has_frame("turn/start")
		end)
		f2.session:set_sandbox_mode(READ_ONLY)
		local ended2 = f2.wait_job_done(j2)
		expect.eq(ended2.status, "failed")
		wait_until("narrow notice did not arrive", function()
			return #f2.notes > 0
		end)
		expect.match(f2.notes[1].text, "Permissions were narrowed")
		expect.match(f2.notes[1].text, "partial before narrow")

		-- 3. session switch stops background run and reaps grandchild
		local f3 = setup("codex", { hold = true, grandchild = true })
		f3.start_bg({ description = "session switch tree" })
		wait_until("grandchild not spawned for session switch", function()
			return #f3.log("grandchild") > 0
		end)
		local gc3 = f3.log("grandchild")[1]
		f3.host:get("bus"):emit("session/changed", { session_id = "other-session" })
		wait_until("grandchild still alive after session switch", function()
			return not pid_alive(gc3)
		end)

		-- 4. unload/dispose stops background run and reaps grandchild
		local f4 = setup("codex", { hold = true, grandchild = true })
		f4.start_bg({ description = "unload tree" })
		wait_until("grandchild not spawned for unload", function()
			return #f4.log("grandchild") > 0
		end)
		local gc4 = f4.log("grandchild")[1]
		f4.host:dispose()
		expect.falsy(pid_alive(gc4))
	end)

	it("returns unsupported when the jobs service is absent", function()
		local f = setup("codex", {}, {
			builtins = { "llm", "commands", "tools", "agent", "context", "session", "approvals", "permissions" },
		})
		local res = f.call("delegate_codex", { prompt = "bg without jobs", background = true })
		expect.truthy(res.is_error)
		expect.eq(res.error_code, "external_agent.unsupported")
	end)
end)
