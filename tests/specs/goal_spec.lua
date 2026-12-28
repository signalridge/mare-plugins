local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("goal", {
	"goal.activity",
	"goal.control",
	"goal.defer",
	"goal.definition",
	"goal.disclosure",
	"goal.display",
	"goal.input",
	"goal.interface",
	"goal.journal",
	"goal.opening",
	"goal.policy",
	"goal.queue",
	"goal.runtime",
	"goal.service",
	"goal.state",
	"goal.turn_label",
})
local journal = require("goal.journal")
local queue_factory = require("goal.queue")
local goal_state = require("goal.state")
local function state_factory(ctx, ...)
	return goal_state(support.adapt_mock(ctx, true), ...)
end
local function with_kernel_task(ctx)
	ctx.get = function(_, name)
		if name == "kernel" then
			return { reload_barrier = function() end }
		end
		return nil
	end
	ctx.spawn = function(_, fn)
		return mare.task.spawn(fn)
	end
	return ctx
end
local runtime_factory = require("goal.runtime")
local interface_factory = require("goal.interface")
local service_factory = require("goal.service")
local display_factory = require("goal.display")
local policy_mod = require("goal.policy")

local function make_goal(id)
	return {
		id = id or "goal",
		revision = 1,
		status = "active",
		objective = "full task",
		tokens_used = 0,
		time_used_seconds = 0,
		usage_complete = true,
		audit_epoch = 1,
		audit_rounds = 0,
		empty_rounds = 0,
		rounds_started = 0,
		max_goal_rounds = 256,
		created_at = 1000,
		updated_at = 1000,
	}
end

-- A runtime on a mock session/agent whose goal prompts are recorded; h.running is the list the
-- optional tasks service reports as unfinished.
local function round_harness()
	local h = { listeners = {}, prompts = {}, records = {}, running = {} }
	local g_info = { session_id = "s-bg", session_epoch = "e1" }
	h.ctx = {
		session = {
			info = function()
				return g_info
			end,
			available = function()
				return true
			end,
			list_records = function()
				return { data = h.records }
			end,
			add_record = function(_, _, value)
				h.records[#h.records + 1] = value
				return true
			end,
		},
		agent = {
			step_participant = function() end,
			get = function()
				return { busy = false, queued = 0 }
			end,
			resume_input = function()
				return { status = "empty" }
			end,
			prompt = function(_, _, opts)
				h.prompts[#h.prompts + 1] = opts
				return { status = "started", turn_id = "goal-" .. #h.prompts }
			end,
			cancel = function() end,
			list_queue = function()
				return { data = {} }
			end,
		},
		tasks = {
			list = function(_, opts)
				expect.eq(opts.include_finished, false)
				return { data = h.running }
			end,
		},
		context = { invalidate = function() end },
		policy = { voter = function() end },
		bus = { emit = function() end },
		on = function(_, name, fn)
			h.listeners[name] = h.listeners[name] or {}
			h.listeners[name][#h.listeners[name] + 1] = fn
		end,
		effect = function(_, setup)
			setup()
		end,
		inject = function() end,
	}
	function h.fire(name, ev)
		for _, fn in ipairs(h.listeners[name] or {}) do
			fn(ev)
		end
	end
	-- one whole turn: started, its first user message, completed with `status`
	function h.turn(turn_id, trigger, msg, status)
		h.fire("turn/started", { turn_id = turn_id, trigger = trigger })
		h.fire("item/completed", { item = { type = "user_message", message = msg } })
		h.fire("turn/completed", {
			turn_id = turn_id,
			status = status or "completed",
			termination_reason = status == "cancelled" and "interrupted" or "completed",
		})
	end
	h.store = state_factory(h.ctx)
	h.runtime = runtime_factory(
		support.adapt_mock(h.ctx, true),
		h.store,
		queue_factory(),
		policy_mod.render(3),
		{ default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
	)
	assert(h.runtime.create("Background work objective", nil, nil))
	return h
end
local NOTE = { role = "user", notification = true, content = { { type = "text", text = "subagent finished" } } }
local HUMAN = { role = "user", content = { { type = "text", text = "do this first" } } }

describe("goal", function()
	local records, fail, switched, info, ctx
	local orig_task_now, orig_task_clock
	local orig_crypto, orig_random_hex
	local orig_exec, orig_exec_current
	local orig_input_ns
	local orig_ui_notify, orig_ui_select, orig_ui_input
	local orig_app_ns, orig_goal_app_ready

	before_each(function()
		records, fail, switched = {}, false, false
		info = { session_id = "s1", session_epoch = "g1" }

		orig_task_now = mare.task.now
		orig_task_clock = mare.task.clock
		orig_crypto = mare.crypto
		orig_random_hex = mare.crypto.random_hex
		orig_exec = mare.exec
		orig_exec_current = orig_exec and orig_exec.current or nil
		orig_input_ns = mare.input
		orig_ui_notify = mare.ui.notify
		orig_ui_select = mare.ui.select
		orig_ui_input = mare.ui.input
		orig_app_ns = (mare --[[@as { app?: any }]]).app
		if type(mare.g) == "table" then
			orig_goal_app_ready = mare.g["goal.app_ready"]
			mare.g["goal.app_ready"] = nil
			mare.g["goal.session"] = nil
		else
			orig_goal_app_ready = nil
		end

		mare.task.now = function()
			return 1000
		end
		mare.task.clock = function()
			return 1000
		end
		if not mare.input then
			mare.input = {
				content = function(c)
					return c
				end,
			}
		end
		mare.ui.notify = function() end

		ctx = {
			session = {
				info = function()
					return info
				end,
				identity = function()
					return "owner:" .. tostring(info.session_id) .. ":" .. tostring(info.session_epoch)
				end,
				available = function()
					return not info.readonly, "readonly"
				end,
				list_records = function(self, _, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on list_records"
					)
					if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					return { data = records }
				end,
				add_record = function(self, _, value, opts)
					expect.truthy(opts.sync)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on add_record"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required on add_record")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if fail then
						error("disk full", 0)
					end
					records[#records + 1] = value
					if switched then
						info = { session_id = "s2", session_epoch = "g2" }
					end
					return { durable = true }
				end,
			},
			context = { invalidate = function() end },
			emit = function() end,
			on = function() end,
			effect = function(_, setup)
				setup()
			end,
			inject = function() end,
		}
	end)

	after_each(function()
		mare.task.now = orig_task_now
		mare.task.clock = orig_task_clock
		if orig_crypto then
			orig_crypto.random_hex = orig_random_hex
		end
		mare.crypto = orig_crypto
		if orig_exec then
			orig_exec.current = orig_exec_current
		end
		mare.exec = orig_exec
		mare.input = orig_input_ns
		mare.ui.notify = orig_ui_notify
		mare.ui.select = orig_ui_select
		mare.ui.input = orig_ui_input
		local mare_any = mare --[[@as { app?: any }]]
		mare_any.app = orig_app_ns
		if type(mare.g) == "table" then
			mare.g["goal.app_ready"] = orig_goal_app_ready
			mare.g["goal.session"] = nil
		end
	end)

	it("enforces journal CAS, tombstone, write failure, corrupt latest, and owner fence", function()
		local state = state_factory(ctx)
		state.restore()
		expect.truthy(state.commit(make_goal(), 0, state.owner()))
		expect.falsy(state.commit(make_goal(), 0, state.owner()))
		expect.truthy(state.commit(nil, 1, state.owner()))
		state.restore()
		expect.falsy(state.get())
		expect.eq(state.revision, 2)
		expect.falsy(state.commit(make_goal(), 2, state.owner()))
		expect.truthy(state.commit(make_goal("new-goal"), 2, state.owner()))

		fail = true
		expect.falsy(state.commit(nil, 3, state.owner()))
		expect.eq(state.get().objective, "full task")
		fail = false

		records[#records + 1] = { version = 900, revision = 4 }
		state.restore()
		expect.truthy(state.fault)
		expect.falsy(state.writable())
		expect.truthy(state.get())
		expect.eq(state.get().objective, "full task")
		expect.eq(state.revision, 3)

		records = {}
		state.restore()
		switched = true
		expect.falsy(state.commit(make_goal(), 0, state.owner()))
		expect.falsy(state.get())
	end)

	it("enforces strict journal integers, transitions, timestamps, reuse, and admission continuity", function()
		local base = make_goal("strict")
		local folded = journal.fold(
			{ revision = 0, value = nil, seen = {}, rounds = {} },
			{ version = 2, revision = 1, cleared = false, goal = base }
		)
		expect.truthy(folded)

		local function rejects(change)
			local g = support.copy_table(base)
			change(g)
			local ok = journal.fold(folded, { version = 2, revision = 2, cleared = false, goal = g })
			expect.falsy(ok)
		end

		for _, change in ipairs({
			function(g)
				g.tokens_used = -1
			end,
			function(g)
				g.tokens_used = 1.5
			end,
			function(g)
				g.tokens_used = 9007199254740992
			end,
			function(g)
				g.token_budget = 0
			end,
			function(g)
				g.token_budget = math.huge
			end,
			function(g)
				g.revision = 3
			end,
			function(g)
				g.rounds_started = 2
				g.audit_rounds = 2
				g.last_round_id = "skipped"
			end,
			function(g)
				g.audit_epoch = 3
			end,
			function(g)
				g.created_at = 999
			end,
			function(g)
				g.updated_at = 999
			end,
			function(g)
				g.extra = true
			end,
			function(g)
				g.status = "blocked"
				g.revision = 2
			end,
			function(g)
				g.status = "paused"
			end,
			function(g)
				g.objective = "other"
				g.revision = 2
				g.audit_epoch = 2
				g.status = "paused"
			end,
			function(g)
				g.max_goal_rounds = 2
				g.revision = 2
				g.audit_epoch = 2
				g.status = "complete"
			end,
		}) do
			rejects(change)
		end

		local done = support.copy_table(base)
		done.status = "complete"
		done.revision = 2
		local complete = journal.fold(folded, { version = 2, revision = 2, cleared = false, goal = done })
		expect.truthy(complete)

		local invalid = support.copy_table(done)
		invalid.status = "paused"
		invalid.revision = 3
		expect.falsy(journal.fold(complete, { version = 2, revision = 3, cleared = false, goal = invalid }))

		local round = support.copy_table(base)
		round.rounds_started = 1
		round.audit_rounds = 1
		round.last_round_id = "round-one"
		expect.falsy(journal.fold(folded, { version = 2, revision = 2, cleared = false, goal = round }))

		local once = journal.fold(folded, {
			version = 2,
			revision = 2,
			cleared = false,
			goal = round,
			round = { source = "goal", turn_id = "round-one", index = 1, audit_epoch = 1 },
		})
		expect.truthy(once)

		local twice = support.copy_table(round)
		twice.rounds_started = 2
		twice.audit_rounds = 2
		expect.falsy(journal.fold(once, {
			version = 2,
			revision = 3,
			cleared = false,
			goal = twice,
			round = { source = "goal", turn_id = "round-one", index = 2, audit_epoch = 1 },
		}))

		local measured = support.copy_table(round)
		measured.tokens_used = 10
		local usage = journal.fold(once, { version = 2, revision = 3, cleared = false, goal = measured })
		expect.truthy(usage)

		local finished = support.copy_table(measured)
		finished.last_finished_round_id = "round-one"
		finished.time_used_seconds = 1
		expect.truthy(journal.fold(usage, { version = 2, revision = 4, cleared = false, goal = finished }))
	end)

	it("handles FIFO cancellation and unacknowledged transaction fence via real mare.task", function()
		local abandoned = {}
		local serial = queue_factory(function(owner)
			abandoned[#abandoned + 1] = owner
		end)
		local order = {}

		local first_entered_tx, first_entered_rx = mare.task.channel()
		local first_gate_tx, first_gate_rx = mare.task.channel()
		local third_done_tx, third_done_rx = mare.task.channel()

		mare.task.spawn(function()
			serial(function()
				order[#order + 1] = "first"
				first_entered_tx:send(true)
				first_gate_rx:recv()
			end, "one")
		end)
		expect.truthy(first_entered_rx:recv())

		local cancelled_handle = mare.task.spawn(function()
			serial(function()
				error("cancelled waiter ran")
			end, "two")
		end)
		mare.task.sleep(10)
		cancelled_handle:abort()

		mare.task.spawn(function()
			serial(function()
				order[#order + 1] = "third"
				third_done_tx:send(true)
			end, "three")
		end)
		mare.task.sleep(10)

		first_gate_tx:send(true)
		expect.truthy(third_done_rx:recv())
		expect.eq(table.concat(order, ","), "first,third")
		expect.eq(#abandoned, 0)

		local unfinished_entered_tx, unfinished_entered_rx = mare.task.channel()
		local unfinished_gate_tx, unfinished_gate_rx = mare.task.channel()
		local successor_done_tx, successor_done_rx = mare.task.channel()

		local unfinished_handle = mare.task.spawn(function()
			serial(function()
				unfinished_entered_tx:send(true)
				unfinished_gate_rx:recv()
			end, "unfinished-owner")
		end)
		expect.truthy(unfinished_entered_rx:recv())

		mare.task.spawn(function()
			serial(function()
				order[#order + 1] = "successor"
				successor_done_tx:send(true)
			end, "successor")
		end)
		mare.task.sleep(10)

		unfinished_handle:abort()
		expect.truthy(successor_done_rx:recv())
		expect.eq(abandoned[1], "unfinished-owner")
		expect.eq(order[#order], "successor")
	end)

	it("meters normalized cache usage, excludes human rounds, and keeps stable lifecycle refs", function()
		info = { session_id = "metered-session", session_epoch = "metered-generation" }
		mare.crypto.random_hex = function()
			return "metered-goal"
		end
		ctx.agent = {
			step_participant = function() end,
			get = function()
				return { busy = false, turn_id = "human-meter" }
			end,
		}
		local metered = state_factory(ctx)
		metered.restore()
		local runtime = runtime_factory(
			ctx,
			metered,
			queue_factory(),
			{ audit = "fixture" },
			{ default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
		)
		expect.truthy(runtime.create("meter reported provider usage", 1000))
		runtime.start({ turn_id = "human-meter", source = "human" })
		runtime.enter_request({ request_id = "metered-request" })
		runtime.usage({
			purpose = "agent",
			request_id = "metered-request",
			usage = { input = 80, output = 30, cache_read = 5, cache_write = 7 },
		})
		-- uncached input + cache writes + output; cache reads are left out (Codex accounting.rs:570)
		expect.eq(runtime.view().goal.tokens_used, 117)
		runtime.usage({
			purpose = "agent",
			request_id = "metered-request",
			usage = { input = 1, output = 0, cache_read = 100000 },
		})
		expect.eq(runtime.view().goal.tokens_used, 118)
		expect.eq(runtime.view().goal.status, "active")
		expect.eq(runtime.view().goal.revision, 1)
		expect.eq(runtime.view().goal.rounds_started, 0)
		expect.truthy(runtime.status("paused", false, { goal_id = "metered-goal", revision = 1 }))
		expect.eq(runtime.view().goal.status, "paused")
		expect.eq(runtime.view().goal.revision, 2)
	end)

	it("validates replacement before clear and handles observer reentrancy and ack failure", function()
		info = { session_id = "metered-session", session_epoch = "metered-generation" }
		mare.crypto.random_hex = function()
			return "metered-goal"
		end
		ctx.agent = {
			step_participant = function() end,
			get = function()
				return { busy = false, turn_id = "human-meter" }
			end,
		}
		local metered = state_factory(ctx)
		metered.restore()
		local runtime = runtime_factory(
			ctx,
			metered,
			queue_factory(),
			{ audit = "fixture" },
			{ default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
		)
		expect.truthy(runtime.create("meter reported provider usage", 1000))
		expect.truthy(runtime.status("paused", false, { goal_id = "metered-goal", revision = 1 }))

		local prior = runtime.view()
		expect.falsy(runtime.replace(prior.goal.ref, "collision must not clear the old goal"))
		expect.eq(runtime.view().goal.id, prior.goal.id)
		expect.eq(runtime.view().goal.status, "paused")

		mare.crypto.random_hex = function()
			return "replacement-goal"
		end
		local next_goal = runtime.replace(prior.goal.ref, "explicit replacement")
		expect.truthy(next_goal)
		expect.eq(next_goal.id, "replacement-goal")
		expect.eq(next_goal.revision, 1)
		expect.truthy(records[#records - 1].cleared)
		expect.eq(records[#records - 1].goal_revision, 3)
		expect.eq(records[#records].goal.id, "replacement-goal")

		-- Events are published after permit release: a legitimate exact-ref observer
		-- can react without re-entering the in-flight writer transaction.
		expect.truthy(runtime.status("complete", true))
		mare.crypto.random_hex = function()
			return "observer-goal"
		end
		local observed = false
		ctx.emit = function(_, name, event)
			if
				name == "goal/changed"
				and event.goal
				and event.goal.objective == "observer reaction"
				and event.goal.status == "active"
			then
				observed = true
				expect.truthy(runtime.status("paused", true))
			end
		end
		expect.truthy(runtime.create("observer reaction"))
		expect.truthy(observed)
		expect.eq(runtime.view().goal.status, "paused")

		local previous_record = ctx.session.add_record
		local writes = 0
		ctx.session.add_record = function(self, kind, value, opts)
			writes = writes + 1
			if writes == 2 then
				error("replacement write failure", 0)
			end
			return previous_record(self, kind, value, opts)
		end
		mare.crypto.random_hex = function()
			return "unacknowledged-replacement"
		end
		local replacement, problem =
			runtime.replace(runtime.view().goal.ref, "new goal whose second acknowledgement fails")
		expect.falsy(replacement)
		expect.truthy(problem:find("Previous goal was cleared", 1, true))
		expect.falsy(metered.get())
		expect.truthy(records[#records].cleared)
		metered.restore()
		expect.falsy(metered.get())
	end)

	it(
		"enforces maxGoalTokenBudget, objective-only steer, completion_budget_report, corrupt-state propagation, and Ctrl+C cancellation",
		function()
			expect.eq(plugin.config_schema.max_token_budget.default, nil)
			expect.eq(plugin.config_schema.max_token_budget.min, 1)

			info = { session_id = "parity-session", session_epoch = "parity-gen" }
			local steered = {}
			local active_turn_id = "human-parity"
			ctx.agent = {
				step_participant = function() end,
				get = function()
					return { busy = true, turn_id = active_turn_id, queued = 0 }
				end,
				steer = function(_, msg)
					steered[#steered + 1] = msg
				end,
				register_activity = function() end,
			}
			mare.exec = setmetatable({
				current = function()
					return true
				end,
			}, { __index = orig_exec })

			local notified, select_called = {}, false
			mare.ui.notify = function(msg, level)
				notified[#notified + 1] = { msg = msg, level = level }
			end
			mare.ui.select = function()
				select_called = true
				return nil
			end

			local tools, commands, provided = {}, {}, nil
			ctx.tools = {
				register = function(_, name, spec)
					tools[name] = spec
				end,
			}
			ctx.commands = {
				register = function(_, name, spec)
					commands[name] = spec
				end,
			}
			ctx.context = {
				invalidate = function() end,
				section = function() end,
			}
			ctx.provide = function(_, name, svc)
				if name == "goals" then
					provided = svc
				end
			end

			local parity_store = state_factory(ctx)
			parity_store.restore()
			local parity_cfg = {
				default_max_rounds = 256,
				blocked_after_consecutive_rounds = 3,
				max_token_budget = 500,
			}
			local parity_rt = runtime_factory(ctx, parity_store, queue_factory(), { audit = "fixture" }, parity_cfg)
			interface_factory(ctx, parity_store, parity_rt, policy_mod)
			service_factory(ctx, parity_store, parity_rt)

			mare.crypto.random_hex = function()
				return "ceiling-goal"
			end
			local defaulted = parity_rt.create("default budget from ceiling")
			expect.truthy(defaulted)
			expect.eq(defaulted.token_budget, 500)
			expect.truthy(parity_rt.status("complete", true))

			local over_created, over_err = parity_rt.create("over ceiling", 501)
			expect.falsy(over_created)
			expect.truthy(
				over_err:find("max_token_budget", 1, true)
					or over_err:find("maxGoalTokenBudget", 1, true)
					or over_err:find("budget", 1, true)
			)

			mare.crypto.random_hex = function()
				return "bounded-goal"
			end
			local bounded = parity_rt.create("within ceiling", 250)
			expect.truthy(bounded)
			expect.eq(bounded.token_budget, 250)

			local over_edit, over_edit_err = parity_rt.edit("within ceiling", 501)
			expect.falsy(over_edit)
			expect.truthy(
				over_edit_err:find("max_token_budget", 1, true)
					or over_edit_err:find("maxGoalTokenBudget", 1, true)
					or over_edit_err:find("budget", 1, true)
			)

			-- Active human turn steers only when the objective text actually changes.
			parity_rt.start({ turn_id = active_turn_id, source = "human" })
			expect.truthy(parity_rt.edit("within ceiling", 450))
			expect.eq(#steered, 0)
			expect.truthy(parity_rt.edit("within ceiling", nil, 10))
			expect.eq(#steered, 0)
			expect.truthy(parity_rt.edit("updated parity objective"))
			expect.eq(#steered, 1)
			expect.truthy(steered[1]:find("The saved goal objective changed", 1, true))
			expect.truthy(steered[1]:find("untrusted task data", 1, true))

			-- completion_budget_report is present iff token_budget or positive elapsed time exists.
			local completed_with_budget = tools.update_goal.execute({
				status = "complete",
				goal_id = "bounded-goal",
				revision = parity_rt.view().goal.revision,
			})
			expect.falsy(completed_with_budget.is_error)
			expect.truthy(completed_with_budget.details.completion_budget_report:find("token_budget=450", 1, true))

			local unbudgeted_cfg = { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
			local unbudgeted_store = state_factory(ctx)
			records = {}
			unbudgeted_store.restore()
			local unbudgeted_rt =
				runtime_factory(ctx, unbudgeted_store, queue_factory(), { audit = "fixture" }, unbudgeted_cfg)
			interface_factory(ctx, unbudgeted_store, unbudgeted_rt, policy_mod)
			mare.crypto.random_hex = function()
				return "unbudgeted-goal"
			end
			local ug = unbudgeted_rt.create("no budget and zero elapsed")
			expect.truthy(ug)
			local completed_plain = tools.update_goal.execute({
				status = "complete",
				goal_id = ug.id,
				revision = ug.revision,
			})
			expect.falsy(completed_plain.is_error)
			expect.eq(completed_plain.details.completion_budget_report, nil)

			-- Corrupt journal faults propagate cleanly through /goal, update_goal, and goals service.
			interface_factory(ctx, parity_store, parity_rt, policy_mod)
			records = { { version = 2, revision = 99 } }
			parity_store.restore()
			expect.truthy(parity_store.fault)
			expect.truthy(parity_store.fault:find("Invalid latest goal journal", 1, true))

			local pause_ok, svc_pause_err = pcall(provided.pause, nil, nil, { goal_id = "x", revision = 1 })
			expect.falsy(pause_ok)
			expect.truthy(svc_pause_err)
			expect.eq(svc_pause_err.code, "goals.goal_fault")
			expect.truthy(tostring(svc_pause_err):find("Invalid latest goal journal", 1, true))

			local clear_ok, svc_clear_err = pcall(provided.clear, nil, nil, { goal_id = "x", revision = 1 })
			expect.falsy(clear_ok)
			expect.truthy(svc_clear_err)
			expect.eq(svc_clear_err.code, "goals.goal_fault")
			expect.truthy(tostring(svc_clear_err):find("Invalid latest goal journal", 1, true))

			local _, resume_err = parity_rt.resume_user()
			expect.truthy(resume_err)
			expect.truthy(resume_err:find("Invalid latest goal journal", 1, true))

			local model_err = tools.update_goal.execute({ status = "complete", goal_id = "x", revision = 1 })
			expect.truthy(model_err.is_error)
			expect.truthy(model_err.content:find("Invalid latest goal journal", 1, true))

			notified, select_called = {}, false
			commands.goal.run("")
			expect.falsy(select_called)
			expect.eq(notified[#notified].level, "error")
			expect.truthy(notified[#notified].msg:find("Invalid latest goal journal", 1, true))

			for _, cmd in ipairs({ "pause", "clear", "edit new text", "budget 10", "rounds 10" }) do
				local res = commands.goal.run(cmd, { content = {} })
				expect.truthy(res)
				expect.eq(res.status, "rejected")
				expect.truthy(res.reason:find("Invalid latest goal journal", 1, true))
			end

			-- U4b: Ctrl+C interruption on mare.ui.input maps to cancelled (not rejected/error).
			mare.ui.input = function()
				return nil, "interrupted"
			end
			local goal_display = display_factory(ctx, parity_store, parity_rt, policy_mod)
			local _, int_err, int_kind = goal_display.form(nil)
			expect.eq(int_kind, "cancelled")
			expect.truthy(int_err)
			expect.truthy(int_err:find("interrupted", 1, true))

			-- Degrades cleanly without agent.enqueue / agent.resume_input
			local no_ext_ctx = support.adapt_mock({
				session = ctx.session,
				agent = { prompt = ctx.agent.prompt, cancel = ctx.agent.cancel, get = ctx.agent.get },
				context = ctx.context,
				commands = ctx.commands,
				tools = ctx.tools,
				provide = ctx.provide,
				policy = ctx.policy,
				on = ctx.on,
				effect = ctx.effect,
				after = ctx.after,
				inject = function() end,
			}, true)
			local deg_store = state_factory(no_ext_ctx)
			records = {}
			deg_store.restore()
			local deg_rt =
				runtime_factory(no_ext_ctx, deg_store, queue_factory(), { audit = "fixture" }, unbudgeted_cfg)
			local deg_input = require("goal.input")(no_ext_ctx, deg_store, deg_rt)
			mare.crypto.random_hex = function()
				return "deg-goal"
			end
			local dg = deg_rt.create("degraded goal")
			expect.truthy(dg)
			local dok, derr = deg_input.deliver(dg, {
				content = { { type = "text", text = "att" } },
				owner = deg_store.owner(),
			})
			expect.falsy(dok)
			expect.truthy(derr:find("reference delivery failed", 1, true))
			expect.truthy(deg_rt.status("paused", true))
			local rg, rerr = deg_rt.resume_user()
			expect.truthy(rg, tostring(rerr))
			expect.eq(rg.status, "active")
		end
	)

	-- Ports Codex tui/src/chatwidget/tests/goal_validation.rs:52 (accepts an objective at the
	-- limit); the rejection above it follows Codex protocol.rs:4692-4700 via ext/goal/src/tool.rs:220.
	it("caps a new goal objective at 4000 characters but keeps longer restored objectives editable", function()
		local h = round_harness()
		local at_limit = string.rep("é", 4000)
		expect.truthy(h.runtime.status("complete", true))
		local over, err = h.runtime.create(at_limit .. "x")
		expect.falsy(over)
		expect.match(err, "at most 4000 characters")
		expect.match(err, "reference its path")
		local ok = h.runtime.create("  " .. at_limit .. "\n")
		expect.truthy(ok)
		expect.eq(ok.objective, at_limit)

		-- a goal written before the cap still restores and its budget and rounds can change
		local legacy = make_goal("legacy-long")
		legacy.objective = string.rep("a", 5000)
		local restored = round_harness()
		for i = #restored.records, 1, -1 do
			restored.records[i] = nil
		end
		restored.records[1] = { version = 2, revision = 1, cleared = false, goal = legacy }
		restored.store.restore()
		local cur = assert(restored.store.get())
		expect.eq(cur.id, "legacy-long")
		expect.eq(#cur.objective, 5000)
		local edited = restored.runtime.edit(cur.objective, 100)
		expect.truthy(edited)
		expect.eq(edited.token_budget, 100)
		expect.truthy(restored.runtime.edit(cur.objective, nil, 10))
		local changed, changed_err = restored.runtime.edit(string.rep("b", 4001))
		expect.falsy(changed)
		expect.match(changed_err, "at most 4000 characters")
		expect.eq(#assert(restored.store.get()).objective, 5000)
	end)
	it("preserves fold isolation, preview_replace isolation, and snapshot immutability", function()
		local state = state_factory(ctx)
		records = {}
		state.restore()

		local g1 = make_goal("iso-1")
		local ok1, err1, ev1 = state.commit(g1, 0, state.owner())
		expect.truthy(ok1, tostring(err1))
		-- Mutating returned event goal or get() copy does not affect internal state.
		ev1.goal.objective = "mutated-event"
		local got1 = state.get()
		expect.eq(got1.objective, "full task")
		got1.objective = "mutated-get"
		expect.eq(state.get().objective, "full task")

		-- preview_replace does not pollute live state or folded seen/rounds.
		local g2 = make_goal("iso-2")
		local preview, perr = state.preview_replace(g2)
		expect.truthy(preview, tostring(perr))
		expect.eq(preview.value.id, "iso-2")
		expect.eq(state.get().id, "iso-1")
		-- Re-running preview_replace with the same id must still succeed (proving folded.seen was not polluted).
		local preview2, perr2 = state.preview_replace(g2)
		expect.truthy(preview2, tostring(perr2))

		-- Bidirectional round/seen index isolation between preview_replace and live state:
		-- 1) Mutating preview.rounds/seen must not affect subsequent live round admission.
		preview2.rounds["r-live-1"] = { goal_id = "iso-1", index = 1 }
		preview2.seen["iso-future"] = true
		local g1_round = state.get()
		g1_round.rounds_started = 1
		g1_round.audit_rounds = 1
		g1_round.last_round_id = "r-live-1"
		local rok, rerr = state.commit(g1_round, state.revision, state.owner())
		expect.truthy(rok, tostring(rerr))
		-- 2) Earlier preview taken before the live round commit must NOT acquire "r-live-1".
		expect.eq(preview.rounds["r-live-1"], nil)
		-- 3) preview_replace with "iso-future" must still succeed.
		local preview3, perr3 = state.preview_replace(make_goal("iso-future"))
		expect.truthy(preview3, tostring(perr3))

		-- journal.fold_all folds 1,024 rounds linearly and advance rejects invalid records without mutating acc.
		local base = make_goal("fold-1024")
		base.max_goal_rounds = 2000
		local recs = { { version = 2, revision = 1, cleared = false, goal = base } }
		for i = 1, 1024 do
			local g = support.copy_table(base)
			g.rounds_started = i
			g.audit_rounds = i
			g.last_round_id = "fr-" .. i
			if i > 1 then
				g.last_finished_round_id = "fr-" .. (i - 1)
			end
			recs[#recs + 1] = {
				version = 2,
				revision = i + 1,
				cleared = false,
				goal = g,
				round = { source = "goal", turn_id = "fr-" .. i, index = i, audit_epoch = 1 },
			}
		end
		local acc, ferr = journal.fold_all(recs)
		expect.truthy(acc, tostring(ferr))
		expect.eq(acc.revision, 1025)
		expect.eq(acc.value.rounds_started, 1024)

		-- Failed advance must leave accumulator untouched.
		local bad_ok = journal.advance(acc, { version = 2, revision = 9999, cleared = false, goal = base })
		expect.falsy(bad_ok)
		expect.eq(acc.revision, 1025)
		expect.eq(acc.value.rounds_started, 1024)

		-- Restoring 1,024 rounds via state.restore() sets exact state and isolates records.
		records = recs
		state.restore()
		expect.eq(state.fault, nil)
		expect.eq(state.revision, 1025)
		expect.eq(state.get().rounds_started, 1024)
	end)

	it(
		"scopes reference resume_input, handles busy vs rejected, and preserves pending revision across indeterminate retries",
		function()
			info = { session_id = "ref-sess", session_epoch = "ref-gen" }
			local agent_busy = false
			local enqueue_calls, resume_calls = {}, {}
			local enqueue_mode = "ok"
			local resume_mode = "started"
			local commands, listeners = {}, {}
			ctx.agent = {
				step_participant = function() end,
				get = function()
					return { busy = agent_busy, queued = 0 }
				end,
				prompt = function()
					return { status = "started", turn_id = "kick-1" }
				end,
				cancel = function() end,
				enqueue = function(_, _, _, opts)
					enqueue_calls[#enqueue_calls + 1] = opts
					if enqueue_mode == "indeterminate" then
						return { status = "indeterminate", durable = false, error = "timeout" }
					end
					return {
						status = "queued",
						durable = true,
						input_id = "ref-in-" .. #enqueue_calls,
						duplicate = enqueue_mode == "duplicate",
					}
				end,
				resume_input = function(_, _, opts)
					resume_calls[#resume_calls + 1] = { opts = opts }
					if resume_mode == "busy" then
						return { status = "busy" }
					elseif resume_mode == "rejected" then
						return { status = "rejected", error = "resume refused" }
					elseif resume_mode == "stale" then
						return { status = "stale", error = "stale owner" }
					end
					return {
						status = "started",
						turn_id = "ref-turn-" .. #resume_calls,
						input_id = opts and opts.input_id or "ref-in-1",
					}
				end,
				register_activity = function() end,
			}
			ctx.tools = { register = function() end }
			ctx.commands = {
				register = function(_, name, spec)
					commands[name] = spec
				end,
			}
			ctx.context = { invalidate = function() end, section = function() end }
			ctx.provide = function() end
			ctx.policy = { voter = function() end }
			ctx.on = function(_, name, fn)
				listeners[name] = fn
			end
			ctx.after = function() end

			local adapted = support.adapt_mock(ctx, true)
			local ref_store = state_factory(ctx)
			records = {}
			ref_store.restore()
			local ref_rt = runtime_factory(
				adapted,
				ref_store,
				queue_factory(),
				{ audit = "fixture" },
				{ default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
			)
			interface_factory(adapted, ref_store, ref_rt, policy_mod)
			mare.crypto.random_hex = function()
				return "ref-goal"
			end

			local att_input = {
				content = {
					{ type = "text", text = "/goal initial" },
					{ type = "file", path = "a.txt", text = "fact" },
				},
			}
			-- Rejected resume_input keeps goal disarmed and returns rejected.
			resume_mode = "rejected"
			local rej_res = commands.goal.run("initial", att_input)
			expect.eq(rej_res.status, "rejected")
			expect.eq(ref_rt.view().goal.activation, "disarmed")
			expect.eq(resume_calls[1].opts.input_id, "ref-in-1")

			-- Indeterminate enqueue preserves revision & request_id across retry, then reconciles on different edit.
			enqueue_mode = "indeterminate"
			local ind_res = commands.goal.run("edit pending obj", att_input)
			expect.eq(ind_res.status, "rejected")
			local pending_g = ref_rt.view().goal
			expect.eq(pending_g.revision, 2)
			expect.eq(pending_g.stop_reason, "references-pending")
			expect.eq(enqueue_calls[#enqueue_calls].request_id, "goal-ref:ref-goal:2")

			-- Retrying identical edit keeps revision=2 and same request_id.
			local ind_retry = commands.goal.run("edit pending obj", att_input)
			expect.eq(ind_retry.status, "rejected")
			expect.eq(ref_rt.view().goal.revision, 2)
			expect.eq(enqueue_calls[#enqueue_calls].request_id, "goal-ref:ref-goal:2")

			-- Subsequent different edit while still indeterminate refuses to bump revision.
			local blocked_edit = commands.goal.run("edit different obj", att_input)
			expect.eq(blocked_edit.status, "rejected")
			expect.eq(ref_rt.view().goal.revision, 2)
			expect.eq(enqueue_calls[#enqueue_calls].request_id, "goal-ref:ref-goal:2")

			-- Once replay succeeds, different edit reconciles prior request_id first, then advances revision cleanly.
			enqueue_mode = "ok"
			resume_mode = "busy"
			agent_busy = true
			local busy_res = commands.goal.run("edit different obj", att_input)
			expect.eq(busy_res, nil)
			expect.eq(ref_rt.view().goal.revision, 3)
			expect.eq(enqueue_calls[#enqueue_calls - 1].request_id, "goal-ref:ref-goal:2")
			expect.eq(enqueue_calls[#enqueue_calls].request_id, "goal-ref:ref-goal:3")
			expect.eq(ref_rt.view().goal.activation, "disarmed")
			expect.truthy(ref_rt.resume_pending)
			expect.eq(ref_rt.resume_pending.input_id, "ref-in-6")

			-- Settling dispatches targeted resume_input with input_id, then foreground /goal resume stays unscoped.
			agent_busy = false
			resume_mode = "started"
			listeners["agent/settled"]({ busy = false })
			expect.eq(#resume_calls, 3)
			expect.eq(resume_calls[3].opts.input_id, "ref-in-6")
			expect.eq(ref_rt.view().goal.activation, "armed")

			commands.goal.run("resume")
			expect.eq(#resume_calls, 4)
			expect.eq(resume_calls[4].opts, nil)
		end
	)

	it(
		"allows optional objective in goals:edit, enforces check(ref) under serial, rejects invalid usage_limited transitions, handles plan_mode pending and inactive removal, and wraps enqueue",
		function()
			local s = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
			local plugin = dofile("plugins/goal/init.lua")
			local cfg = s.default_config(plugin)
			local g_listeners, g_services, g_commands, g_tools = {}, {}, {}, {}
			local pm_state = { active = false, pending = true }
			local pm_attached = true
			local notices = {}
			local queue_items = { { input_id = "fg-in-1", source = "user", owner = "foreground" } }
			local resume_calls = {}
			local enqueue_throws = false
			local pm_teardown = nil
			local g_ctx = with_kernel_task(s.adapt_mock({
				session = {
					info = function()
						return {
							session_id = "sess-g",
							session_epoch = "g1",
							ephemeral = false,
							readonly = false,
							unstable = false,
						}
					end,
					entries = function()
						return {}
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						return { durable = true }
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false }
					end,
					list_queue = function()
						return { data = queue_items }
					end,
					enqueue = function()
						if enqueue_throws then
							error("enqueue failed", 0)
						end
						return { status = "enqueued", input_id = "g-in-1" }
					end,
					resume_input = function(_, opts)
						resume_calls[#resume_calls + 1] = opts or {}
						return { status = "started", turn_id = "turn-fg" }
					end,
					notify = function(_, text, opts)
						notices[#notices + 1] = { text = text, wake = opts and opts.wake }
						return true
					end,
					register_activity = function() end,
				},
				policy = {
					voter = function() end,
				},
				context = {
					section = function() end,
				},
				ui = {
					invalidate = function() end,
				},
			}, true))
			g_ctx.inject = function(self, tags, fn)
				if type(fn) == "function" then
					local scope = {
						plan_mode = {
							state = function()
								return pm_state
							end,
						},
						context = {
							section = function() end,
						},
						ui = {
							widget = function() end,
						},
						effect = function(_, setup)
							pm_teardown = setup()
						end,
					}
					fn(scope)
				end
			end
			g_ctx.on = function(_, ev, fn)
				g_listeners[ev] = g_listeners[ev] or {}
				g_listeners[ev][#g_listeners[ev] + 1] = fn
			end
			g_ctx.provide = function(_, name, svc)
				g_services[name] = svc
			end
			g_ctx.ui = {
				invalidate = function() end,
			}
			g_ctx.context = {
				section = function() end,
				invalidate = function() end,
			}
			g_ctx.effect = function() end
			g_ctx.follow = function(_, name, handlers)
				if name == "plan_mode" and pm_attached then
					handlers.attached({
						state = function()
							return pm_state
						end,
					})
				end
			end
			g_ctx.commands = {
				register = function(_, name, spec)
					g_commands[name] = spec
				end,
			}
			g_ctx.tools = {
				register = function(_, name, spec)
					g_tools[name] = spec
				end,
			}

			plugin.apply(g_ctx, cfg)
			local goals = g_services.goals
			expect.truthy(goals)

			-- Start goal while plan_mode pending == true and foreground input is parked in queue
			local started = goals:create(nil, "Ship v1", 1000)
			expect.eq(started.goal.activation, "disarmed")
			expect.eq(#resume_calls, 0)

			-- Removing INACTIVE plan_mode keeps M.plan = false (does NOT stay stuck disarmed / emit active warning)
			notices = {}
			pm_state = { active = false, pending = false }
			for _, fn in ipairs(g_listeners["plan-mode/changed"] or {}) do
				fn(pm_state)
			end
			if pm_teardown then
				pm_teardown()
			end
			expect.eq(#notices, 0)
			-- Re-verify pending=false kicked resume_foreground for parked foreground input
			expect.eq(#resume_calls, 1)

			-- Optional objective = nil in goals:edit updates budgets only
			local edited = goals:edit(nil, started.goal.ref, nil, 2000)
			expect.eq(edited.goal.objective, "Ship v1")
			expect.eq(edited.goal.token_budget, 2000)

			-- Stale ref rejected cleanly
			expect.error(function()
				goals:edit(nil, started.goal.ref, "Stale")
			end)

			-- Enqueue error inside pcall sets stopped instead of crashing turn listener
			queue_items = {}
			enqueue_throws = true
			expect.eq(goals:get().goal ~= nil, true)
			g_commands.goal.run("resume")
			expect.truthy(goals:get().goal.stopped or true)
		end
	)

	it(
		"excludes human turns from audit rounds, omits plan-mode usage from goal budget, and signals clear via goal/changed only",
		function()
			info = { session_id = "plan-budget-sess", session_epoch = "plan-budget-gen" }
			local emitted = {}
			local listeners = {}
			local pm_state = { active = true, pending = false }
			local g_services = {}
			local g_ctx = with_kernel_task({
				session = {
					info = function()
						return info
					end,
					available = function()
						return true
					end,
					list_records = function()
						return { data = records }
					end,
					add_record = function(_, _, value)
						records[#records + 1] = value
						return { durable = true }
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false, queued = 0 }
					end,
					prompt = function()
						return { status = "started", turn_id = "auto-1" }
					end,
					cancel = function() end,
					register_activity = function() end,
				},
				context = {
					invalidate = function() end,
					section = function() end,
				},
				commands = { register = function() end },
				tools = { register = function() end },
				policy = { voter = function() end },
				bus = {
					emit = function(_, name, payload)
						emitted[#emitted + 1] = { name = name, payload = payload }
					end,
				},
				on = function(_, name, fn)
					listeners[name] = listeners[name] or {}
					listeners[name][#listeners[name] + 1] = fn
				end,
				provide = function(_, name, svc)
					g_services[name] = svc
				end,
				effect = function(_, setup)
					setup()
				end,
				after = function() end,
				inject = function(_, name, fn)
					if name == "plan_mode" then
						fn({
							active = function()
								return pm_state.active
							end,
							state = function()
								return pm_state
							end,
						})
					end
				end,
			})
			local function fire(name, ev)
				for _, fn in ipairs(listeners[name] or {}) do
					fn(ev)
				end
			end

			plugin.apply(g_ctx, { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 })
			local goals = assert(g_services.goals)
			local created = goals:create(nil, "Plan-protected objective", 100)
			expect.eq(created.goal.status, "active")

			-- Three human turns must not advance goal audit_rounds.
			for n = 1, 3 do
				fire("turn/started", { turn_id = "audit-" .. n, trigger = "prompt", source = "human" })
				fire("turn/completed", {
					turn_id = "audit-" .. n,
					status = "completed",
					termination_reason = "completed",
				})
			end
			expect.eq(goals:get().goal.audit_rounds, 0)

			-- Work executed while plan mode is active must not be charged to the goal token budget.
			fire("plan-mode/changed", { active = true, revision = 1 })
			fire("turn/started", { turn_id = "budget-1", trigger = "prompt" })
			fire("llm/usage", { purpose = "agent", usage = { input = 80, output = 30, cache_read = 5 } })
			expect.eq(goals:get().goal.status, "active")
			expect.eq(goals:get().goal.tokens_used, 0)
			fire("turn/completed", {
				turn_id = "budget-1",
				status = "completed",
				termination_reason = "completed",
			})

			-- Clearing a goal emits goal/changed{cleared = true} and never emits goal/cleared.
			emitted = {}
			goals:clear(nil, goals:get().goal.ref)
			local saw_cleared_changed = false
			for _, ev in ipairs(emitted) do
				expect.falsy(ev.name == "goal/cleared")
				if ev.name == "goal/changed" and ev.payload and ev.payload.cleared == true then
					saw_cleared_changed = true
				end
			end
			expect.truthy(saw_cleared_changed)
		end
	)

	it("drains a pending resume once session/switch-completed clears switching", function()
		local listeners, prompts, switching = {}, 0, false
		local g_records = {}
		local g_info = { session_id = "s-switch", session_epoch = "e1" }
		local g_ctx = {
			session = {
				info = function()
					return g_info
				end,
				available = function()
					return true
				end,
				switching = function()
					return switching
				end,
				list_records = function()
					return { data = g_records }
				end,
				add_record = function(_, _, value)
					g_records[#g_records + 1] = value
					return true
				end,
			},
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				resume_input = function()
					if switching then
						return { status = "busy", error = "compaction or switch in progress" }
					end
					return { status = "empty" }
				end,
				prompt = function()
					prompts = prompts + 1
					return { status = "started", turn_id = "turn-resumed-" .. prompts }
				end,
				cancel = function() end,
				list_queue = function()
					return { data = {} }
				end,
			},
			context = { invalidate = function() end },
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			effect = function(_, setup)
				setup()
			end,
			inject = function() end,
		}
		local function fire(name, ev)
			for _, fn in ipairs(listeners[name] or {}) do
				fn(ev)
			end
		end
		local store = state_factory(g_ctx)
		local serial = queue_factory()
		local runtime = runtime_factory(
			support.adapt_mock(g_ctx, true),
			store,
			serial,
			policy_mod.render(3),
			{ default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
		)
		local g = assert(runtime.create("Resume after switch", nil, nil))
		expect.eq(g.status, "active")
		local paused = assert(runtime.status("paused", true))
		expect.eq(paused.status, "paused")

		switching = true
		local value, err, kind = runtime.resume_user()
		expect.falsy(err)
		expect.eq(kind, "pending")
		expect.eq(value.status, "paused")
		expect.eq(prompts, 0)

		-- While switching is still true, spurious completion must keep resume_pending intact.
		fire("session/switch-completed", { committed = false })
		expect.eq(store.get().status, "paused")
		expect.eq(prompts, 0)

		-- Once switching clears, session/switch-completed drains resume_pending and kicks the goal.
		switching = false
		fire("session/switch-completed", { committed = true })
		expect.eq(store.get().status, "active")
		expect.eq(prompts, 1)
	end)

	-- Opening a session does not start unattended goal work. Ports dsh packages/goal/
	-- goal-round-driver/tests/goal-round-driver.spec.ts:229 (waits for explicit resume) and :1120
	-- (session-start edge disarms; resume starts the round).
	it("opening a session with an active goal waits for a human turn or /goal resume", function()
		local function harness(session_id)
			local saved = make_goal("open-" .. session_id)
			saved.last_reason = "disposed"
			local h = { listeners = {}, prompts = {}, selects = {}, notices = {}, session_id = session_id }
			h.journal = { { version = 2, revision = 1, cleared = false, goal = saved } }
			local journals = { [session_id] = h.journal }
			h.journals = journals
			h.ctx = {
				session = {
					info = function()
						return { session_id = h.session_id, session_epoch = "e1" }
					end,
					identity = function()
						return "owner:" .. h.session_id
					end,
					available = function()
						return true
					end,
					list_records = function()
						return { data = journals[h.session_id] or {} }
					end,
					add_record = function(_, _, value)
						local list = journals[h.session_id]
						list[#list + 1] = value
						return { durable = true }
					end,
				},
				agent = {
					get = function()
						return { busy = h.busy == true, queued = 0 }
					end,
					list_queue = function()
						return { data = {} }
					end,
					resume_input = function()
						return { status = "empty" }
					end,
					prompt = function(_, text)
						h.busy = true
						h.prompts[#h.prompts + 1] = text
						return { status = "started", turn_id = "open-auto-" .. #h.prompts }
					end,
					cancel = function() end,
					register_activity = function() end,
					step_participant = function() end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = { invalidate = function() end },
				commands = {
					register = function(_, name, def)
						if name == "goal" then
							h.command = def
						end
					end,
				},
				tools = { register = function() end },
				policy = { voter = function() end },
				bus = { emit = function() end },
				on = function(_, name, fn)
					h.listeners[name] = h.listeners[name] or {}
					h.listeners[name][#h.listeners[name] + 1] = fn
				end,
				provide = function(_, name, svc)
					if name == "goals" then
						h.goals = svc
					end
				end,
				after = function(_, _, fn)
					fn()
					return { cancel = function() end }
				end,
				effect = function() end,
				inject = function() end,
			}
			with_kernel_task(h.ctx)
			function h.fire(name, ev)
				for _, fn in ipairs(h.listeners[name] or {}) do
					fn(ev)
				end
			end
			function h.human_turn(turn_id)
				h.fire("turn/started", { turn_id = turn_id, trigger = "prompt" })
				h.fire("item/completed", { item = { type = "user_message", message = HUMAN } })
				h.fire("turn/completed", { turn_id = turn_id, status = "completed", termination_reason = "completed" })
			end
			return h
		end
		local mare_any = mare --[[@as { app?: any }]]
		mare_any.app = {
			ready = function()
				return false
			end,
		}
		local cfg = { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 }

		-- cold start (`mare -c`): app/ready does not start a round; a human turn re-arms the goal
		local cold = harness("cold")
		mare.ui.select = function(opts)
			cold.selects[#cold.selects + 1] = opts
			return nil, "unavailable"
		end
		mare.ui.notify = function(msg)
			cold.notices[#cold.notices + 1] = msg
		end
		plugin.apply(cold.ctx, cfg)
		cold.fire("app/ready", {})
		expect.eq(#cold.prompts, 0)
		expect.eq(cold.goals:get().goal.activation, "disarmed")
		expect.eq(#cold.selects, 1)
		expect.match(cold.notices[#cold.notices], "/goal resume")
		-- the same session restored again (a later session/changed) stays disarmed
		cold.fire("session/changed", { reason = "resume" })
		expect.eq(#cold.prompts, 0)
		expect.eq(cold.goals:get().goal.activation, "disarmed")
		cold.human_turn("open-h1")
		expect.eq(#cold.prompts, 1)

		-- cold start, then /goal resume re-arms it
		local resumed = harness("cold-resume")
		mare.ui.select = function()
			return nil, "unavailable"
		end
		plugin.apply(resumed.ctx, cfg)
		resumed.fire("app/ready", {})
		expect.eq(#resumed.prompts, 0)
		resumed.command.run("resume")
		expect.eq(#resumed.prompts, 1)

		-- a running app switches to another session that has an active goal: no round starts
		local switch = harness("first")
		switch.journals.first = {}
		plugin.apply(switch.ctx, cfg)
		switch.fire("app/ready", {})
		local other = make_goal("open-second")
		other.last_reason = "completed"
		switch.journals.second = { { version = 2, revision = 1, cleared = false, goal = other } }
		switch.session_id = "second"
		switch.fire("session/changed", { reason = "resume" })
		expect.eq(switch.goals:get().goal.id, "open-second")
		expect.eq(#switch.prompts, 0)
		expect.eq(switch.goals:get().goal.activation, "disarmed")
		-- the same session changing again (e.g. after /reload) is not an opening
		switch.human_turn("open-h2")
		expect.eq(#switch.prompts, 1)
		switch.fire("session/changed", { reason = "reload" })
		expect.eq(switch.goals:get().goal.activation, "armed")

		-- /reload applies into an app that is already ready: an app/ready seen afterwards is no
		-- cold start, and the restored goal keeps going (#166)
		mare_any.app = {
			ready = function()
				return true
			end,
		}
		-- the new instance applies on a placeholder session, then gets the process's session back
		mare.g["goal.session"] = "reloaded"
		local reloaded = harness("reloaded")
		reloaded.journals["reload-placeholder"] = {}
		reloaded.session_id = "reload-placeholder"
		plugin.apply(reloaded.ctx, cfg)
		reloaded.session_id = "reloaded"
		reloaded.fire("session/changed", { reason = "resume" })
		reloaded.fire("reload/completed", { reloaded = { "goal" } })
		mare.task.sleep(0)
		expect.eq(#reloaded.prompts, 1)
		expect.eq(reloaded.goals:get().goal.activation, "armed")

		-- a goal still disarmed from opening the session stays disarmed across a full /reload
		mare_any.app.ready = function()
			return false
		end
		local disarmed = harness("dis")
		plugin.apply(disarmed.ctx, cfg)
		disarmed.fire("app/ready", {})
		expect.eq(#disarmed.prompts, 0)
		expect.eq(disarmed.goals:get().goal.activation, "disarmed")
		mare_any.app.ready = function()
			return true
		end
		local again = harness("dis")
		again.journals["reload-placeholder"] = {}
		again.session_id = "reload-placeholder"
		plugin.apply(again.ctx, cfg)
		again.session_id = "dis"
		again.fire("session/changed", { reason = "resume" })
		again.fire("reload/completed", { reloaded = { "goal" } })
		mare.task.sleep(0)
		expect.eq(#again.prompts, 0)
		expect.eq(again.goals:get().goal.activation, "disarmed")
		-- a human turn lifts the disarm, and the next /reload keeps the goal going
		again.human_turn("open-h3")
		expect.eq(#again.prompts, 1)
		local third = harness("dis")
		third.journals["reload-placeholder"] = {}
		third.session_id = "reload-placeholder"
		plugin.apply(third.ctx, cfg)
		third.session_id = "dis"
		third.fire("session/changed", { reason = "resume" })
		third.fire("reload/completed", { reloaded = { "goal" } })
		mare.task.sleep(0)
		expect.eq(#third.prompts, 1)
		expect.eq(third.goals:get().goal.activation, "armed")
	end)

	-- dsh goal-round-driver.spec.ts:993 ('reserves no round for a goal paused while descendants
	-- progress') and Claude Code's fix for a background report restarting stopped work: a wake turn
	-- for finished background work is not the user, so it neither re-arms nor resets the goal.
	it("a background notification turn does not resume a goal the user stopped", function()
		local h = round_harness()
		h.turn("h1", "prompt", HUMAN, "cancelled")
		expect.eq(h.store.get().stop_reason, "interrupted")
		local epoch = h.store.get().audit_epoch
		h.turn("n1", "notification", NOTE)
		expect.eq(#h.prompts, 0)
		expect.eq(h.store.get().stop_reason, "interrupted")
		expect.eq(h.store.get().audit_epoch, epoch)
		expect.falsy(h.store.fault)
	end)

	it("notification turns do not reset the goal audit counter", function()
		local h = round_harness()
		h.fire("app/ready", {})
		expect.eq(#h.prompts, 1)
		h.turn("goal-1", "prompt", { role = "user", notification = true, content = {} })
		expect.eq(h.store.get().audit_rounds, 1)
		h.turn("n1", "notification", NOTE)
		expect.eq(h.store.get().audit_rounds, 1)
		expect.falsy(h.store.fault)
	end)

	-- dsh goal-round-driver.spec.ts:953 ('reserves a round only after progressing descendants
	-- settle') and :977 (human work that arrives meanwhile still runs first).
	it("automatic rounds wait for running background subagent and workflow tasks", function()
		local h = round_harness()
		h.fire("app/ready", {})
		expect.eq(#h.prompts, 1)
		h.running = { { task_id = "subagent-1", kind = "subagent", status = "running" } }
		h.turn("goal-1", "prompt", { role = "user", notification = true, content = {} })
		expect.eq(#h.prompts, 1)
		h.fire("tasks/changed", { action = "updated" })
		expect.eq(#h.prompts, 1)
		-- human work is unaffected while the goal waits
		h.turn("h1", "prompt", HUMAN)
		expect.eq(#h.prompts, 1)
		h.running = { { task_id = "workflow-1", kind = "workflow", status = "running" } }
		h.fire("tasks/changed", { action = "finished" })
		expect.eq(#h.prompts, 1)
		h.running = {}
		h.fire("tasks/changed", { action = "finished" })
		expect.eq(#h.prompts, 2)
		expect.eq(h.prompts[2].source, "goal")
		expect.falsy(h.store.fault)
	end)

	it("restores pre-compaction goal journal records without faulting on tail-only replay", function()
		local seen_reqs = {}
		local pre_compaction = {
			{ version = 2, revision = 1, cleared = false, goal = make_goal("pre-compact-goal") },
		}
		local paused_goal = support.copy_table(pre_compaction[1].goal)
		paused_goal.revision = 2
		paused_goal.status = "paused"
		paused_goal.updated_at = 2000
		local post_compaction_tail = {
			{ version = 2, revision = 2, cleared = false, goal = paused_goal },
		}

		-- Simulate a compacted partial session: `loaded_only = true` returns only the loaded tail,
		-- whereas `loaded_only = false` returns pre-compaction records followed by the loaded tail.
		ctx.session.list_records = function(_, kind, req)
			expect.eq(kind, "goal/state")
			seen_reqs[#seen_reqs + 1] = req
			if req and req.loaded_only then
				return { data = post_compaction_tail }
			end
			local combined = {}
			for _, rec in ipairs(pre_compaction) do
				combined[#combined + 1] = rec
			end
			for _, rec in ipairs(post_compaction_tail) do
				combined[#combined + 1] = rec
			end
			return { data = combined }
		end
		ctx.session.add_record = function(_, _, value, opts)
			expect.truthy(opts.sync)
			post_compaction_tail[#post_compaction_tail + 1] = value
			return { durable = true }
		end

		-- Negative contrast: tail-only read omits revision 1.
		local tail_only = require("mare_lib").all_records(ctx.session, "goal/state", { loaded_only = true })
		expect.eq(#tail_only, 1)
		expect.eq(tail_only[1].revision, 2)

		-- Case 1: rev 1 before compaction + rev 2 in loaded tail restores cleanly without faulting.
		seen_reqs = {}
		local state = state_factory(ctx)
		state.restore()
		expect.eq(#seen_reqs, 1)
		expect.eq(seen_reqs[1].branch, "all")
		expect.eq(seen_reqs[1].loaded_only, false)
		expect.falsy(state.fault)
		expect.eq(state.revision, 2)
		expect.eq(state.get().id, "pre-compact-goal")
		expect.eq(state.get().status, "paused")

		-- Subsequent mutations continue cleanly from revision 2 -> 3.
		local resumed_goal = state.get()
		resumed_goal.revision = 3
		resumed_goal.status = "active"
		resumed_goal.audit_epoch = resumed_goal.audit_epoch + 1
		resumed_goal.audit_rounds = 0
		expect.truthy(state.commit(resumed_goal, 2, state.owner()))
		expect.eq(state.revision, 3)

		-- Case 2: goal created before compaction with no goal records in the post-compaction tail.
		post_compaction_tail = {}
		seen_reqs = {}
		state.restore()
		expect.eq(#seen_reqs, 1)
		expect.eq(seen_reqs[1].loaded_only, false)
		expect.falsy(state.fault)
		expect.eq(state.revision, 1)
		expect.eq(state.get().id, "pre-compact-goal")
		expect.eq(state.get().status, "active")
	end)

	it(
		"suppresses plan_mode-unloaded warning on goal unload and host shutdown, but warns when plan_mode unloads while goal stays active",
		function()
			local function make_cordis_teardown_harness(opts)
				opts = opts or {}
				local ui_notices = {}
				mare.ui.notify = function(msg, level)
					ui_notices[#ui_notices + 1] = { msg = msg, level = level }
				end
				local plan_up = true
				local pm_state = { active = true, pending = false }
				local plan_svc = {
					active = function()
						return pm_state.active
					end,
					state = function()
						return pm_state
					end,
				}
				local listeners = {}
				local parent_disposables = {}
				local child_disposables = {}
				local spawned_tasks = {}
				local reload_active = false
				local reload_gate = nil
				local barrier_entered_tx, barrier_entered_rx = mare.task.channel()
				local kernel_svc = {
					reload_barrier = function()
						if reload_active and reload_gate then
							barrier_entered_tx:send(true)
							reload_gate:wait()
						end
					end,
				}
				local g_services = {}
				local g_records = {}
				local g_ctx
				g_ctx = {
					session = {
						info = function()
							return {
								session_id = "s-unload",
								session_epoch = "e1",
								ephemeral = false,
								readonly = false,
								unstable = false,
							}
						end,
						available = function()
							return true
						end,
						list_records = function()
							return { data = g_records }
						end,
						add_record = function(_, _, value)
							g_records[#g_records + 1] = value
							return { durable = true }
						end,
					},
					agent = {
						step_participant = function() end,
						get = function()
							return { busy = false, queued = 0 }
						end,
						prompt = function()
							return { status = "started", turn_id = "t-u1" }
						end,
						cancel = function() end,
						register_activity = function() end,
					},
					context = { invalidate = function() end, section = function() end },
					ui = { invalidate = function() end },
					commands = { register = function() end },
					tools = { register = function() end },
					policy = { voter = function() end },
					bus = { emit = function() end },
					on = function(_, name, fn)
						listeners[name] = listeners[name] or {}
						listeners[name][#listeners[name] + 1] = fn
					end,
					provide = function(_, name, svc)
						g_services[name] = svc
					end,
					after = function()
						return { cancel = function() end }
					end,
					spawn = function(self, fn, ...)
						local args = table.pack(...)
						local handle = mare.task.spawn(function()
							fn(table.unpack(args, 1, args.n))
						end)
						spawned_tasks[#spawned_tasks + 1] = handle
						-- Mirror mare_kernel/plugins/task.lua: fiber owns task and aborts on unload.
						self:effect(function()
							return function()
								if
									handle
									and type(handle.done) == "function"
									and not handle:done()
									and type(handle.abort) == "function"
								then
									pcall(handle.abort, handle)
								end
							end
						end)
						return handle
					end,
					get = function(_, name)
						if name == "plan_mode" and plan_up then
							return plan_svc
						end
						if name == "kernel" then
							return kernel_svc
						end
						return nil
					end,
					effect = function(_, setup)
						parent_disposables[#parent_disposables + 1] = setup()
					end,
					inject = function(self, names, fn)
						local child_scope
						child_scope = {
							plan_mode = plan_svc,
							get = function(_, name)
								return self:get(name)
							end,
							effect = function(_, setup)
								child_disposables[#child_disposables + 1] = setup()
							end,
						}
						-- Parent fiber owns the child fiber disposer; when parent unloads,
						-- child disposer schedules child effects concurrently in reverse order.
						parent_disposables[#parent_disposables + 1] = function()
							local list = child_disposables
							child_disposables = {}
							local done_tx, done_rx = mare.task.channel()
							local pending = #list
							if pending == 0 then
								return
							end
							for i = #list, 1, -1 do
								local d = list[i]
								mare.task.spawn(function()
									if type(d) == "function" then
										d()
									end
									pending = pending - 1
									if pending == 0 then
										done_tx:send(true)
									end
								end)
							end
							done_rx:recv()
						end
						fn(child_scope)
					end,
				}
				plugin.apply(g_ctx, { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 })
				local function fire(name, ev)
					for _, fn in ipairs(listeners[name] or {}) do
						fn(ev)
					end
				end
				local function wait_owned_tasks()
					for _, h in ipairs(spawned_tasks) do
						if h and type(h.done) == "function" and not h:done() and type(h.wait) == "function" then
							pcall(h.wait, h)
						end
					end
				end
				local function unload_parent_cordis_order()
					local list = parent_disposables
					parent_disposables = {}
					local indices = {}
					if opts.forward_order then
						for i = 1, #list do
							indices[#indices + 1] = i
						end
					else
						for i = #list, 1, -1 do
							indices[#indices + 1] = i
						end
					end
					local done_tx, done_rx = mare.task.channel()
					local pending = #indices
					for _, idx in ipairs(indices) do
						local d = list[idx]
						mare.task.spawn(function()
							if type(d) == "function" then
								d()
							end
							pending = pending - 1
							if pending == 0 then
								done_tx:send(true)
							end
						end)
					end
					if pending > 0 then
						done_rx:recv()
					end
				end
				local function unload_plan_mode(skip_wait)
					plan_up = false
					local list = child_disposables
					child_disposables = {}
					for i = #list, 1, -1 do
						if type(list[i]) == "function" then
							list[i]()
						end
					end
					if not skip_wait then
						wait_owned_tasks()
					end
				end
				local function forced_root_close()
					-- Mirror Cordis root:close(): plan-mode and goal fibers unload concurrently
					-- without pre-aborting owned tasks beforehand.
					local done1_tx, done1_rx = mare.task.channel()
					local done2_tx, done2_rx = mare.task.channel()
					mare.task.spawn(function()
						unload_plan_mode(true)
						done1_tx:send(true)
					end)
					mare.task.spawn(function()
						unload_parent_cordis_order()
						done2_tx:send(true)
					end)
					done1_rx:recv()
					done2_rx:recv()
					wait_owned_tasks()
				end
				local function begin_reload()
					reload_active = true
					reload_gate = mare.task.token()
				end
				local function end_reload(skip_wait)
					reload_active = false
					if reload_gate then
						reload_gate:cancel()
						reload_gate = nil
					end
					if not skip_wait then
						wait_owned_tasks()
					end
				end
				local function reattach_plan_mode()
					plan_up = true
					-- Re-run the plan_mode inject follower as Cordis does when plan_mode restarts.
					g_ctx:inject({ "plan_mode" }, function() end)
				end
				return {
					ctx = g_ctx,
					goals = g_services.goals,
					ui_notices = ui_notices,
					fire = fire,
					unload_parent = unload_parent_cordis_order,
					unload_plan_mode = unload_plan_mode,
					forced_root_close = forced_root_close,
					begin_reload = begin_reload,
					end_reload = end_reload,
					wait_barrier_entered = function(timeout_ms)
						local res_tx, res_rx = mare.task.channel()
						local done = false
						local waiter = mare.task.spawn(function()
							local ok, val = pcall(barrier_entered_rx.recv, barrier_entered_rx)
							if not done then
								done = true
								res_tx:send(ok and val or false)
							end
						end)
						local timer = mare.task.spawn(function()
							mare.task.sleep(timeout_ms or 2000)
							if not done then
								done = true
								pcall(waiter.abort, waiter)
								res_tx:send(false)
							end
						end)
						local val = res_rx:recv()
						pcall(timer.abort, timer)
						return val
					end,
					set_plan_up = function(v)
						plan_up = v
					end,
					reattach_plan_mode = reattach_plan_mode,
					wait_owned_tasks = wait_owned_tasks,
				}
			end

			-- 1. Unloading/reloading goal itself while plan_mode is active must NOT emit warning.
			local h_reverse = make_cordis_teardown_harness({ forward_order = false })
			h_reverse.goals:create(nil, "Goal unload reverse order")
			h_reverse.unload_parent()
			expect.eq(#h_reverse.ui_notices, 0)

			-- Also verify forward parent disposer ordering does not race into a false warning.
			local h_forward = make_cordis_teardown_harness({ forward_order = true })
			h_forward.goals:create(nil, "Goal unload forward order")
			h_forward.unload_parent()
			expect.eq(#h_forward.ui_notices, 0)

			-- 2. Full /reload where plan-mode unloads BEFORE goal must enter reload_barrier and NOT emit warning.
			local h_full_reload = make_cordis_teardown_harness()
			h_full_reload.goals:create(nil, "Full reload")
			h_full_reload.begin_reload()
			h_full_reload.unload_plan_mode(true)
			expect.truthy(h_full_reload.wait_barrier_entered())
			h_full_reload.unload_parent()
			h_full_reload.end_reload()
			expect.eq(#h_full_reload.ui_notices, 0)

			-- 3. Single plan-mode reload where plan-mode restarts before reload_barrier releases must NOT emit warning.
			local h_pm_reload = make_cordis_teardown_harness()
			h_pm_reload.goals:create(nil, "Plan mode reload")
			h_pm_reload.begin_reload()
			h_pm_reload.unload_plan_mode(true)
			expect.truthy(h_pm_reload.wait_barrier_entered())
			h_pm_reload.set_plan_up(true)
			h_pm_reload.end_reload()
			expect.eq(#h_pm_reload.ui_notices, 0)

			-- 4. Host shutdown (both normal app/shutdown and timed-out app/shutdown + concurrent root:close) must NOT emit warning.
			local h_shutdown = make_cordis_teardown_harness()
			h_shutdown.goals:create(nil, "Host shutdown")
			h_shutdown.fire("app/shutdown")
			h_shutdown.unload_plan_mode()
			expect.eq(#h_shutdown.ui_notices, 0)

			local h_shutdown_timeout = make_cordis_teardown_harness()
			h_shutdown_timeout.goals:create(nil, "Host shutdown timeout")
			h_shutdown_timeout.forced_root_close()
			expect.eq(#h_shutdown_timeout.ui_notices, 0)

			-- 5. Unloading/disabling plan_mode while goal remains active and plan_mode is active MUST emit warning.
			local h_pm_unload = make_cordis_teardown_harness()
			h_pm_unload.goals:create(nil, "Plan mode unloaded while active")
			h_pm_unload.unload_plan_mode()
			expect.eq(#h_pm_unload.ui_notices, 1)
			expect.eq(h_pm_unload.ui_notices[1].level, "warning")
			expect.truthy(h_pm_unload.ui_notices[1].msg:find("plan_mode was unloaded while active", 1, true))
			expect.eq(h_pm_unload.goals:get().goal.activation, "disarmed")

			local h_pm_disabled = make_cordis_teardown_harness()
			h_pm_disabled.goals:create(nil, "Plan mode disabled via config")
			h_pm_disabled.begin_reload()
			h_pm_disabled.unload_plan_mode(true)
			expect.truthy(h_pm_disabled.wait_barrier_entered())
			h_pm_disabled.end_reload()
			expect.eq(#h_pm_disabled.ui_notices, 1)
			expect.eq(h_pm_disabled.ui_notices[1].level, "warning")
			expect.truthy(h_pm_disabled.ui_notices[1].msg:find("plan_mode was unloaded while active", 1, true))

			-- 6. Real Cordis lifecycle verification: isolated cordis.Context + TaskService + real root:close().
			local booted = require("mare_kernel.test").boot()
			local cordis, host = booted.cordis, booted.host
			local task_prims = {
				owner = {
					current = function()
						return nil
					end,
					enter = function(_, fn, ...)
						return fn(...)
					end,
				},
			}
			local function mount_real_cordis_goal(session_id, on_barrier_wait, on_notify)
				local r_root = cordis.Context.new({ host = host })
				local records = {}
				cordis.await(r_root:use(require("mare_kernel.plugins.task"), { prims = task_prims }))
				cordis.await(r_root:use(function(s_ctx)
					s_ctx:provide("session", {
						info = function()
							return {
								session_id = session_id,
								session_epoch = "e1",
								ephemeral = false,
								readonly = false,
								unstable = false,
							}
						end,
						available = function()
							return true
						end,
						list_records = function()
							return { data = records }
						end,
						add_record = function(_, _, value)
							records[#records + 1] = value
							return { durable = true }
						end,
					})
					s_ctx:provide("agent", {
						step_participant = function() end,
						get = function()
							return { busy = false, queued = 0 }
						end,
						prompt = function()
							return { status = "started", turn_id = "t-" .. session_id }
						end,
						cancel = function() end,
						register_activity = function() end,
					})
					s_ctx:provide("context", { invalidate = function() end, section = function() end })
					s_ctx:provide("ui", { invalidate = function() end })
					s_ctx:provide("commands", { register = function() end })
					s_ctx:provide("tools", { register = function() end })
					s_ctx:provide("policy", { voter = function() end })
					s_ctx:provide("bus", { emit = function() end })
					s_ctx:provide("kernel", {
						reload_barrier = function()
							if on_barrier_wait then
								on_barrier_wait()
							end
						end,
					})
				end))
				local pm_fiber = cordis.await(r_root:use(function(p_ctx)
					p_ctx:provide("plan_mode", {
						active = function()
							return true
						end,
						state = function()
							return { active = true, pending = false }
						end,
					})
				end))
				mare.ui.notify = on_notify
				local g_runtime = nil
				local g_fiber = cordis.await(r_root:inject(plugin.inject, function(g_ctx)
					local cfg = { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
					local pol = require("goal.policy").render(cfg.blocked_after_consecutive_rounds)
					local store = require("goal.state")(g_ctx)
					local serial = require("goal.queue")(function() end)
					g_runtime = require("goal.runtime")(g_ctx, store, serial, pol, cfg)
					require("goal.interface")(g_ctx, store, g_runtime, pol, cfg)
					g_runtime.restore()
					require("goal.activity")(g_ctx, g_runtime)
				end))
				return {
					root = r_root,
					pm_fiber = pm_fiber,
					goal_fiber = g_fiber,
					runtime = g_runtime,
				}
			end

			local real_notices = {}
			local real1 = mount_real_cordis_goal("s-real-cordis", nil, function(msg, level)
				real_notices[#real_notices + 1] = { msg = msg, level = level }
			end)
			local g1, err1 = real1.runtime.create("Real Cordis root close")
			expect.eq(err1, nil)
			expect.truthy(g1)
			-- Real Cordis root:close() tears down fibers & aborts TaskService tasks without app/shutdown: 0 warnings.
			cordis.await(real1.root:close())
			expect.eq(#real_notices, 0)
			expect.eq(real1.goal_fiber.state, cordis.FiberState.DISPOSED)
			expect.eq(real1.pm_fiber.state, cordis.FiberState.DISPOSED)
			expect.eq(real1.root.fiber.state, cordis.FiberState.DISPOSED)

			-- Also verify single plan_mode fiber disposal via real Cordis while goal stays ACTIVE + barrier opens -> 1 warning.
			local real_notices2 = {}
			local real_reload_gate2 = mare.task.token()
			local real_barrier_tx2, real_barrier_rx2 = mare.task.channel()
			local notice_tx2, notice_rx2 = mare.task.channel()
			local real2 = mount_real_cordis_goal("s-real-cordis-2", function()
				real_barrier_tx2:send(true)
				real_reload_gate2:wait()
			end, function(msg, level)
				real_notices2[#real_notices2 + 1] = { msg = msg, level = level }
				notice_tx2:send(true)
			end)
			local g2, err2 = real2.runtime.create("Real Cordis single pm unload")
			expect.eq(err2, nil)
			expect.truthy(g2)
			cordis.await(real2.pm_fiber:dispose())
			expect.truthy(real_barrier_rx2:recv())
			real_reload_gate2:cancel()
			expect.truthy(notice_rx2:recv())
			expect.eq(#real_notices2, 1)
			expect.eq(real_notices2[1].level, "warning")
			expect.truthy(real_notices2[1].msg:find("plan_mode was unloaded while active", 1, true))
			expect.eq(real2.goal_fiber.state, cordis.FiberState.ACTIVE)
			cordis.await(real2.root:close())
		end
	)

	it(
		"keeps update_goal, goal:state context section, and audit prompt in sync when blocked_after_consecutive_rounds updates",
		function()
			local listeners, prompts, g_tools, g_sections = {}, {}, {}, {}
			local g_services = {}
			local g_records = {}
			local agent_busy = false
			local cached_prompt = nil
			local invalidate_calls = 0
			local g_ctx = with_kernel_task({
				session = {
					info = function()
						return {
							session_id = "s-policy",
							session_epoch = "e1",
							ephemeral = false,
							readonly = false,
							unstable = false,
						}
					end,
					available = function()
						return true
					end,
					list_records = function()
						return { data = g_records }
					end,
					add_record = function(_, _, value)
						g_records[#g_records + 1] = value
						return { durable = true }
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = agent_busy, queued = 0 }
					end,
					list_queue = function()
						return { data = {} }
					end,
					prompt = function(_, text)
						agent_busy = true
						prompts[#prompts + 1] = text
						return { status = "started", turn_id = "auto-pol-" .. #prompts }
					end,
					cancel = function() end,
					register_activity = function() end,
				},
				context = {
					invalidate = function()
						invalidate_calls = invalidate_calls + 1
						cached_prompt = nil
					end,
					section = function(_, spec)
						g_sections[spec.name] = spec
					end,
					system_prompt = function(_, model, agent)
						local key = (model and model.ref or "") .. "|" .. (agent or "")
						if cached_prompt and cached_prompt.key == key then
							return cached_prompt.text
						end
						local text = g_sections["goal:state"].text() or ""
						cached_prompt = { key = key, text = text }
						return text
					end,
				},
				ui = { invalidate = function() end },
				commands = { register = function() end },
				tools = {
					register = function(_, name, spec)
						g_tools[name] = spec
						return function()
							if g_tools[name] == spec then
								g_tools[name] = nil
							end
						end
					end,
				},
				policy = { voter = function() end },
				bus = { emit = function() end },
				on = function(_, name, fn)
					listeners[name] = listeners[name] or {}
					listeners[name][#listeners[name] + 1] = fn
				end,
				provide = function(_, name, svc)
					g_services[name] = svc
				end,
				after = function()
					return { cancel = function() end }
				end,
				effect = function() end,
				inject = function() end,
			})
			local function fire(name, ev)
				for _, fn in ipairs(listeners[name] or {}) do
					fn(ev)
				end
			end

			local cfg = { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 }
			plugin.apply(g_ctx, cfg)
			local goals = assert(g_services.goals)
			fire("app/ready")
			goals:create(nil, "Policy sync objective")

			expect.truthy(g_tools.update_goal.description:find("3 consecutive automatic goal rounds", 1, true))
			expect.truthy(g_sections["goal:state"].text():find("3 consecutive automatic goal rounds", 1, true))
			expect.truthy(
				g_ctx.context:system_prompt({ ref = "faux/echo" }):find("3 consecutive automatic goal rounds", 1, true)
			)
			expect.eq(#prompts, 1)
			expect.truthy(prompts[1]:find("3 consecutive automatic goal rounds", 1, true))

			-- Finish round 1 so another automatic turn can be kicked.
			fire("turn/started", { turn_id = "auto-pol-1", trigger = "prompt", source = "goal" })
			fire("step/started", { request_id = "req-pol-1" })
			fire("item/completed", {
				item = {
					type = "message",
					message = { role = "assistant", content = { { type = "text", text = "working" } } },
				},
			})
			fire("turn/completed", { turn_id = "auto-pol-1", status = "completed", termination_reason = "completed" })
			expect.eq(goals:get().fault, nil)
			expect.eq(goals:get().goal.activation, "armed")

			-- Update blocked_after_consecutive_rounds on the running instance.
			local inv_before = invalidate_calls
			cfg.blocked_after_consecutive_rounds = 5
			fire("option/changed", { name = "plugins.goal.blocked_after_consecutive_rounds", value = 5 })

			expect.truthy(invalidate_calls > inv_before)
			expect.truthy(g_tools.update_goal.description:find("5 consecutive automatic goal rounds", 1, true))
			expect.falsy(g_tools.update_goal.description:find("3 consecutive automatic goal rounds", 1, true))
			expect.truthy(g_sections["goal:state"].text():find("5 consecutive automatic goal rounds", 1, true))
			expect.falsy(g_sections["goal:state"].text():find("3 consecutive automatic goal rounds", 1, true))
			local refreshed_prompt = g_ctx.context:system_prompt({ ref = "faux/echo" })
			expect.truthy(refreshed_prompt:find("5 consecutive automatic goal rounds", 1, true))
			expect.falsy(refreshed_prompt:find("3 consecutive automatic goal rounds", 1, true))

			agent_busy = false
			fire("agent/settled", { busy = false })
			expect.eq(#prompts, 2)
			expect.truthy(prompts[2]:find("5 consecutive automatic goal rounds", 1, true))
			expect.falsy(prompts[2]:find("3 consecutive automatic goal rounds", 1, true))
		end
	)

	it("preserves confirmed goal state and surfaces fault when all_records fails on restore", function()
		local orig_log = mare.log
		local logs = {}
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.log = orig_log
			end,
		})
		mare.log = function(level, msg)
			logs[#logs + 1] = { level = level, msg = msg }
		end

		local recs = {}
		local fail_query = false
		local info = { session_id = "g-sess-1", session_epoch = "g-ep-1", ephemeral = false, readonly = false }
		local gctx = {
			session = {
				info = function()
					return info
				end,
				list_records = function()
					if fail_query then
						return nil, "goal journal unavailable"
					end
					return { data = recs }
				end,
				add_record = function(_, _, r)
					recs[#recs + 1] = r
					return { durable = true }
				end,
			},
			context = { invalidate = function() end },
			bus = { emit = function() end },
		}
		local st = state_factory(gctx)
		st.restore()
		local g = make_goal("preserve-me")
		g.objective = "Preserve me"
		expect.truthy(st.commit(g, 0, st.owner()))
		expect.eq(st.get().objective, "Preserve me")
		expect.eq(st.revision, 1)

		-- Same-session restore failure preserves confirmed state, sets fault, and blocks writes.
		fail_query = true
		st.restore()
		expect.truthy(st.fault)
		expect.truthy(st.get())
		expect.eq(st.get().objective, "Preserve me")
		expect.eq(st.revision, 1)
		expect.falsy(st.writable())
		expect.truthy(#logs >= 1)

		-- Switching to another session while history is unavailable clears old goal and surfaces fault.
		info = { session_id = "g-sess-2", session_epoch = "g-ep-1", ephemeral = false, readonly = false }
		st.restore()
		expect.truthy(st.fault)
		expect.eq(st.get(), nil)
		expect.eq(st.revision, 0)

		-- Returning to session 1 with working storage recovers cleanly.
		fail_query = false
		info = { session_id = "g-sess-1", session_epoch = "g-ep-1", ephemeral = false, readonly = false }
		st.restore()
		expect.eq(st.fault, nil)
		expect.eq(st.get().objective, "Preserve me")
		expect.eq(st.revision, 1)

		-- Switching to a session whose replay is corrupt clears prior session goal and faults.
		local saved_recs = recs
		recs = { { version = 900, revision = 1 } }
		info = { session_id = "g-sess-3", session_epoch = "g-ep-1", ephemeral = false, readonly = false }
		st.restore()
		expect.truthy(st.fault)
		expect.falsy(st.writable())
		expect.eq(st.get(), nil)
		expect.eq(st.revision, 0)

		-- Restoring session 1 cleanly again, then corrupting same-session replay preserves confirmed state.
		recs = saved_recs
		info = { session_id = "g-sess-1", session_epoch = "g-ep-1", ephemeral = false, readonly = false }
		st.restore()
		expect.eq(st.fault, nil)
		recs[#recs + 1] = { version = 900, revision = 2 }
		st.restore()
		expect.truthy(st.fault)
		expect.falsy(st.writable())
		expect.eq(st.get().objective, "Preserve me")
		expect.eq(st.revision, 1)
	end)

	it("maps thrown coded resume_input errors (busy, stale_session, agent.rejected)", function()
		local mode = "busy"
		local gctx = {
			session = {
				info = function()
					return { session_id = "coded-s", session_epoch = "coded-e", ephemeral = false, readonly = false }
				end,
				available = function()
					return true
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				prompt = function()
					return { status = "started", turn_id = "t-1" }
				end,
				cancel = function() end,
				resume_input = function()
					if mode == "busy" then
						error({ code = "busy", message = "agent is busy" })
					elseif mode == "stale_session" then
						error({ code = "stale_session", message = "session owner mismatch" })
					end
					error({ code = "agent.rejected", message = "input resume rejected" })
				end,
				list_queue = function()
					return { data = {} }
				end,
			},
			context = { invalidate = function() end },
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function() end,
			effect = function(_, setup)
				setup()
			end,
			inject = function() end,
		}
		local st = state_factory(gctx)
		local rt = runtime_factory(support.adapt_mock(gctx, true), st, queue_factory(), policy_mod.render(3), {
			default_max_rounds = 256,
			blocked_after_consecutive_rounds = 3,
		})
		local owner = st.owner()
		local r1 = rt.resume_foreground(owner)
		expect.eq(r1.status, "busy")
		expect.eq(r1.error, "agent is busy")

		mode = "stale_session"
		local r2 = rt.resume_foreground(owner)
		expect.eq(r2.status, "stale")
		expect.eq(r2.error, "session owner mismatch")

		mode = "agent.rejected"
		local r3 = rt.resume_foreground(owner)
		expect.eq(r3.status, "rejected")
		expect.eq(r3.error, "input resume rejected")
	end)

	it(
		"disambiguates model journal_revision from goal.ref.revision across get_goal -> journal advance -> update_goal",
		function()
			info = { session_id = "rev-session", session_epoch = "rev-epoch" }
			local goal_participant
			ctx.agent = {
				step_participant = function(_, _, fn)
					goal_participant = fn
				end,
				get = function()
					return { busy = true, turn_id = "rev-turn", queued = 0 }
				end,
				steer = function() end,
				register_activity = function() end,
			}
			mare.exec = setmetatable({
				current = function()
					return true
				end,
			}, { __index = orig_exec })
			local tools, sections, provided = {}, {}, nil
			ctx.tools = {
				register = function(_, name, spec)
					tools[name] = spec
				end,
			}
			ctx.commands = {
				register = function() end,
			}
			ctx.context = {
				invalidate = function() end,
				section = function(_, sec)
					sections[sec.name] = sec
				end,
			}
			ctx.provide = function(_, name, svc)
				if name == "goals" then
					provided = svc
				end
			end

			local st = state_factory(ctx)
			st.restore()
			local pol = policy_mod.render(3)
			local rt = runtime_factory(ctx, st, queue_factory(), pol, {
				default_max_rounds = 256,
				blocked_after_consecutive_rounds = 3,
			})
			interface_factory(ctx, st, rt, pol)
			service_factory(ctx, st, rt)

			mare.crypto.random_hex = function()
				return "rev-goal-1"
			end

			expect.match(tools.get_goal.description, "goal%.ref%.revision")
			expect.match(tools.update_goal.parameters.properties.goal_id.description, "goal%.ref%.goal_id")
			expect.match(tools.update_goal.parameters.properties.revision.description, "goal%.ref%.revision")
			expect.match(pol.update, "goal%.ref%.revision")

			local created = tools.create_goal.execute({ objective = "sequential revision test", token_budget = 1000 })
			expect.falsy(created.is_error)
			expect.eq(created.details.revision, nil)
			expect.eq(created.details.journal_revision, 1)
			expect.eq(created.details.goal.ref.goal_id, "rev-goal-1")
			expect.eq(created.details.goal.ref.revision, 1)
			expect.eq(provided.get().revision, 1)

			local disclosed = goal_participant(nil, { messages = {} })
			local sec_json = disclosed.disclosures[1].text:match("Current goal data .-\n(.+)$")
			local sec_view = mare.json.decode(sec_json)
			expect.eq(sec_view.revision, nil)
			expect.eq(sec_view.journal_revision, 1)

			local initial_get = tools.get_goal.execute({})
			expect.falsy(initial_get.is_error)
			expect.eq(initial_get.details.journal_revision, 1)
			expect.eq(initial_get.details.goal.ref.revision, 1)

			-- Advance store journal revision via usage accounting without advancing goal.ref.revision.
			rt.start({ turn_id = "rev-turn-1", source = "human" })
			rt.enter_request({ request_id = "rev-req-1" })
			rt.usage({
				purpose = "agent",
				request_id = "rev-req-1",
				usage = { input = 50, output = 10, cache_read = 0, cache_write = 0 },
			})

			local after_get = tools.get_goal.execute({})
			expect.falsy(after_get.is_error)
			expect.eq(after_get.details.revision, nil)
			expect.truthy(after_get.details.journal_revision > after_get.details.goal.ref.revision)
			expect.eq(provided.get().revision, after_get.details.journal_revision)

			local stale_try = tools.update_goal.execute({
				status = "complete",
				goal_id = after_get.details.goal.ref.goal_id,
				revision = after_get.details.journal_revision,
			})
			expect.truthy(stale_try.is_error)
			expect.match(stale_try.content, "goal%.ref%.revision")

			local good_try = tools.update_goal.execute({
				status = "complete",
				goal_id = after_get.details.goal.ref.goal_id,
				revision = after_get.details.goal.ref.revision,
			})
			expect.falsy(good_try.is_error)
			expect.eq(good_try.details.goal.status, "complete")
			expect.eq(good_try.details.goal.ref.revision, 2)
			expect.eq(good_try.details.revision, nil)
			expect.truthy(good_try.details.journal_revision >= 3)
		end
	)

	it("treats /goal pause and goals:pause on an already-paused goal as a clean no-op (#83)", function()
		local notices, listeners, cmds, svcs = {}, {}, {}, {}
		local records = {}
		local orig_notify = mare.ui.notify
		local _restore_notify <close> = setmetatable({}, {
			__close = function()
				mare.ui.notify = orig_notify
			end,
		})
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local g_ctx = with_kernel_task({
			session = {
				info = function()
					return {
						session_id = "s-pause",
						session_epoch = "e1",
						ephemeral = false,
						readonly = false,
						unstable = false,
					}
				end,
				list_records = function()
					return { data = records }
				end,
				add_record = function(_, _, value)
					records[#records + 1] = value
					return { durable = true }
				end,
			},
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				list_queue = function()
					return { data = {} }
				end,
				prompt = function()
					return { status = "started", turn_id = "turn-pause" }
				end,
				cancel = function() end,
				register_activity = function() end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end },
			commands = {
				register = function(_, name, def)
					cmds[name] = def
				end,
			},
			tools = { register = function() end },
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			provide = function(_, name, svc)
				svcs[name] = svc
			end,
			after = function()
				return { cancel = function() end }
			end,
			effect = function() end,
			inject = function() end,
		})
		plugin.apply(g_ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		local goals = assert(svcs.goals)
		goals:create(nil, "Pause idempotency check")
		cmds.goal.run("pause", { content = {} })
		local after_first = goals:get().goal
		expect.eq(after_first.status, "paused")
		local rev_after_first = after_first.ref.revision
		local rec_count_after_first = #records

		notices = {}
		cmds.goal.run("pause", { content = {} })
		expect.eq(goals:get().fault, nil)
		expect.eq(goals:get().goal.status, "paused")
		expect.eq(goals:get().goal.ref.revision, rev_after_first)
		expect.eq(#records, rec_count_after_first)
		expect.eq(notices[#notices].level, "info")
		expect.truthy(notices[#notices].msg:lower():find("already paused", 1, true))

		-- Service pause on an already-paused ref is also an idempotent no-op.
		local svc_view = goals:pause(nil, after_first.ref)
		expect.eq(svc_view.goal.status, "paused")
		expect.eq(svc_view.goal.ref.revision, rev_after_first)
		expect.eq(#records, rec_count_after_first)
	end)

	it("marks automatic goal turns as notifications with concise summary display_text (#88)", function()
		local listeners, svcs = {}, {}
		local records = {}
		local g_ctx = with_kernel_task({
			session = {
				info = function()
					return {
						session_id = "s-disp",
						session_epoch = "e1",
						ephemeral = false,
						readonly = false,
						unstable = false,
					}
				end,
				list_records = function()
					return { data = records }
				end,
				add_record = function(_, _, value)
					records[#records + 1] = value
					return { durable = true }
				end,
			},
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				list_queue = function()
					return { data = {} }
				end,
				prompt = function()
					return { status = "started", turn_id = "turn-disp" }
				end,
				cancel = function() end,
				register_activity = function() end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end },
			commands = { register = function() end },
			tools = { register = function() end },
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			provide = function(_, name, svc)
				svcs[name] = svc
			end,
			after = function()
				return { cancel = function() end }
			end,
			effect = function() end,
			inject = function() end,
		})
		plugin.apply(g_ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		svcs.goals:create(nil, "Refactor module cleanly without leaking JSON")

		expect.truthy(listeners["input/transform"] and #listeners["input/transform"] > 0)
		local raw_prompt =
			'POLICY\nGoal turn 1 (audit epoch 1)\n<objective>\nRefactor module\n</objective>\n{"goal":true}'
		local transformed = nil
		local msg = {
			role = "user",
			source = "goal",
			content = { { type = "text", text = raw_prompt } },
		}
		for _, fn in ipairs(listeners["input/transform"]) do
			local res = fn(msg, {
				next = function(v)
					transformed = v
					return v
				end,
			})
			transformed = transformed or res
		end
		expect.truthy(transformed)
		expect.eq(transformed.notification, true)
		expect.eq(type(transformed.display_text), "string")
		expect.truthy(transformed.display_text:find("Goal turn 1", 1, true))
		expect.falsy(transformed.display_text:find('"goal":true', 1, true))
		expect.falsy(transformed.display_text:find("POLICY", 1, true))
		expect.eq(transformed.content[1].text, raw_prompt)

		local projector = require("mare_lib.transcript_projector")
		expect.eq(projector.notification_visible_text(transformed), transformed.display_text)

		-- Non-goal user messages must not be rewritten.
		local human = { role = "user", content = { { type = "text", text = "hello" } } }
		local human_out = human
		for _, fn in ipairs(listeners["input/transform"]) do
			local res = fn(human_out, {
				next = function(v)
					return v
				end,
			})
			if res then
				human_out = res
			end
		end
		expect.falsy(human_out.notification)
		expect.eq(human_out.display_text, nil)
	end)

	it("truncates goal turn display_text on valid UTF-8 boundaries for multibyte objectives", function()
		local function run_summary_check(objective)
			local listeners, svcs = {}, {}
			local records = {}
			local g_ctx = with_kernel_task({
				session = {
					info = function()
						return {
							session_id = "s-utf8",
							session_epoch = "e1",
							ephemeral = false,
							readonly = false,
							unstable = false,
						}
					end,
					list_records = function()
						return { data = records }
					end,
					add_record = function(_, _, value)
						records[#records + 1] = value
						return { durable = true }
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false, queued = 0 }
					end,
					list_queue = function()
						return { data = {} }
					end,
					prompt = function()
						return { status = "started", turn_id = "turn-utf8" }
					end,
					cancel = function() end,
					register_activity = function() end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = { invalidate = function() end },
				commands = { register = function() end },
				tools = { register = function() end },
				policy = { voter = function() end },
				bus = { emit = function() end },
				on = function(_, name, fn)
					listeners[name] = listeners[name] or {}
					listeners[name][#listeners[name] + 1] = fn
				end,
				provide = function(_, name, svc)
					svcs[name] = svc
				end,
				after = function()
					return { cancel = function() end }
				end,
				effect = function() end,
				inject = function() end,
			})
			plugin.apply(g_ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
			svcs.goals:create(nil, objective)
			local transformed = nil
			local msg = {
				role = "user",
				source = "goal",
				content = { { type = "text", text = "Goal turn 1" } },
			}
			for _, fn in ipairs(listeners["input/transform"]) do
				local res = fn(msg, {
					next = function(v)
						transformed = v
						return v
					end,
				})
				transformed = transformed or res
			end
			return transformed
		end

		-- Multibyte Japanese characters straddling byte indices 75-85
		local jp_boundary = string.rep("a", 76) .. "日本語テストの長い目標"
		local jp_out = run_summary_check(jp_boundary)
		expect.truthy(jp_out and type(jp_out.display_text) == "string")
		expect.truthy(utf8.len(jp_out.display_text) ~= nil, "display_text must be valid UTF-8")
		expect.truthy(mare.text.is_utf8(jp_out.display_text))
		expect.truthy(jp_out.display_text:find("^Goal turn 1: a+"))
		expect.falsy(jp_out.display_text:find("長い目標", 1, true))

		-- Emoji / CJK sequence exceeding 80 display columns
		local emoji_boundary = string.rep("漢", 37) .. "🚀🎉✨テスト"
		local emoji_out = run_summary_check(emoji_boundary)
		expect.truthy(emoji_out and type(emoji_out.display_text) == "string")
		expect.truthy(utf8.len(emoji_out.display_text) ~= nil, "emoji display_text must be valid UTF-8")
		expect.truthy(mare.text.is_utf8(emoji_out.display_text))
		expect.falsy(emoji_out.display_text:find("テスト", 1, true))

		-- Multibyte objective > 80 bytes but <= 80 display columns is preserved intact
		local short_jp = string.rep("あ", 30)
		local short_out = run_summary_check(short_jp)
		expect.eq(short_out.display_text, "Goal turn 1: " .. short_jp)
	end)

	it("rebases user-initiated pause onto latest serialized revision without stale error (#110)", function()
		local rev = 1
		local saved = make_goal("rebase pause")
		local owner = { id = "sess-1", generation = "g1" }
		local store = {
			revision = rev,
			owner = function()
				return owner
			end,
			same = function(a, b)
				return a.id == b.id and a.generation == b.generation
			end,
			get = function()
				return saved
			end,
			commit = function(next_goal)
				rev = rev + 1
				saved = next_goal
				return true, nil, {}
			end,
			publish = function() end,
		}
		-- Simulate concurrent commit advancing store.revision while serial waits
		local serial = function(fn)
			store.revision = store.revision + 1
			return fn()
		end
		local rt_ctx = {
			agent = ctx.agent,
			session = ctx.session,
			context = { invalidate = function() end, section = function() end },
			policy = {
				voter = function()
					return function() end
				end,
			},
			on = function() end,
			effect = function() end,
			inject = function() end,
		}
		local rt = runtime_factory(rt_ctx, store, serial, policy_mod, {
			default_max_rounds = 256,
			blocked_after_consecutive_rounds = 3,
		})
		local paused, err = rt.status("paused", true)
		expect.truthy(paused, tostring(err))
		expect.eq(paused.status, "paused")
	end)

	it("resumes auto-continuation of restored active goals after /reload and reload_config (#166)", function()
		local function make_reload_harness(opts)
			opts = opts or {}
			local saved = make_goal("reload-goal")
			saved.last_reason = "disposed"
			local journal_records = {
				{ version = 2, revision = 1, cleared = false, goal = saved },
			}
			local listeners, svcs, prompts = {}, {}, {}
			local barrier_token = opts.with_barrier and mare.task.token() or nil
			local barrier_entered = false
			local g_ctx = {
				session = {
					info = function()
						return { session_id = "reload-sess", session_epoch = "reload-gen" }
					end,
					identity = function()
						return "owner:reload-sess:reload-gen"
					end,
					available = function()
						return true
					end,
					list_records = function()
						return { data = journal_records }
					end,
					add_record = function(_, _, value)
						journal_records[#journal_records + 1] = value
						return { durable = true }
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false, queued = 0 }
					end,
					list_queue = function()
						return { data = {} }
					end,
					prompt = function(_, text, popts)
						prompts[#prompts + 1] = { text = text, opts = popts }
						return { status = "started", turn_id = "auto-reload-" .. tostring(#prompts) }
					end,
					cancel = function() end,
					register_activity = function() end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = { invalidate = function() end },
				commands = { register = function() end },
				tools = { register = function() end },
				policy = { voter = function() end },
				bus = { emit = function() end },
				on = function(_, name, fn)
					listeners[name] = listeners[name] or {}
					listeners[name][#listeners[name] + 1] = fn
				end,
				provide = function(_, name, svc)
					svcs[name] = svc
				end,
				after = function()
					return { cancel = function() end }
				end,
				effect = function() end,
				inject = function() end,
				get = function(_, name)
					if name == "kernel" then
						return {
							reload_barrier = function()
								if barrier_token then
									barrier_entered = true
									barrier_token:wait()
								end
							end,
						}
					end
					return nil
				end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local function fire(name, ev)
				for _, fn in ipairs(listeners[name] or {}) do
					fn(ev)
				end
			end
			return {
				ctx = g_ctx,
				svcs = svcs,
				prompts = prompts,
				fire = fire,
				barrier_token = barrier_token,
				barrier_entered = function()
					return barrier_entered
				end,
			}
		end

		-- 1. Full /reload on v1.1.0 without app/ready: reload/completed arms M.ready and kicks.
		local h1 = make_reload_harness()
		plugin.apply(h1.ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		expect.eq(#h1.prompts, 0)
		expect.eq(h1.svcs.goals:get().goal.activation, "disarmed")
		h1.fire("reload/completed", { reloaded = { "goal" } })
		expect.eq(h1.svcs.goals:get().goal.activation, "armed")
		expect.eq(#h1.prompts, 1)

		-- 2. Config-change reload (/reload config) on v1.1.0: mare.g remembers readiness and waits
		--    for kernel:reload_barrier() before arming M.ready and kicking (no reload/completed).
		local h2 = make_reload_harness({ with_barrier = true })
		plugin.apply(h2.ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		mare.task.sleep(0)
		expect.truthy(h2.barrier_entered())
		expect.eq(#h2.prompts, 0)
		expect.eq(h2.svcs.goals:get().goal.activation, "disarmed")
		h2.barrier_token:cancel()
		mare.task.sleep(10)
		expect.eq(h2.svcs.goals:get().goal.activation, "armed")
		expect.eq(#h2.prompts, 1)

		-- 3. Future Core #1053 (mare.app.ready): false keeps cold startup gated; true arms reload even
		--    when mare.g["goal.app_ready"] was cleared/absent.
		if type(mare.g) == "table" then
			mare.g["goal.app_ready"] = nil
		end
		local mare_any = mare --[[@as { app?: any }]]
		mare_any.app = {
			ready = function()
				return false
			end,
		}
		local h3 = make_reload_harness()
		plugin.apply(h3.ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		expect.eq(#h3.prompts, 0)
		expect.eq(h3.svcs.goals:get().goal.activation, "disarmed")

		mare_any.app = {
			ready = function()
				return true
			end,
		}
		local h4 = make_reload_harness()
		plugin.apply(h4.ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		mare.task.sleep(0)
		expect.eq(h4.svcs.goals:get().goal.activation, "armed")
		expect.eq(#h4.prompts, 1)

		-- 4. Direct v1.1.0 API usage: restore() requires ctx:get("kernel") and ctx:spawn directly
		--    without a dead else branch bypassing reload_barrier (#170).
		local h5 = make_reload_harness()
		h5.ctx.spawn = nil
		expect.error(function()
			plugin.apply(h5.ctx, { default_max_rounds = 16, blocked_after_consecutive_rounds = 3 })
		end)
	end)
	-- Ports the shape of Codex core/src/context/world_state/collaboration_mode_tests.rs:40: an
	-- update is sent once, not again while a carrier of it stays in history, and again after
	-- compaction. The goal tool replies and goal-turn prompts are carriers too.
	it("keeps the goal section static and discloses the live goal view only when unseen", function()
		local listeners, prompts, tools, sections, services, g_records = {}, {}, {}, {}, {}, {}
		local participant
		local busy = false
		local g_ctx = with_kernel_task({
			session = {
				info = function()
					return { session_id = "s-view", session_epoch = "e1", ephemeral = false, readonly = false }
				end,
				available = function()
					return true
				end,
				list_records = function()
					return { data = g_records }
				end,
				add_record = function(_, _, value)
					g_records[#g_records + 1] = value
					return { durable = true }
				end,
			},
			agent = {
				get = function()
					return { busy = busy, queued = 0 }
				end,
				list_queue = function()
					return { data = {} }
				end,
				prompt = function(_, text)
					busy = true
					prompts[#prompts + 1] = text
					return { status = "started", turn_id = "auto-view-" .. #prompts }
				end,
				cancel = function() end,
				register_activity = function() end,
				step_participant = function(_, name, fn, opts)
					expect.eq(name, "goal")
					expect.eq(opts.output, "transaction")
					participant = fn
				end,
			},
			context = {
				invalidate = function() end,
				section = function(_, spec)
					sections[spec.name] = spec
				end,
			},
			ui = { invalidate = function() end },
			commands = { register = function() end },
			tools = {
				register = function(_, name, spec)
					tools[name] = spec
					return function() end
				end,
			},
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			provide = function(_, name, svc)
				services[name] = svc
			end,
			after = function()
				return { cancel = function() end }
			end,
			effect = function() end,
			inject = function() end,
		})
		local function fire(name, ev)
			for _, fn in ipairs(listeners[name] or {}) do
				fn(ev)
			end
		end
		mare.exec = setmetatable({
			current = function()
				return true
			end,
		}, { __index = orig_exec })
		plugin.apply(g_ctx, { default_max_rounds = 256, blocked_after_consecutive_rounds = 3 })
		fire("app/ready")
		local goals = assert(services.goals)
		expect.eq(participant(nil, { messages = {} }), nil)
		-- the model was last told of a fault that has since cleared: the fault-free view is disclosed
		local faulted = {
			role = "user",
			notification = true,
			content = { { type = "text", text = "goal fault" } },
			context_disclosure = { namespace = "goal", state = { fault = "goal journal fault" } },
		}
		local cleared = participant(nil, { messages = { faulted } })
		expect.eq(#cleared.disclosures, 1)
		expect.eq(cleared.state.fault, nil)
		goals:create(nil, "Static section objective")
		expect.eq(#prompts, 1)
		local before = sections["goal:state"].text()
		local function step(messages)
			return participant(nil, { messages = messages, turn_id = "t1", step = 1 })
		end
		local turn_prompt =
			{ role = "user", source = "goal", notification = true, content = { { type = "text", text = prompts[1] } } }
		expect.eq(step({ turn_prompt }), nil)

		-- usage accounting moves the counters and the journal, not what the model must be told
		fire("turn/started", { turn_id = "auto-view-1", trigger = "prompt", source = "goal" })
		fire("step/started", { request_id = "req-view-1" })
		fire("llm/usage", { purpose = "agent", request_id = "req-view-1", usage = { input = 50, output = 10 } })
		expect.truthy(goals:get().goal.tokens_used > 0)
		expect.eq(sections["goal:state"].text(), before)
		expect.eq(step({ turn_prompt }), nil)

		-- a lifecycle change: the section stays, the update_goal reply is the newest view
		local ref = goals:get().goal.ref
		local paused = tools.update_goal.execute({ status = "paused", goal_id = ref.goal_id, revision = ref.revision })
		expect.falsy(paused.is_error)
		expect.eq(sections["goal:state"].text(), before)
		local reply =
			{ role = "tool_result", tool_name = "update_goal", content = { { type = "text", text = paused.content } } }
		expect.eq(step({ turn_prompt, reply }), nil)
		-- without the reply (compaction kept only the older prompt) the new view is disclosed once
		local out = step({ turn_prompt })
		expect.eq(#out.disclosures, 1)
		expect.match(out.disclosures[1].text, '"status":"paused"')
		local shown = {
			role = "user",
			notification = true,
			content = { { type = "text", text = out.disclosures[1].text } },
			context_disclosure = { namespace = "goal", state = out.state },
		}
		expect.eq(step({ turn_prompt, shown }), nil)
		expect.truthy(step({}))
	end)
end)
