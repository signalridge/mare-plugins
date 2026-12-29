local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

support.preload_modules(
	"schedule",
	{ "schedule.policy", "schedule.loop_store", "schedule.scheduler", "schedule.interface" }
)
local policy = require("schedule.policy")
local make_scheduler = require("schedule.scheduler")
local make_interface = require("schedule.interface")

describe("schedule /loop scheduler", function()
	local now, timers, listeners, current, calls, loop_notices, identity, cancel_calls
	local orig_now, orig_mode, orig_notify, orig_connected, orig_args
	local ctx, scheduler, records, ui_notices, spawned

	local function active_timers()
		local n = 0
		for _, t in ipairs(timers) do
			if not t.cancelled and not t.fired then
				n = n + 1
			end
		end
		return n
	end

	local function advance(ms)
		local target = now + ms
		while true do
			local due
			for _, t in ipairs(timers) do
				if not t.cancelled and not t.fired and t.due <= target and (not due or t.due < due.due) then
					due = t
				end
			end
			if not due then
				now = target
				return
			end
			now, due.fired = due.due, true
			due.fn()
		end
	end

	local function create(prompt, interval)
		return assert(scheduler.create(nil, nil, prompt, interval))
	end

	local function control(action, id)
		return scheduler.control(nil, nil, action, id)
	end

	local function finish(err)
		local turn = current
		current = nil
		listeners["turn/completed"]({ turn_id = turn, error = err })
		advance(0)
	end

	-- Let the record writer drain; the clock is fake, so yielding is enough.
	local function flush()
		for _ = 1, 50 do
			mare.task.yield()
		end
	end

	-- End this scheduler as a process exit does, then start one over the same session records.
	local function restart(next_identity, downtime_ms)
		flush()
		listeners["app/shutdown"]()
		listeners.dispose()
		for _, task in ipairs(spawned) do
			task:abort()
		end
		mare.g["schedule.loops_announced"] = nil
		current, listeners, spawned = nil, {}, {}
		now = now + (downtime_ms or 0)
		identity = next_identity or { session_id = identity.session_id, session_epoch = identity.session_epoch .. "+" }
		scheduler = make_scheduler(ctx)
	end

	before_each(function()
		now = 0
		records, ui_notices, spawned = {}, {}, {}
		mare.g["schedule.loops_announced"] = nil
		orig_mode, mare.mode = mare.mode, "tui"
		orig_args, mare.args = mare.args, {}
		mare.g["schedule.ui_ready"] = nil
		orig_notify, orig_connected = mare.ui.notify, mare.ui.connected
		mare.ui.notify = function(text)
			ui_notices[#ui_notices + 1] = text
		end
		mare.ui.connected = function()
			return true
		end
		timers = {}
		listeners = {}
		current = nil
		calls = {}
		loop_notices = {}
		identity = { session_id = "A", session_epoch = "one" }

		orig_now = mare.task.now
		mare.task.now = function()
			return now
		end

		ctx = support.adapt_mock({ session = {}, agent = {} })
		function ctx.session:info()
			return identity
		end
		function ctx.session:switching()
			return false
		end
		function ctx.session:identity()
			return identity.session_id .. "/" .. identity.session_epoch
		end
		-- As the core does inside a tool call, the write yields before it lands.
		function ctx.session:add_record(kind, data, opts)
			mare.task.yield()
			assert(opts.owner == self:identity(), "stale session owner")
			records[#records + 1] = { kind = kind, data = mare.json.decode(mare.json.encode(data)) }
			return { durable = false, record_id = tostring(#records) }
		end
		function ctx.session:list_records(kind)
			local rows = mare.json.array({})
			for _, record in ipairs(records) do
				if record.kind == kind then
					rows[#rows + 1] = record.data
				end
			end
			return { data = rows }
		end
		function ctx:spawn(fn)
			local task = mare.task.spawn(fn)
			spawned[#spawned + 1] = task
			return task
		end
		function ctx.agent:get()
			return { turn_id = current, busy = current ~= nil }
		end
		function ctx.agent:notify(text, opts)
			loop_notices[#loop_notices + 1] = { text = text, wake = opts and opts.wake }
			return true
		end
		function ctx.agent:prompt(text, opts)
			if opts and opts.expected_session then
				expect.eq(opts.expected_session.session_id, identity.session_id)
			end
			if current then
				error(mare.error("busy", "agent is busy"), 0)
			end
			current = "turn-" .. (#calls + 1)
			calls[#calls + 1] = { text = text, turn = current, at = now }
			return { status = "started", turn_id = current }
		end
		function ctx:after(delay, fn)
			local handle = { due = now + delay, fn = fn }
			function handle:abort()
				self.cancelled = true
			end
			timers[#timers + 1] = handle
			return handle
		end
		function ctx:on(event, fn)
			listeners[event] = fn
		end
		function ctx:effect(setup)
			local fn = setup()
			listeners.dispose = fn
		end
		-- core agent:cancel (v1.2.1): cancels only the named turn, and only while it is the active
		-- one; always returns a table, with turn_id set only when a turn was cancelled. The queue is
		-- cleared unless clear_queue = false.
		cancel_calls = {}
		function ctx.agent:cancel(req)
			cancel_calls[#cancel_calls + 1] = req
			if current and current == req.turn_id then
				local turn = current
				current = nil
				return { removed = {}, turn_id = turn }
			end
			return { removed = {} }
		end

		scheduler = make_scheduler(ctx)
	end)

	after_each(function()
		if listeners and listeners.dispose then
			listeners.dispose()
		end
		for _, task in ipairs(spawned) do
			task:abort()
		end
		mare.task.now, mare.mode, mare.args = orig_now, orig_mode, orig_args
		mare.ui.notify, mare.ui.connected = orig_notify, orig_connected
	end)

	it("rejects intervals under 60s and maintains a single next-due timer across multiple tasks", function()
		expect.falsy(scheduler.create(nil, nil, "too short", 59999))

		local single_a = create("one", 60000)
		local single_b = create("two", 120000)
		local single_c = create("three", 180000)
		expect.eq(active_timers(), 1)
		expect.truthy(control("pause", single_b))
		expect.eq(active_timers(), 1)
		expect.truthy(control("stop", single_a))
		expect.truthy(control("stop", single_b))
		expect.truthy(control("stop", single_c))
		expect.eq(active_timers(), 0)
	end)

	it("runs fixed-interval tasks, supports pause/resume/stop, and preserves prompt text", function()
		local fixed = create("/lua must remain text", 60000)
		advance(59999)
		expect.eq(#calls, 0)
		advance(1)
		expect.eq(#calls, 1)
		expect.truthy(calls[1].text:find("/lua must remain text", 1, true))

		finish()
		advance(60000)
		expect.eq(#calls, 2)
		finish()

		expect.truthy(control("pause", fixed))
		advance(600000)
		expect.eq(#calls, 2)
		expect.truthy(control("resume", fixed))
		advance(59999)
		expect.eq(#calls, 2)
		advance(1)
		expect.eq(#calls, 3)

		expect.truthy(control("stop", fixed))
		expect.eq(current, nil)
		expect.eq(#scheduler.list(), 0)
	end)

	it("supports adaptive scheduling with submit validation and fallback", function()
		local adaptive = create("watch")
		advance(60000)
		local prompt = calls[#calls].text
		local id, rev, token = prompt:match("task_id=(%d+), revision=(%d+), run_token=([%x]+)")
		expect.eq(id, adaptive)

		local args = { task_id = id, revision = tonumber(rev), run_token = token, delay_ms = 59999, reason = "bad" }
		expect.falsy(scheduler.submit(nil, nil, args))
		args.delay_ms = 3600000
		expect.truthy(scheduler.submit(nil, nil, args))
		expect.falsy(scheduler.submit(nil, nil, args))

		finish()
		expect.eq(scheduler.list()[1].effective_delay, 3600000)
		advance(3600000)
		finish()
		expect.truthy(scheduler.list()[1].delay_reason:find("No valid interval", 1, true))
		expect.truthy(control("stop", adaptive))
	end)

	it("defers during busy periods and pauses on aborted turn", function()
		current = "human"
		local pending = create("pending", 60000)
		advance(180000)
		expect.truthy(scheduler.list()[1].pending)
		expect.eq(current, "human")

		local before = #calls
		finish()
		expect.eq(#calls, before + 1)
		finish("aborted")
		expect.eq(scheduler.list()[1].status, "paused")
		expect.truthy(control("stop", pending))
	end)

	it("keeps task active and pending when foreground input is owned", function()
		local foreground_blocked = true
		local orig_prompt = ctx.agent.prompt
		function ctx.agent:prompt(text, opts)
			if foreground_blocked then
				return { status = "foreground", error = "owned input must be resumed first" }
			end
			return orig_prompt(self, text, opts)
		end

		local fg_task = create("wait for foreground", 60000)
		local fg_before = #calls
		advance(60000)
		expect.eq(#calls, fg_before)
		expect.eq(scheduler.list()[1].status, "active")
		expect.eq(scheduler.list()[1].pending, true)

		foreground_blocked = false
		finish()
		expect.eq(#calls, fg_before + 1)
		finish()
		expect.truthy(control("stop", fg_task))
	end)

	it("stops /loop without draining queued input and reports cancellation only when it happened (#192)", function()
		local running = create("running", 60000)
		advance(60000)
		expect.eq(current, "turn-1")
		local ok, note = control("stop", running)
		expect.truthy(ok)
		expect.eq(note, "Cancellation requested for running task")
		expect.eq(cancel_calls[#cancel_calls].turn_id, "turn-1")
		expect.eq(cancel_calls[#cancel_calls].clear_queue, false)

		-- owned turn is no longer the active one: cancel returns a table without turn_id
		local stale = create("stale", 60000)
		advance(60000)
		local owned = current
		current = "human"
		local ok2, note2 = control("stop", stale)
		expect.truthy(ok2)
		expect.eq(note2, "Task stopped")
		expect.eq(cancel_calls[#cancel_calls].turn_id, owned)
		expect.eq(cancel_calls[#cancel_calls].clear_queue, false)
		expect.eq(current, "human")

		-- session change cancels owned turns but keeps the queue too
		current = nil
		create("on switch", 60000)
		advance(60000)
		listeners["session/changed"]({ reason = "switch" })
		expect.eq(cancel_calls[#cancel_calls].clear_queue, false)
	end)

	it("retries a busy/foreground-rejected due task on a bounded timer and on settle/compact (#192)", function()
		-- busy without turn/completed (e.g. a manual /compact or a modal)
		local blocked = "busy"
		local orig_prompt = ctx.agent.prompt
		function ctx.agent:prompt(text, opts)
			if blocked then
				return { status = blocked, error = "not now" }
			end
			return orig_prompt(self, text, opts)
		end
		local task = create("retry me", 60000)
		advance(60000)
		expect.eq(#calls, 0)
		expect.eq(scheduler.list()[1].pending, true)
		blocked = nil
		advance(5000)
		expect.eq(#calls, 1)
		finish()

		-- foreground rejection, then agent/settled re-pumps before the retry timer fires
		blocked = "foreground"
		advance(60000)
		expect.eq(#calls, 1)
		blocked = nil
		listeners["agent/settled"]({ busy = false })
		advance(0)
		expect.eq(#calls, 2)
		finish()

		-- compact/completed re-pumps too; agent/settled with busy = true does not
		blocked = "busy"
		advance(60000)
		blocked = nil
		listeners["agent/settled"]({ busy = true })
		advance(0)
		expect.eq(#calls, 2)
		listeners["compact/completed"]({})
		advance(0)
		expect.eq(#calls, 3)
		finish()
		expect.truthy(control("stop", task))
	end)

	it("expires paused tasks after 7 days and rejects resume", function()
		local expiring = create("seven days", 60000)
		expect.truthy(control("pause", expiring))
		advance(7 * 24 * 60 * 60000)
		expect.eq(scheduler.list()[1].status, "expired")
		expect.falsy(control("resume", expiring))
		expect.truthy(control("stop", expiring))
	end)

	it("rejects /loop intervals of 7d or longer while 6d fires once before 7d expiry", function()
		local seven_days = 7 * 24 * 60 * 60000
		local eight_days = 8 * 24 * 60 * 60000
		local six_days = 6 * 24 * 60 * 60000

		for _, spec in ipairs({ "7d", "8d", "104249992d" }) do
			local parsed, perr = policy.interval(spec)
			expect.eq(parsed, nil)
			expect.truthy(perr and (perr:find("7%-day") or perr:find("seven%-day")))
		end

		for _, ms in ipairs({ seven_days, eight_days }) do
			local created, cerr = scheduler.create(nil, nil, "too infrequent", ms)
			expect.eq(created, nil)
			expect.truthy(cerr and (cerr:find("7%-day") or cerr:find("seven%-day")))
		end

		local loop_cmd
		local ui_notices = {}
		local orig_notify = mare.ui.notify
		mare.ui.notify = function(msg, level)
			ui_notices[#ui_notices + 1] = { msg = msg, level = level }
		end
		local iface_ctx = {
			commands = {
				register = function(_, name, def)
					if name == "loop" then
						loop_cmd = def
					end
				end,
			},
			tools = { register = function() end },
		}
		make_interface(iface_ctx, scheduler)
		loop_cmd.run("7d check dashboard")
		expect.eq(#scheduler.list(), 0)
		expect.eq(ui_notices[#ui_notices].level, "error")
		expect.truthy(ui_notices[#ui_notices].msg:find("7%-day") or ui_notices[#ui_notices].msg:find("seven%-day"))
		loop_cmd.run("8d check dashboard")
		expect.eq(#scheduler.list(), 0)
		expect.eq(ui_notices[#ui_notices].level, "error")
		mare.ui.notify = orig_notify

		expect.eq(policy.interval("6d"), six_days)
		local id6 = create("six days", six_days)
		advance(six_days - 1)
		expect.eq(#calls, 0)
		advance(1)
		expect.eq(#calls, 1)
		finish()
		advance(24 * 60 * 60000)
		expect.eq(scheduler.list()[1].status, "expired")
		expect.truthy(control("stop", id6))
	end)

	it(
		"clears tasks on session switch, emits fork reminder only when non-empty, and rejects create after dispose",
		function()
			local old = create("old", 60000)
			identity = { session_id = "B", session_epoch = "two" }
			listeners["session/changed"]({ id = "B", reason = "switch" })
			advance(60000)
			expect.eq(#scheduler.list(), 0)
			expect.falsy(control("resume", old))
			expect.eq(#loop_notices, 0)

			local fork_src = create("fork-src", 60000)
			expect.truthy(fork_src)
			identity = { session_id = "C", session_epoch = "three" }
			listeners["session/changed"]({ id = "C", reason = "fork" })
			expect.eq(#scheduler.list(), 0)
			expect.eq(#loop_notices, 1)
			expect.eq(loop_notices[1].wake, false)
			expect.truthy(loop_notices[1].text:find("forked session", 1, true))

			identity = { session_id = "D", session_epoch = "four" }
			listeners["session/changed"]({ id = "D", reason = "fork" })
			expect.eq(#loop_notices, 1)

			listeners.dispose()
			expect.falsy(scheduler.create(nil, nil, "disposed"))
		end
	)

	it(
		"defers /loop delivery while plan_mode is active or pending, sets input_context.schedule, and tracks step-ready turns",
		function()
			local pm_state = { active = false, pending = true }
			local submitted_opts = {}
			local orig_prompt = ctx.agent.prompt
			function ctx.agent:prompt(text, opts)
				submitted_opts[#submitted_opts + 1] = opts
				return orig_prompt(self, text, opts)
			end
			local step_vote = nil
			function ctx:on(ev, fn)
				listeners[ev] = fn
			end
			local voters = {}
			ctx.policy = {
				voter = function(_, ev, fn)
					voters[ev] = fn
				end,
			}
			local pm_sched = make_scheduler(ctx, function()
				return {
					state = function()
						return pm_state
					end,
				}
			end)

			local id = assert(pm_sched.create(nil, nil, "loop-pm", 60000))
			advance(60000)
			-- Deferred while plan_mode pending == true
			expect.eq(#calls, 0)
			expect.eq(pm_sched.list()[1].pending, true)

			-- Un-gate via plan-mode/changed -> delivers immediately with input_context.schedule
			pm_state = { active = false, pending = false }
			listeners["plan-mode/changed"](pm_state)
			advance(0)
			expect.eq(#calls, 1)
			expect.truthy(submitted_opts[1].input_context and submitted_opts[1].input_context.schedule)
			expect.eq(submitted_opts[1].input_context.schedule.loop, true)
			expect.eq(submitted_opts[1].input_context.schedule.task_id, id)

			-- Tracked turn passes agent/step-ready plan-mode voter when inactive, denies if plan_mode flips active
			expect.eq(voters["agent/step-ready"]({ turn_id = current }), nil)
			pm_state = { active = true, pending = false }
			local vote = voters["agent/step-ready"]({ turn_id = current })
			expect.eq(vote.decision, "deny")
			expect.truthy(pm_sched.control(nil, nil, "stop", id))
		end
	)

	it(
		"formats /loop list due and expires timestamps as human-readable time instead of epoch ms floats (#88)",
		function()
			now = 1796313000000
			local cmds, notices = {}, {}
			local orig_notify = mare.ui.notify
			local _restore_n <close> = setmetatable({}, {
				__close = function()
					mare.ui.notify = orig_notify
				end,
			})
			mare.ui.notify = function(text, level)
				notices[#notices + 1] = { text = text, level = level }
			end
			local iface_ctx = support.adapt_mock({
				commands = {
					register = function(_, name, def)
						cmds[name] = def
					end,
				},
				tools = { register = function() end },
			})
			make_interface(iface_ctx, scheduler)
			assert(scheduler.create(nil, nil, "check ci", 60000))
			cmds.loop.run("list")
			expect.eq(#notices, 1)
			local out = notices[1].text
			expect.falsy(out:find("1796313", 1, true), "raw epoch ms float leaked in /loop list: " .. out)
			expect.falsy(out:find("%.0%s"), "raw .0 float leaked in /loop list: " .. out)
			expect.truthy(out:find("due=", 1, true))
			expect.truthy(out:find("expires=", 1, true))
			expect.match(out, "%d%d:%d%d")
		end
	)

	it(
		"rejects /loop control commands with non-numeric IDs and interval-only args without creating loops (#98)",
		function()
			local cmds, notices = {}, {}
			local orig_notify = mare.ui.notify
			local _restore_n <close> = setmetatable({}, {
				__close = function()
					mare.ui.notify = orig_notify
				end,
			})
			mare.ui.notify = function(text, level)
				notices[#notices + 1] = { text = text, level = level }
			end
			local iface_ctx = support.adapt_mock({
				commands = {
					register = function(_, name, def)
						cmds[name] = def
					end,
				},
				tools = { register = function() end },
			})
			make_interface(iface_ctx, scheduler)

			for _, line in ipairs({ "pause x", "resume abc", "stop nope" }) do
				cmds.loop.run(line)
				expect.eq(#scheduler.list(), 0)
				expect.eq(notices[#notices].level, "error")
				expect.truthy(notices[#notices].text:find("Invalid loop ID", 1, true))
			end

			cmds.loop.run("1m")
			expect.eq(#scheduler.list(), 0)
			expect.eq(notices[#notices].level, "warning")
			expect.truthy(notices[#notices].text:find("Missing prompt", 1, true))

			cmds.loop.run("10s")
			expect.eq(#scheduler.list(), 0)
			expect.eq(notices[#notices].level, "error")
			expect.truthy(notices[#notices].text:find("missing prompt", 1, true))

			-- Fractional/unit-attempted intervals must be rejected, while word prompts starting with digits succeed.
			for _, bad in ipairs({ ".5m", ".5m check", "1.5m check", "-5m check", "10ms check", "5" }) do
				cmds.loop.run(bad)
				expect.eq(#scheduler.list(), 0, "expected rejection for: " .. bad)
				expect.eq(notices[#notices].level, "error", "expected error notice for: " .. bad)
			end

			for _, prompt_arg in ipairs({ "2fa-check", "2fa-check verify", "3d-model render", "1st-check" }) do
				cmds.loop.run(prompt_arg)
				local list = scheduler.list()
				expect.eq(#list, 1, "expected adaptive loop for: " .. prompt_arg)
				expect.eq(list[1].prompt, prompt_arg)
				expect.truthy(control("stop", list[1].id))
			end

			cmds.loop.run("ping")
			expect.eq(#scheduler.list(), 1)
			expect.truthy(control("stop", scheduler.list()[1].id))
		end
	)

	-- dim crates/dim-agent-scheduler/tests/loop_flow.rs:1219 (a restart neither fires early nor twice)
	it("restores a loop after a restart and fires it at its due time, not before", function()
		local id = create("check the deploy", 1800000)
		advance(600000)
		restart()
		local task = scheduler.list()[1]
		expect.eq(task.id, id)
		expect.eq(task.prompt, "check the deploy")
		expect.eq(task.mode, "fixed")
		expect.eq(task.effective_delay, 1800000)
		advance(1199999)
		expect.eq(#calls, 0)
		advance(1)
		expect.eq(#calls, 1)
		finish()
		advance(1799999)
		expect.eq(#calls, 1)
	end)

	-- dim crates/dim-agent-scheduler/src/loops.rs:808-813; dsh packages/schedule/schedule/README.md:12
	it("runs a loop that missed several rounds while mare was down exactly once", function()
		create("overdue", 1800000)
		advance(1800000)
		finish()
		restart(nil, 5 * 3600000)
		advance(0)
		expect.eq(#calls, 2)
		finish()
		advance(1799999)
		expect.eq(#calls, 2)
		advance(1)
		expect.eq(#calls, 3)
	end)

	-- dim crates/dim-agent-scheduler/tests/loop_flow.rs:449 (expiry); Kimi Code
	-- packages/agent-core-v2/src/features/cron/cronService.ts:473-478 (a fork starts without tasks)
	it("does not restore stopped or expired loops, or a source session's loops in a fork", function()
		local stopped = create("stopped", 60000)
		expect.truthy(control("stop", stopped))
		create("kept", 6 * 86400000)
		restart()
		expect.eq(#scheduler.list(), 1)
		expect.eq(scheduler.list()[1].prompt, "kept")

		local source = identity
		restart({ session_id = "fork", session_epoch = "f" })
		expect.eq(#scheduler.list(), 0)

		restart(source, 7 * 86400000)
		advance(0)
		expect.eq(#scheduler.list(), 0)
		expect.eq(#calls, 0)
	end)

	it("keeps a loop created after a restart when an earlier loop of the session had ended", function()
		local first = create("ended", 60000)
		expect.truthy(control("pause", first))
		expect.truthy(control("stop", first))
		restart()
		create("new", 60000)
		restart()
		expect.eq(#scheduler.list(), 1)
		expect.eq(scheduler.list()[1].prompt, "new")
	end)

	it("restores nothing in print mode, where a due loop would run before the prompt", function()
		create("overdue", 60000)
		flush()
		mare.mode = "print"
		restart(nil, 3600000)
		advance(0)
		expect.eq(#scheduler.list(), 0)
		expect.eq(#calls, 0)
	end)

	it("restores an adaptive loop's chosen interval and rejects the previous process's run token", function()
		local id = create("watch")
		local function submission()
			local task_id, rev, token = calls[#calls].text:match("task_id=(%d+), revision=(%d+), run_token=([%x]+)")
			return {
				task_id = task_id,
				revision = tonumber(rev),
				run_token = token,
				delay_ms = 600000,
				reason = "quiet",
			}
		end
		advance(60000)
		expect.truthy(scheduler.submit(nil, nil, submission()))
		finish()
		advance(600000)
		local stale = submission()

		restart()
		expect.eq(scheduler.list()[1].effective_delay, 600000)
		expect.eq(scheduler.list()[1].delay_reason, "quiet")
		advance(0)
		expect.eq(#calls, 3)
		local fresh = submission()
		expect.eq(fresh.task_id, id)
		expect.falsy(scheduler.submit(nil, nil, stale))
		expect.truthy(scheduler.submit(nil, nil, fresh))
	end)

	it("restores the newest state of a loop paused and resumed at once, whatever the record order", function()
		local id = create("quick", 1800000)
		advance(600000)
		-- the scheduler's fences: control must not yield, though add_record does
		mare.task.call_sync(function()
			assert(control("pause", id))
			assert(control("resume", id))
		end)
		flush()
		for i = 1, #records // 2 do
			records[i], records[#records + 1 - i] = records[#records + 1 - i], records[i]
		end
		restart(nil, 600000)
		expect.eq(scheduler.list()[1].status, "active")
		-- the resume at 10 min restarted the interval
		advance(1199999)
		expect.eq(#calls, 0)
		advance(1)
		expect.eq(#calls, 1)
	end)

	it("restores again after a session change clears the loops, and names each loop once", function()
		create("check the deploy", 1800000)
		restart()
		expect.eq(#ui_notices, 1)
		expect.truthy(ui_notices[1]:find("check the deploy", 1, true))

		local first = identity
		identity = { session_id = first.session_id, session_epoch = "resumed" }
		listeners["session/changed"]({ reason = "resume" })
		expect.eq(#scheduler.list(), 0)
		listeners["session/loaded"]({})
		listeners["session/loaded"]({})
		expect.eq(#scheduler.list(), 1)
		expect.eq(#ui_notices, 1)

		identity = { session_id = "B", session_epoch = "b" }
		listeners["session/changed"]({ reason = "new" })
		create("other session", 1800000)
		flush()
		identity = first
		listeners["session/changed"]({ reason = "resume" })
		listeners["session/loaded"]({})
		expect.eq(#ui_notices, 1)
		identity = { session_id = "B", session_epoch = "b2" }
		listeners["session/changed"]({ reason = "resume" })
		listeners["session/loaded"]({})
		expect.eq(#ui_notices, 2)
		expect.truthy(ui_notices[2]:find("other session", 1, true))
	end)

	it("reports a loop that expired while mare was down once, not at every later start", function()
		local old = create("old", 1800000)
		expect.truthy(control("pause", old))
		advance(6 * 86400000)
		create("kept", 1800000)
		restart(nil, 86400000)
		restart()
		expect.eq(#ui_notices, 2)
		expect.truthy(ui_notices[1]:find("expired", 1, true))
		expect.truthy(ui_notices[2]:find("kept", 1, true))
		expect.falsy(ui_notices[2]:find("expired", 1, true))
		-- the ended loop's id is not handed out again
		expect.eq(create("new", 1800000), "3")
	end)

	it("does not report a loop at the next start that expired while mare was running", function()
		local old = create("old", 1800000)
		expect.truthy(control("pause", old))
		advance(6 * 86400000)
		create("kept", 1800000)
		advance(86400000)
		restart()
		expect.eq(#ui_notices, 1)
		expect.falsy(ui_notices[1]:find("expired", 1, true))
	end)

	-- `mare --resume <id> --fork-session`: the core opens the source session, then forks it.
	it("announces no loops of the source session when startup leaves it for a fork", function()
		create("source loop", 1800000)
		flush()
		local source = identity
		local function start(args)
			identity = { session_id = "startup", session_epoch = "s" }
			mare.g["schedule.ui_ready"] = nil
			mare.args = args
			restart(identity)
			identity = { session_id = source.session_id, session_epoch = "resumed" }
			listeners["session/changed"]({ reason = "resume" })
			listeners["session/loaded"]({})
			if args.fork_session then
				identity = { session_id = "fork", session_epoch = "f" }
				listeners["session/changed"]({ reason = "fork" })
				listeners["session/loaded"]({})
			end
			listeners["ui/ready"]()
		end
		start({ fork_session = true })
		expect.eq(#scheduler.list(), 0)
		expect.eq(#ui_notices, 0)

		-- once startup is over, going back to the source announces its loops at once
		identity = { session_id = source.session_id, session_epoch = "back" }
		listeners["session/changed"]({ reason = "resume" })
		listeners["session/loaded"]({})
		expect.eq(#ui_notices, 1)

		start({})
		expect.eq(#ui_notices, 2)
	end)
end)
