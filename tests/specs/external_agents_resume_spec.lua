-- external-agents P6: continuation via `external-agents/run` session records (`session` param by
-- vendor id or run_id, owner/fork/agent/format checks, current permissions on resume, active-run
-- lock, per-driver resume protocol, and fail-closed session mismatch before sending the prompt).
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

local function temp_dir()
	local dir = ("%s/ext-resume-%s"):format(mare.env("TMPDIR") or "/tmp", mare.crypto.random_hex(6))
	mare.fs.mkdir(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return mare.fs.realpath(dir)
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

local function flag_value(argv, name)
	for i, arg in ipairs(argv) do
		if arg == name then
			return argv[i + 1]
		end
	end
	return nil
end

local function setup(scenarios, opts)
	opts = opts or {}
	support.preload_modules("external-agents", MODULES)
	local dirs = {}
	local agents = {
		codex = { enabled = false },
		claude = { enabled = false },
		gemini = { enabled = false },
	}
	if scenarios.codex then
		local dir = temp_dir()
		dirs.codex = dir
		mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenarios.codex))
		agents.codex = { command = FAKE_CODEX, env = { FAKE_CODEX_DIR = dir } }
	end
	if scenarios.claude then
		local dir = temp_dir()
		dirs.claude = dir
		mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenarios.claude))
		agents.claude = { command = FAKE_CLAUDE, env = { FAKE_CLAUDE_DIR = dir } }
	end
	if scenarios.acp then
		local dir = temp_dir()
		dirs.acp = dir
		mare.fs.write(dir .. "/scenario.json", mare.json.encode(scenarios.acp))
		agents.acp = {
			driver = "acp",
			command = FAKE_ACP,
			args = { "--acp" },
			modes = { read_only = "ask", auto = "code" },
			env = { FAKE_ACP_DIR = dir },
		}
	end
	local host = t.host({ builtins = BUILTINS })
	expect.settled(host)
	local session = host:get("session")
	session:set_sandbox_mode(opts.mode or AUTO)
	host:load(support.load_lua("plugins/external-agents/init.lua"), { agents = agents })
	expect.settled(host)
	local tools = host:get("tools")
	local jobs = host:get("jobs")
	local f = { host = host, session = session, tools = tools, jobs = jobs, dirs = dirs }
	function f.set_scenario(driver, scenario)
		mare.fs.write(dirs[driver] .. "/scenario.json", mare.json.encode(scenario))
	end
	function f.log(driver, field)
		return read_log(dirs[driver], field)
	end
	function f.frame_index(driver, method)
		for i, frame in ipairs(f.log(driver, "frame")) do
			if frame.method == method then
				return i
			end
		end
		return nil
	end
	function f.call(name, args)
		return tools:execute({ id = "call-" .. mare.crypto.random_hex(3), name = name, arguments = args }, {
			approve = function()
				return { decision = "allow" }
			end,
		})
	end
	function f.records()
		return session:list_records("external-agents/run", { limit = 200 }).data
	end
	function f.reset_log(driver)
		local path = dirs[driver] .. "/log.jsonl"
		if mare.fs.exists(path) then
			mare.fs.remove(path)
		end
	end
	return f
end

describe("external-agents (continuation)", function()
	t.after_each(function()
		while #temp_dirs > 0 do
			pcall(mare.fs.remove, table.remove(temp_dirs), true)
		end
	end)

	it(
		"records metadata without prompt or answer and resumes Codex by vendor id and run_id with current permissions",
		function()
			local f = setup({ codex = {} }, { mode = AUTO })
			local secret_prompt = "SECRET_PROMPT_TEXT_123"
			local first = f.call("delegate_codex", { prompt = secret_prompt, description = "initial pass" })
			expect.falsy(first.is_error, tostring(first.content))
			local recs = f.records()
			expect.truthy(#recs >= 2)
			local encoded = mare.json.encode(recs)
			expect.falsy(encoded:find(secret_prompt, 1, true))
			expect.falsy(encoded:find("done", 1, true))
			local run_id = first.details.run_id
			local vendor_id = first.details.vendor_session
			expect.truthy(vendor_id)

			-- Narrow permissions before resuming: the resumed run must get read-only, not auto.
			f.reset_log("codex")
			f.session:set_sandbox_mode(READ_ONLY)
			local second = f.call("delegate_codex", { prompt = "continue by vendor id", session = vendor_id })
			expect.falsy(second.is_error, tostring(second.content))
			local resume_idx = f.frame_index("codex", "thread/resume")
			local turn_idx = f.frame_index("codex", "turn/start")
			expect.truthy(resume_idx, "thread/resume was not sent")
			expect.truthy(turn_idx, "turn/start was not sent")
			expect.truthy(resume_idx < turn_idx)
			local resume_frame, turn_frame
			for _, frame in ipairs(f.log("codex", "frame")) do
				if frame.method == "thread/resume" then
					resume_frame = frame
				elseif frame.method == "turn/start" then
					turn_frame = frame
				end
			end
			expect.eq(resume_frame.params.threadId, vendor_id)
			expect.eq(resume_frame.params.sandbox, "read-only")
			expect.eq(turn_frame.params.sandboxPolicy.type, "readOnly")

			-- Resume by run_id (survives compaction removing vendor_session from earlier tool text).
			f.reset_log("codex")
			local third = f.call("delegate_codex", { prompt = "continue by run id", session = run_id })
			expect.falsy(third.is_error, tostring(third.content))
			expect.truthy(f.frame_index("codex", "thread/resume"))
		end
	)

	it(
		"resumes Claude with --resume and current permissions, and fails closed before prompt on session mismatch",
		function()
			local f = setup({ claude = {} }, { mode = AUTO })
			local first = f.call("delegate_claude", { prompt = "first claude", description = "claude task" })
			expect.falsy(first.is_error, tostring(first.content))
			local vendor_id = first.details.vendor_session
			expect.eq(vendor_id, "claude-session-1")

			f.reset_log("claude")
			f.session:set_sandbox_mode(READ_ONLY)
			local second = f.call("delegate_claude", { prompt = "second claude", session = vendor_id })
			expect.falsy(second.is_error, tostring(second.content))
			local argv = f.log("claude", "argv")[#f.log("claude", "argv")]
			expect.eq(flag_value(argv, "--resume"), vendor_id)
			local settings = mare.json.decode(flag_value(argv, "--settings"))
			expect.eq(settings.sandbox.autoAllowBashIfSandboxed, false)

			-- Mismatch in initialize response fails closed BEFORE sending the user prompt.
			f.reset_log("claude")
			f.set_scenario("claude", { init_session_id = "other-claude-session" })
			local bad = f.call("delegate_claude", { prompt = "must not be sent", session = vendor_id })
			expect.truthy(bad.is_error)
			expect.eq(bad.error_code, "external_agent.process_failed")
			expect.match(bad.content, "different session")
			local sent_user = false
			for _, frame in ipairs(f.log("claude", "frame")) do
				if frame.type == "user" then
					sent_user = true
				end
			end
			expect.falsy(sent_user, "prompt was sent despite session mismatch")
		end
	)

	it(
		"resumes ACP via session/load, refuses without loadSession, and fails closed on mismatch before prompt",
		function()
			local acp_events = {
				{
					method = "session/update",
					params = {
						sessionId = "acp-session-1",
						update = {
							sessionUpdate = "agent_message_chunk",
							content = { type = "text", text = "acp answer" },
						},
					},
				},
			}
			local f = setup({
				acp = {
					capabilities = { loadSession = true },
					modes = { currentModeId = "ask", availableModes = { { id = "ask" }, { id = "code" } } },
					events = acp_events,
				},
			}, { mode = AUTO })
			local first = f.call("delegate_acp", { prompt = "first acp" })
			expect.falsy(first.is_error, tostring(first.content))
			local vendor_id = first.details.vendor_session

			f.reset_log("acp")
			local second = f.call("delegate_acp", { prompt = "second acp", session = vendor_id })
			expect.falsy(second.is_error, tostring(second.content))
			local load_idx = f.frame_index("acp", "session/load")
			local prompt_idx = f.frame_index("acp", "session/prompt")
			expect.truthy(load_idx, "session/load was not sent")
			expect.truthy(prompt_idx)
			expect.truthy(load_idx < prompt_idx)

			-- Mismatch on session/load fails closed BEFORE session/prompt.
			f.reset_log("acp")
			f.set_scenario("acp", {
				capabilities = { loadSession = true },
				load_session_id = "acp-other-session",
				events = acp_events,
			})
			local bad = f.call("delegate_acp", { prompt = "must not run", session = vendor_id })
			expect.truthy(bad.is_error)
			expect.eq(bad.error_code, "external_agent.process_failed")
			expect.falsy(f.frame_index("acp", "session/prompt"), "session/prompt was sent despite session mismatch")

			-- Agent without loadSession is refused with unsupported.
			f.reset_log("acp")
			f.set_scenario("acp", { capabilities = {}, events = acp_events })
			local unsup = f.call("delegate_acp", { prompt = "cannot load", session = vendor_id })
			expect.truthy(unsup.is_error)
			expect.eq(unsup.error_code, "external_agent.unsupported")
			expect.falsy(f.frame_index("acp", "session/load"))
		end
	)

	it("fails closed on Codex thread/resume mismatch before sending turn/start", function()
		local f = setup({ codex = {} })
		local first = f.call("delegate_codex", { prompt = "first" })
		expect.falsy(first.is_error)
		local vendor_id = first.details.vendor_session

		f.reset_log("codex")
		f.set_scenario("codex", { resume_thread_id = "thread-wrong" })
		local bad = f.call("delegate_codex", { prompt = "must not start turn", session = vendor_id })
		expect.truthy(bad.is_error)
		expect.eq(bad.error_code, "external_agent.process_failed")
		expect.match(bad.content, "different session")
		expect.falsy(f.frame_index("codex", "turn/start"), "turn/start was sent despite thread mismatch")
	end)

	it(
		"refuses foreign/forked sessions, other agents, and option-like ids before spawning, and lists last 3 runs",
		function()
			local f = setup({ codex = {}, claude = {} })
			local current_sid = f.session:info().session_id
			-- Old session / foreign session (simulates a fork carrying parent records).
			f.session:add_record("external-agents/run", {
				run_id = "ext-parent1",
				agent = "codex",
				owner_session = "parent-session-id",
				vendor_session = "thread-parent",
				cwd = mare.cwd,
				status = "completed",
				started_at_ms = mare.task.now() - 5000,
				ended_at_ms = mare.task.now() - 4000,
			})
			-- Another agent's run in this session.
			f.session:add_record("external-agents/run", {
				run_id = "ext-claude1",
				agent = "claude",
				owner_session = current_sid,
				vendor_session = "claude-only-1",
				cwd = mare.cwd,
				status = "completed",
				started_at_ms = mare.task.now() - 3000,
				ended_at_ms = mare.task.now() - 2000,
			})
			-- Four resumable Codex runs so not-found must list only the last 3.
			for i = 1, 4 do
				f.session:add_record("external-agents/run", {
					run_id = "ext-r" .. i,
					agent = "codex",
					owner_session = current_sid,
					vendor_session = "thread-r" .. i,
					cwd = mare.cwd,
					description = "task " .. i,
					status = "completed",
					started_at_ms = mare.task.now() - (1000 * (10 - i)),
					ended_at_ms = mare.task.now() - (1000 * (9 - i)),
				})
			end

			for _, bad_id in ipairs({ "--dangerously-skip-permissions", "-c", "../escape", "a/b", "has space", "" }) do
				local res = f.call("delegate_codex", { prompt = "nope", session = bad_id })
				expect.truthy(res.is_error, "expected error for " .. bad_id)
				expect.eq(res.error_code, "invalid_arguments")
				expect.match(res.content, "Invalid session id")
			end

			local fork_err = f.call("delegate_codex", { prompt = "forked", session = "thread-parent" })
			expect.truthy(fork_err.is_error)
			expect.eq(fork_err.error_code, "invalid_arguments")
			expect.match(fork_err.content, "another mare session")

			local other_err = f.call("delegate_codex", { prompt = "wrong agent", session = "claude-only-1" })
			expect.truthy(other_err.is_error)
			expect.eq(other_err.error_code, "invalid_arguments")
			expect.match(other_err.content, "belongs to claude")

			local missing = f.call("delegate_codex", { prompt = "missing", session = "no-such-run" })
			expect.truthy(missing.is_error)
			expect.eq(missing.error_code, "invalid_arguments")
			expect.match(missing.content, "ext%-r4")
			expect.match(missing.content, "ext%-r3")
			expect.match(missing.content, "ext%-r2")
			expect.falsy(missing.content:find("ext-r1", 1, true), "only the last 3 runs should be listed")

			-- None of those refusals spawned a vendor process.
			expect.eq(#f.log("codex", "argv"), 0)
			expect.eq(#f.log("claude", "argv"), 0)
		end
	)

	it("prevents continuing a vendor session while a run on it is already active", function()
		local f = setup({ codex = { hold = true } })
		local current_sid = f.session:info().session_id
		f.session:add_record("external-agents/run", {
			run_id = "ext-prev",
			agent = "codex",
			owner_session = current_sid,
			vendor_session = "thread-1",
			cwd = mare.cwd,
			status = "completed",
			started_at_ms = mare.task.now() - 2000,
			ended_at_ms = mare.task.now() - 1000,
		})
		local first = f.call("delegate_codex", { prompt = "hold active", session = "thread-1", background = true })
		expect.falsy(first.is_error, tostring(first.content))
		local job_id = first.details.job_id
		wait_until("codex did not start turn", function()
			return f.frame_index("codex", "turn/start") ~= nil
		end)
		wait_until("continued run missing start record", function()
			for _, rec in ipairs(f.records()) do
				if rec.run_id == first.details.run_id and rec.status == "running" then
					return true
				end
			end
		end)

		local second = f.call("delegate_codex", { prompt = "double resume", session = "thread-1" })
		expect.truthy(second.is_error)
		expect.eq(second.error_code, "external_agent.already_running")

		mare.fs.write(f.dirs.codex .. "/release", "go")
		wait_until("first job did not finish", function()
			local j = f.jobs:get(job_id)
			return j and j.status ~= "running"
		end)

		f.set_scenario("codex", {})
		local third = f.call("delegate_codex", { prompt = "after end", session = "thread-1" })
		expect.falsy(third.is_error, tostring(third.content))
	end)

	it("reuses the recorded cwd on resume, lets explicit cwd win, and refuses a missing recorded cwd", function()
		local f = setup({ claude = {} })
		local sub = mare.cwd .. "/ext-resume-sub-" .. mare.crypto.random_hex(4)
		mare.fs.mkdir(sub)
		temp_dirs[#temp_dirs + 1] = sub
		local real_sub = mare.fs.realpath(sub)

		local first = f.call("delegate_claude", { prompt = "in sub", cwd = real_sub })
		expect.falsy(first.is_error, tostring(first.content))
		local vendor_id = first.details.vendor_session

		-- Continuing without cwd reuses sub.
		f.reset_log("claude")
		local second = f.call("delegate_claude", { prompt = "still in sub", session = vendor_id })
		expect.falsy(second.is_error, tostring(second.content))
		local cwds = f.log("claude", "cwd")
		expect.eq(cwds[#cwds], real_sub)

		-- Explicit cwd overrides the recorded cwd.
		f.reset_log("claude")
		local third = f.call("delegate_claude", { prompt = "back to root", session = vendor_id, cwd = mare.cwd })
		expect.falsy(third.is_error, tostring(third.content))
		local cwds3 = f.log("claude", "cwd")
		expect.eq(cwds3[#cwds3], mare.fs.realpath(mare.cwd))

		-- Removing sub refuses resuming that run without cwd and names the directory.
		mare.fs.remove(sub, true)
		f.reset_log("claude")
		local gone = f.call("delegate_claude", { prompt = "missing sub", session = first.details.run_id })
		expect.truthy(gone.is_error)
		expect.eq(gone.error_code, "invalid_arguments")
		expect.truthy(gone.content:find(real_sub, 1, true) ~= nil, tostring(gone.content))
		expect.eq(#f.log("claude", "argv"), 0)
	end)

	it("does not write an end record into a different session after a session switch", function()
		local f = setup({ codex = { hold = true } })
		local current_sid = f.session:info().session_id
		local saved = {}
		local orig_info = f.session.info
		local orig_add = f.session.add_record
		f.session.info = function(self)
			local info = orig_info(self)
			info.session_id = current_sid
			return info
		end
		f.session.add_record = function(self, kind, data, opts)
			if kind == "external-agents/run" then
				saved[#saved + 1] = { session_id = current_sid, status = data.status }
			end
			return orig_add(self, kind, data, opts)
		end

		local first = f.call("delegate_codex", { prompt = "hold", background = true })
		expect.falsy(first.is_error, tostring(first.content))
		local job_id = first.details.job_id
		wait_until("start record not written", function()
			return #saved >= 1
		end)
		-- Simulate switching to session B before the run finishes.
		current_sid = "session-B"
		f.host:get("bus"):emit("session/changed", { session_id = "session-B" })
		mare.fs.write(f.dirs.codex .. "/release", "go")
		wait_until("job did not end", function()
			local j = f.jobs:get(job_id)
			return j == nil or j.status ~= "running"
		end)
		mare.task.sleep(100)
		for _, entry in ipairs(saved) do
			expect.falsy(entry.session_id == "session-B", "wrote external-agents/run record into session-B")
		end
		f.session.info = orig_info
		f.session.add_record = orig_add
	end)

	it("writes a start record and holds the active-session lock for a fresh Claude run", function()
		local sid = "claude-fresh-lock"
		local f = setup({
			claude = {
				hold = true,
				session_id = sid,
				early = { { type = "system", subtype = "init", session_id = sid } },
			},
		})
		local first = f.call("delegate_claude", { prompt = "fresh hold", background = true })
		expect.falsy(first.is_error, tostring(first.content))
		local job_id = first.details.job_id
		wait_until("fresh Claude start record missing", function()
			for _, rec in ipairs(f.records()) do
				if rec.vendor_session == sid and rec.status == "running" then
					return true
				end
			end
		end)
		local dup = f.call("delegate_claude", { prompt = "concurrent resume", session = sid })
		expect.truthy(dup.is_error)
		expect.eq(dup.error_code, "external_agent.already_running")

		mare.fs.write(f.dirs.claude .. "/release", "go")
		wait_until("fresh Claude job did not finish", function()
			local j = f.jobs:get(job_id)
			return j and j.status ~= "running"
		end)
		f.set_scenario("claude", { session_id = sid })
		local next_run = f.call("delegate_claude", { prompt = "after end", session = sid })
		expect.falsy(next_run.is_error, tostring(next_run.content))
	end)

	it("uses the same foreign-frame skip rule on resumed Claude runs", function()
		local f = setup({ claude = {} })
		local first = f.call("delegate_claude", { prompt = "seed" })
		expect.falsy(first.is_error, tostring(first.content))
		local sid = first.details.vendor_session
		f.set_scenario("claude", {
			session_id = sid,
			events = {
				{ type = "system", subtype = "init", session_id = sid },
				{
					type = "assistant",
					session_id = "other-sub-session",
					message = { role = "assistant", content = { { type = "text", text = "IGNORE_ME" } } },
				},
				{ type = "result", subtype = "success", is_error = false, session_id = sid, result = "KEPT_RESULT" },
			},
		})
		local second = f.call("delegate_claude", { prompt = "resume", session = sid })
		expect.falsy(second.is_error, tostring(second.content))
		expect.match(second.content, "KEPT_RESULT")
		expect.falsy(second.content:find("IGNORE_ME", 1, true))
	end)
end)
