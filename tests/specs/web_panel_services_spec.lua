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
local team_plugin =
	support.load_plugin("team", { "team.journal", "team.board", "team.store", "team.view", "team.snapshot" })
local terminals_plugin = support.load_plugin("terminals", {
	"terminal.config",
	"terminal.buffer",
	"terminal.backends",
	"terminal.registry",
	"terminal.operation",
	"terminal.jobs",
	"terminal.panel_service",
	"terminal.view",
})
local schedule_plugin = support.load_plugin("schedule", {
	"schedule.codec",
	"schedule.payload_budget",
	"schedule.value",
	"schedule.timing",
	"schedule.policy",
	"schedule.store",
	"schedule.engine",
	"schedule.domain",
	"schedule.delivery",
	"schedule.loop_store",
	"schedule.scheduler",
	"schedule.interface",
	"schedule.management",
})
local todo_plugin = support.load_plugin("todo", { "todo.disclosure", "todo.model", "todo.view" })

describe("web panel service projections", function()
	local orig_state_read, orig_state_set, orig_notify, orig_now, orig_spawn
	local state_data, fake_now

	before_each(function()
		orig_state_read = mare.state.read
		orig_state_set = mare.state.set
		orig_notify = mare.ui.notify
		orig_now = mare.task.now
		orig_spawn = mare.pty.spawn
		state_data = {}
		fake_now = 1700000000000

		mare.state.read = function(ns)
			if ns then
				return state_data[ns]
			end
			return state_data
		end
		mare.state.set = function(k, v)
			state_data[k] = v
		end
		mare.ui.notify = function() end
		mare.task.now = function()
			return fake_now
		end
	end)

	after_each(function()
		mare.state.read = orig_state_read
		mare.state.set = orig_state_set
		mare.ui.notify = orig_notify
		mare.task.now = orig_now
		mare.pty.spawn = orig_spawn
	end)

	it("workflows exposes snapshot() and inspect() over session records", function()
		local services = {}
		local records = {
			["workflow/run-start"] = {
				{
					run_id = "run-1",
					name = "audit-code",
					description = "Audit modules",
					started_at_ms = 1000,
					meta = {
						name = "audit-code",
						description = "Audit modules",
						phases = { { title = "Scan", detail = "Find targets" }, { title = "Verify" } },
					},
				},
			},
			["workflow/agent-start"] = {
				{ run_id = "run-1", seq = 1, label = "scanner", phase = "Scan", model = "test", started_at_ms = 1010 },
			},
			["workflow/agent-end"] = {
				{
					run_id = "run-1",
					seq = 1,
					status = "completed",
					ok = true,
					duration_ms = 250,
					ended_at_ms = 1260,
					summary = "ok",
				},
			},
			["workflow/run-end"] = {
				{ run_id = "run-1", status = "completed", duration_ms = 300, ended_at_ms = 1300 },
			},
		}
		local ctx = {
			tools = { register = function() end, touch = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end, register_entry_renderer = function() end },
			session = {
				info = function()
					return { session_id = "s-wf", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function(_, kind)
					return { data = records[kind] or {} }
				end,
			},
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
		}

		wf_plugin.apply(ctx, support.default_config(wf_plugin))
		local wf = services.workflows
		expect.truthy(wf ~= nil)

		local snap = wf.snapshot()
		expect.eq(snap.tool_name, "workflow")
		expect.eq(snap.counts.total, 1)
		expect.eq(snap.counts.completed, 1)
		expect.eq(#snap.runs, 1)
		expect.eq(snap.runs[1].run_id, "run-1")
		expect.eq(#snap.runs[1].phases, 2)
		expect.eq(snap.runs[1].phases[1].title, "Scan")
		expect.eq(snap.runs[1].phases[1].status, "completed")
		expect.eq(snap.runs[1].phases[2].title, "Verify")
		expect.eq(snap.runs[1].agents[1].summary, "ok")

		local detail = wf.inspect(nil, nil, "run-1")
		expect.eq(detail.run_id, "run-1")
		expect.eq(detail.counts.completed, 1)

		local ok_missing, err_missing = pcall(wf.inspect, nil, nil, "missing-run")
		expect.falsy(ok_missing)
		expect.eq(err_missing.code, "workflows.unknown_run")

		local wf_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		wf_summary.track_run({
			run_id = "run-log-ts",
			name = "audit-code",
			status = "running",
			started_at_ms = 1000,
			phases = {},
			agents = {},
			logs = {
				{ timestamp = 1234, phase = "Scan", message = "logged from engine" },
			},
		})
		local sum_snap = wf_summary.snapshot()
		expect.eq(#sum_snap.runs, 1)
		expect.eq(sum_snap.runs[1].logs[1].ts_ms, 1234)
		expect.eq(sum_snap.runs[1].logs[1].phase, "Scan")
		expect.eq(sum_snap.runs[1].logs[1].message, "logged from engine")

		-- Bounding regression test: many runs & huge logs stay well under 1 MiB and flag truncated.
		local big_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		local big_logs = {}
		local chunk = string.rep("x", 3500)
		for l = 1, 150 do
			big_logs[l] = { timestamp = 1000 + l, phase = "Scan", message = chunk .. tostring(l) }
		end
		local many_agents = {}
		for a = 1, 120 do
			many_agents[a] =
				{ seq = a, label = "a-" .. tostring(a), status = "completed", summary = string.rep("s", 1500) }
		end
		for i = 1, 25 do
			big_summary.track_run({
				run_id = "big-run-" .. tostring(i),
				name = "big-workflow",
				status = "completed",
				started_at_ms = 1000 + i,
				phases = {},
				agents = i == 25 and many_agents or {},
				logs = i == 25 and big_logs or {},
			})
		end
		local bounded_snap = big_summary.snapshot()
		expect.eq(bounded_snap.counts.total, 25)
		expect.eq(bounded_snap.counts.completed, 25)
		expect.eq(bounded_snap.truncated, true)
		expect.truthy(#bounded_snap.runs <= 20)
		expect.truthy(#mare.json.encode_strict(bounded_snap) <= 512 * 1024)

		local bounded_inspect = big_summary.inspect("big-run-25")
		expect.eq(bounded_inspect.truncated, true)
		expect.eq(bounded_inspect.counts.total, 120)
		expect.truthy(#mare.json.encode_strict(bounded_inspect) <= 512 * 1024)

		-- Linear trimming check: shrinking a 500-agent + 200-log run must NOT re-encode the full payload O(N^2) times.
		local linear_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		local lin_agents, lin_logs = {}, {}
		for a = 1, 500 do
			lin_agents[a] =
				{ seq = a, label = "ag-" .. tostring(a), status = "completed", summary = string.rep("s", 1600) }
		end
		for l = 1, 200 do
			lin_logs[l] = { timestamp = 1000 + l, phase = "Scan", message = string.rep("l", 1800) }
		end
		linear_summary.track_run({
			run_id = "linear-trim-run",
			name = "linear-trim",
			status = "completed",
			started_at_ms = 1000,
			phases = {},
			agents = lin_agents,
			logs = lin_logs,
		})
		local orig_encode_strict = mare.json.encode_strict
		local large_encode_calls = 0
		mare.json.encode_strict = function(val)
			local s = orig_encode_strict(val)
			if type(s) == "string" and #s > 64 * 1024 then
				large_encode_calls = large_encode_calls + 1
			end
			return s
		end
		local ok_lin, lin_err = pcall(function()
			local lin_insp = linear_summary.inspect("linear-trim-run")
			expect.eq(lin_insp.truncated, true)
			expect.truthy(#orig_encode_strict(lin_insp) <= 512 * 1024)
			expect.truthy(
				large_encode_calls <= 4,
				"expected linear trimming without repeated large encodes, got " .. tostring(large_encode_calls)
			)
		end)
		mare.json.encode_strict = orig_encode_strict
		assert(ok_lin, lin_err)

		-- Phase-heavy / metadata-heavy run must also shrink strictly under 512 KiB.
		local phase_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		local many_phases = {}
		for p = 1, 250 do
			many_phases[p] = {
				title = "phase-" .. tostring(p) .. "-" .. string.rep("t", 128),
				detail = string.rep("d", 3000),
			}
		end
		phase_summary.track_run({
			run_id = "phase-heavy-run",
			name = "phase-heavy",
			description = string.rep("desc-", 4000),
			status = "completed",
			started_at_ms = 2000,
			meta = { phases = many_phases },
			agents = {},
			logs = {},
		})
		local phase_snap = phase_summary.snapshot()
		expect.eq(phase_snap.truncated, true)
		expect.truthy(#mare.json.encode_strict(phase_snap) <= 512 * 1024)

		local phase_inspect = phase_summary.inspect("phase-heavy-run")
		expect.eq(phase_inspect.truncated, true)
		expect.truthy(#mare.json.encode_strict(phase_inspect) <= 512 * 1024)

		-- Extreme oversized tool_name / run_id / status must stay <= 512 KiB and roundtrip snapshot -> inspect.
		local shared_prefix = string.rep("p", 200)
		local giant_id_1 = shared_prefix .. "-1-" .. string.rep("r", 600 * 1024)
		local giant_id_2 = shared_prefix .. "-2-" .. string.rep("r", 600 * 1024)
		local giant_tool = string.rep("w", 600 * 1024)
		local giant_status = string.rep("s", 600 * 1024)
		local id_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		id_summary.track_run({
			run_id = giant_id_1,
			name = "giant-one",
			status = "completed",
			started_at_ms = 3000,
			phases = {},
			agents = {},
			logs = {},
		})
		id_summary.track_run({
			run_id = giant_id_2,
			name = "giant-two",
			status = giant_status,
			stop_unconfirmed = true,
			started_at_ms = 4000,
			phases = {},
			agents = {},
			logs = {},
		})
		local giant_snap = id_summary.snapshot(true, giant_tool)
		expect.eq(giant_snap.truncated, true)
		expect.eq(#giant_snap.runs, 2)
		expect.truthy(#giant_snap.runs[1].run_id <= 128)
		expect.truthy(#giant_snap.runs[2].run_id <= 128)
		expect.eq(giant_snap.runs[2].stop_unconfirmed, true)
		expect.truthy(giant_snap.runs[1].run_id ~= giant_snap.runs[2].run_id)
		expect.truthy(#mare.json.encode_strict(giant_snap) <= 512 * 1024)

		-- Roundtrip snapshot run_id -> inspect() and original run_id -> inspect()
		local rt_1 = id_summary.inspect(giant_snap.runs[1].run_id)
		expect.truthy(rt_1 ~= nil)
		expect.eq(rt_1.name, "giant-one")
		expect.eq(rt_1.run_id, giant_snap.runs[1].run_id)
		expect.eq(rt_1.truncated, true)
		expect.truthy(#mare.json.encode_strict(rt_1) <= 512 * 1024)

		local rt_2 = id_summary.inspect(giant_snap.runs[2].run_id)
		expect.truthy(rt_2 ~= nil)
		expect.eq(rt_2.name, "giant-two")
		expect.eq(rt_2.run_id, giant_snap.runs[2].run_id)
		expect.eq(rt_2.truncated, true)
		expect.truthy(#mare.json.encode_strict(rt_2) <= 512 * 1024)

		local orig_rt_2 = id_summary.inspect(giant_id_2)
		expect.truthy(orig_rt_2 ~= nil)
		expect.eq(orig_rt_2.run_id, giant_snap.runs[2].run_id)
		expect.eq(orig_rt_2.truncated, true)
		expect.truthy(#mare.json.encode_strict(orig_rt_2) <= 512 * 1024)

		-- Alias namespace collision test (both insert orders: long-before-short AND short-before-long).
		local colliding_alias = giant_snap.runs[1].run_id
		id_summary.track_run({
			run_id = colliding_alias,
			name = "short-after-long",
			status = "completed",
			started_at_ms = 5000,
			phases = {},
			agents = {},
			logs = {},
		})
		local after_collision_snap = id_summary.snapshot()
		expect.eq(#after_collision_snap.runs, 3)
		local r1_id = after_collision_snap.runs[1].run_id
		local r3_id = after_collision_snap.runs[3].run_id
		expect.truthy(r1_id ~= r3_id)
		expect.eq(r3_id, colliding_alias)
		expect.eq(id_summary.inspect(colliding_alias).name, "short-after-long")
		expect.eq(id_summary.inspect(r1_id).name, "giant-one")
		expect.eq(id_summary.inspect(giant_id_1).name, "giant-one")

		local short_first_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		short_first_summary.track_run({
			run_id = colliding_alias,
			name = "short-first",
			status = "completed",
			started_at_ms = 6000,
			phases = {},
			agents = {},
			logs = {},
		})
		short_first_summary.track_run({
			run_id = giant_id_1,
			name = "long-second",
			status = "completed",
			started_at_ms = 7000,
			phases = {},
			agents = {},
			logs = {},
		})
		local sf_snap = short_first_summary.snapshot()
		expect.eq(#sf_snap.runs, 2)
		expect.truthy(sf_snap.runs[1].run_id ~= sf_snap.runs[2].run_id)
		expect.eq(short_first_summary.inspect(colliding_alias).name, "short-first")
		expect.eq(short_first_summary.inspect(sf_snap.runs[2].run_id).name, "long-second")
		expect.eq(short_first_summary.inspect(giant_id_1).name, "long-second")

		-- Corrupted non-numeric scalar timestamps/durations stay bounded <= 512 KiB.
		local corrupt_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		local giant_str = string.rep("z", 600 * 1024)
		corrupt_summary.track_run({
			run_id = "corrupt-ts-run",
			name = "corrupt",
			status = "completed",
			started_at_ms = giant_str,
			ended_at_ms = giant_str,
			duration_ms = giant_str,
			phases = {},
			agents = {},
			logs = {},
		})
		local corrupt_snap = corrupt_summary.snapshot()
		expect.truthy(#mare.json.encode_strict(corrupt_snap) <= 512 * 1024)
		expect.eq(corrupt_snap.runs[1].started_at_ms, nil)
		expect.eq(corrupt_snap.runs[1].duration_ms, nil)
		local corrupt_inspect = corrupt_summary.inspect("corrupt-ts-run")
		expect.truthy(#mare.json.encode_strict(corrupt_inspect) <= 512 * 1024)
		expect.eq(corrupt_inspect.started_at_ms, nil)
		expect.eq(corrupt_inspect.duration_ms, nil)

		-- Extreme float overflow in derived duration_ms & non-numeric started_clock yield duration_ms == nil (never inf/nan).
		local overflow_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		overflow_summary.track_run({
			run_id = "overflow-dur-run",
			name = "overflow",
			status = "completed",
			started_at_ms = -1e308,
			ended_at_ms = 1e308,
			phases = {},
			agents = {},
			logs = {},
		})
		overflow_summary.track_run({
			run_id = "bad-clock-run",
			name = "bad-clock",
			status = "running",
			started_clock = "not-a-number",
			phases = {},
			agents = {},
			logs = {},
		})
		local ov_snap = overflow_summary.snapshot()
		expect.eq(ov_snap.runs[1].duration_ms, nil)
		expect.eq(ov_snap.runs[2].duration_ms, nil)
		expect.truthy(#mare.json.encode_strict(ov_snap) <= 512 * 1024)
		local ov_insp = overflow_summary.inspect("overflow-dur-run")
		expect.eq(ov_insp.duration_ms, nil)
		expect.truthy(#mare.json.encode_strict(ov_insp) <= 512 * 1024)

		-- (a) Surviving run with non-string scalars, NaN timestamps, and status="total" normalizes cleanly without wiping fields or corrupting counts.
		local bad_scalar_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		bad_scalar_summary.track_run({
			run_id = "bad-scalar-run",
			name = "bad-scalar",
			status = "total",
			error = 123,
			current_phase = { nested = true },
			started_at_ms = 0 / 0,
			meta = { phases = { { title = "PhaseA", detail = 789, provider = {} } } },
			agents = { { seq = 1, label = "a1", phase = "PhaseA", status = "failed", error = 456 } },
			logs = {},
		})
		local bs_snap = bad_scalar_summary.snapshot()
		expect.eq(bs_snap.counts.total, 1)
		expect.eq(bs_snap.counts.failed, 1)
		expect.eq(bs_snap.runs[1].error, nil)
		expect.eq(bs_snap.runs[1].current_phase, nil)
		expect.eq(bs_snap.runs[1].started_at_ms, nil)
		expect.eq(bs_snap.runs[1].phases[1].detail, nil)
		expect.eq(bs_snap.runs[1].phases[1].provider, nil)
		expect.eq(bs_snap.runs[1].agents[1].error, nil)
		expect.truthy(#mare.json.encode_strict(bs_snap) <= 512 * 1024)

		local bs_insp = bad_scalar_summary.inspect("bad-scalar-run")
		expect.eq(bs_insp.error, nil)
		expect.eq(bs_insp.current_phase, nil)
		expect.eq(bs_insp.phases[1].detail, nil)
		expect.eq(bs_insp.agents[1].error, nil)
		expect.truthy(#mare.json.encode_strict(bs_insp) <= 512 * 1024)

		-- (b) Invalid UTF-8 bytes in run_id, name, status, agent.status, current_phase, meta.phases, tool_name + started_clock overflow
		-- stay encode_strict-safe, retain surviving agents/logs/runs, and match normalized phase status.
		local bad_utf8 = string.rep("\xff", 4)
		local utf8_summary = require("workflow.summary").create(ctx, { session = ctx.session })
		local orig_clock = mare.task.clock
		mare.task.clock = function()
			return 1e308
		end
		local ok_utf8, utf8_err = pcall(function()
			utf8_summary.track_run({
				run_id = "bad-" .. bad_utf8,
				name = "name-" .. bad_utf8,
				status = "running",
				current_phase = "Active-" .. bad_utf8,
				started_clock = -1e308,
				meta = {
					phases = {
						{ title = "Active-" .. bad_utf8, detail = "det-" .. bad_utf8 },
						{ title = "Other-" .. bad_utf8 },
					},
				},
				agents = {
					{ seq = 1, label = "a1", phase = "Other-" .. bad_utf8, status = "st-" .. bad_utf8 },
				},
				logs = {
					{ timestamp = 1234, phase = "Active-" .. bad_utf8, message = "kept-log-" .. bad_utf8 },
				},
			})
			utf8_summary.track_run({
				run_id = "healthy-second-run",
				name = "healthy",
				status = "completed",
				started_at_ms = 2000,
				phases = {},
				agents = {},
				logs = {},
			})
			local u_snap = utf8_summary.snapshot(true, "tool-" .. bad_utf8)
			expect.eq(#u_snap.runs, 2)
			expect.eq(u_snap.runs[1].duration_ms, nil)
			expect.eq(#u_snap.runs[1].agents, 1)
			expect.eq(#u_snap.runs[1].logs, 1)
			expect.eq(u_snap.runs[1].phases[1].status, "running")
			expect.truthy(#mare.json.encode_strict(u_snap) <= 512 * 1024)

			local u_insp = utf8_summary.inspect(u_snap.runs[1].run_id)
			expect.truthy(u_insp ~= nil)
			expect.eq(u_insp.duration_ms, nil)
			expect.eq(#u_insp.agents, 1)
			expect.eq(#u_insp.logs, 1)
			expect.eq(u_insp.phases[1].status, "running")
			expect.truthy(#mare.json.encode_strict(u_insp) <= 512 * 1024)
		end)
		mare.task.clock = orig_clock
		assert(ok_utf8, utf8_err)
	end)

	it("team exposes snapshot() with member summaries and release_lease()", function()
		local services = {}
		local records = {}
		local ctx = {
			tools = { register = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end },
			session = {
				info = function()
					return { session_id = "s-team", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function(_, kind)
					local out = {}
					for _, r in ipairs(records) do
						if r.kind == kind then
							out[#out + 1] = r.data
						end
					end
					return { data = out }
				end,
				add_record = function(_, kind, data)
					records[#records + 1] = { kind = kind, data = data }
					return { durable = true }
				end,
			},
			provide = function(_, name, impl)
				services[name] = impl
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		team_plugin.apply(ctx, { shared_file = false, default_lease_ms = 5000, widget = false })
		local team = services.team
		expect.truthy(team ~= nil)

		local task = team.create(nil, nil, { title = "Build panel", owner = "worker-a", lease_ms = 5000 })
		local list_null = team.list(nil, nil, mare.json.null)
		expect.eq(list_null.counts.total, 1)

		local snap = team.snapshot()
		expect.eq(snap.counts.total, 1)
		expect.eq(snap.counts.in_progress, 1)
		expect.eq(#snap.members, 1)
		expect.eq(snap.members[1].owner, "worker-a")
		expect.eq(snap.members[1].active_count, 1)
		expect.eq(snap.now_ms, fake_now)

		local released = team.release_lease(nil, nil, task.id, mare.json.null)
		expect.eq(released.id, task.id)
		expect.eq(released.status, "pending")
		expect.eq(math.type(released.revision), "integer")
		expect.eq(math.type(released.updated_at_ms), "integer")
		expect.eq(released.owner, nil)
		expect.eq(released.notes, nil)
		expect.eq(released.description, nil)
		local after_release = team.snapshot()
		expect.eq(after_release.tasks[1].status, "pending")
		expect.eq(after_release.tasks[1].owner, nil)
		expect.eq(after_release.tasks[1].notes[#after_release.tasks[1].notes].author, "web_panel")

		local huge_task = team.create(nil, nil, {
			title = "Huge board task",
			description = string.rep("D", 1024 * 1024),
			owner = "worker-big",
			lease_ms = 5000,
		})
		local huge_released = team.release_lease(nil, nil, huge_task.id, huge_task.revision)
		expect.eq(huge_released.id, huge_task.id)
		expect.eq(huge_released.status, "pending")
		expect.truthy(#mare.json.encode_strict(huge_released) < 1024)

		local ok_bad, err_bad = pcall(team.release_lease, nil, nil, task.id)
		expect.falsy(ok_bad)
		expect.eq(err_bad.code, "team.invalid_state")

		-- Concurrent completion between read and release_lease must fail with conflict
		-- and never reopen a completed task even when force=true / expected_revision omitted.
		local task2 = team.create(nil, nil, { title = "Finish work", owner = "worker-b", lease_ms = 5000 })
		local stale_rev = task2.revision
		local done = team.update(nil, nil, {
			id = task2.id,
			status = "completed",
			owner = "worker-b",
			expected_revision = stale_rev,
			lease_token = task2.lease_token,
		})
		expect.eq(done.status, "completed")

		local ok_conflict, err_conflict = pcall(team.release_lease, nil, nil, task2.id, stale_rev)
		expect.falsy(ok_conflict)
		expect.eq(err_conflict.code, "team.conflict")

		local team_board = require("team.board")
		local board_state = team_board.new_board()
		local bt = team_board.create(board_state, { title = "Done", owner = "worker-b", lease_ms = 5000 }, fake_now, {
			default_lease_ms = 5000,
		})
		local comp = team_board.update(
			board_state,
			{ id = bt.task.id, status = "completed", owner = "worker-b", lease_token = bt.task.lease_token },
			fake_now,
			{ default_lease_ms = 5000 }
		)
		expect.truthy(comp ~= nil)
		local stored_bt = board_state.tasks[bt.task.id]
		expect.eq(stored_bt.status, "completed")
		local reopen_res, _, reopen_code = team_board.update(board_state, {
			id = bt.task.id,
			status = "pending",
			expected_revision = stored_bt.revision,
			force = true,
			disallow_reopen = true,
			require_in_progress = true,
		}, fake_now, { default_lease_ms = 5000 })
		expect.eq(reopen_res, nil)
		expect.eq(reopen_code, "team.invalid_state")
	end)

	it("terminals exposes snapshot(), inspect(), and signal()", function()
		local services, tools = {}, {}
		local signalled = {}
		mare.pty.spawn = function()
			local tx, rx = mare.task.channel(4)
			local stopped = false
			return {
				pid = function()
					return 4242
				end,
				view = function()
					return {
						screen = "mare> ",
						tail = "mare> ",
						alternate_screen = false,
						prompt_generation = 1,
					}
				end,
				page = function(_, opts)
					return {
						text = "line1\nmare> ",
						total_lines = 2,
						line_begin = 1,
						line_end = 2,
						truncated = false,
						req_count = opts.count,
					}
				end,
				foreground = function()
					return { pgid = 9001, input_waiting = false }
				end,
				exit_status = function()
					return stopped and { code = 0 } or nil
				end,
				read = function()
					return rx:recv()
				end,
				read_text = function()
					return rx:recv()
				end,
				signal = function(_, sig)
					signalled[#signalled + 1] = sig
					return 9001
				end,
				stop = function()
					stopped = true
					pcall(tx.close, tx)
					return { stopped = true, stop_unconfirmed = false }
				end,
			}
		end

		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			context = { section = function() end },
			policy = { voter = function() end },
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		local cfg = support.default_config(terminals_plugin)
		cfg.poll_interval_ms = 1
		terminals_plugin.apply(ctx, cfg)
		local svc = services.terminals
		expect.truthy(svc ~= nil)

		local empty = svc:snapshot()
		expect.eq(#empty.sessions, 0)
		expect.truthy(#empty.backends >= 2)

		local cancel = mare.task.token()
		local opened = tools.terminal_open.execute(
			{ name = "demo", cwd = mare.cwd },
			{ cancel = cancel, cwd = mare.cwd }
		)
		expect.falsy(opened.is_error, tostring(opened.content))
		local sid = opened.details.session_id

		local snap = svc:snapshot()
		expect.eq(#snap.sessions, 1)
		expect.eq(snap.sessions[1].session_id, sid)
		expect.eq(snap.foreground_signals, true)

		local page = svc:inspect(nil, sid, 0, 50)
		expect.eq(page.session_id, sid)
		expect.eq(page.total_lines, 2)

		local sig_res = svc:signal(nil, sid, "SIGINT")
		expect.eq(sig_res.delivered, true)
		expect.eq(sig_res.target_pgid, 9001)
		expect.eq(signalled[1], "SIGINT")

		local ok_miss, err_miss = pcall(svc.inspect, svc, nil, "missing-term")
		expect.falsy(ok_miss)
		expect.eq(err_miss.code, "terminals.unknown_terminal")

		tools.terminal_close.execute({ session_id = sid }, { cancel = cancel })
	end)

	it("terminals bounds snapshot() and inspect() within 512 KiB even when read_max_bytes is 4 MiB", function()
		local services, tools = {}, {}
		local giant_text = string.rep("x\n", 1024 * 1024)
		mare.pty.spawn = function()
			local tx, rx = mare.task.channel(4)
			local stopped = false
			return {
				pid = function()
					return 5150
				end,
				view = function(_, opts)
					local max_b = (opts and opts.max_bytes) or (4 * 1024 * 1024)
					local screen = giant_text:sub(1, math.min(#giant_text, max_b))
					return {
						screen = screen,
						view_truncated = #screen < #giant_text,
						tail = "mare> ",
						alternate_screen = false,
						prompt_generation = 1,
					}
				end,
				page = function(_, opts)
					local max_b = (opts and opts.max_bytes) or (4 * 1024 * 1024)
					local text = giant_text:sub(1, math.min(#giant_text, max_b))
					return {
						text = text,
						total_lines = 100000,
						line_begin = 1,
						line_end = 150,
						truncated = #text < #giant_text,
					}
				end,
				foreground = function()
					return { pgid = 9002, input_waiting = false }
				end,
				exit_status = function()
					return stopped and { code = 0 } or nil
				end,
				read = function()
					return rx:recv()
				end,
				read_text = function()
					return rx:recv()
				end,
				stop = function()
					stopped = true
					pcall(tx.close, tx)
					return { stopped = true, stop_unconfirmed = false }
				end,
			}
		end

		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			context = { section = function() end },
			policy = { voter = function() end },
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		local cfg = support.default_config(terminals_plugin)
		cfg.poll_interval_ms = 1
		cfg.read_max_bytes = 4 * 1024 * 1024
		terminals_plugin.apply(ctx, cfg)
		local svc = services.terminals

		local cancel = mare.task.token()
		local opened = tools.terminal_open.execute(
			{ name = "giant", cwd = mare.cwd },
			{ cancel = cancel, cwd = mare.cwd }
		)
		expect.falsy(opened.is_error, tostring(opened.content))
		local sid = opened.details.session_id

		local snap = svc:snapshot()
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)

		local page = svc:inspect(nil, sid, 0, 150)
		expect.truthy(#mare.json.encode_strict(page) <= 512 * 1024)
		expect.eq(page.truncated, true)

		tools.terminal_close.execute({ session_id = sid }, { cancel = cancel })
	end)

	it("terminals retains tail UTF-8 output when inspect() or multi-session snapshot() overflows 512 KiB", function()
		local services, tools = {}, {}
		local screen_payload = "HEAD_SCREEN_" .. string.rep("a", 30 * 1024) .. "\xC3\xA9_TAIL_SCREEN"
		local page_payload = "HEAD_PAGE_" .. string.rep("b", 530 * 1024) .. "\xC3\xA9_TAIL_PAGE"
		mare.pty.spawn = function()
			local tx, rx = mare.task.channel(4)
			local stopped = false
			return {
				pid = function()
					return 5151
				end,
				view = function()
					return {
						screen = screen_payload,
						view_truncated = false,
						tail = "mare> ",
						alternate_screen = false,
						prompt_generation = 1,
					}
				end,
				page = function()
					return {
						text = page_payload,
						total_lines = 5000,
						line_begin = 1,
						line_end = 200,
						truncated = false,
					}
				end,
				foreground = function()
					return { pgid = 9003, input_waiting = false }
				end,
				exit_status = function()
					return stopped and { code = 0 } or nil
				end,
				read = function()
					return rx:recv()
				end,
				read_text = function()
					return rx:recv()
				end,
				stop = function()
					stopped = true
					pcall(tx.close, tx)
					return { stopped = true, stop_unconfirmed = false }
				end,
			}
		end

		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			context = { section = function() end },
			policy = { voter = function() end },
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		local cfg = support.default_config(terminals_plugin)
		cfg.poll_interval_ms = 1
		cfg.max_sessions = 24
		cfg.read_max_bytes = 4 * 1024 * 1024
		terminals_plugin.apply(ctx, cfg)
		local svc = services.terminals

		local cancel = mare.task.token()
		local sids = {}
		for i = 1, 20 do
			local opened = tools.terminal_open.execute(
				{ name = "t-" .. tostring(i), cwd = mare.cwd },
				{ cancel = cancel, cwd = mare.cwd }
			)
			expect.falsy(opened.is_error, tostring(opened.content))
			sids[#sids + 1] = opened.details.session_id
		end

		local snap = svc:snapshot()
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)
		expect.eq(snap.sessions[1].view_truncated, true)
		expect.truthy(snap.sessions[1].screen:find("_TAIL_SCREEN", 1, true) ~= nil)
		expect.eq(snap.sessions[1].screen:find("HEAD_SCREEN_", 1, true), nil)

		local page = svc:inspect(nil, sids[1], 0, 200)
		local encoded_page = mare.json.encode_strict(page)
		expect.truthy(#encoded_page <= 512 * 1024)
		expect.eq(page.truncated, true)
		expect.truthy(page.text:find("_TAIL_PAGE", 1, true) ~= nil)
		expect.eq(page.text:find("HEAD_PAGE_", 1, true), nil)

		for _, sid in ipairs(sids) do
			tools.terminal_close.execute({ session_id = sid }, { cancel = cancel })
		end
	end)

	it("terminals aligns nonzero offset pagination, line counts, and strict 512 KiB fallback", function()
		local services, tools = {}, {}
		local lines = {}
		for i = 1, 200 do
			lines[i] = ("line-%04d-%s"):format(i, string.rep("z", 2900))
		end
		local page_payload = table.concat(lines, "\n")
		local function count_lines_ref(s)
			if #s == 0 then
				return 0
			end
			local n = 1
			for _ in s:gmatch("\n") do
				n = n + 1
			end
			if s:sub(-1) == "\n" then
				n = n - 1
			end
			return n
		end
		mare.pty.spawn = function()
			local tx, rx = mare.task.channel(4)
			local stopped = false
			return {
				pid = function()
					return 5152
				end,
				view = function()
					return {
						screen = string.rep("\x1b", 8000),
						view_truncated = false,
						tail = "mare> ",
						alternate_screen = false,
						prompt_generation = 1,
					}
				end,
				page = function(_, opts)
					local off = (opts and opts.offset) or 0
					return {
						text = page_payload,
						total_lines = 500,
						line_begin = off,
						line_end = off + 200,
						truncated = false,
					}
				end,
				foreground = function()
					return { pgid = 9004, input_waiting = false }
				end,
				exit_status = function()
					return stopped and { code = 0 } or nil
				end,
				read = function()
					return rx:recv()
				end,
				read_text = function()
					return rx:recv()
				end,
				stop = function()
					stopped = true
					pcall(tx.close, tx)
					return { stopped = true, stop_unconfirmed = false }
				end,
			}
		end

		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			context = { section = function() end },
			policy = { voter = function() end },
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		local cfg = support.default_config(terminals_plugin)
		cfg.poll_interval_ms = 1
		cfg.read_max_bytes = 4 * 1024 * 1024
		terminals_plugin.apply(ctx, cfg)
		local svc = services.terminals

		-- Register a giant backend name so snapshot() must exercise its unconditional 512 KiB fallback.
		svc:register({ effect = function() end }, string.rep("b", 600 * 1024), {
			open = function()
				return mare.pty.spawn({})
			end,
		})

		local cancel = mare.task.token()
		local opened = tools.terminal_open.execute(
			{ name = string.rep("n", 64), cwd = mare.cwd },
			{ cancel = cancel, cwd = mare.cwd }
		)
		expect.falsy(opened.is_error, tostring(opened.content))
		local sid = opened.details.session_id

		local snap = svc:snapshot()
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)
		expect.eq(snap.truncated, true)

		for _, off in ipairs({ 0, 50 }) do
			local page = svc:inspect(nil, sid, off, 200)
			expect.truthy(#mare.json.encode_strict(page) <= 512 * 1024)
			expect.eq(page.truncated, true)
			expect.eq(page.line_begin, off)
			expect.eq(page.line_end, off + count_lines_ref(page.text))
			-- Both offset=0 and nonzero offset keep the tail of the window on clean line boundaries.
			expect.truthy(page.text:find("line-0200-", 1, true) ~= nil)
			expect.eq(page.text:find("line-0001-", 1, true), nil)
			expect.truthy(page.text:match("^line%-%d%d%d%d%-") ~= nil)
		end

		tools.terminal_close.execute({ session_id = sid }, { cancel = cancel })
	end)

	it("team bounds large snapshot() payloads within 512 KiB and flags truncated", function()
		local services = {}
		local ctx = {
			tools = { register = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end },
			session = {
				info = function()
					return { session_id = "s-team-big", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			provide = function(_, name, impl)
				services[name] = impl
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		team_plugin.apply(ctx, { shared_file = false, default_lease_ms = 5000, widget = false })
		local team = services.team
		local big_desc = string.rep("d", 8192)
		for i = 1, 140 do
			team.create(nil, nil, {
				title = "Task " .. tostring(i),
				description = big_desc,
				owner = "worker-" .. tostring(i % 5),
				lease_ms = 5000,
			})
		end
		local snap = team.snapshot()
		expect.eq(snap.counts.total, 140)
		expect.eq(snap.truncated, true)
		expect.truthy(#snap.tasks < 140)
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)
	end)

	it("team bounds large members lists and long owner names within 512 KiB", function()
		local services = {}
		local ctx = {
			tools = { register = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end },
			session = {
				info = function()
					return { session_id = "s-team-members", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			provide = function(_, name, impl)
				services[name] = impl
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		team_plugin.apply(ctx, { shared_file = false, default_lease_ms = 5000, widget = false })
		local team = services.team
		local shared_prefix = string.rep("shared-prefix-", 10)
		local suffix = string.rep("o", 3000)
		local target_owner = ("%s%04d-%s"):format(shared_prefix, 1, suffix)
		team.create(nil, nil, {
			title = "M-1",
			owner = target_owner,
			lease_ms = 5000,
		})
		local s1 = team.snapshot()
		expect.eq(s1.truncated, nil)
		expect.eq(#s1.members, 1)
		expect.eq(s1.members[1].owner, target_owner)
		local stable_key = s1.members[1].key
		expect.eq(type(stable_key), "string")

		local extra_ids = {}
		for i = 2, 200 do
			local created = team.create(nil, nil, {
				title = "M-" .. tostring(i),
				owner = ("%s%04d-%s"):format(shared_prefix, i, suffix),
				lease_ms = 5000,
			})
			extra_ids[#extra_ids + 1] = created.id
		end
		local s2 = team.snapshot()
		expect.eq(s2.counts.total, 200)
		expect.eq(s2.truncated, true)
		expect.truthy(#mare.json.encode_strict(s2) <= 512 * 1024)
		expect.eq(s2.members[1].key, stable_key)
		expect.truthy(s2.members[1].owner ~= target_owner)
		local seen_keys = {}
		for _, m in ipairs(s2.members) do
			expect.truthy(#m.owner <= 128)
			expect.eq(type(m.key), "string")
			expect.eq(seen_keys[m.key], nil)
			seen_keys[m.key] = true
		end

		for _, id in ipairs(extra_ids) do
			team.update(nil, nil, { id = id, status = "pending", force = true })
		end
		local s3 = team.snapshot()
		expect.eq(s3.truncated, nil)
		expect.eq(#s3.members, 1)
		expect.eq(s3.members[1].owner, target_owner)
		expect.eq(s3.members[1].key, stable_key)
	end)

	it("team caps extreme member counts within 512 KiB", function()
		local services = {}
		local ctx = {
			tools = { register = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end },
			session = {
				info = function()
					return {
						session_id = "s-team-many-members",
						session_epoch = "e-1",
						ephemeral = false,
						readonly = false,
					}
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			provide = function(_, name, impl)
				services[name] = impl
			end,
			on = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		team_plugin.apply(ctx, { shared_file = false, default_lease_ms = 5000, widget = false })
		local team = services.team
		local tag = string.rep("m", 96)
		for i = 1, 3000 do
			team.create(nil, nil, {
				title = "U-" .. tostring(i),
				owner = ("u-%04d-%s"):format(i, tag),
				lease_ms = 5000,
			})
		end
		local snap = team.snapshot()
		expect.eq(snap.counts.total, 3000)
		expect.eq(snap.truncated, true)
		expect.truthy(#snap.members < 3000)
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)
	end)

	it("schedule exposes snapshot() and toggle_durable()", function()
		local services = {}
		local task_store = { schema_version = 1, tasks = {} }
		local durable_ns = {}
		local orig_snapshot = mare.state.snapshot
		local orig_cas = mare.state.compare_exchange
		mare.state.read = function(ns)
			if ns == "schedule.tasks" then
				return task_store, 1
			end
			return state_data
		end
		mare.state.snapshot = function(req)
			local entry = durable_ns[req.namespace]
			if not entry then
				return { status = "ok", snapshot = { exists = false, revision = 0, value = mare.json.null } }
			end
			return { status = "ok", snapshot = { exists = true, revision = entry.revision, value = entry.value } }
		end
		mare.state.compare_exchange = function(req)
			local entry = durable_ns[req.namespace]
			local cur_rev = entry and entry.revision or 0
			if req.expected_revision ~= cur_rev then
				return { status = "conflict" }
			end
			local new_rev = cur_rev + 1
			durable_ns[req.namespace] = { revision = new_rev, value = req.value }
			return { status = "ok", snapshot = { revision = new_rev } }
		end

		local notices = {}
		local ctx = {
			agent = {
				get = function()
					return { busy = false }
				end,
				prompt = function()
					return { status = "busy" }
				end,
				cancel = function()
					return false
				end,
				notify = function(_, msg)
					notices[#notices + 1] = msg
				end,
			},
			session = {
				info = function()
					return {
						session_id = "s-sched",
						session_epoch = "e-1",
						ephemeral = false,
						readonly = false,
						unstable = false,
					}
				end,
				switching = function()
					return false
				end,
			},
			commands = { register = function() end },
			tools = { register = function() end },
			policy = { voter = function() end },
			bus = { emit = function() end },
			provide = function(_, name, svc)
				services[name] = svc
			end,
			on = function() end,
			after = function()
				return { abort = function() end }
			end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			effect = function() end,
		}

		local ok_run, run_err = pcall(function()
			schedule_plugin.apply(ctx, support.default_config(schedule_plugin))
			local sched = services.schedule
			expect.truthy(sched ~= nil)

			local created = sched.create_durable(nil, nil, {
				title = "Daily digest",
				prompt = "summarize",
				timing = { kind = "every", every_seconds = 3600 },
				target = { kind = "session", session_id = "s-sched" },
			})
			mare.task.sleep(20)
			expect.eq(#notices, 1)
			expect.match(notices[1], "change: created")
			notices = {}
			local did = created.record.id
			local receipt = {
				message_id = "msg-1",
				input_id = "msg-1",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = "summarize",
			}
			local stored_task = durable_ns["schedule.tasks"].value.tasks[1]
			stored_task.delivery_history.records = mare.json.array({ receipt })
			stored_task.last_delivery = {
				message_id = "msg-1",
				input_id = "msg-1",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = "summarize",
			}

			local loop_id = sched.create(nil, nil, "check ci", 60000)
			local list_all = sched.list_durable(nil, nil, mare.json.null)
			expect.eq(list_all.total, 1)
			expect.eq(#list_all.items[1].delivery_history.records, 1)

			local snap = sched.snapshot()
			expect.eq(#snap.loop_tasks, 1)
			expect.eq(snap.loop_tasks[1].id, loop_id)
			expect.eq(type(snap.durable.items), "table")
			expect.eq(#snap.durable.items, 1)
			expect.eq(snap.durable.items[1].delivery_history.records, nil)
			expect.eq(snap.durable.items[1].delivery_history.record_count, 1)
			expect.eq(snap.durable.items[1].delivery_history.last_delivery.input_id, "msg-1")
			expect.eq(snap.limits.minimum_seconds, 60)

			local ctrl_pause = sched.control(nil, nil, "pause", loop_id)
			expect.eq(ctrl_pause.id, loop_id)
			expect.eq(ctrl_pause.action, "pause")
			expect.eq(ctrl_pause.status, "paused")
			expect.eq(ctrl_pause.ok, nil)
			expect.eq(ctrl_pause.note, "Task paused")
			local ctrl_resume = sched.control(nil, nil, "resume", loop_id)
			expect.eq(ctrl_resume.action, "resume")
			expect.eq(ctrl_resume.status, "active")
			expect.eq(ctrl_resume.ok, nil)

			local hist = sched.history(nil, nil, { id = did, limit = 15 })
			expect.eq(#hist.records, 1)
			expect.eq(hist.records[1].input_id, "msg-1")
			expect.eq(hist.truncated, false)

			local toggled = sched.toggle_durable(nil, nil, did, false, mare.json.null)
			expect.eq(toggled.id, did)
			expect.eq(toggled.status, "paused")
			expect.eq(math.type(toggled.revision), "integer")
			expect.eq(type(toggled.updated_at), "string")
			expect.eq(type(toggled.scheduled_at), "string")
			expect.eq(toggled.record, nil)
			expect.eq(toggled.delivery_history, nil)
			-- Same-session panel toggles must attribute actor_session_id so no external change notice fires.
			mare.task.sleep(20)
			expect.eq(#notices, 0)

			-- Unattributed edit from outside this session still emits the external-change notice.
			sched.edit(nil, nil, {
				id = did,
				action = "update",
				patch = { active = true },
			})
			mare.task.sleep(20)
			expect.eq(#notices, 1)
			expect.match(notices[1], "changed outside this session")
			-- Reset back to paused for subsequent conflict/cleanup checks.
			local restored_toggle = sched.toggle_durable(nil, nil, did, false, mare.json.null)
			expect.eq(restored_toggle.status, "paused")
			mare.task.sleep(20)
			expect.eq(#notices, 1)

			local ok_conflict, err_conflict = pcall(sched.toggle_durable, nil, nil, did, true, created.updated_at)
			expect.falsy(ok_conflict)
			expect.eq(err_conflict.code, "schedule.conflict")

			local ok_miss, err_miss = pcall(sched.toggle_durable, nil, nil, "missing-id", false)
			expect.falsy(ok_miss)
			expect.eq(err_miss.code, "schedule.not_found")

			-- When >200 durable tasks exist, snapshot() flags durable.truncated and preserves true total.
			local tasks = durable_ns["schedule.tasks"].value.tasks
			for i = 2, 205 do
				tasks[i] = {
					revision = 1,
					record = {
						id = ("dur-%03d"):format(i),
						title = "Task " .. tostring(i),
						prompt = "ping",
						kind = "every",
						scheduled_at = created.record.scheduled_at,
					},
					timing = mare.json.decode_lossless(mare.json.encode_strict(created.timing)),
					pattern = mare.json.decode_lossless(mare.json.encode_strict(created.pattern)),
					target = { kind = "session", session_id = "s-sched" },
					involved_session_ids = mare.json.array({ "s-sched" }),
					status = "active",
					created_at = created.created_at,
					updated_at = created.updated_at,
					delivery_history = {
						records = mare.json.array({}),
						earlier_records_unavailable = false,
						earlier_records_pruned = false,
					},
				}
			end
			durable_ns["schedule.tasks"].revision = durable_ns["schedule.tasks"].revision + 1
			local trunc_snap = sched.snapshot()
			expect.eq(trunc_snap.durable.total, 205)
			expect.eq(#trunc_snap.durable.items, 200)
			expect.eq(trunc_snap.durable.shown, 200)
			expect.eq(trunc_snap.durable.truncated, true)
			expect.eq(trunc_snap.loop_truncated, false)
			expect.truthy(#mare.json.encode_strict(trunc_snap) <= 512 * 1024)

			-- Oversized top-level item.last_delivery.prompt is clipped cleanly instead of evicting the durable item.
			durable_ns["schedule.tasks"].value.tasks = mare.json.array({ stored_task })
			local huge_prompt = string.rep("L", 600 * 1024)
			stored_task.record.prompt = huge_prompt
			stored_task.last_delivery.prompt = huge_prompt
			stored_task.delivery_history.records[1].prompt = huge_prompt
			durable_ns["schedule.tasks"].revision = durable_ns["schedule.tasks"].revision + 1
			local huge_toggle = sched.toggle_durable(nil, nil, did, false, mare.json.null)
			expect.eq(huge_toggle.id, did)
			expect.eq(huge_toggle.status, "paused")
			expect.truthy(#mare.json.encode_strict(huge_toggle) < 1024)

			local clipped_hist = sched.history(nil, nil, { id = did, limit = 15 })
			expect.eq(#clipped_hist.records, 1)
			expect.eq(clipped_hist.truncated, true)
			expect.eq(clipped_hist.next_before, nil)
			expect.truthy(#mare.json.encode_strict(clipped_hist) <= 512 * 1024)

			-- Multi-record byte-bounded history stops below 512 KiB and yields working next_before pagination.
			local r_chunk = string.rep("H", 200 * 1024)
			local rec_h1 = {
				message_id = "h-1",
				input_id = "h-1",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = r_chunk,
			}
			local rec_h2 = {
				message_id = "h-2",
				input_id = "h-2",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = r_chunk,
			}
			local rec_h3 = {
				message_id = "h-3",
				input_id = "h-3",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = r_chunk,
			}
			stored_task.delivery_history.records = mare.json.array({ rec_h1, rec_h2, rec_h3 })
			stored_task.last_delivery = mare.json.decode_lossless(mare.json.encode_strict(rec_h3))
			durable_ns["schedule.tasks"].revision = durable_ns["schedule.tasks"].revision + 1
			local hp1 = sched.history(nil, nil, { id = did, limit = 15 })
			expect.eq(#hp1.records, 2)
			expect.eq(hp1.records[1].message_id, "h-3")
			expect.eq(hp1.records[2].message_id, "h-2")
			expect.eq(hp1.truncated, true)
			expect.eq(hp1.next_before, "h-2")
			expect.truthy(#mare.json.encode_strict(hp1) <= 512 * 1024)
			local hp2 = sched.history(nil, nil, { id = did, limit = 15, before = hp1.next_before })
			expect.eq(#hp2.records, 1)
			expect.eq(hp2.records[1].message_id, "h-1")
			expect.eq(hp2.truncated, false)
			expect.eq(hp2.next_before, nil)
			stored_task.delivery_history.records = mare.json.array({
				{
					message_id = "msg-1",
					input_id = "msg-1",
					target_session_id = "s-sched",
					scheduled_at = created.record.scheduled_at,
					delivered_at = created.record.scheduled_at,
					prompt = huge_prompt,
				},
			})
			stored_task.last_delivery = {
				message_id = "msg-1",
				input_id = "msg-1",
				target_session_id = "s-sched",
				scheduled_at = created.record.scheduled_at,
				delivered_at = created.record.scheduled_at,
				prompt = huge_prompt,
			}
			durable_ns["schedule.tasks"].revision = durable_ns["schedule.tasks"].revision + 1
			local clipped_snap = sched.snapshot()
			expect.eq(clipped_snap.truncated, true)
			expect.eq(clipped_snap.durable.truncated, true)
			expect.eq(clipped_snap.durable.shown, 1)
			expect.eq(clipped_snap.loop_truncated, false)
			expect.truthy(#clipped_snap.durable.items[1].last_delivery.prompt <= 4096)
			expect.truthy(#mare.json.encode_strict(clipped_snap) <= 512 * 1024)

			-- Independent loop truncation tracking when session loops overflow 512 KiB.
			for i = 1, 180 do
				sched.create(nil, nil, string.rep("p" .. tostring(i), 1000), 60000)
			end
			local big_snap = sched.snapshot()
			expect.eq(big_snap.truncated, true)
			expect.eq(big_snap.loop_truncated, true)
			expect.eq(big_snap.loop_total, 181)
			expect.truthy(#big_snap.loop_tasks < 181)
			expect.truthy(#mare.json.encode_strict(big_snap) <= 512 * 1024)
		end)
		mare.state.snapshot = orig_snapshot
		mare.state.compare_exchange = orig_cas
		assert(ok_run, run_err)
	end)

	it("todo bounds oversized snapshot() within 512 KiB with total and truncated", function()
		local services, tools = {}, {}
		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			session = {
				info = function()
					return { session_id = "s-todo-big", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			commands = { register = function() end },
			ui = { widget = function() end, invalidate = function() end },
			agent = { register_activity = function() end, step_participant = function() end },
			policy = { voter = function() end },
			provide = function(_, name, impl)
				services[name] = impl
			end,
			on = function() end,
		}

		todo_plugin.apply(ctx, { allow_parallel_in_progress = false })
		local items = mare.json.array({})
		local big_content = string.rep("x", 4096)
		for i = 1, 240 do
			items[#items + 1] = {
				content = ("step-%03d-%s"):format(i, big_content),
				status = i == 1 and "in_progress" or "pending",
			}
		end
		tools.todo_write.execute({
			todos = items,
			explanation = string.rep("e", 16384),
		}, { cancel = mare.task.token() })

		local snap = services.todo.snapshot()
		expect.eq(snap.truncated, true)
		expect.eq(snap.total, 240)
		expect.truthy(#snap.todos < 240)
		expect.truthy(#snap.explanation <= 8192)
		expect.truthy(#mare.json.encode_strict(snap) <= 512 * 1024)
	end)
end)
