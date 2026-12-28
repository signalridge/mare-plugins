local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
local schedule_support =
	assert(load(mare.fs.read("tests/specs/schedule_support.lua"), "@tests/specs/schedule_support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

describe("schedule durable domain", function()
	local env, domain, engine, drive

	before_each(function()
		env = schedule_support.fixture()
		domain = env.domain
		engine = env.engine
		drive = env.drive
	end)

	after_each(function()
		env.restore()
	end)

	it("validates delivery limits and rejects unavailable target runtime", function()
		local limits = domain.delivery_limits()
		expect.eq(limits.minimum_seconds, 60)
		expect.eq(limits.delivery_available, true)
		expect.eq(limits.background_targets_available, false)

		local bad_target, terr = domain.create(nil, nil, {
			title = "bg",
			prompt = "p",
			timing = { kind = "after", after_seconds = 60 },
			target = { kind = "new" },
		})
		expect.falsy(bad_target)
		expect.eq(terr.code, "target_runtime_unavailable")

		for _, tool_name in ipairs({ "schedule_create", "schedule_edit" }) do
			local target_prop = env.tools[tool_name].parameters.properties.target
			expect.eq(#target_prop.enum, 1)
			expect.eq(target_prop.enum[1], "current")
		end
	end)

	it("maps not_future timing to schedule.invalid_schedule at the service boundary (#192)", function()
		local lib = require("mare_lib")
		local orig_service = lib.service
		local svc
		lib.service = function(_, name, impl)
			if name == "schedule" then
				svc = impl
			end
		end
		env.ctx.spawn = function()
			return { cancel = function() end, abort = function() end }
		end
		local ok, err = pcall(schedule_support.plugin.apply, env.ctx, support.default_config(schedule_support.plugin))
		lib.service = orig_service
		expect.truthy(ok, err)
		local created, cerr = pcall(svc.create_durable, nil, nil, {
			title = "past",
			prompt = "p",
			timing = { kind = "at", at = "2000-01-01T00:00:00Z" },
			target = { kind = "session", session_id = "sess-1" },
		})
		expect.falsy(created)
		expect.eq(cerr.code, "schedule.invalid_schedule")
		expect.eq(cerr.message, "Timing has no future occurrence")
	end)

	it("prunes delivery_history oldest-first by count and age", function()
		local rec_task = assert(domain.create(nil, nil, {
			title = "Prune test",
			prompt = "Check history",
			timing = { kind = "every", every_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))
		local recorded_ids = {}
		for i = 1, 5 do
			env.now = env.now + 60000
			local res = assert(drive())
			expect.truthy(res.admitted)
			recorded_ids[i] = res.receipt.message_id
		end

		local viewed = assert(domain.view(nil, nil, { id = rec_task.record.id }))
		expect.eq(#viewed.delivery_history.records, 3)
		expect.eq(viewed.delivery_history.earlier_records_pruned, true)
		expect.eq(viewed.delivery_history.records[1].message_id, recorded_ids[3])
		expect.eq(viewed.delivery_history.records[2].message_id, recorded_ids[4])
		expect.eq(viewed.delivery_history.records[3].message_id, recorded_ids[5])

		env.now = env.now + 3 * 86400000
		local age_res = assert(drive())
		local viewed_age = assert(domain.view(nil, nil, { id = rec_task.record.id }))
		expect.eq(#viewed_age.delivery_history.records, 1)
		expect.eq(viewed_age.delivery_history.records[1].message_id, age_res.receipt.message_id)
	end)

	it("supports cursor pagination on delivery history", function()
		local p_task = assert(domain.create(nil, nil, {
			title = "History page",
			prompt = "Page",
			timing = { kind = "every", every_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))
		local page_ids = {}
		for i = 1, 3 do
			env.now = env.now + 60000
			local r = assert(domain.run(nil, nil, { id = p_task.record.id }))
			page_ids[i] = r.receipt.message_id
		end

		local page1 = assert(domain.history(nil, nil, { id = p_task.record.id, limit = 2 }))
		expect.eq(#page1.records, 2)
		expect.eq(page1.records[1].message_id, page_ids[3])
		expect.eq(page1.records[2].message_id, page_ids[2])
		expect.eq(page1.next_before, page_ids[2])

		local page2 = assert(domain.history(nil, nil, { id = p_task.record.id, limit = 2, before = page1.next_before }))
		expect.eq(#page2.records, 1)
		expect.eq(page2.records[1].message_id, page_ids[1])
		expect.eq(page2.next_before, nil)

		local _, bad_cursor = domain.history(nil, nil, { id = p_task.record.id, limit = 2, before = "missing" })
		expect.eq(bad_cursor.code, "delivery_cursor_not_found")
	end)

	it("refuses subagent tool calls and handles /schedule management commands", function()
		local rec_task = assert(domain.create(nil, nil, {
			title = "Cmd test",
			prompt = "Run cmd",
			timing = { kind = "every", every_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))

		mare.agent_id = "sub-1"
		local sub_res = env.tools.schedule_list.execute({})
		expect.truthy(sub_res.is_error)
		expect.truthy(sub_res.content:find("subagent_session", 1, true))
		mare.agent_id = nil

		expect.eq(env.cmds.schedule.run("limits").status, "completed")
		expect.eq(env.cmds.schedule.run("unknown-action").status, "rejected")
		expect.eq(env.cmds.schedule.run("pause " .. rec_task.record.id).status, "completed")
		expect.eq(domain.view(nil, nil, { id = rec_task.record.id }).status, "paused")
		expect.eq(env.cmds.schedule.run("resume " .. rec_task.record.id).status, "completed")
		expect.eq(domain.view(nil, nil, { id = rec_task.record.id }).status, "active")
		expect.eq(env.cmds.schedule.run("delete " .. rec_task.record.id).status, "completed")
		expect.eq(env.cmds.schedule.run("view " .. rec_task.record.id).status, "rejected")
	end)

	it(
		"formats /schedule commands as readable text without raw JSON and provides tool summary/render (#122)",
		function()
			env.ui_notices = {}
			expect.eq(env.cmds.schedule.run("list").status, "completed")
			expect.eq(env.ui_notices[#env.ui_notices].msg, "No scheduled tasks.")

			local t = assert(domain.create(nil, nil, {
				title = "Morning Check",
				prompt = "Check inbox",
				timing = { kind = "every", every_seconds = 120 },
				target = { kind = "session", session_id = "sess-1" },
			}))
			env.ui_notices = {}
			expect.eq(env.cmds.schedule.run("list").status, "completed")
			local list_msg = env.ui_notices[#env.ui_notices].msg
			expect.truthy(list_msg:find("Scheduled tasks", 1, true))
			expect.truthy(list_msg:find("Morning Check", 1, true))
			expect.falsy(list_msg:find('{"items":', 1, true))

			expect.eq(env.cmds.schedule.run("view " .. t.record.id).status, "completed")
			local view_msg = env.ui_notices[#env.ui_notices].msg
			expect.truthy(view_msg:find("Morning Check", 1, true))
			expect.falsy(view_msg:find('{"record":', 1, true))

			expect.eq(env.cmds.schedule.run("history " .. t.record.id).status, "completed")
			local hist_msg = env.ui_notices[#env.ui_notices].msg
			expect.truthy(hist_msg:find("No delivery receipts", 1, true))
			expect.falsy(hist_msg:find('"records":[]', 1, true))

			expect.eq(env.cmds.schedule.run("limits").status, "completed")
			local limits_msg = env.ui_notices[#env.ui_notices].msg
			expect.truthy(limits_msg:find("Minimum interval:", 1, true))
			expect.falsy(limits_msg:find('"minimum_seconds":', 1, true))

			expect.eq(env.cmds.schedule.run("delete-inactive").status, "completed")
			local del_msg = env.ui_notices[#env.ui_notices].msg
			expect.truthy(del_msg:find("Deleted 0 inactive", 1, true))
			expect.falsy(del_msg:find('{"deleted":', 1, true))

			expect.eq(env.tools.schedule_create.summary({ title = "T1" }), "ScheduleCreate(T1)")
			expect.eq(env.tools.schedule_list.summary({ active = true }), "ScheduleList(active=true)")
			expect.eq(env.tools.schedule_view.summary({ id = t.record.id }), "ScheduleView(" .. t.record.id .. ")")
			expect.eq(
				env.tools.schedule_edit.summary({ action = "update", id = t.record.id }),
				"ScheduleEdit(update: " .. t.record.id .. ")"
			)
			local list_res = env.tools.schedule_list.execute({}, nil)
			expect.eq(type(list_res.details), "table")
			expect.truthy(env.tools.schedule_list.render({}, list_res, false) ~= nil)
			local view_res = env.tools.schedule_view.execute({ id = t.record.id }, nil)
			expect.eq(type(view_res.details), "table")
			expect.truthy(env.tools.schedule_view.render({ id = t.record.id }, view_res, true) ~= nil)

			-- Block-array res.content without details (real Core TUI render path, #122)
			local list_block = mare.json.encode(env.tools.schedule_list.render({}, {
				content = { { type = "text", text = list_res.content } },
			}, false))
			expect.falsy(list_block:find("table:", 1, true))
			expect.truthy(list_block:find("Scheduled tasks", 1, true))

			local view_block = mare.json.encode(env.tools.schedule_view.render({ id = t.record.id }, {
				content = { { type = "text", text = view_res.content } },
			}, false))
			expect.falsy(view_block:find("table:", 1, true))
			expect.truthy(view_block:find("Check", 1, true))

			local err_block = mare.json.encode(env.tools.schedule_list.render({}, {
				content = { { type = "text", text = '{"code":"not_found","message":"missing task"}' } },
				is_error = true,
			}, false))
			expect.falsy(err_block:find("table:", 1, true))
			expect.truthy(err_block:find("missing task", 1, true))
		end
	)

	it(
		"emits non-waking change notices for external edits, skips self-actor, and keeps delete_inactive silent",
		function()
			local p_task = assert(domain.create(nil, nil, {
				title = "Editable task",
				prompt = "Original",
				timing = { kind = "every", every_seconds = 60 },
				target = { kind = "session", session_id = "sess-1" },
			}))
			env.agent_notices = {}
			expect.eq(env.cmds.schedule.run("pause " .. p_task.record.id).status, "completed")
			expect.eq(#env.agent_notices, 0)
			expect.eq(env.cmds.schedule.run("resume " .. p_task.record.id).status, "completed")
			expect.eq(#env.agent_notices, 0)
			expect.eq(env.cmds.schedule.run("pause " .. p_task.record.id).status, "completed")
			expect.eq(#env.agent_notices, 0)
			expect.eq(
				env.cmds.schedule.run(
					'create {"title":"Slash created","prompt":"Check","timing":{"kind":"after","after_seconds":3600},"target":{"kind":"session","session_id":"sess-1"}}'
				).status,
				"completed"
			)
			expect.eq(#env.agent_notices, 0)

			env.agent_notices = {}
			local tool_created = env.tools.schedule_create.execute({
				title = "Self tool task",
				prompt = "Self check",
				rrule = "DTSTART:20261201T000000Z\nRRULE:FREQ=DAILY;COUNT=2",
				target = "current",
			})
			expect.falsy(tool_created.is_error)
			expect.eq(#env.agent_notices, 0)

			local ext_edit = domain.edit(nil, nil, {
				id = p_task.record.id,
				action = "update",
				expected_updated_at = assert(domain.view(nil, nil, { id = p_task.record.id })).updated_at,
				patch = { title = "History Page Edited", prompt = "Updated prompt" },
			})
			expect.truthy(ext_edit)
			expect.eq(#env.agent_notices, 1)
			expect.eq(env.agent_notices[1].wake, false)
			expect.truthy(env.agent_notices[1].text:find("[SCHEDULE CHANGE]", 1, true))
			expect.truthy(env.agent_notices[1].text:find("schedule_title_json", 1, true))

			local one_shot = assert(domain.create(nil, nil, {
				title = "Ended cleanup",
				prompt = "Done once",
				timing = { kind = "after", after_seconds = 60 },
				target = { kind = "session", session_id = "sess-1" },
			}))
			env.now = env.now + 60000
			env.queued = {}
			expect.truthy(drive())
			expect.eq(domain.view(nil, nil, { id = one_shot.record.id }).status, "ended")

			env.agent_notices = {}
			local del_res = assert(domain.delete_inactive())
			expect.eq(del_res.deleted, 1)
			expect.eq(#env.agent_notices, 0)
			engine.drain_notices()
		end
	)

	it("emits durable fork reminder only when source session has non-ended tasks", function()
		assert(domain.create(nil, nil, {
			title = "Source durable task",
			prompt = "Check fork",
			timing = { kind = "every", every_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))

		local init_listeners, init_disposed = {}, {}
		local init_session = {
			session_id = "sess-1",
			session_epoch = "gen-1",
			ephemeral = false,
			readonly = false,
			unstable = false,
		}
		local init_notices = {}
		local init_ctx = {
			session = {
				info = function()
					return init_session
				end,
				switching = function()
					return false
				end,
				entries = function()
					return {}
				end,
			},
			agent = {
				get = function()
					return { busy = false }
				end,
				list_queue = function()
					return { data = mare.json.array({}) }
				end,
				messages = function()
					return {}
				end,
				persist_error = function()
					return nil
				end,
				notify = function(_, text, nopts)
					init_notices[#init_notices + 1] = { text = text, wake = nopts and nopts.wake }
					return true
				end,
			},
			tools = { register = function() end },
			commands = { register = function() end },
			on = function(_, name, fn)
				init_listeners[name] = init_listeners[name] or {}
				init_listeners[name][#init_listeners[name] + 1] = fn
			end,
			effect = function(_, setup)
				local fn = setup()
				init_disposed[#init_disposed + 1] = fn
			end,
			provide = function() end,
			spawn = function() end,
			emit = function() end,
			log = function() end,
		}

		local base_support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
		schedule_support.plugin.apply(init_ctx, base_support.default_config(schedule_support.plugin))

		init_session = {
			session_id = "sess-fork-1",
			session_epoch = "gen-fork-1",
			ephemeral = false,
			readonly = false,
			unstable = false,
		}
		for _, fn in ipairs(init_listeners["session/changed"]) do
			fn({ session_id = "sess-fork-1", reason = "fork" })
		end
		expect.eq(#init_notices, 1)
		expect.eq(init_notices[1].wake, false)
		expect.truthy(init_notices[1].text:find("durable scheduled tasks", 1, true))

		init_session = {
			session_id = "sess-fork-2",
			session_epoch = "gen-fork-2",
			ephemeral = false,
			readonly = false,
			unstable = false,
		}
		for _, fn in ipairs(init_listeners["session/changed"]) do
			fn({ session_id = "sess-fork-2", reason = "fork" })
		end
		expect.eq(#init_notices, 1)

		for _, fn in ipairs(init_disposed) do
			fn()
		end
	end)

	-- dim crates/dim-agent-scheduler/tests/session_flow.rs:481 and :2370 (a job whose target is gone
	-- stops looking live), adapted: a session target belongs to that session alone, so deleting the
	-- session removes its durable tasks instead of leaving undeletable zombies.
	it("removes durable tasks that target a deleted session and keeps the others", function()
		local function create(title)
			local task, err = domain.create(nil, nil, {
				title = title,
				prompt = "Check CI",
				timing = { kind = "every", every_seconds = 60 },
				target = { kind = "session", session_id = env.session.session_id },
			})
			assert(task, mare.json.encode(err))
			return task
		end
		create("Deleted session task")
		env.session = {
			session_id = "sess-2",
			session_epoch = "gen-2",
			ephemeral = false,
			readonly = false,
			unstable = false,
		}
		local kept = create("Live session task")

		local listeners, disposed, emitted = {}, {}, {}
		local init_ctx = {
			session = {
				info = function()
					return env.session
				end,
				switching = function()
					return false
				end,
				entries = function()
					return {}
				end,
			},
			agent = {
				get = function()
					return { busy = false }
				end,
				list_queue = function()
					return { data = mare.json.array({}) }
				end,
				messages = function()
					return {}
				end,
				persist_error = function()
					return nil
				end,
				notify = function()
					return true
				end,
			},
			tools = { register = function() end },
			commands = { register = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			effect = function(_, setup)
				disposed[#disposed + 1] = setup()
			end,
			provide = function() end,
			spawn = function() end,
			emit = function(_, name, payload)
				emitted[#emitted + 1] = { name = name, payload = payload }
			end,
			log = function() end,
		}
		schedule_support.plugin.apply(init_ctx, support.default_config(schedule_support.plugin))
		local function fire(name, ev)
			for _, fn in ipairs(listeners[name] or {}) do
				fn(ev)
			end
		end
		local function ids()
			local out = {}
			local page, err = domain.list(nil, nil, { limit = 500 })
			assert(page, mare.json.encode(err))
			for _, task in ipairs(page.items) do
				out[#out + 1] = task.record.id
			end
			return out
		end

		fire("session/changed", { session_id = "sess-2", reason = "archive" })
		expect.eq(#ids(), 2)

		fire("session/deleted", { session_id = "sess-1" })
		local left = ids()
		expect.eq(#left, 1)
		expect.eq(left[1], kept.record.id)
		local changed = false
		for _, ev in ipairs(emitted) do
			if ev.name == "schedule/changed" and ev.payload.change == "target_deleted" then
				changed = true
			end
		end
		expect.truthy(changed)

		for _, fn in ipairs(disposed) do
			fn()
		end
	end)

	it("resets next_at when editing an after task with the same after_seconds", function()
		local one = assert(domain.create(nil, nil, {
			title = "Same after",
			prompt = "Ping",
			timing = { kind = "after", after_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))
		local initial_sched = one.record.scheduled_at
		env.now = env.now + 25000
		local updated = assert(domain.edit(nil, nil, {
			id = one.record.id,
			action = "update",
			expected_updated_at = one.record.updated_at,
			patch = {
				timing = { kind = "after", after_seconds = 60 },
			},
		}))
		expect.truthy(updated.record.scheduled_at > initial_sched)
	end)

	it("recovers notice queue and drain_notices when a notice callback throws", function()
		local make_store = require("schedule.store")
		local info_calls, notified = 0, 0
		local spawned = {}
		local sctx = {
			session = {
				info = function()
					info_calls = info_calls + 1
					if info_calls == 1 then
						error("transient session info error", 0)
					end
					return {
						session_id = "s-target",
						session_epoch = "g1",
						ephemeral = false,
						readonly = false,
						unstable = false,
					}
				end,
				switching = function()
					return false
				end,
				list = function()
					return { data = {} }
				end,
				list_records = function()
					return { data = {} }
				end,
			},
			agent = {
				notify = function()
					notified = notified + 1
				end,
			},
			spawn = function(_, fn)
				spawned[#spawned + 1] = fn
			end,
			on = function() end,
			effect = function() end,
			emit = function() end,
			bus = { emit = function() end },
		}
		local st = make_store(sctx, { cooldown_seconds = 1 })
		local notice_payload = function(id, title)
			return true,
				true,
				nil,
				{
					change = "created",
					task = {
						record = { id = id, title = title },
						target = { session_id = "s-target" },
						involved_session_ids = { "s-target" },
					},
					actor_session_id = "s-other",
				}
		end
		assert(st.mutate(function()
			return notice_payload("t-1", "Notice recovery")
		end))
		assert(st.mutate(function()
			return notice_payload("t-2", "Second notice")
		end))
		expect.eq(#spawned, 1)
		spawned[1]()
		expect.eq(notified, 1)
		expect.eq(st.drain_notices(), true)
	end)

	it("settles drain_notices promptly when notice worker stops on cancellation or disposal", function()
		local make_store = require("schedule.store")

		local function make_notice_store(opts)
			local disposers = {}
			local notify_entered_tx, notify_entered_rx = mare.task.channel()
			local notify_gate_tx, notify_gate_rx = mare.task.channel()
			local sctx = {
				session = {
					info = function()
						return {
							session_id = "s-target",
							session_epoch = "g1",
							ephemeral = false,
							readonly = false,
							unstable = false,
						}
					end,
					switching = function()
						return false
					end,
				},
				agent = {
					notify = function()
						notify_entered_tx:send(true)
						if opts.block_notify then
							notify_gate_rx:recv()
						end
					end,
				},
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
				on = function() end,
				effect = function(_, setup)
					local fn = setup()
					if type(fn) == "function" then
						disposers[#disposers + 1] = fn
					end
				end,
				emit = function() end,
				bus = { emit = function() end },
			}
			local st = make_store(sctx, { cooldown_seconds = 1 })
			local function enqueue_two()
				for i = 1, 2 do
					assert(st.mutate(function()
						return true,
							true,
							nil,
							{
								change = "created",
								task = {
									record = { id = "t-" .. i, title = "Notice " .. i },
									target = { session_id = "s-target" },
									involved_session_ids = { "s-target" },
								},
								actor_session_id = "s-other",
							}
					end))
				end
			end
			return st, disposers, enqueue_two, notify_entered_rx, notify_gate_tx
		end

		-- Case A: disposal happens while worker is delivering item 1 with item 2 still queued.
		local st1, disp1, enq1, ent1_rx, gate1_tx = make_notice_store({ block_notify = true })
		enq1()
		ent1_rx:recv()
		local drained1 = false
		mare.task.spawn(function()
			st1.drain_notices()
			drained1 = true
		end)
		mare.task.yield()
		for _, fn in ipairs(disp1) do
			fn()
		end
		gate1_tx:send(true)
		local _, winner1 = mare.task.select(function()
			while not drained1 do
				mare.task.sleep(5)
			end
			return "drained"
		end, function()
			mare.task.sleep(250)
			return "timed_out"
		end)
		expect.eq(winner1, "drained")
		expect.eq(st1.drain_notices(), true)

		-- Case B: spawned notice worker is hard-cancelled mid-delivery with item 2 remaining in queue.
		local spawned_workers = {}
		local st2
		local ent2_tx, ent2_rx = mare.task.channel()
		local gate2_tx, gate2_rx = mare.task.channel()
		local sctx2 = {
			session = {
				info = function()
					return {
						session_id = "s-target",
						session_epoch = "g1",
						ephemeral = false,
						readonly = false,
						unstable = false,
					}
				end,
				switching = function()
					return false
				end,
			},
			agent = {
				notify = function()
					ent2_tx:send(true)
					gate2_rx:recv()
				end,
			},
			spawn = function(_, fn)
				spawned_workers[#spawned_workers + 1] = fn
			end,
			on = function() end,
			effect = function() end,
			emit = function() end,
			bus = { emit = function() end },
		}
		st2 = make_store(sctx2, { cooldown_seconds = 1 })
		for i = 1, 2 do
			assert(st2.mutate(function()
				return true,
					true,
					nil,
					{
						change = "created",
						task = {
							record = { id = "tc-" .. i, title = "Cancel " .. i },
							target = { session_id = "s-target" },
							involved_session_ids = { "s-target" },
						},
						actor_session_id = "s-other",
					}
			end))
		end
		expect.eq(#spawned_workers, 1)
		local drained2 = false
		mare.task.spawn(function()
			st2.drain_notices()
			drained2 = true
		end)
		mare.task.select(function()
			spawned_workers[1]()
		end, function()
			ent2_rx:recv()
			return "abort_worker"
		end)
		gate2_rx:close()
		local _, winner2 = mare.task.select(function()
			while not drained2 do
				mare.task.sleep(5)
			end
			return "drained"
		end, function()
			mare.task.sleep(250)
			return "timed_out"
		end)
		expect.eq(winner2, "drained")
		expect.eq(st2.drain_notices(), true)
	end)

	it("enforces session ownership and durable writable checks on pause, title edit, and delete", function()
		local t = assert(domain.create(nil, nil, {
			title = "Owned task",
			prompt = "Check ownership",
			timing = { kind = "every", every_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))
		local rev = t.record.updated_at

		-- Cross-session pause, title edit, and delete are all rejected
		env.session.session_id = "sess-2"
		local res_pause, err_pause = domain.edit(nil, nil, {
			id = t.record.id,
			action = "update",
			expected_updated_at = rev,
			patch = { active = false },
		})
		expect.falsy(res_pause)
		expect.eq(err_pause and err_pause.code, "target_unavailable")

		local res_title, err_title = domain.edit(nil, nil, {
			id = t.record.id,
			action = "update",
			expected_updated_at = rev,
			patch = { title = "Hijacked" },
		})
		expect.falsy(res_title)
		expect.eq(err_title and err_title.code, "target_unavailable")

		local res_del, err_del = domain.edit(nil, nil, {
			id = t.record.id,
			action = "delete",
			expected_updated_at = rev,
		})
		expect.falsy(res_del)
		expect.eq(err_del and err_del.code, "target_unavailable")

		-- Same-session readonly or ephemeral sessions cannot pause or delete either
		env.session.session_id = "sess-1"
		for _, mode in ipairs({ { readonly = true, ephemeral = false }, { readonly = false, ephemeral = true } }) do
			env.session.readonly = mode.readonly
			env.session.ephemeral = mode.ephemeral
			local rp, ep = domain.edit(nil, nil, {
				id = t.record.id,
				action = "update",
				expected_updated_at = rev,
				patch = { active = false },
			})
			expect.falsy(rp)
			expect.eq(ep and ep.code, "target_unavailable")

			local rd, ed = domain.edit(nil, nil, {
				id = t.record.id,
				action = "delete",
				expected_updated_at = rev,
			})
			expect.falsy(rd)
			expect.eq(ed and ed.code, "target_unavailable")
		end
		env.session.readonly = false
		env.session.ephemeral = false

		-- Cross-session hijack via `patch.target` is rejected without mutating the task
		env.session.session_id = "sess-2"
		local res_hijack, err_hijack = domain.edit(nil, nil, {
			id = t.record.id,
			action = "update",
			expected_updated_at = rev,
			patch = {
				target = { kind = "session", session_id = "sess-2" },
				active = false,
				title = "Hijacked",
			},
		})
		expect.falsy(res_hijack)
		expect.eq(err_hijack and err_hijack.code, "target_unavailable")
		local still_owned = assert(domain.view(nil, nil, { id = t.record.id }))
		expect.eq(still_owned.record.title, "Owned task")
		expect.eq(still_owned.status, "active")
		expect.eq(still_owned.target.session_id, "sess-1")

		-- `service.run` in readonly or ephemeral session rejects BEFORE writing any reservation
		env.session.session_id = "sess-1"
		local before_run_rev = mare.state.snapshot({ namespace = "schedule.tasks" }).snapshot.revision
		for _, mode in ipairs({ { readonly = true, ephemeral = false }, { readonly = false, ephemeral = true } }) do
			env.session.readonly = mode.readonly
			env.session.ephemeral = mode.ephemeral
			local run_ok, run_err = domain.run(nil, nil, { id = t.record.id })
			expect.falsy(run_ok)
			expect.eq(run_err and run_err.code, "target_unavailable")
		end
		env.session.readonly = false
		env.session.ephemeral = false
		expect.eq(mare.state.snapshot({ namespace = "schedule.tasks" }).snapshot.revision, before_run_rev)

		-- Delete `t` before driving one-shot tasks to "ended"
		local del_t = assert(domain.edit(nil, nil, {
			id = t.record.id,
			action = "delete",
		}))
		expect.eq(del_t.deleted, true)

		-- `delete_inactive` requires durable writable current session and only deletes ended tasks owned by it
		local ended_1 = assert(domain.create(nil, nil, {
			title = "Ended sess-1",
			prompt = "One",
			timing = { kind = "after", after_seconds = 60 },
			target = { kind = "session", session_id = "sess-1" },
		}))
		env.session.session_id = "sess-2"
		local ended_2 = assert(domain.create(nil, nil, {
			title = "Ended sess-2",
			prompt = "Two",
			timing = { kind = "after", after_seconds = 60 },
			target = { kind = "session", session_id = "sess-2" },
		}))
		env.now = env.now + 60000
		env.session.session_id = "sess-1"
		expect.truthy(assert(drive()).admitted)
		env.now = env.now + 60000
		env.session.session_id = "sess-2"
		expect.truthy(assert(drive()).admitted)
		expect.eq(assert(domain.view(nil, nil, { id = ended_1.record.id })).status, "ended")
		expect.eq(assert(domain.view(nil, nil, { id = ended_2.record.id })).status, "ended")

		env.session.readonly = true
		local di_ro, di_ro_err = domain.delete_inactive(nil, nil, {})
		expect.falsy(di_ro)
		expect.eq(di_ro_err and di_ro_err.code, "target_unavailable")
		env.session.readonly = false

		local di_res = assert(domain.delete_inactive(nil, nil, {}))
		expect.eq(di_res.deleted, 1)
		local s1_kept = assert(domain.view(nil, nil, { id = ended_1.record.id }))
		expect.eq(s1_kept.status, "ended")
		local s2_gone, s2_err = domain.view(nil, nil, { id = ended_2.record.id })
		expect.falsy(s2_gone)
		expect.eq(s2_err and s2_err.code, "schedule_not_found")
	end)

	it("reports clear validation errors for after_seconds, unknown target.kind, and weekly.weekdays (#120)", function()
		local r1, e1 = domain.create(nil, nil, {
			title = "bad-after",
			prompt = "p",
			timing = { kind = "after", after_seconds = 0 },
			target = { kind = "session", session_id = "sess-1" },
		})
		expect.falsy(r1)
		expect.eq(e1.code, "invalid_rule")
		expect.truthy(e1.message:find("after_seconds", 1, true), e1.message)
		expect.falsy(e1.message:find("every requires at least 60", 1, true), e1.message)

		local r2, e2 = domain.create(nil, nil, {
			title = "bad-target",
			prompt = "p",
			timing = { kind = "after", after_seconds = 60 },
			target = { kind = "x" },
		})
		expect.falsy(r2)
		expect.eq(e2.code, "invalid_selector")
		expect.truthy(e2.message:find("Unknown target kind", 1, true), e2.message)

		local r3, e3 = domain.create(nil, nil, {
			title = "bad-weekdays",
			prompt = "p",
			timing = { kind = "weekly", weekly = { time = "09:00", time_zone = "UTC", weekdays = { "mon" } } },
			target = { kind = "session", session_id = "sess-1" },
		})
		expect.falsy(r3)
		expect.eq(e3.code, "invalid_rule")
		expect.truthy(e3.message:find("1..7", 1, true), e3.message)
		expect.falsy(e3.message:find("expected a JSON number", 1, true), e3.message)
	end)

	it("formats /schedule not-found errors consistently without exposing internal codes (#124)", function()
		for _, sub in ipairs({ "view", "history", "run", "pause", "resume", "delete" }) do
			env.ui_notices = {}
			local res = env.cmds.schedule.run(sub .. " nonexistent-id")
			expect.eq(res.status, "rejected")
			expect.eq(env.ui_notices[#env.ui_notices].msg, "Unknown task")
			expect.falsy(env.ui_notices[#env.ui_notices].msg:find("schedule_not_found", 1, true))
		end
	end)

	it("delivers [SCHEDULE CHANGE] notice on request/prepare before Turn 1 starts (#129)", function()
		local init_listeners, init_disposed, init_notices = {}, {}, {}
		local init_session = {
			session_id = "sess-ext-1",
			session_epoch = "gen-1",
			ephemeral = false,
			readonly = false,
			unstable = false,
		}
		local init_ctx = {
			session = {
				info = function()
					return init_session
				end,
				switching = function()
					return false
				end,
				entries = function()
					return {}
				end,
			},
			agent = {
				get = function()
					return { busy = false }
				end,
				list_queue = function()
					return { data = mare.json.array({}) }
				end,
				messages = function()
					return {}
				end,
				persist_error = function()
					return nil
				end,
				notify = function(_, text, nopts)
					init_notices[#init_notices + 1] = { text = text, wake = nopts and nopts.wake }
					if #init_notices == 1 then
						-- Simulate yielding during notify commit while another request/prepare reads store (#129).
						mare.task.sleep(1)
						for _, fn in ipairs(init_listeners["request/prepare"] or {}) do
							fn({ cancel = mare.task.token() })
						end
					end
					return true
				end,
			},
			tools = { register = function() end },
			commands = { register = function() end },
			on = function(_, name, fn)
				init_listeners[name] = init_listeners[name] or {}
				init_listeners[name][#init_listeners[name] + 1] = fn
			end,
			effect = function(_, setup)
				local fn = setup()
				init_disposed[#init_disposed + 1] = fn
			end,
			provide = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
			emit = function() end,
			log = function() end,
		}
		local base_support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
		schedule_support.plugin.apply(init_ctx, base_support.default_config(schedule_support.plugin))
		-- Let startup drive() initialize last_seen_revision.
		mare.task.yield()

		local snap = mare.state.snapshot({ namespace = "schedule.tasks" })
		local next_val = snap.snapshot.exists and env.clone(snap.snapshot.value)
			or { version = 1, tasks = mare.json.array({}) }
		next_val.tasks[#next_val.tasks + 1] = {
			revision = 1,
			record = {
				id = "ext-turn1-task",
				title = "External Turn 1 Task",
				prompt = "Ping",
				kind = "after",
				scheduled_at = "2099-01-01T00:00:00.000Z",
			},
			timing = { kind = "after", after_seconds = 3600 },
			pattern = { kind = "instant", at_ms = 4070908800000 },
			target = { kind = "session", session_id = "sess-ext-1" },
			involved_session_ids = mare.json.array({ "sess-ext-1" }),
			status = "active",
			created_at = "2026-12-01T00:00:00.000Z",
			updated_at = "2026-12-01T00:00:00.000Z",
			delivery_history = {
				records = mare.json.array({}),
				earlier_records_unavailable = false,
				earlier_records_pruned = false,
			},
		}
		local saved = mare.state.compare_exchange({
			namespace = "schedule.tasks",
			expected_revision = snap.snapshot.revision,
			value = next_val,
		})
		expect.eq(saved.status, "ok")

		expect.eq(#init_notices, 0)
		for _, fn in ipairs(init_listeners["request/prepare"] or {}) do
			fn({ cancel = mare.task.token() })
		end
		expect.eq(#init_notices, 1)
		expect.eq(init_notices[1].wake, false)
		expect.truthy(init_notices[1].text:find("[SCHEDULE CHANGE]", 1, true))
		expect.truthy(init_notices[1].text:find("External Turn 1 Task", 1, true))

		for _, fn in ipairs(init_disposed) do
			fn()
		end
	end)

	it("omits internal error codes and wraps JSON parse errors with usage guidance in /schedule (#859)", function()
		-- Programmatic domain.create still returns structured internal codes.
		local r_unknown, e_unknown = domain.create(nil, nil, { prompt = "hi", interval = "5m" })
		expect.falsy(r_unknown)
		expect.eq(e_unknown.code, "invalid_selector")
		expect.eq(e_unknown.message, "Unknown field: interval")

		local r_empty, e_empty = domain.create(nil, nil, {})
		expect.falsy(r_empty)
		expect.eq(e_empty.code, "invalid_rule")
		expect.eq(e_empty.message, "title must be text")

		-- User-facing /schedule command omits invalid_selector: / invalid_rule: prefixes.
		env.ui_notices = {}
		local rej_unknown = env.cmds.schedule.run('create {"prompt":"hi","interval":"5m"}')
		expect.eq(rej_unknown.status, "rejected")
		expect.eq(rej_unknown.reason, "Unknown field: interval")
		expect.eq(#env.ui_notices, 1)
		expect.eq(env.ui_notices[1].level, "error")
		expect.eq(env.ui_notices[1].msg, "Unknown field: interval")
		expect.falsy(env.ui_notices[1].msg:find("invalid_selector", 1, true))

		env.ui_notices = {}
		local rej_empty = env.cmds.schedule.run("create {}")
		expect.eq(rej_empty.status, "rejected")
		expect.eq(rej_empty.reason, "title must be text")
		expect.eq(#env.ui_notices, 1)
		expect.eq(env.ui_notices[1].level, "error")
		expect.eq(env.ui_notices[1].msg, "title must be text")
		expect.falsy(env.ui_notices[1].msg:find("invalid_rule", 1, true))

		-- Invalid JSON wraps raw parser error with friendly usage guidance without hiding detail.
		env.ui_notices = {}
		local rej_json = env.cmds.schedule.run("create notjson")
		expect.eq(rej_json.status, "rejected")
		expect.eq(#env.ui_notices, 1)
		expect.eq(env.ui_notices[1].level, "error")
		local notice = env.ui_notices[1].msg
		expect.eq(rej_json.reason, notice)
		expect.truthy(notice:find("Invalid JSON", 1, true), notice)
		expect.truthy(notice:find("Usage: /schedule create", 1, true), notice)
		expect.truthy(notice:find("expected ident", 1, true), notice)
	end)
end)
