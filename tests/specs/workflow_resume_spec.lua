local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local wf_plugin = support.load_plugin("workflow", {
	"workflow.config",
	"workflow.schema",
	"workflow.events",
	"workflow.records",
	"workflow.canon",
	"workflow.replay",
	"workflow.resume",
	"workflow.notice",
	"workflow.vm",
	"workflow.projection",
	"workflow.summary",
	"workflow.policy",
	"workflow.runner",
	"workflow.child_tools",
	"workflow.members",
	"workflow.agent_spawn",
	"workflow.background",
	"workflow.pause",
	"workflow.library",
	"workflow.engine",
	"workflow.commands",
})

local canon = require("workflow.canon")
local commands_mod = require("workflow.commands")
local config = require("workflow.config")
local engine_mod = require("workflow.engine")
local records = require("workflow.records")
local summary_mod = require("workflow.summary")

local META = { name = "fan-out", description = "Fan out and join" }

--- A session store that outlives the engines ("processes") attached to it.
local function new_session()
	local S = { stored = {} }
	function S.info()
		return { session_id = "s-1", session_epoch = "e-1", ephemeral = false, readonly = false }
	end
	function S.identity()
		return "owner:s-1:e-1"
	end
	function S.add_record(_, kind, data)
		S.stored[#S.stored + 1] = { kind = kind, data = mare.json.clone(data) }
		return { durable = true }
	end
	function S.list_records(_, kind)
		return { data = S.of(kind) }
	end
	function S.of(kind)
		local out = {}
		for _, r in ipairs(S.stored) do
			if r.kind == kind then
				out[#out + 1] = mare.json.clone(r.data)
			end
		end
		return out
	end
	--- Forget the records of `kind` that match, as if the process died before writing them.
	function S.drop(kind, match)
		for i = #S.stored, 1, -1 do
			local r = S.stored[i]
			if r.kind == kind and (not match or match(r.data)) then
				table.remove(S.stored, i)
			end
		end
	end
	return S
end

--- One process attached to `session`. `reply(spec)` answers a child; `P.prompts` lists the children
--- that really ran.
local function new_process(session, reply, opts)
	opts = opts or {}
	local cfg = support.default_config(wf_plugin)
	for k, v in pairs(opts.cfg or {}) do
		cfg[k] = v
	end
	cfg = config.normalize(cfg)
	local P = { prompts = {}, specs = {}, jobs = {} }
	local ctx = {
		emit = function() end,
		spawn = function(_, fn)
			return mare.task.spawn(fn)
		end,
	}
	local jobs = {
		track = function(_, spec)
			P.jobs[#P.jobs + 1] = spec
			return { job_id = "job-" .. #P.jobs }
		end,
	}
	P.engine = engine_mod.new({
		ctx = ctx,
		get_cfg = function()
			return cfg
		end,
		svc = { session = session, jobs = jobs, tasks = opts.tasks },
		runner = function(spec, run_opts)
			P.prompts[#P.prompts + 1] = spec.prompt
			P.specs[#P.specs + 1] = spec
			local out = reply(spec, run_opts)
			if type(out) == "string" then
				return { ok = true, status = "completed", text = out }
			end
			return out
		end,
	})
	return P
end

local function echo(spec)
	return "re:" .. spec.prompt
end

local function failed()
	return { ok = false, status = "failed", error = "boom" }
end

local function sorted(list)
	local out = { table.unpack(list) }
	table.sort(out)
	return table.concat(out, ",")
end

local function run_id_of(session, n)
	return session.of("workflow/run-start")[n].run_id
end

describe("workflow resume", function()
	local orig_mode, orig_notify

	before_each(function()
		orig_mode = mare.mode
		orig_notify = mare.ui.notify
		mare.ui.notify = function() end
	end)

	after_each(function()
		mare.mode = orig_mode
		mare.ui.notify = orig_notify
	end)

	it("continues an interrupted run without running its finished agents again", function()
		local script = [[
			local r = parallel({
				function() return agent("first " .. args.topic) end,
				function() return agent("second") end,
			})
			local third = agent("third", {
				schema = { type = "object", properties = { n = { type = "integer" } }, required = { "n" } },
			})
			return { r[1], r[2], third and third.n, agent("fourth") }
		]]
		local function reply(spec)
			if spec.prompt == "third" then
				return { ok = true, status = "completed", structured = { n = 3 } }
			end
			return echo(spec)
		end
		local args = { topic = "x" }
		local clean = new_process(new_session(), reply).engine.run({ meta = META, script = script, args = args })
		expect.falsy(clean.is_error, clean.content)

		local session = new_session()
		new_process(session, reply).engine.run({ meta = META, script = script, args = args })
		local old_id = run_id_of(session, 1)
		-- killed while the fourth agent was running
		session.drop("workflow/run-end")
		session.drop("workflow/run-result")
		session.drop("workflow/agent-end", function(r)
			return r.seq == 4
		end)

		local second = new_process(session, reply)
		local res = second.engine.run({ resume = old_id })
		expect.falsy(res.is_error, res.content)
		expect.eq(second.prompts, { "fourth" })
		expect.eq(mare.json.encode(res.details.result), mare.json.encode(clean.details.result))
		local new_id = run_id_of(session, 2)
		expect.truthy(res.content:find(new_id, 1, true) and res.content:find(old_id, 1, true), res.content)
		expect.match(res.content, "3 reused, 1 ran again")
	end)

	it("reuses pipeline agents whose children finish in another order", function()
		local script = [[
			local r = pipeline(args.items,
				function(item) return agent("read " .. item) end,
				function(text) return agent("check " .. text) end)
			local out = {}
			for i = 1, r.n do out[i] = r[i] or "none" end
			return out
		]]
		local args = { items = mare.json.array({ "a", "b", "c", "d", "e" }) }
		local session = new_session()
		local broken = { ["read d"] = true, ["check re:read a"] = true }
		local first = new_process(session, function(spec)
			mare.task.sleep(spec.prompt:find("a$") and 40 or 2)
			return broken[spec.prompt] and failed() or echo(spec)
		end, { cfg = { max_concurrent_agents = 2 } })
		first.engine.run({ meta = META, script = script, args = args })
		expect.eq(#first.prompts, 9)
		session.drop("workflow/run-end")

		local second = new_process(session, function(spec)
			mare.task.sleep(spec.prompt:find("d$") and 40 or 2)
			return echo(spec)
		end, { cfg = { max_concurrent_agents = 2 } })
		local res = second.engine.run({ resume = run_id_of(session, 1) })
		expect.eq(sorted(second.prompts), "check re:read a,check re:read d,read d")
		expect.eq(res.details.result[1], "re:check re:read a")
		expect.eq(res.details.result[5], "re:check re:read e")
	end)

	it("runs a downstream agent live when its rerun upstream changes the prompt", function()
		local script = [[
			local up = agent("up") or "nothing"
			return agent("down " .. up)
		]]
		local session = new_session()
		new_process(session, function(spec)
			return spec.prompt == "up" and failed() or echo(spec)
		end).engine.run({ meta = META, script = script })

		local second = new_process(session, function(spec)
			return spec.prompt == "up" and "fresh" or echo(spec)
		end)
		session.drop("workflow/run-end")
		local res = second.engine.run({ resume = run_id_of(session, 1) })
		expect.eq(second.prompts, { "up", "down fresh" })
		expect.eq(res.details.result, "re:down fresh")
	end)

	it("hashes what the script asked for, not how it is displayed", function()
		local base = { prompt = "p", type = "general", tools = { "zeta", "alpha", "zeta" }, schema = { a = 1, b = 2 } }
		local function hash(change)
			local input = support.shallow_copy(base)
			for k, v in pairs(change or {}) do
				input[k] = v
			end
			return canon.input_hash(input)
		end
		expect.eq(hash({ tools = { "alpha", "zeta" }, schema = { b = 2, a = 1 } }), hash())
		for key, value in pairs({ prompt = "q", type = "plan", model = "m", tools = { "alpha" }, cwd = "sub" }) do
			expect.truthy(hash({ [key] = value }) ~= hash(), key)
		end

		-- label and phase never reach the hash
		local session = new_session()
		new_process(session, echo).engine.run({
			meta = META,
			script = [[ agent("same", { label = "one", phase = "A" }) return agent("same", { label = "two", phase = "B" }) ]],
		})
		local starts = session.of("workflow/agent-start")
		expect.eq(starts[1].input_hash, starts[2].input_hash)
	end)

	it("reuses agents under another caller's tools and cwd, and keeps the recorded cwd", function()
		local root = mare.cwd
		local session = new_session()
		local script = [[
			agent("done", { tools = { "read", "bash" }, cwd = "sub" })
			return agent("pending", { cwd = "sub" })
		]]
		new_process(session, function(spec)
			return spec.prompt == "pending" and failed() or echo(spec)
		end).engine.run({ meta = META, script = script }, { cwd = root, declared_tools = { "read", "bash" } })
		session.drop("workflow/run-end")

		local second = new_process(session, echo)
		local res = second.engine.run(
			{ resume = run_id_of(session, 1) },
			{ cwd = "/somewhere/else", declared_tools = { "read" } }
		)
		expect.falsy(res.is_error, res.content)
		expect.eq(second.prompts, { "pending" })
		expect.eq(second.specs[1].cwd, root:gsub("/$", "") .. "/sub")
	end)

	it("follows a chain of resumes back to the agent that produced each value", function()
		local script = [[
			local a = agent("a")
			local b = agent("b") or "none"
			return { a, b, agent("c") }
		]]
		local session = new_session()
		new_process(session, function(spec)
			return spec.prompt == "b" and failed() or echo(spec)
		end).engine.run({ meta = META, script = script })
		local first_id = run_id_of(session, 1)
		session.drop("workflow/run-end")

		-- the second attempt reuses "a" and is killed while "b" runs, before it reaches "c"
		new_process(session, echo).engine.run({ resume = first_id })
		local second_id = run_id_of(session, 2)
		session.drop("workflow/run-end")
		for _, kind in ipairs({ "workflow/agent-start", "workflow/agent-end", "workflow/agent-value" }) do
			session.drop(kind, function(r)
				return r.run_id == second_id and r.seq > 1
			end)
		end

		local third = new_process(session, echo)
		local res = third.engine.run({ resume = second_id })
		expect.eq(third.prompts, { "b" })
		expect.eq(res.details.result, { "re:a", "re:b", "re:c" })
		local sources = {}
		for _, r in ipairs(session.of("workflow/agent-end")) do
			if r.run_id == run_id_of(session, 3) then
				sources[r.seq] = r.reused_from or "live"
			end
		end
		expect.eq(sources, { first_id .. "#1", "live", first_id .. "#3" })
	end)

	it("reconstructs older records unchanged and refuses to resume them", function()
		local session = new_session()
		session:add_record(
			"workflow/run-start",
			{ run_id = "wf-old", name = "old", description = "d", meta = META, started_at_ms = 1 }
		)
		session:add_record("workflow/agent-start", { run_id = "wf-old", seq = 1, label = "a", started_at_ms = 2 })
		local run = records.reconstruct(session)[1]
		expect.eq({ run.status, run.agents[1].status, run.resumable }, { "interrupted", "interrupted", false })

		local p = new_process(session, echo)
		local res = p.engine.run({ resume = "wf-old" })
		expect.truthy(res.is_error)
		expect.match(res.content, "without its script")
		expect.truthy(p.engine.run({ resume = "wf-unknown" }).is_error)
		expect.eq(#p.prompts, 0)
	end)

	it("keeps the payload records out of the reconstructed history", function()
		local session = new_session()
		new_process(session, echo).engine.run({ meta = META, script = [[ return agent("a") ]] })
		local read = {}
		local list_records = session.list_records
		session.list_records = function(self, kind)
			read[kind] = true
			return list_records(self, kind)
		end
		local with_payloads = records.reconstruct(session)
		for _, kind in ipairs({ "workflow/run-input", "workflow/agent-value", "workflow/run-result" }) do
			expect.eq(#session.of(kind), 1)
			expect.falsy(read[kind], kind)
			session.drop(kind)
		end
		expect.eq(records.reconstruct(session), with_payloads)
	end)

	it("refuses a nested resume, mixed arguments and a second resume of the same run", function()
		local session = new_session()
		new_process(session, failed).engine.run({ meta = META, script = [[ return agent("a") or "none" ]] })
		session.drop("workflow/run-end")
		local id = run_id_of(session, 1)

		local release = mare.task.token()
		local p = new_process(session, function(spec)
			mare.task.timeout(2000, function()
				release:wait()
			end)
			return echo(spec)
		end)
		mare.mode = "child"
		expect.match(p.engine.run({ resume = id }).content, "depth limit 1")
		mare.mode = orig_mode
		for key, value in pairs({ script = "return 1", meta = META, args = { x = 1 } }) do
			expect.truthy(p.engine.run({ resume = id, [key] = value }).is_error, key)
		end
		expect.eq(#p.prompts, 0)

		-- background: the reservation must outlive the tool call that made it
		local started = p.engine.run({ resume = id, run_in_background = true })
		expect.falsy(started.is_error, started.content)
		expect.match(p.engine.run({ resume = id }).content, "already being resumed")
		expect.match(p.engine.run({ resume = started.details.run_id }).content, "still running")
		release:cancel()
		p.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(#p.prompts, 1)
		expect.falsy(p.engine.run({ resume = id }).is_error)
	end)

	it("returns a completed background run's result after its job output is gone", function()
		local session = new_session()
		local p = new_process(session, echo)
		local started =
			p.engine.run({ meta = META, script = [[ return { answer = agent("a") } ]], run_in_background = true })
		p.jobs[1].handle:wait({ timeout_ms = 5000 })
		local id = run_id_of(session, 1)
		expect.eq(started.details.run_id, id)
		expect.truthy(started.content:find(id, 1, true), started.content)
		expect.eq(session.of("workflow/run-start")[1].job_id, "job-1")

		local later = new_process(session, echo)
		local res = later.engine.run({ resume = id })
		expect.falsy(res.is_error, res.content)
		expect.match(res.content, "re:a")
		expect.eq(#later.prompts, 0)
		expect.eq(#session.of("workflow/run-start"), 1)
	end)

	it("tells the model once about runs a crash left open", function()
		local session = new_session()
		local p = new_process(session, echo)
		p.engine.run({ meta = META, script = [[ return agent("a") ]], run_in_background = true })
		p.jobs[1].handle:wait({ timeout_ms = 5000 })
		p.engine.run({ meta = META, script = [[ return agent("b") ]] })
		local lost, finished = run_id_of(session, 1), run_id_of(session, 2)
		session.drop("workflow/run-end", function(r)
			return r.run_id == lost
		end)

		local orig_read = mare.state.read
		local _state <close> = setmetatable({}, {
			__close = function()
				mare.state.read = orig_read
			end,
		})
		mare.state.read = function()
			return { workflow_enabled = true }
		end
		local notes, renderers = {}, {}
		local function load_session(ev)
			local handlers = {}
			wf_plugin.apply({
				tools = { register = function() end, touch = function() end },
				commands = { register = function() end },
				context = { section = function() end },
				ui = {
					register_entry_renderer = function(_, kind, def)
						renderers[kind] = def
					end,
				},
				session = session,
				agent = {
					notify = function(_, text, opts)
						notes[#notes + 1] = { text = text, opts = opts }
					end,
				},
				emit = function() end,
				on = function(_, name, fn)
					handlers[name] = fn
				end,
				provide = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}, support.default_config(wf_plugin))
			handlers["session/loaded"](ev)
		end

		load_session({ navigated = true })
		expect.eq(#notes, 0)
		load_session({})
		load_session({})
		expect.eq(#notes, 1)
		expect.eq(notes[1].opts.wake, false)
		expect.truthy(notes[1].text:find(lost, 1, true), notes[1].text)
		expect.truthy(notes[1].text:find("job-1", 1, true), notes[1].text)
		expect.falsy(notes[1].text:find(finished, 1, true))

		-- the closing run-end must not draw the run a second time
		expect.truthy(renderers["workflow/run-start"].compact({ data = { run_id = lost } }))
		expect.eq(renderers["workflow/run-end"].compact({ data = { run_id = lost, background = true } }), nil)
	end)

	it("refuses /workflow resume while plan mode is active, pending or unreadable, or when jobs is absent", function()
		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local started = 0
		local plan_state = { active = true, pending = false }
		local plan_err = false
		local svc = { jobs = {
			track = function()
				return { job_id = "job-1" }
			end,
		} }
		local cmd = commands_mod.new({
			svc = svc,
			engine = {
				is_active = function()
					return false
				end,
				run = function()
					started = started + 1
					return { content = "started" }
				end,
			},
			summary = {
				list = function()
					return { { run_id = "wf-1", name = "demo", status = "failed", resumable = true, agents = {} } }
				end,
			},
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
			plan_mode_of = function()
				return {
					state = function()
						if plan_err then
							error("plan mode unavailable")
						end
						return plan_state
					end,
				}
			end,
		})

		cmd.run("resume wf-1")
		expect.match(notices[#notices].msg, "plan mode")
		plan_state = { active = false, pending = true }
		cmd.run("resume wf-1")
		expect.match(notices[#notices].msg, "plan mode")
		plan_state = { active = false, pending = false }
		plan_err = true
		cmd.run("resume")
		expect.match(notices[#notices].msg, "plan mode")
		expect.eq(started, 0)

		plan_err = false
		svc.jobs = nil
		cmd.run("resume wf-1")
		expect.match(notices[#notices].msg, "needs the jobs service")
		expect.eq(started, 0)
	end)

	it("resumes from /workflow resume picker with command-origin context and lists latest 10 in status", function()
		local orig_select = mare.ui.select
		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.ui.select = orig_select
			end,
		})

		local root = mare.cwd
		local session = new_session()
		local script = [[
			agent("done", { tools = { "read", "bash" }, cwd = "sub" })
			return agent("pending", { cwd = "sub" })
		]]
		new_process(session, function(spec)
			return spec.prompt == "pending" and failed() or echo(spec)
		end).engine.run({ meta = META, script = script }, { cwd = root, declared_tools = { "read", "bash" } })
		local old_id = run_id_of(session, 1)
		session.drop("workflow/run-end")

		local summary = summary_mod.create({ ui = { register_entry_renderer = function() end } }, { session = session })
		summary.rebuild()
		local second = new_process(session, echo)
		local picked_opts = nil
		mare.ui.select = function(opts)
			picked_opts = opts
			return 1
		end
		local seen_origin = nil
		local orig_run = second.engine.run
		local wrapped_engine = {
			is_active = second.engine.is_active,
			run = function(params, origin)
				seen_origin = origin
				return orig_run(params, origin)
			end,
		}
		local cmd = commands_mod.new({
			svc = {
				session = session,
				jobs = {
					track = function()
						return { job_id = "job-check" }
					end,
				},
			},
			engine = wrapped_engine,
			summary = summary,
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
			plan_mode_of = function()
				return nil
			end,
		})

		cmd.run("resume")
		expect.truthy(picked_opts and #picked_opts.items == 1)
		expect.match(picked_opts.items[1].label, "interrupted")
		expect.match(picked_opts.items[1].label, "fan%-out")
		expect.match(picked_opts.items[1].label, "1/2")
		expect.truthy(picked_opts.items[1].preview)
		expect.eq(seen_origin, {})
		second.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(second.prompts, { "pending" })
		expect.eq(second.specs[1].cwd, root:gsub("/$", "") .. "/sub")
		local resume_notice = notices[#notices].msg
		expect.match(resume_notice, "^Resumed fan%-out in the background %(wf%-%x+%)%. Check /workflow status%.$")
		expect.falsy(resume_notice:find("job_output", 1, true), resume_notice)

		-- cancel picker starts nothing
		local before_count = #second.jobs
		mare.ui.select = function()
			return nil, "cancelled"
		end
		cmd.run("resume")
		expect.eq(#second.jobs, before_count)

		-- status caps at latest 10 runs and marks resumable when no picker is available
		mare.ui.select = nil
		local many = {}
		for i = 1, 12 do
			many[i] = {
				run_id = ("wf-%02d"):format(i),
				name = "run-" .. i,
				status = "completed",
				resumable = i % 2 == 0,
				started_at_ms = math.floor(mare.task.now()) - (12 - i) * 60000,
				agents = {},
				counts = { completed = 1, total = 2 },
			}
		end
		local status_cmd = commands_mod.new({
			svc = {},
			engine = second.engine,
			summary = {
				list = function()
					return many
				end,
			},
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
		})
		status_cmd.run("status")
		local msg = notices[#notices].msg
		expect.truthy(msg:find("wf-12", 1, true), msg)
		expect.truthy(msg:find("wf-03", 1, true), msg)
		expect.falsy(msg:find("wf-02", 1, true), msg)
		expect.truthy(msg:find("resumable", 1, true), msg)
		expect.truthy(msg:find("Usage: /workflow on|off|status", 1, true), msg)
	end)

	it("exposes resumable/resume_of/reused in snapshot and loads result_text lazily in inspect only", function()
		local session = new_session()
		local p = new_process(session, function(spec)
			return spec.prompt == "b" and failed() or echo(spec)
		end)
		p.engine.run({ meta = META, script = [[ local a = agent("a") return agent("b") or a ]] })
		local first_id = run_id_of(session, 1)
		session.drop("workflow/run-end")
		session.drop("workflow/run-result")

		local p2 = new_process(session, echo)
		p2.engine.run({ resume = first_id })
		local second_id = run_id_of(session, 2)

		local result_reads = 0
		local orig_list = session.list_records
		session.list_records = function(self, kind)
			if kind == "workflow/run-result" then
				result_reads = result_reads + 1
			end
			return orig_list(self, kind)
		end

		local sum = summary_mod.create({ ui = { register_entry_renderer = function() end } }, { session = session })
		sum.rebuild()
		expect.eq(result_reads, 0)

		local snap = sum.snapshot(true, "workflow")
		expect.eq(result_reads, 0)
		local snap_run = snap.runs[2]
		expect.eq(snap_run.resumable, true)
		expect.eq(snap_run.resume_of, first_id)
		expect.eq(snap_run.reused, 1)
		expect.eq(snap_run.result_text, nil)

		local detail = sum.inspect(second_id)
		expect.eq(result_reads, 1)
		expect.eq(detail.resume_of, first_id)
		expect.eq(detail.reused, 1)
		expect.match(detail.result_text, "re:b")

		local rendered = mare.json.encode(summary_mod.render_run(detail, false))
		expect.truthy(rendered:find("resumed from " .. first_id, 1, true), rendered)
		expect.truthy(rendered:find("1 reused", 1, true), rendered)
	end)

	it("drains in-flight children on /workflow pause, parks new calls, and resumes from paused", function()
		local script = [[
			local r = parallel({
				function() return agent("first") end,
				function() return agent("second") end,
			})
			return { r[1], r[2], agent("third") }
		]]
		local session = new_session()
		local both_started_tx, both_started_rx = mare.task.channel(1)
		local release = mare.task.token()
		local inflight = 0
		local p = new_process(session, function(spec)
			if spec.prompt == "first" or spec.prompt == "second" then
				inflight = inflight + 1
				if inflight == 2 then
					both_started_tx:try_send(true)
				end
				mare.task.timeout(5000, function()
					release:wait()
				end)
			end
			return echo(spec)
		end)

		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local started = p.engine.run({ meta = META, script = script, run_in_background = true })
		expect.falsy(started.is_error, started.content)
		local paused_id = started.details.run_id
		mare.task.timeout(5000, function()
			both_started_rx:recv()
		end)

		local sum = summary_mod.create({ ui = { register_entry_renderer = function() end } }, { session = session })
		local cmd = commands_mod.new({
			svc = { session = session },
			engine = p.engine,
			summary = sum,
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
		})
		cmd.run("pause")
		expect.truthy(notices[#notices].msg:find("Pausing workflow " .. paused_id, 1, true), notices[#notices].msg)

		release:cancel()
		local jst = p.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(jst.code, 0)
		local out = p.jobs[1].handle:read({ max_bytes = 65536 }).text
		expect.match(out, "was paused by the user")
		expect.match(out, "Do not resume it unless the user asks")
		expect.eq(sorted(p.prompts), "first,second")
		expect.eq(#session.of("workflow/agent-start"), 2)
		expect.eq(#session.of("workflow/agent-value"), 2)
		expect.eq(session.of("workflow/run-end")[1].status, "paused")
		expect.eq(#session.of("workflow/run-result"), 0)

		sum.rebuild()
		local snap = sum.snapshot(true, "workflow")
		expect.eq(snap.counts.paused, 1)
		expect.eq(snap.counts.failed, 0)

		local resumed = new_process(session, echo)
		local res = resumed.engine.run({ resume = paused_id })
		expect.falsy(res.is_error, res.content)
		expect.eq(resumed.prompts, { "third" })
		expect.eq(res.details.result, { "re:first", "re:second", "re:third" })
	end)

	it("settles as paused when pause wins during the last in-flight child, and cancel beats pause", function()
		-- Case 1: pause wins during the last in-flight child
		local session = new_session()
		local entered_tx, entered_rx = mare.task.channel(1)
		local release = mare.task.token()
		local p = new_process(session, function(spec)
			entered_tx:try_send(true)
			mare.task.timeout(5000, function()
				release:wait()
			end)
			return echo(spec)
		end)
		local started = p.engine.run({ meta = META, script = [[ return agent("only") ]], run_in_background = true })
		mare.task.timeout(5000, function()
			entered_rx:recv()
		end)
		local ok_pause = p.engine.pause(started.details.run_id)
		expect.eq(ok_pause, true)
		release:cancel()
		local jst = p.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(jst.code, 0)
		expect.eq(session.of("workflow/run-end")[1].status, "paused")
		expect.eq(#session.of("workflow/agent-value"), 1)
		expect.eq(#session.of("workflow/run-result"), 0)

		-- Case 2: external cancel (job_kill) beats pause immediately
		local session2 = new_session()
		local entered2_tx, entered2_rx = mare.task.channel(1)
		local hold2 = mare.task.token()
		local p2 = new_process(session2, function(spec, run_opts)
			entered2_tx:try_send(true)
			mare.task.timeout(5000, function()
				mare.task.select(function()
					run_opts.cancel:wait()
				end, function()
					hold2:wait()
				end)
			end)
			if run_opts.cancel:is_cancelled() then
				return { ok = false, status = "cancelled", error = "cancelled" }
			end
			return echo(spec)
		end)
		local started2 = p2.engine.run({ meta = META, script = [[ return agent("held") ]], run_in_background = true })
		mare.task.timeout(5000, function()
			entered2_rx:recv()
		end)
		p2.engine.pause(started2.details.run_id)
		p2.jobs[1].handle:kill()
		p2.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(session2.of("workflow/run-end")[1].status, "cancelled")
	end)

	it("holds back queued agents on pause, counts only running children, and resumes them", function()
		local script = [[
			local f = {}
			for i = 1, 8 do
				f[i] = function() return agent("p" .. i) end
			end
			local r = parallel(f)
			return { r, agent("after") }
		]]
		local session = new_session()
		local finished_tasks = {}
		local tasks_mock = {
			register = function()
				return function() end
			end,
			update = function() end,
			finish = function(_, task_id, status)
				finished_tasks[task_id] = status
			end,
		}
		local two_tx, two_rx = mare.task.channel(1)
		local release = mare.task.token()
		local n = 0
		local p = new_process(session, function(spec)
			n = n + 1
			if n == 2 then
				two_tx:try_send(true)
			end
			mare.task.timeout(5000, function()
				release:wait()
			end)
			return echo(spec)
		end, { cfg = { max_concurrent_agents = 2 }, tasks = tasks_mock })

		local st = p.engine.run({ meta = META, script = script, run_in_background = true })
		expect.falsy(st.is_error, st.content)
		local paused_id = st.details.run_id
		mare.task.timeout(5000, function()
			two_rx:recv()
		end)
		-- With max_concurrent_agents = 2, the VM spawns 4 workers: 2 run and 2 wait in the semaphore queue.
		local waited = 0
		while #session.of("workflow/agent-start") < 4 and waited < 100 do
			mare.task.sleep(10)
			waited = waited + 1
		end
		mare.task.sleep(20)
		local before = #p.prompts
		expect.eq(before, 2)

		local ok_pause, pause_msg = p.engine.pause(paused_id)
		expect.eq(ok_pause, true)
		expect.match(pause_msg, "waiting for 2 in%-flight agents")

		release:cancel()
		local jst = p.jobs[1].handle:wait({ timeout_ms = 8000 })
		expect.eq(jst.code, 0)
		expect.eq(#p.prompts, 2)
		local out = p.jobs[1].handle:read({ max_bytes = 65536 }).text
		expect.match(out, "was paused by the user")
		expect.match(out, "2 of 4 agents finished")
		expect.eq(session.of("workflow/run-end")[1].status, "paused")
		expect.eq(#session.of("workflow/run-result"), 0)

		local completed, cancelled = 0, 0
		for _, r in ipairs(session.of("workflow/agent-end")) do
			if r.status == "completed" then
				completed = completed + 1
			elseif r.status == "cancelled" then
				cancelled = cancelled + 1
				expect.eq(r.error, "paused")
			end
			expect.eq(finished_tasks[paused_id .. "#" .. r.seq], r.status)
		end
		expect.eq(completed, 2)
		expect.eq(cancelled, 2)

		local resumed = new_process(session, echo, { cfg = { max_concurrent_agents = 2 } })
		local res = resumed.engine.run({ resume = paused_id })
		expect.falsy(res.is_error, res.content)
		expect.eq(#resumed.prompts, 7)
		expect.eq(res.details.result[2], "re:after")

		-- Cancel still wins immediately while queued agents are parked after a pause.
		local session2 = new_session()
		local two2_tx, two2_rx = mare.task.channel(1)
		local hold2 = mare.task.token()
		local m = 0
		local p2 = new_process(session2, function(spec, run_opts)
			m = m + 1
			if m == 2 then
				two2_tx:try_send(true)
			end
			mare.task.timeout(5000, function()
				mare.task.select(function()
					run_opts.cancel:wait()
				end, function()
					hold2:wait()
				end)
			end)
			if run_opts.cancel:is_cancelled() then
				return { ok = false, status = "cancelled", error = "cancelled" }
			end
			return echo(spec)
		end, { cfg = { max_concurrent_agents = 2 } })
		local st2 = p2.engine.run({ meta = META, script = script, run_in_background = true })
		mare.task.timeout(5000, function()
			two2_rx:recv()
		end)
		waited = 0
		while #session2.of("workflow/agent-start") < 4 and waited < 100 do
			mare.task.sleep(10)
			waited = waited + 1
		end
		mare.task.sleep(20)
		p2.engine.pause(st2.details.run_id)
		mare.task.sleep(50)
		p2.jobs[1].handle:kill()
		p2.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(#p2.prompts, 2)
		expect.eq(session2.of("workflow/run-end")[1].status, "cancelled")
	end)

	it("opens a picker for /workflow status, requires explicit Resume, and falls back when unavailable", function()
		local orig_select = mare.ui.select
		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.ui.select = orig_select
			end,
		})

		local runs = {}
		local now = math.floor(mare.task.now())
		for i = 1, 12 do
			runs[i] = {
				run_id = ("wf-%02d"):format(i),
				name = "run-" .. i,
				status = i == 12 and "paused" or (i == 11 and "completed" or "failed"),
				resumable = i % 2 == 0,
				started_at_ms = now - (12 - i) * 60000,
				agents = {},
				counts = { completed = 1, total = 2 },
			}
		end
		local resumed_ids = {}
		local cmd = commands_mod.new({
			svc = {
				jobs = {
					track = function()
						return { job_id = "job-1" }
					end,
				},
			},
			engine = {
				is_active = function(id)
					return id == "wf-10"
				end,
				run = function(params)
					resumed_ids[#resumed_ids + 1] = params.resume
					return { content = "resumed " .. params.resume }
				end,
			},
			summary = {
				list = function()
					return runs
				end,
			},
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
		})

		-- Selecting a resumable run opens a second picker; choosing Close (1) starts nothing.
		local calls = {}
		local answers = { 1, 1 }
		mare.ui.select = function(opts)
			calls[#calls + 1] = opts
			return table.remove(answers, 1)
		end
		cmd.run("status")
		expect.eq(#calls, 2)
		expect.match(calls[1].title, "Workflow is on")
		expect.match(calls[1].title, "10 latest of 12")
		expect.eq(#calls[1].items, 10)
		expect.eq(calls[1].items[1].detail, "wf-12")
		expect.match(calls[1].items[1].label, "resumable")
		expect.truthy(calls[1].items[1].preview)
		expect.eq(calls[1].items[10].detail, "wf-03")
		-- wf-10 is active, so it must not be marked resumable
		expect.falsy(calls[1].items[3].label:find("resumable", 1, true))
		expect.eq(calls[2].items[1].label, "Close")
		expect.eq(calls[2].items[2].label, "Resume")
		expect.eq(#resumed_ids, 0)

		-- Explicit Resume (2) starts the run.
		answers = { 1, 2 }
		cmd.run("status")
		expect.eq(resumed_ids, { "wf-12" })

		-- Non-resumable run (wf-11 is index 2) opens no second picker and starts nothing.
		calls = {}
		answers = { 2 }
		cmd.run("status")
		expect.eq(#calls, 1)
		expect.eq(#resumed_ids, 1)

		-- Unavailable picker (mare -p / headless RPC) falls back to the text list.
		mare.ui.select = function()
			return nil, "unavailable"
		end
		cmd.run("status")
		local msg = notices[#notices].msg
		expect.truthy(msg:find("wf-12", 1, true), msg)
		expect.truthy(msg:find("wf-03", 1, true), msg)
		expect.falsy(msg:find("wf-02", 1, true), msg)
		expect.truthy(msg:find("resumable", 1, true), msg)
	end)
end)
