local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local team_plugin = support.load_plugin(
	"team",
	{ "team.journal", "team.board", "team.mirror", "team.store", "team.view", "team.snapshot" }
)
local board_mod = require("team.board")
local view_mod = require("team.view")

describe("team", function()
	local tools, commands, events, records, sections, widgets, provided
	local session_info, fail_persist, last_select, notices
	local orig_select, orig_notify, orig_now, fake_now

	before_each(function()
		tools, commands, events, records, sections, widgets, provided = {}, {}, {}, {}, {}, {}, nil
		session_info = { session_id = "sess-team", session_epoch = "epoch-1", ephemeral = false, readonly = false }
		fail_persist, last_select, notices = false, nil, {}
		fake_now = 10000

		orig_select = mare.ui.select
		orig_notify = mare.ui.notify
		orig_now = mare.task.now
		mare.ui.select = function(spec)
			last_select = spec
		end
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		mare.task.now = function()
			return fake_now
		end

		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			commands = {
				register = function(_, name, def)
					commands[name] = def
				end,
			},
			context = {
				section = function(_, def)
					sections[def.name] = def
				end,
				invalidate = function() end,
			},
			ui = {
				widget = function(_, name, def)
					widgets[name] = def
				end,
				invalidate = function() end,
			},
			session = {
				info = function()
					return session_info
				end,
				identity = function()
					return "owner:" .. tostring(session_info.session_id) .. ":" .. tostring(session_info.session_epoch)
				end,
				list_records = function(self, kind, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on list_records"
					)
					if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					local out = {}
					for _, r in ipairs(records) do
						if r.kind == kind then
							out[#out + 1] = r.data
						end
					end
					return { data = out }
				end,
				add_record = function(self, kind, data, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on add_record"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required on add_record")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if fail_persist then
						error("disk error", 0)
					end
					records[#records + 1] = { kind = kind, data = data }
					return { durable = true }
				end,
			},
			provide = function(_, name, impl)
				expect.eq(name, "team")
				provided = impl
			end,
			on = function(_, name, fn)
				events[name] = fn
			end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		team_plugin.apply(ctx, {
			default_lease_ms = 5000,
			release_on_agent_end = true,
			widget = true,
			shared_file = false,
		})
	end)

	after_each(function()
		mare.ui.select = orig_select
		mare.ui.notify = orig_notify
		mare.task.now = orig_now
	end)

	it("manages dependencies, auto-unblock, cycle rejection, and priority claiming", function()
		expect.eq(sections["team:board"].text(), nil)
		expect.eq(widgets.team.render(80), nil)

		local t1 = tools.team_create.execute({ title = "Design schema", priority = "medium" })
		expect.falsy(t1.is_error)
		expect.eq(t1.details.id, "T-1")
		expect.truthy(t1.details.ready)

		local t2 = tools.team_create.execute({
			title = "Implement parser",
			priority = "high",
			blocked_by = { "T-1" },
		})
		expect.falsy(t2.is_error)
		expect.eq(t2.details.blocked, true)
		expect.eq(t2.details.ready, false)

		local t3 = tools.team_create.execute({ title = "Write docs", priority = "low" })
		expect.falsy(t3.is_error)

		-- Cycle detection: T-1 blocked by T-2 creates T-1 -> T-2 -> T-1
		local cyc = tools.team_update.execute({ id = "T-1", add_blocked_by = { "T-2" } })
		expect.truthy(cyc.is_error)
		expect.eq(cyc.error_code, "team.invalid_dependency")

		-- Blocked task cannot be claimed or completed
		local blk_claim = tools.team_claim.execute({ id = "T-2", owner = "agent-1" })
		expect.truthy(blk_claim.is_error)
		expect.eq(blk_claim.error_code, "team.task_blocked")

		local blk_comp = tools.team_complete.execute({ id = "T-2" })
		expect.truthy(blk_comp.is_error)
		expect.eq(blk_comp.error_code, "team.task_blocked")

		-- Next ready claim picks T-1 (medium > low, since T-2 is blocked)
		local c1 = tools.team_claim.execute({ owner = "agent-1" })
		expect.falsy(c1.is_error)
		expect.eq(c1.details.id, "T-1")
		expect.eq(c1.details.owner, "agent-1")

		-- Complete T-1 auto-unblocks T-2
		local done1 = tools.team_complete.execute({
			id = "T-1",
			owner = "agent-1",
			result = "Schema ready",
		})
		expect.falsy(done1.is_error)
		expect.eq(#done1.details.unblocked, 1)
		expect.eq(done1.details.unblocked[1], "T-2")

		-- Now next claim picks T-2 (high priority > T-3 low)
		local c2 = tools.team_claim.execute({ owner = "agent-2" })
		expect.falsy(c2.is_error)
		expect.eq(c2.details.id, "T-2")
	end)

	it("enforces lease conflicts, stale-owner/revision/token safety, and lease expiry reclaim", function()
		tools.team_create.execute({ title = "Shared work" })
		local claimed = tools.team_claim.execute({ id = "T-1", owner = "agent-a", lease_ms = 1000 })
		expect.falsy(claimed.is_error)
		local token_a = claimed.details.lease_token

		-- Active lease blocks another owner
		local steal = tools.team_claim.execute({ id = "T-1", owner = "agent-b" })
		expect.truthy(steal.is_error)
		expect.eq(steal.error_code, "team.lease_conflict")

		-- Stale owner cannot update or complete without force
		local stale_upd = tools.team_update.execute({ id = "T-1", owner = "agent-b", note = "hi" })
		expect.truthy(stale_upd.is_error)
		expect.eq(stale_upd.error_code, "team.stale_owner")

		local stale_comp = tools.team_complete.execute({ id = "T-1", owner = "agent-b" })
		expect.truthy(stale_comp.is_error)
		expect.eq(stale_comp.error_code, "team.stale_owner")

		-- Wrong expected_revision / lease_token rejected
		local bad_rev =
			tools.team_update.execute({ id = "T-1", owner = "agent-a", expected_revision = 999, note = "x" })
		expect.truthy(bad_rev.is_error)
		expect.eq(bad_rev.error_code, "team.conflict")

		local bad_tok = tools.team_complete.execute({ id = "T-1", owner = "agent-a", lease_token = "wrong" })
		expect.truthy(bad_tok.is_error)
		expect.eq(bad_tok.error_code, "team.stale_lease")

		-- Advance clock past lease expiry -> agent-b can reclaim
		fake_now = fake_now + 1500
		local listed = tools.team_list.execute({})
		expect.eq(listed.details.tasks[1].lease_stale, true)

		local reclaimed = tools.team_claim.execute({ id = "T-1", owner = "agent-b" })
		expect.falsy(reclaimed.is_error)
		expect.eq(reclaimed.details.owner, "agent-b")
		expect.truthy(reclaimed.details.lease_token ~= token_a)
	end)

	it(
		"serializes concurrent claims, honors cancellation, rebuilds on /resume, and releases on subagent exit",
		function()
			tools.team_create.execute({ title = "Race task" })

			local r1, r2
			local t1 = mare.task.spawn(function()
				r1 = tools.team_claim.execute({ id = "T-1", owner = "worker-1" })
			end)
			local t2 = mare.task.spawn(function()
				r2 = tools.team_claim.execute({ id = "T-1", owner = "worker-2" })
			end)
			t1:wait()
			t2:wait()
			expect.truthy((not r1.is_error and r2.is_error) or (r1.is_error and not r2.is_error))

			-- Subagent completion releases active lease held by that subagent
			local winner = not r1.is_error and "worker-1" or "worker-2"
			events["subagent/completed"]({ agent_id = winner, status = "failed" })
			local after_rel = tools.team_list.execute({}).details.tasks[1]
			expect.eq(after_rel.status, "pending")
			expect.eq(after_rel.owner, nil)

			-- Cancelled token aborts before mutating
			local tok = mare.task.token()
			tok:cancel()
			local c_res = tools.team_create.execute({ title = "Never saved" }, { cancel = tok })
			expect.truthy(c_res.is_error)
			expect.eq(c_res.error_code, "cancelled")
			expect.eq(tools.team_list.execute({}).details.counts.total, 1)

			-- Persistence failure rolls back mutation
			fail_persist = true
			local p_err = tools.team_create.execute({ title = "Disk fail" })
			expect.truthy(p_err.is_error)
			expect.eq(p_err.error_code, "persist_failed")
			expect.eq(tools.team_list.execute({}).details.counts.total, 1)
			fail_persist = false

			-- Readonly session refuses mutations
			session_info.readonly = true
			local ro = tools.team_create.execute({ title = "Readonly" })
			expect.truthy(ro.is_error)
			expect.eq(ro.error_code, "read_only")
			session_info.readonly = false

			-- /resume rebuild from session records
			local saved_count = #records
			expect.truthy(saved_count >= 2)
			provided.clear()
			expect.eq(provided.list().counts.total, 0)
			-- Restore from earlier records (drop the clear record at tail)
			records[#records] = nil
			events["session/loaded"]()
			expect.eq(provided.list().counts.total, 1)
			expect.eq(provided.list().tasks[1].title, "Race task")

			-- /team inspector & widget & context
			expect.truthy(widgets.team.render(80) ~= nil)
			expect.match(sections["team:board"].text(), "Race task")
			commands.team.run("")
			mare.task.sleep(20)
			expect.truthy(last_select)
			expect.eq(last_select.title, "Team Board")
			expect.eq(#last_select.tabs, 5)
			local prev = last_select.on_highlight(1, 1)
			expect.match(mare.json.encode(prev), "Race task")
		end
	)

	it(
		"enforces team invariants: strict Cordis bus inject, shared file cross-VM, lease expiry, update DAG/lease transitions, cancelled waiter handoff, monotonic IDs, and live inspector clock",
		function()
			-- 1. Strict Cordis-like plugin context verifying `bus` is declared in `inject`
			local inject_set = {}
			for _, dep in ipairs(team_plugin.inject or {}) do
				inject_set[dep] = true
			end
			expect.truthy(inject_set.bus)

			local strict_tools, strict_records, strict_emitted = {}, {}, {}
			local strict_ctx = setmetatable({
				tools = {
					register = function(_, name, def)
						strict_tools[name] = def
					end,
				},
				commands = { register = function() end },
				context = { section = function() end, invalidate = function() end },
				ui = { widget = function() end, invalidate = function() end },
				session = {
					info = function()
						return { session_id = "strict-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = strict_records }
					end,
					add_record = function(_, _, data)
						strict_records[#strict_records + 1] = data
						return { durable = true }
					end,
				},
				bus = {
					emit = function(_, name, payload)
						strict_emitted[#strict_emitted + 1] = { name = name, payload = payload }
					end,
				},
				provide = function() end,
				on = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}, {
				__index = function(_, key)
					if not inject_set[key] then
						error(("cannot get property %q without inject"):format(tostring(key)), 2)
					end
					return nil
				end,
			})
			team_plugin.apply(strict_ctx, { default_lease_ms = 2000, shared_file = false })
			local st1 = strict_tools.team_create.execute({ title = "Strict task" })
			expect.falsy(st1.is_error)
			expect.eq(#strict_records, 1)
			expect.eq(strict_emitted[#strict_emitted].name, "team/task-created")

			-- 2. Shared board across two VM stores via mare.lock.file + --no-session skip
			local orig_state_path = mare.paths.state
			local tmp_dir = orig_state_path .. "/team-spec-" .. mare.crypto.random_hex(4)
			mare.fs.mkdir(tmp_dir)
			mare.paths.state = tmp_dir
			local store_mod = require("team.store")
			local eph_store = store_mod.create(strict_ctx, { shared_file = true, default_lease_ms = 5000 }, {
				session = {
					info = function()
						return { session_id = "eph-1", session_epoch = "g1", ephemeral = true, readonly = false }
					end,
				},
			})
			eph_store.create({ title = "Ephemeral only" })
			expect.falsy(mare.fs.exists(tmp_dir .. "/team/eph-1.json"))

			local parent_store = store_mod.create(strict_ctx, { shared_file = true, default_lease_ms = 5000 }, {
				session = {
					info = function()
						return { session_id = "shared-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						return { durable = true }
					end,
				},
			})
			local p_task, p_err = parent_store.create({ title = "Parent task" })
			expect.falsy(p_err)
			expect.truthy(p_task)
			expect.truthy(mare.fs.exists(tmp_dir .. "/team/shared-sess.json"))

			local orig_mode = mare.mode
			mare.mode = "child"
			local child_store = store_mod.create(
				strict_ctx,
				{ shared_file = true, session_id = "shared-sess", default_lease_ms = 5000 },
				{
					session = {
						info = function()
							return { session_id = "child-vm", session_epoch = "g1", ephemeral = true, readonly = false }
						end,
					},
				}
			)
			child_store.restore()
			local child_list = child_store.list()
			expect.eq(#child_list.tasks, 1)
			expect.eq(child_list.tasks[1].title, "Parent task")
			local claimed_child = child_store.claim({ id = "T-1", owner = "worker-child" })
			expect.truthy(claimed_child)
			expect.eq(claimed_child.owner, "worker-child")
			mare.mode = orig_mode
			local parent_saw = parent_store.list()
			expect.eq(parent_saw.tasks[1].status, "in_progress")
			expect.eq(parent_saw.tasks[1].owner, "worker-child")
			mare.paths.state = orig_state_path

			-- 3. Active lease + expiry check even when args.owner omitted
			local t1 = tools.team_create.execute({ title = "Owned work" })
			local blk_dep = tools.team_create.execute({ title = "Dependent", blocked_by = { t1.details.id } })
			expect.truthy(tools.team_claim.execute({ id = t1.details.id, owner = "alice", lease_ms = 1000 }))
			local anon_comp = tools.team_complete.execute({ id = t1.details.id })
			expect.truthy(anon_comp.is_error)
			expect.eq(anon_comp.error_code, "team.stale_owner")

			-- Object-shaped blocked_by is rejected
			local bad_dep = tools.team_create.execute({ title = "Bad deps", blocked_by = { foo = "T-1" } })
			expect.truthy(bad_dep.is_error)
			expect.eq(bad_dep.error_code, "team.invalid_dependency")

			-- team_update enforces DAG & lease rules
			local jump_done = tools.team_update.execute({ id = blk_dep.details.id, status = "completed" })
			expect.truthy(jump_done.is_error)
			expect.eq(jump_done.error_code, "team.task_blocked")

			-- Advance clock past lease expiry -> even matching owner must reclaim
			fake_now = fake_now + 1500
			local exp_upd = tools.team_update.execute({ id = t1.details.id, owner = "alice", renew_lease = true })
			expect.truthy(exp_upd.is_error)
			expect.eq(exp_upd.error_code, "team.stale_lease")

			-- Live inspector preview checks current clock dynamically
			local view_inst = view_mod.build_inspector({
				list = function()
					return tools.team_list.execute({}).details
				end,
			})
			local prev_exp = mare.json.encode(view_inst.on_highlight(1, 1))
			expect.match(prev_exp, "expired")

			-- Reclaim and complete via team_update -> auto-unblocks blk_dep
			local recl = tools.team_claim.execute({ id = t1.details.id, owner = "alice" })
			expect.falsy(recl.is_error)
			local upd_done = tools.team_update.execute({ id = t1.details.id, owner = "alice", status = "completed" })
			expect.falsy(upd_done.is_error)
			local after_blk = tools.team_list.execute({ ready_only = true }).details
			local found_unblocked = false
			for _, tk in ipairs(after_blk.tasks) do
				if tk.id == blk_dep.details.id then
					found_unblocked = true
				end
			end
			expect.truthy(found_unblocked)

			-- 4. Subagent completion handles nil gaps (agent_id=nil, child_session_id set) and ignores stale session_epoch
			local t_rel = tools.team_create.execute({ title = "Child owned" })
			tools.team_claim.execute({ id = t_rel.details.id, owner = "cs-unique" })
			events["subagent/completed"]({
				child_session_id = "cs-unique",
				parent_session_id = "sess-team",
				parent_session_epoch = "old-epoch",
			})
			expect.eq(tools.team_list.execute({ owner = "cs-unique" }).details.counts.in_progress, 1)
			events["subagent/completed"]({
				child_session_id = "cs-unique",
				parent_session_id = "sess-team",
				parent_session_epoch = "epoch-1",
			})
			expect.eq(tools.team_list.execute({ owner = "cs-unique" }).details.counts.in_progress, 0)

			-- 5. Monotonic IDs across clear
			local seq_before = tonumber(t_rel.details.id:match("T%-(%d+)"))
			provided.clear()
			local after_clear = tools.team_create.execute({ title = "Fresh after clear" })
			local seq_after = tonumber(after_clear.details.id:match("T%-(%d+)"))
			expect.truthy(seq_after > seq_before)
			local stale_ref = tools.team_update.execute({ id = t1.details.id, note = "stale" })
			expect.truthy(stale_ref.is_error)
			expect.eq(stale_ref.error_code, "team.unknown_task")

			-- 6. Cancelled waiter in mutex queue does not strand later live waiter
			local hold_tok = mare.task.token()
			local w_res1, w_res2
			local slow_record = strict_ctx.session.add_record
			local slow_store = store_mod.create(strict_ctx, { shared_file = false }, {
				session = {
					info = function()
						return { session_id = "q-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function(...)
						mare.task.sleep(60)
						return slow_record(...)
					end,
				},
			})
			local f_hold = mare.task.spawn(function()
				slow_store.create({ title = "Holder" })
			end)
			mare.task.sleep(10)
			local f_cancel = mare.task.spawn(function()
				w_res1 = slow_store.create({ title = "Cancelled waiter" }, hold_tok)
			end)
			local f_live = mare.task.spawn(function()
				w_res2 = slow_store.create({ title = "Live waiter" })
			end)
			mare.task.sleep(15)
			hold_tok:cancel()
			f_hold:wait()
			f_cancel:wait()
			f_live:wait()
			expect.eq(w_res1, nil)
			expect.truthy(w_res2 ~= nil and w_res2.title == "Live waiter")

			-- 7. Shared mirror seeding, ephemeral isolation, journal rollback, lock-free on_change, release ownership, terminal guard, and view cleared fallback
			local recheck_dir = orig_state_path .. "/team-recheck-" .. mare.crypto.random_hex(4)
			mare.fs.mkdir(recheck_dir)
			mare.paths.state = recheck_dir

			-- Restored parent whose shared mirror is absent seeds mirror so child creates T-2 (not T-1)
			local restored_parent = store_mod.create(strict_ctx, { shared_file = true, default_lease_ms = 5000 }, {
				session = {
					info = function()
						return { session_id = "res-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return {
							data = {
								{
									version = 1,
									seq = 1,
									op = "create",
									timestamp = 1000,
									task = {
										id = "T-1",
										seq = 1,
										title = "Restored task",
										status = "pending",
										priority = "medium",
										blocked_by = {},
										revision = 1,
										notes = {},
										created_at_ms = 1000,
										updated_at_ms = 1000,
									},
								},
							},
						}
					end,
					add_record = function()
						return { durable = true }
					end,
				},
			})
			restored_parent.restore()
			expect.truthy(mare.fs.exists(recheck_dir .. "/team/res-sess.json"))

			local orig_mode2 = mare.mode
			mare.mode = "child"
			local res_child = store_mod.create(strict_ctx, { shared_file = true, session_id = "res-sess" }, {
				session = {
					info = function()
						return { session_id = "c-vm", session_epoch = "g1", ephemeral = true, readonly = false }
					end,
				},
			})
			local ct2 = res_child.create({ title = "Child second" })
			expect.truthy(ct2)
			expect.eq(ct2.id, "T-2")

			-- --no-session ephemeral child with NO session_id never reads/mutates saved session board
			local eph_child = store_mod.create(strict_ctx, { shared_file = true }, {
				session = {
					info = function()
						return { session_id = "eph-c", session_epoch = "g1", ephemeral = true, readonly = false }
					end,
				},
			})
			expect.eq(#eph_child.list().tasks, 0)

			-- Non-workflow child discovers parent session via ctx.session:get without cfg.session_id, mare.args, or direct JSONL reads
			local child_transcript = recheck_dir .. "/child-transcript.jsonl"
			-- Ephemeral child with path must still stay isolated
			local orig_args = mare.args
			mare.args = {
				no_session = false,
				recorded_session_path = child_transcript,
			}
			local eph_with_path = store_mod.create(strict_ctx, { shared_file = true }, {
				session = {
					info = function()
						return {
							session_id = "eph-c-path",
							session_epoch = "g1",
							path = child_transcript,
							ephemeral = true,
							readonly = false,
						}
					end,
					get = function()
						error("ephemeral child must not query parent session metadata")
					end,
				},
			})
			eph_with_path.restore()
			expect.eq(#eph_with_path.list().tasks, 0)

			-- Recorded child resolves parent via ctx.session:get(info.session_id) without reading transcript files directly
			mare.args = {}
			local get_calls = 0
			local subagent_child = store_mod.create(strict_ctx, { shared_file = true }, {
				session = {
					info = function()
						return {
							session_id = "c-subagent",
							session_epoch = "g1",
							path = child_transcript,
							readonly = false,
						}
					end,
					get = function(_, selector)
						get_calls = get_calls + 1
						expect.eq(selector, "c-subagent")
						return { session_id = "c-subagent", parent_session_id = "res-sess" }
					end,
				},
			})
			subagent_child.restore()
			local sub_tasks = subagent_child.list().tasks
			expect.eq(#sub_tasks, 2)
			expect.eq(get_calls, 1)
			local ct3 = subagent_child.create({ title = "Child third via session:get" })
			expect.truthy(ct3)
			expect.eq(ct3.id, "T-3")
			expect.eq(get_calls, 1)
			mare.args = orig_args

			mare.mode = orig_mode2
			expect.eq(#restored_parent.list().tasks, 3)

			-- Journal failure after mirror write rolls back mirror cleanly
			local fail_next = true
			local rb_store = store_mod.create(strict_ctx, { shared_file = true }, {
				session = {
					info = function()
						return { session_id = "rb-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						if fail_next then
							error("disk full", 0)
						end
						return { durable = true }
					end,
				},
			})
			local rb1, _, rb_code = rb_store.create({ title = "Should rollback" })
			expect.eq(rb1, nil)
			expect.eq(rb_code, "persist_failed")
			expect.eq(#rb_store.list().tasks, 0)
			fail_next = false
			local rb2 = rb_store.create({ title = "Retry succeeds as T-1" })
			expect.truthy(rb2)
			expect.eq(rb2.id, "T-1")

			-- on_change runs outside lock and can call store.list() safely
			local change_saw = nil
			local oc_store
			oc_store = store_mod.create(strict_ctx, { shared_file = true }, {
				session = {
					info = function()
						return { session_id = "oc-sess", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						return { durable = true }
					end,
				},
			}, function()
				change_saw = #oc_store.list().tasks
			end)
			oc_store.create({ title = "Hook outside lock" })
			expect.eq(change_saw, 1)

			-- Child named "main" never releases main's task; subagent_id releases child's task
			local t_main = tools.team_create.execute({ title = "Main task" })
			local t_child = tools.team_create.execute({ title = "Sub task" })
			tools.team_claim.execute({ id = t_main.details.id, owner = "main" })
			tools.team_claim.execute({ id = t_child.details.id, owner = "sub-canon-1" })
			events["subagent/completed"]({
				subagent_id = "sub-canon-1",
				name = "main",
				parent_session_id = "sess-team",
				parent_session_epoch = "epoch-1",
			})
			local after_rel = tools.team_list.execute({}).details.tasks
			local by_id = {}
			for _, tk in ipairs(after_rel) do
				by_id[tk.id] = tk
			end
			expect.eq(by_id[t_main.details.id].status, "in_progress")
			expect.eq(by_id[t_main.details.id].owner, "main")
			expect.eq(by_id[t_child.details.id].status, "pending")
			expect.eq(by_id[t_child.details.id].owner, nil)

			-- team_update blocks transition out of cancelled/completed without force
			local t_can = tools.team_create.execute({ title = "Terminal guard" })
			tools.team_update.execute({ id = t_can.details.id, status = "cancelled" })
			local reopen_err = tools.team_update.execute({ id = t_can.details.id, status = "in_progress" })
			expect.truthy(reopen_err.is_error)
			expect.eq(reopen_err.error_code, "team.invalid_state")
			local reopen_forced = tools.team_update.execute({
				id = t_can.details.id,
				status = "in_progress",
				owner = "alice",
				force = true,
			})
			expect.falsy(reopen_forced.is_error)

			-- Clear fallback check in team/view.lua
			local view_tasks = {
				{
					id = "T-LIVE",
					title = "Vanishing",
					status = "pending",
					priority = "medium",
					blocked_by = {},
					unresolved_blockers = {},
					ready = true,
					blocked = false,
					revision = 1,
					notes = {},
				},
			}
			local stale_view = view_mod.build_inspector({
				list = function()
					return {
						tasks = view_tasks,
						counts = {
							total = #view_tasks,
							pending = #view_tasks,
							in_progress = 0,
							ready = #view_tasks,
							blocked = 0,
							completed = 0,
							cancelled = 0,
						},
					}
				end,
			})
			view_tasks = {}
			local missing_prev = mare.json.encode(stale_view.on_highlight(1, 1))
			expect.match(missing_prev, "no longer on the board")

			mare.paths.state = orig_state_path
		end
	)

	it(
		"fails closed on corrupt/mismatched disk, bounds ops on clear, enforces 0600, honors readonly restore, and fixes team contracts",
		function()
			local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
			support_mod.preload_modules("team", { "team.store" })
			local store_mod = require("team.store")
			local plugin = dofile("plugins/team/init.lua")
			expect.eq(plugin.contracts.team.methods.create.result ~= plugin.contracts.team.methods.list.result, true)
			expect.eq(plugin.contracts.team.methods.complete.result ~= plugin.contracts.team.methods.clear.result, true)
			expect.eq(plugin.contracts.team.methods.create.lua.options, "{ cancel?: mare.Token }?")

			local files = {}
			local modes = {}
			local sess = { session_id = "sess-safe", ephemeral = false, readonly = false }
			local mem_ctx = {
				session = {
					info = function()
						return sess
					end,
					add_record = function()
						return { durable = true }
					end,
					entries = function()
						return {}
					end,
				},
				fs = {
					stat = function(_, p)
						return files[p] and { size = #files[p] } or nil, files[p] and nil or "not_found"
					end,
					read = function(_, p)
						if not files[p] then
							return nil, "not_found"
						end
						return files[p]
					end,
					write = function(_, p, data, opts)
						files[p] = data
						modes[p] = opts and opts.mode or nil
						return true
					end,
					mkdir_p = function()
						return true
					end,
				},
				on = function() end,
				effect = function() end,
				emit = function() end,
				log = function() end,
				spawn = function(_, fn)
					mare.task.spawn(fn)
				end,
				agent = { notify = function() end },
				tools = { register = function() end },
				ui = { register_widget = function() end },
				provide = function() end,
				after = function()
					return { cancel = function() end }
				end,
			}

			local orig_state_path = mare.paths.state
			local orig_read, orig_write, orig_mkdir, orig_exists =
				mare.fs.read, mare.fs.write, mare.fs.mkdir, mare.fs.exists
			local write_count = 0
			local _restore_fs <close> = setmetatable({}, {
				__close = function()
					mare.fs.read = orig_read
					mare.fs.write = orig_write
					mare.fs.mkdir = orig_mkdir
					mare.fs.exists = orig_exists
					mare.paths.state = orig_state_path
				end,
			})
			local tmp_team_dir = orig_state_path .. "/team-p1-safety-" .. mare.crypto.random_hex(4)
			orig_mkdir(tmp_team_dir)
			mare.paths.state = tmp_team_dir
			mare.fs.mkdir = function(d)
				return orig_mkdir(d)
			end
			mare.fs.exists = function(p)
				return files[p] ~= nil
			end
			mare.fs.read = function(p)
				if not files[p] then
					return nil, "not_found", "not_found"
				end
				return files[p]
			end
			mare.fs.write = function(p, data, opts)
				write_count = write_count + 1
				files[p] = data
				modes[p] = opts and opts.mode or nil
				return true
			end
			local s = store_mod.create(
				mem_ctx,
				{ max_tasks = 50, default_lease_ms = 60000 },
				{ session = mem_ctx.session }
			)
			local ok_t, err_t = s.create({ title = "Write 0600" })
			expect.truthy(ok_t)
			expect.eq(err_t, nil)
			local path = tmp_team_dir .. "/team/sess-safe.json"
			expect.eq(modes[path], 384)

			-- Clear bounds ops to <= 256 (exact 1 clear marker) and keeps monotonic IDs across clear
			for i = 1, 30 do
				s.create({ title = "Task " .. i })
			end
			local clr, clr_err = s.clear()
			expect.truthy(clr)
			expect.eq(clr_err, nil)
			local persisted = mare.json.decode(files[path])
			expect.eq(#persisted.ops, 1)
			expect.eq(persisted.ops[1].op, "clear")

			-- Corrupt JSON on disk fails closed and does NOT overwrite file
			local saved_corrupt = "{broken json"
			files[path] = saved_corrupt
			local r_corrupt, _, code_corrupt = s.create({ title = "Should fail closed" })
			expect.eq(r_corrupt, nil)
			expect.eq(code_corrupt, "persist_failed")
			expect.eq(files[path], saved_corrupt)

			-- Session mismatch on disk fails closed and does NOT overwrite file
			files[path] =
				mare.json.encode({ version = 1, session_id = "other-sess", next_id = 5, tasks = {}, ops = {} })
			local wrong_snap = files[path]
			local r_mis, _, code_mis = s.create({ title = "Mismatch" })
			expect.eq(r_mis, nil)
			expect.eq(code_mis, "persist_failed")
			expect.eq(files[path], wrong_snap)

			-- Readonly restore reads persisted disk state without mutating disk or acquiring write lock
			files[path] = persisted and mare.json.encode(persisted) or ""
			local before_ro_writes = write_count
			sess.readonly = true
			local rr_ok, rr_err = s.restore()
			expect.truthy(rr_ok)
			expect.eq(rr_err, nil)
			expect.eq(write_count, before_ro_writes)
			sess.readonly = false

			-- Contract cancel token forwards from services.team.create(..., { cancel = tok })
			local provided = nil
			local c_ctx = support_mod.adapt_mock({
				session = mem_ctx.session,
				fs = mem_ctx.fs,
				ui = mem_ctx.ui,
				agent = mem_ctx.agent,
				tools = mem_ctx.tools,
				on = function() end,
				get = function(_, name)
					return name == "session" and mem_ctx.session or nil
				end,
			}, true)
			c_ctx.spawn = function(_, fn)
				mare.task.spawn(fn)
			end
			c_ctx.after = function()
				return { cancel = function() end }
			end
			c_ctx.effect = function() end
			c_ctx.inject = function(_, _, fn)
				if type(fn) == "function" then
					fn({
						context = { section = function() end },
						ui = { widget = function() end },
						commands = { register = function() end },
					})
				end
			end
			c_ctx.provide = function(_, name, svc)
				if name == "team" then
					provided = svc
				end
			end
			plugin.apply(c_ctx, {})
			local tok = mare.task.token()
			tok:cancel()
			expect.error(function()
				provided:create(nil, { title = "Cancelled" }, { cancel = tok })
			end)

			mare.fs.read = orig_read
			mare.fs.write = orig_write
			mare.fs.mkdir = orig_mkdir
			mare.paths.state = orig_state_path
		end
	)

	it("uses cached_snapshot in view.context_text and applies updated_at_ms without rec.timestamp", function()
		local list_called = false
		local cached_opts = nil
		local fake_store = {
			list = function()
				list_called = true
				return { tasks = {} }
			end,
			cached_snapshot = function(opts)
				cached_opts = opts
				return {
					tasks = {
						{
							id = "T-1",
							title = "Cached item",
							status = "pending",
							ready = true,
							unresolved_blockers = {},
							revision = 1,
						},
					},
				}
			end,
		}
		local out = view_mod.context_text(fake_store)
		expect.eq(list_called, false)
		expect.eq(cached_opts.include_completed, false)
		expect.truthy(out:find("Cached item", 1, true))

		local board = board_mod.new_board()
		local create_rec =
			assert(board_mod.create(board, { title = "Track timestamps" }, 100, { default_lease_ms = 5000 }))
		local claim_rec =
			assert(board_mod.claim(board, { id = create_rec.task.id, owner = "a1" }, 200, { default_lease_ms = 5000 }))
		local rel_rec = assert(board_mod.release_owner(board, "a1", 300))
		local comp_rec = assert(board_mod.complete(board, { id = create_rec.task.id }, 400))
		expect.eq(claim_rec.updated_at_ms, 200)
		expect.eq(rel_rec.updated_at_ms, 300)
		expect.eq(comp_rec.updated_at_ms, 400)

		local replayed = assert(board_mod.replay({
			create_rec,
			{
				version = 1,
				seq = 2,
				op = "claim",
				id = create_rec.task.id,
				owner = "a1",
				lease_expires_at_ms = 5200,
				revision = 2,
				updated_at_ms = 250,
			},
			{
				version = 1,
				seq = 3,
				op = "release_batch",
				releases = { { id = create_rec.task.id, revision = 3, notes = {} } },
				updated_at_ms = 350,
			},
			{
				version = 1,
				seq = 4,
				op = "complete",
				id = create_rec.task.id,
				completed_at_ms = 450,
				updated_at_ms = 450,
				revision = 4,
				notes = {},
			},
		}))
		expect.eq(replayed.tasks[create_rec.task.id].updated_at_ms, 450)
		expect.eq(replayed.tasks[create_rec.task.id].completed_at_ms, 450)
	end)

	it("rejects unrepresentable or overflowing team lease durations and aligns schema bounds", function()
		expect.eq(team_plugin.config_schema.default_lease_ms.min, 1000)
		expect.eq(team_plugin.config_schema.default_lease_ms.max, 9007199254740991)

		local board = board_mod.new_board()
		local _, maxint_err, maxint_code = board_mod.create(
			board,
			{ title = "Overflow", owner = "a1", lease_ms = math.maxinteger },
			1700000000000,
			{}
		)
		expect.eq(maxint_code, "team.invalid_task")
		expect.truthy(maxint_err)

		local _, float_err, float_code = board_mod.create(
			board,
			{ title = "Huge float", owner = "a1", lease_ms = 1e20 },
			1700000000000,
			{}
		)
		expect.eq(float_code, "team.invalid_task")
		expect.truthy(float_err)

		local _, exp_err, exp_code = board_mod.create(
			board,
			{ title = "Unrepresentable expiry", owner = "a1", lease_ms = 9007199254740991 },
			1700000000000,
			{}
		)
		expect.eq(exp_code, "team.invalid_task")
		expect.truthy(exp_err)

		-- Exact boundary 9007199254740991 - now is representable
		local ok_rec = assert(
			board_mod.create(
				board,
				{ title = "Exact boundary", owner = "a1", lease_ms = 9007199254740991 - 1700000000000 },
				1700000000000,
				{}
			)
		)
		expect.eq(ok_rec.task.lease_expires_at_ms, 9007199254740991)

		-- Claim and update also reject overflowing lease_ms
		local _, claim_err, claim_code = board_mod.claim(
			board,
			{ id = ok_rec.task.id, owner = "a2", force = true, lease_ms = math.maxinteger },
			1700000000001,
			{}
		)
		expect.eq(claim_code, "team.invalid_task")
		expect.truthy(claim_err)

		local _, upd_err, upd_code = board_mod.update(
			board,
			{ id = ok_rec.task.id, owner = "a1", renew_lease = true, lease_ms = 9007199254740991 },
			1700000000001,
			{}
		)
		expect.eq(upd_code, "team.invalid_task")
		expect.truthy(upd_err)
	end)

	it("registers tool schemas without unsupported bound keywords so mare.schema.compile succeeds", function()
		local forbidden = { minimum = true, maximum = true, minLength = true, maxLength = true }
		local function walk(node, path)
			if type(node) ~= "table" then
				return
			end
			for k, v in pairs(node) do
				expect.falsy(forbidden[k], "unexpected schema keyword " .. tostring(k) .. " at " .. path)
				walk(v, path .. "." .. tostring(k))
			end
		end

		for name, def in pairs(tools) do
			expect.truthy(type(def.parameters) == "table", name .. " parameters must be a table")
			walk(def.parameters, name)
			if mare.schema and type(mare.schema.compile) == "function" then
				local ok_compile, compiled = pcall(mare.schema.compile, def.parameters)
				expect.truthy(ok_compile, name .. " schema failed to compile: " .. tostring(compiled))
			end
		end
	end)

	it("reuses loaded snapshot during preview navigation and refreshes on revision or lease changes", function()
		local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
		support_mod.preload_modules("team", { "team.store", "team.view" })
		local store_mod = require("team.store")

		local orig_state_path = mare.paths.state
		local orig_lock_file = mare.lock.file
		local tmp_dir = orig_state_path .. "/team-nav-cache-" .. mare.crypto.random_hex(4)
		mare.fs.mkdir(tmp_dir)
		local lock_calls = 0
		local _cleanup <close> = setmetatable({}, {
			__close = function()
				mare.lock.file = orig_lock_file
				mare.paths.state = orig_state_path
				mare.fs.remove(tmp_dir, true)
			end,
		})
		mare.paths.state = tmp_dir
		mare.lock.file = function(...)
			lock_calls = lock_calls + 1
			return orig_lock_file(...)
		end

		local sess = { session_id = "nav-sess", session_epoch = "g1", ephemeral = false, readonly = false }
		local nav_ctx = {
			session = {
				info = function()
					return sess
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			on = function() end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local nav_store = store_mod.create(nav_ctx, { shared_file = true, default_lease_ms = 5000 }, {
			session = nav_ctx.session,
		})
		nav_store.create({ title = "Alpha task" })
		nav_store.create({ title = "Leased task", owner = "alice", lease_ms = 1000 })
		nav_store.create({ title = "Gamma task" })

		local list_calls, cached_calls = 0, 0
		local orig_list = nav_store.list
		local orig_cached = nav_store.cached_snapshot
		nav_store.list = function(...)
			list_calls = list_calls + 1
			return orig_list(...)
		end
		nav_store.cached_snapshot = function(...)
			cached_calls = cached_calls + 1
			return orig_cached(...)
		end

		lock_calls = 0
		local insp = view_mod.build_inspector(nav_store)
		expect.eq(list_calls, 1)
		expect.eq(lock_calls, 1)

		-- Navigating across tasks reuses loaded snapshot with zero store.list() or file locks.
		local p1 = mare.json.encode(insp.on_highlight(1, 1))
		local p2 = mare.json.encode(insp.on_highlight(2, 1))
		local p3 = mare.json.encode(insp.on_highlight(3, 1))
		local p1_again = mare.json.encode(insp.on_highlight(1, 1))
		expect.match(p1, "Alpha task")
		expect.match(p2, "Leased task")
		expect.match(p2, "in_progress")
		expect.match(p3, "Gamma task")
		expect.match(p1_again, "Alpha task")
		expect.eq(list_calls, 1)
		expect.eq(lock_calls, 1)

		-- Cross-VM / shared mirror update triggers a refresh on the next preview.
		local peer_orig_mode = mare.mode
		mare.mode = "child"
		local peer_store = store_mod.create(nav_ctx, { shared_file = true, session_id = "nav-sess" }, {
			session = {
				info = function()
					return { session_id = "peer-vm", session_epoch = "g1", ephemeral = true, readonly = false }
				end,
			},
		})
		peer_store.restore()
		peer_store.update({ id = "T-1", note = "peer note update" })
		mare.mode = peer_orig_mode

		local lock_before_peer = lock_calls
		local list_before_peer = list_calls
		local p1_updated = mare.json.encode(insp.on_highlight(1, 1))
		expect.match(p1_updated, "peer note update")
		expect.eq(list_calls, list_before_peer + 1)
		expect.eq(lock_calls, lock_before_peer + 1)

		-- Advancing past lease expiry refreshes lease staleness without acquiring the file lock.
		fake_now = fake_now + 1500
		local cached_before_exp = cached_calls
		local lock_before_exp = lock_calls
		local p2_expired = mare.json.encode(insp.on_highlight(2, 1))
		expect.match(p2_expired, "stale lease")
		expect.match(p2_expired, "expired")
		expect.eq(lock_calls, lock_before_exp)
		expect.eq(cached_calls, cached_before_exp + 1)

		-- Subsequent highlight on the now-stale task reuses the refreshed snapshot.
		insp.on_highlight(2, 1)
		expect.eq(cached_calls, cached_before_exp + 1)
		expect.eq(lock_calls, lock_before_exp)
	end)

	it("refreshes inspector preview across session restore when shared_file is false and boards match 1:1", function()
		local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
		support_mod.preload_modules("team", { "team.store", "team.view" })
		local store_mod = require("team.store")

		local orig_state_path = mare.paths.state
		local tmp_dir = orig_state_path .. "/team-restore-stamp-" .. mare.crypto.random_hex(4)
		mare.fs.mkdir(tmp_dir)
		local _cleanup <close> = setmetatable({}, {
			__close = function()
				mare.paths.state = orig_state_path
				mare.fs.remove(tmp_dir, true)
			end,
		})
		mare.paths.state = tmp_dir

		local active_id = "sess-a"
		local journals = { ["sess-a"] = {}, ["sess-b"] = {} }
		local r_ctx = {
			session = {
				info = function()
					return { session_id = active_id, session_epoch = "g1", ephemeral = false, readonly = false }
				end,
				list_records = function(_, kind)
					if kind ~= "team/task" then
						return { data = {} }
					end
					return { data = journals[active_id] }
				end,
				add_record = function(_, kind, payload)
					if kind == "team/task" then
						local list = journals[active_id]
						list[#list + 1] = mare.json.decode(mare.json.encode(payload))
					end
					return { durable = true }
				end,
			},
			on = function() end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}

		local st = store_mod.create(r_ctx, { shared_file = false, default_lease_ms = 5000 }, {
			session = r_ctx.session,
		})
		st.restore()
		st.create({ title = "Task in Session A" })
		active_id = "sess-b"
		st.restore()
		st.create({ title = "Task in Session B" })

		-- Switch back to Session A (board_gen=1, journal_seq=1) and open inspector.
		active_id = "sess-a"
		st.restore()
		local insp = view_mod.build_inspector(st)
		expect.match(mare.json.encode(insp.on_highlight(1, 1)), "Task in Session A")

		-- Switch to Session B (also board_gen=1, journal_seq=1); on_highlight must refresh via restore_seq.
		active_id = "sess-b"
		st.restore()
		expect.match(mare.json.encode(insp.on_highlight(1, 1)), "Task in Session B")

		-- Absent shared mirror files on distinct sessions produce distinct disk stamps.
		local st_shared = store_mod.create(r_ctx, { shared_file = true, default_lease_ms = 5000 }, {
			session = r_ctx.session,
		})
		active_id = "sess-a"
		local _, disk_a = st_shared.snapshot_stamp()
		active_id = "sess-b"
		local _, disk_b = st_shared.snapshot_stamp()
		expect.match(disk_a, "^missing:")
		expect.match(disk_b, "^missing:")
		expect.truthy(disk_a ~= disk_b)
	end)

	it("captures disk stamp inside list lock and retries after transient lock failures", function()
		local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
		support_mod.preload_modules("team", { "team.store", "team.view" })
		local store_mod = require("team.store")

		local orig_state_path = mare.paths.state
		local orig_lock_file = mare.lock.file
		local orig_mode = mare.mode
		local tmp_dir = orig_state_path .. "/team-lock-stamp-" .. mare.crypto.random_hex(4)
		mare.fs.mkdir(tmp_dir)
		local _cleanup <close> = setmetatable({}, {
			__close = function()
				mare.lock.file = orig_lock_file
				mare.paths.state = orig_state_path
				mare.mode = orig_mode
				mare.fs.remove(tmp_dir, true)
			end,
		})
		mare.paths.state = tmp_dir

		local sess = { session_id = "lock-race-sess", session_epoch = "g1", ephemeral = false, readonly = false }
		local l_ctx = {
			session = {
				info = function()
					return sess
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			on = function() end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local st = store_mod.create(l_ctx, { shared_file = true, default_lease_ms = 5000 }, {
			session = l_ctx.session,
		})
		st.create({ title = "Race task" })

		local peer = store_mod.create(l_ctx, { shared_file = true, session_id = "lock-race-sess" }, {
			session = {
				info = function()
					return { session_id = "peer-vm", session_epoch = "g1", ephemeral = true, readonly = false }
				end,
			},
		})
		mare.mode = "child"
		peer.restore()
		mare.mode = orig_mode

		-- (a) Peer writes revision 2 right inside guard.release() of build_inspector's store.list().
		local hook_armed = true
		mare.lock.file = function(path, opts)
			local guard = orig_lock_file(path, opts)
			if not hook_armed then
				return guard
			end
			return {
				release = function()
					guard:release()
					if hook_armed then
						hook_armed = false
						local saved_lock = mare.lock.file
						mare.lock.file = orig_lock_file
						mare.mode = "child"
						peer.update({ id = "T-1", note = "race rev 2" })
						mare.mode = orig_mode
						mare.lock.file = saved_lock
					end
				end,
			}
		end

		local insp_race = view_mod.build_inspector(st)
		-- Must observe rev 2 on the next highlight rather than freezing at rev 1.
		expect.match(mare.json.encode(insp_race.on_highlight(1, 1)), "race rev 2")
		expect.falsy(hook_armed)

		-- (b) Transient mare.lock.file failure during build_inspector leaves loaded_disk_stamp unset and retries on recovery.
		mare.lock.file = orig_lock_file
		mare.mode = "child"
		peer.update({ id = "T-1", note = "peer rev 3 after lock recovery" })
		mare.mode = orig_mode

		mare.lock.file = function()
			error("transient lock busy")
		end
		local insp_retry = view_mod.build_inspector(st)
		expect.truthy(insp_retry)

		local lock_calls = 0
		mare.lock.file = function(path, opts)
			lock_calls = lock_calls + 1
			return orig_lock_file(path, opts)
		end
		expect.match(mare.json.encode(insp_retry.on_highlight(1, 1)), "peer rev 3 after lock recovery")
		expect.eq(lock_calls, 1)

		-- Subsequent highlight reuses the recovered snapshot without acquiring the lock again.
		expect.match(mare.json.encode(insp_retry.on_highlight(1, 1)), "peer rev 3 after lock recovery")
		expect.eq(lock_calls, 1)
	end)

	it(
		"retains unacknowledged child mutations past 256 mirror cap and preserves state on journal/mirror restore errors",
		function()
			local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
			support_mod.preload_modules("team", { "team.journal", "team.board", "team.store" })
			local store_mod = require("team.store")

			local orig_state_path = mare.paths.state
			local orig_mode = mare.mode
			local orig_read, orig_write, orig_mkdir, orig_exists, orig_remove =
				mare.fs.read, mare.fs.write, mare.fs.mkdir, mare.fs.exists, mare.fs.remove
			local orig_log = mare.log
			local files, journal_records, logs = {}, {}, {}
			local fail_list_records = false
			local _cleanup <close> = setmetatable({}, {
				__close = function()
					mare.paths.state = orig_state_path
					mare.mode = orig_mode
					mare.fs.read = orig_read
					mare.fs.write = orig_write
					mare.fs.mkdir = orig_mkdir
					mare.fs.exists = orig_exists
					mare.fs.remove = orig_remove
					mare.log = orig_log
				end,
			})

			local tmp_dir = orig_state_path .. "/team-durability-" .. mare.crypto.random_hex(4)
			mare.paths.state = tmp_dir
			mare.fs.mkdir = function()
				return true
			end
			mare.fs.exists = function(p)
				return files[p] ~= nil
			end
			mare.fs.read = function(p)
				if not files[p] then
					return nil, "not_found", "not_found"
				end
				return files[p]
			end
			mare.fs.write = function(p, data)
				files[p] = data
				return true
			end
			mare.fs.remove = function(p)
				files[p] = nil
				return true
			end
			mare.log = function(level, msg)
				logs[#logs + 1] = { level = level, msg = msg }
			end

			local sess_info = { session_id = "sess-dur", session_epoch = "ep-1", ephemeral = false, readonly = false }
			local sess_svc = {
				info = function()
					return sess_info
				end,
				identity = function()
					return "owner:" .. tostring(sess_info.session_id) .. ":" .. tostring(sess_info.session_epoch)
				end,
				add_record = function(self, _, rec, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					journal_records[#journal_records + 1] = mare.json.decode(mare.json.encode(rec))
					return { durable = true }
				end,
				list_records = function(self, _, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden"
					)
					if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if fail_list_records then
						return nil, "journal read unavailable"
					end
					return { data = journal_records }
				end,
			}
			local mock_ctx = {
				session = sess_svc,
				on = function() end,
				effect = function() end,
				emit = function() end,
				log = function() end,
				spawn = function(_, fn)
					mare.task.spawn(fn)
				end,
			}

			-- 1. Issue #38: child performs > 256 mutations before parent acknowledges them.
			mare.mode = "child"
			local child_store = store_mod.create(
				mock_ctx,
				{ shared_file = true, session_id = "sess-dur", default_lease_ms = 5000 },
				{ session = sess_svc }
			)
			for i = 1, 270 do
				local created = assert(child_store.create({ title = "Child task " .. i }))
				expect.eq(created.id, "T-" .. i)
			end
			local mirror_path = tmp_dir .. "/team/sess-dur.json"
			local mirror_doc = mare.json.decode(files[mirror_path])
			expect.eq(#mirror_doc.ops, 270)

			-- Parent restores/reconciles, flushing all 270 child mutations to parent session journal.
			mare.mode = "tui"
			local parent_store = store_mod.create(
				mock_ctx,
				{ shared_file = true, default_lease_ms = 5000 },
				{ session = sess_svc }
			)
			local ok_p, err_p = parent_store.restore()
			expect.eq(err_p, nil)
			expect.truthy(ok_p)
			expect.eq(#journal_records, 270)
			expect.eq(#parent_store.list().tasks, 270)

			-- Subsequent parent mutation trims acknowledged mirror ops down to cap while keeping journal intact.
			local t271 = assert(parent_store.create({ title = "Parent task 271" }))
			expect.eq(t271.id, "T-271")
			expect.eq(#journal_records, 271)
			local trimmed_doc = mare.json.decode(files[mirror_path])
			expect.eq(#trimmed_doc.ops <= 256, true)

			-- Removing mirror and resuming from parent journal reconstructs complete committed state.
			files[mirror_path] = nil
			local resumed_store = store_mod.create(
				mock_ctx,
				{ shared_file = true, default_lease_ms = 5000 },
				{ session = sess_svc }
			)
			local ok_res, err_res = resumed_store.restore()
			expect.eq(err_res, nil)
			expect.truthy(ok_res)
			local resumed_list = resumed_store.list()
			expect.eq(#resumed_list.tasks, 271)
			expect.eq(resumed_list.tasks[1].title, "Child task 1")
			expect.eq(resumed_list.tasks[271].title, "Parent task 271")

			-- 2. Issue #39: all_records error on same session surfaces fault and preserves prior confirmed state.
			fail_list_records = true
			local ok_fail_j, err_fail_j = resumed_store.restore()
			expect.falsy(ok_fail_j)
			expect.truthy(err_fail_j)
			expect.truthy(resumed_store.fault)
			expect.eq(#resumed_store.list().tasks, 271)
			local blocked_create, _, blocked_code = resumed_store.create({ title = "Blocked during fault" })
			expect.eq(blocked_create, nil)
			expect.eq(blocked_code, "persist_failed")
			fail_list_records = false
			expect.truthy(resumed_store.restore())
			expect.eq(resumed_store.fault, nil)

			-- 3. Issue #39: corrupt mirror op fails closed on restore, list, and mutate without wiping journal state.
			local seeded_doc = mare.json.decode(files[mirror_path])
			seeded_doc.ops[#seeded_doc.ops + 1] = { version = 1, seq = 999, op = "bogus_corrupt_op" }
			files[mirror_path] = mare.json.encode(seeded_doc)
			local ok_corrupt_m, err_corrupt_m = resumed_store.restore()
			expect.falsy(ok_corrupt_m)
			expect.truthy(err_corrupt_m)
			expect.truthy(resumed_store.fault)
			expect.eq(#resumed_store.list().tasks, 271)
			local mut_corrupt, _, mut_code = resumed_store.create({ title = "Blocked corrupt mirror" })
			expect.eq(mut_corrupt, nil)
			expect.eq(mut_code, "persist_failed")
		end
	)

	it(
		"preserves child-originated board state on mirror fault, validates all mirror ops/snapshots, and keeps unack ops across child clear",
		function()
			local support_mod = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
			support_mod.preload_modules("team", { "team.journal", "team.board", "team.store" })
			local store_mod = require("team.store")

			local orig_state_path = mare.paths.state
			local orig_mode = mare.mode
			local orig_read, orig_write, orig_mkdir, orig_exists, orig_remove =
				mare.fs.read, mare.fs.write, mare.fs.mkdir, mare.fs.exists, mare.fs.remove
			local orig_lock_file = mare.lock and mare.lock.file or nil
			local orig_log = mare.log
			local files, journal_records = {}, {}
			local fail_lock = false
			local fail_add_at = nil
			local _cleanup <close> = setmetatable({}, {
				__close = function()
					mare.paths.state = orig_state_path
					mare.mode = orig_mode
					mare.fs.read = orig_read
					mare.fs.write = orig_write
					mare.fs.mkdir = orig_mkdir
					mare.fs.exists = orig_exists
					mare.fs.remove = orig_remove
					if mare.lock then
						mare.lock.file = orig_lock_file
					end
					mare.log = orig_log
				end,
			})

			local tmp_dir = orig_state_path .. "/team-xval-" .. mare.crypto.random_hex(4)
			mare.paths.state = tmp_dir
			mare.fs.mkdir = function()
				return true
			end
			mare.fs.exists = function(p)
				return files[p] ~= nil
			end
			mare.fs.read = function(p)
				if not files[p] then
					return nil, "not_found", "not_found"
				end
				return files[p]
			end
			mare.fs.write = function(p, data)
				files[p] = data
				return true
			end
			mare.fs.remove = function(p)
				files[p] = nil
				return true
			end
			if mare.lock then
				mare.lock.file = function(path, opts)
					if fail_lock then
						return nil, "mirror lock denied"
					end
					return orig_lock_file(path, opts)
				end
			end
			mare.log = function() end

			local sess_info = { session_id = "sess-xval", session_epoch = "ep-1", ephemeral = false, readonly = false }
			local sess_svc = {
				info = function()
					return sess_info
				end,
				add_record = function(_, _, rec)
					if fail_add_at and rec.seq == fail_add_at then
						return nil, "injected journal write error"
					end
					journal_records[#journal_records + 1] = mare.json.decode(mare.json.encode(rec))
					return { durable = true }
				end,
				list_records = function()
					return { data = journal_records }
				end,
			}
			local mock_ctx = {
				session = sess_svc,
				on = function() end,
				effect = function() end,
				emit = function() end,
				log = function() end,
				spawn = function(_, fn)
					mare.task.spawn(fn)
				end,
			}

			-- P2-5: child clear retains prior unacknowledged ops so parent journal gets complete history.
			mare.mode = "child"
			local child = store_mod.create(
				mock_ctx,
				{ shared_file = true, session_id = "sess-xval", default_lease_ms = 5000 },
				{ session = sess_svc }
			)
			assert(child.create({ title = "Pre-clear 1" }))
			assert(child.create({ title = "Pre-clear 2" }))
			local cleared = assert(child.clear())
			expect.eq(cleared.cleared, 2)
			local mirror_path = tmp_dir .. "/team/sess-xval.json"
			local after_clear_doc = mare.json.decode(files[mirror_path])
			expect.eq(#after_clear_doc.ops, 3)

			-- Parent reconciles all 3 child ops (2 creates + clear) into parent journal without leaking global _.
			_G._ = nil
			mare.mode = "tui"
			local parent = store_mod.create(
				mock_ctx,
				{ shared_file = true, default_lease_ms = 5000 },
				{ session = sess_svc }
			)
			expect.truthy(parent.restore())
			expect.eq(#journal_records, 3)
			expect.eq(_G._, nil)

			-- P2-2: child creates T-3 & T-4; parent observes via readonly sync (`list`) so prev_board has T-3 & T-4,
			-- while journal only has up to seq 3 (`loaded_from_journal == true`).
			mare.mode = "child"
			assert(child.create({ title = "Child live 3" }))
			assert(child.create({ title = "Child live 4" }))
			mare.mode = "tui"
			expect.eq(#parent.list().tasks, 2)

			-- Inject lock failure (when available) and corrupt mirror op with seq <= doc.board.journal_seq (P2-3).
			if mare.lock then
				fail_lock = true
				local ok_lock_fail, err_lock_fail = parent.restore()
				expect.falsy(ok_lock_fail)
				expect.truthy(err_lock_fail)
				expect.truthy(parent.fault)
				expect.eq(#parent.list().tasks, 2)
				fail_lock = false
			end

			local bad_seq_doc = mare.json.decode(files[mirror_path])
			local saved_mirror = files[mirror_path]
			bad_seq_doc.ops[#bad_seq_doc.ops + 1] = { version = 1, seq = 1, op = "bogus_low_seq" }
			files[mirror_path] = mare.json.encode(bad_seq_doc)
			local ok_bad_op, err_bad_op = parent.restore()
			expect.falsy(ok_bad_op)
			expect.truthy(err_bad_op)
			expect.truthy(parent.fault)
			-- P2-2: child-originated tasks in prev_board survive mirror fault on same-session restore.
			expect.eq(#parent.list().tasks, 2)

			-- Malformed doc.board snapshot and invalid doc.journal_flushed_seq also fail closed.
			local bad_board_doc = mare.json.decode(saved_mirror)
			bad_board_doc.board.order = { 123 }
			files[mirror_path] = mare.json.encode(bad_board_doc)
			local ok_bad_board = parent.restore()
			expect.falsy(ok_bad_board)
			expect.eq(#parent.list().tasks, 2)

			local bad_flushed_doc = mare.json.decode(saved_mirror)
			bad_flushed_doc.journal_flushed_seq = "not-a-number"
			files[mirror_path] = mare.json.encode(bad_flushed_doc)
			local ok_bad_flushed = parent.restore()
			expect.falsy(ok_bad_flushed)
			expect.eq(#parent.list().tasks, 2)

			-- P2-3 strict snapshot & subfield op guards (never crash restore() or list()).
			local snapshot_mutations = {
				function(d)
					d.board.next_seq = nil
				end,
				function(d)
					d.board.tasks["T-3"].id = "wrong-id"
				end,
				function(d)
					d.board.tasks["T-3"].status = "bogus_status"
				end,
				function(d)
					d.board.tasks["T-3"].seq = "bad"
				end,
				function(d)
					d.board.tasks["T-3"].revision = "bad"
				end,
				function(d)
					d.board.tasks["T-3"].lease_expires_at_ms = "bad"
				end,
			}
			for _, mutate_doc in ipairs(snapshot_mutations) do
				local d = mare.json.decode(saved_mirror)
				mutate_doc(d)
				files[mirror_path] = mare.json.encode(d)
				local ok_s, err_s = parent.restore()
				expect.falsy(ok_s)
				expect.truthy(err_s)
				expect.truthy(parent.fault)
				expect.eq(#parent.list().tasks, 2)
			end

			local snapshot_bijection_mutations = {
				function(d)
					d.board.order[#d.board.order + 1] = "T-3"
				end,
				function(d)
					d.board.order[#d.board.order + 1] = "T-dangling"
				end,
				function(d)
					d.board.tasks["T-orphan"] = {
						id = "T-orphan",
						seq = 99,
						title = "Orphan",
						status = "pending",
						revision = 1,
					}
				end,
			}
			for _, mutate_bij in ipairs(snapshot_bijection_mutations) do
				local d = mare.json.decode(saved_mirror)
				mutate_bij(d)
				files[mirror_path] = mare.json.encode(d)
				local ok_bij, err_bij = parent.restore()
				expect.falsy(ok_bij)
				expect.truthy(tostring(err_bij):find("corrupt team mirror", 1, true))
				expect.truthy(parent.fault)
				expect.eq(#parent.list().tasks, 2)
			end

			local journal_before_bad_ops = #journal_records
			local bad_subfields = {
				{ version = 1, seq = 99, op = "create", task = { id = "T-bad-seq", title = "Bad seq", seq = "bad" } },
				{
					version = 1,
					seq = 99,
					op = "create",
					task = { id = "T-bad-notes", title = "Bad notes", notes = 123 },
				},
				{
					version = 1,
					seq = 1,
					op = "create",
					task = { id = "T-low-notes", title = "Low notes", notes = 123 },
				},
				{ version = 1, seq = 99, op = "create", task = { id = "T-empty-title", title = "" } },
				{
					version = 1,
					seq = 1,
					op = "create",
					task = { id = "T-bad-status", title = "Bad status", status = "bogus" },
				},
				{ version = 1, seq = 99, op = "claim", id = "T-missing" },
				{ version = 1, seq = 1, op = "claim", id = "T-missing", owner = "a1", lease_expires_at_ms = "bad" },
				{ version = 1, seq = 99, op = "update", snapshot = { status = "pending" } },
				{ version = 1, seq = 1, op = "update", id = "T-missing", snapshot = { status = "bogus" } },
				{ version = 1, seq = 99, op = "complete" },
				{ version = 1, seq = 1, op = "complete", id = "T-missing", notes = 123 },
				{ version = 1, seq = 99, op = "release" },
				{ version = 1, seq = 1, op = "release", id = "T-missing", notes = 123 },
				{ version = 1, seq = 99, op = "release_batch", releases = { 123 } },
				{ version = 1, seq = 1, op = "release_batch", releases = { { id = "" } } },
				{ version = 1, seq = 1, op = "release_batch", releases = { { id = "T-missing", notes = 123 } } },
				{ version = 1, seq = 99, op = "clear", next_seq = "bad" },
				{ version = 1, seq = 1, op = "clear", board_gen = "bad" },
			}
			for _, bad_op in ipairs(bad_subfields) do
				local d = mare.json.decode(saved_mirror)
				d.ops[#d.ops + 1] = bad_op
				files[mirror_path] = mare.json.encode(d)
				local ok_o, err_o = parent.restore()
				expect.falsy(ok_o)
				expect.truthy(err_o)
				expect.truthy(tostring(err_o):find("corrupt team mirror", 1, true))
				expect.truthy(parent.fault)
				expect.eq(#parent.list().tasks, 2)
				expect.eq(#journal_records, journal_before_bad_ops)
			end

			-- Partial flush preservation: op seq 4 flushes, op seq 5 fails; recovery does not duplicate seq 4.
			files[mirror_path] = saved_mirror
			fail_add_at = 5
			local ok_partial = parent.restore()
			expect.falsy(ok_partial)
			expect.truthy(parent.fault)
			expect.eq(#journal_records, 4)
			fail_add_at = nil
			expect.truthy(parent.restore())
			expect.eq(parent.fault, nil)
			expect.eq(#journal_records, 5)
			expect.eq(#parent.list().tasks, 2)

			-- P2-A: Stage-1 board_mod.replay rejects non-table input and corrupt journal subfields
			-- via stage1_err (setting S.fault and preserving same-session prev_board / clearing cross-session).
			local non_table_rep, non_table_err = board_mod.replay("not-a-table")
			expect.eq(non_table_rep, nil)
			expect.truthy(non_table_err)

			local saved_journal = {}
			for i, rec in ipairs(journal_records) do
				saved_journal[i] = rec
			end
			journal_records[#journal_records + 1] =
				{ version = 1, seq = 99, op = "create", task = { id = "T-j-bad", title = "Bad", seq = "bad" } }
			local ok_j1, err_j1 = parent.restore()
			expect.falsy(ok_j1)
			expect.truthy(err_j1)
			expect.truthy(parent.fault)
			expect.eq(#parent.list().tasks, 2)

			journal_records[#journal_records] =
				{ version = 1, seq = 99, op = "update", id = "T-3", snapshot = { status = "bogus" } }
			local ok_j2, err_j2 = parent.restore()
			expect.falsy(ok_j2)
			expect.truthy(err_j2)
			expect.truthy(parent.fault)
			expect.eq(#parent.list().tasks, 2)

			-- Switched session with corrupt Stage-1 journal clears stale state while faulting.
			sess_info = { session_id = "sess-xval-2", session_epoch = "ep-1", ephemeral = false, readonly = false }
			local ok_j_sw, err_j_sw = parent.restore()
			expect.falsy(ok_j_sw)
			expect.truthy(err_j_sw)
			expect.truthy(parent.fault)
			expect.eq(#parent.list().tasks, 0)

			-- Restore session 1 cleanly.
			journal_records = saved_journal
			sess_info = { session_id = "sess-xval", session_epoch = "ep-1", ephemeral = false, readonly = false }
			expect.truthy(parent.restore())
			expect.eq(parent.fault, nil)
			expect.eq(#parent.list().tasks, 2)
		end
	)

	it(
		"normalizes Lua file:line prefixes and stack tracebacks out of S.fault, run_tool, and service errors (#80)",
		function()
			local orig_list_records = records
			local bad_ctx_records = nil
			records = setmetatable({}, {
				__len = function()
					return #orig_list_records
				end,
				__ipairs = function()
					return ipairs(orig_list_records)
				end,
			})
			-- Replace session.list_records temporarily on a fresh store via team.apply
			local l_tools, l_events, l_provided = {}, {}, nil
			local l_ctx = {
				tools = {
					register = function(_, name, def)
						l_tools[name] = def
					end,
				},
				commands = { register = function() end },
				context = { invalidate = function() end, section = function() end },
				ui = { invalidate = function() end, widget = function() end },
				session = {
					info = function()
						return { session_id = "s-norm", session_epoch = "e-1", ephemeral = false, readonly = false }
					end,
					identity = function()
						return "owner:s-norm:e-1"
					end,
					list_records = function()
						error(
							"runtime error: plugins/team/lua/team/store.lua:740: store IO error\nstack traceback:\n\tfoo.lua:1"
						)
					end,
					add_record = function()
						error("plugins/team/lua/team/store.lua:388: write boom\nstack traceback:\n\tbar.lua:2")
					end,
				},
				provide = function(_, name, impl)
					if name == "team" then
						l_provided = impl
					end
				end,
				on = function(_, ev, fn)
					l_events[ev] = fn
				end,
				inject = function(_, _, fn)
					fn(_)
				end,
				emit = function() end,
			}
			l_ctx.inject = function(_, _, fn)
				fn(l_ctx)
			end
			team_plugin.apply(l_ctx, { shared_file = false, default_lease_ms = 5000 })
			l_events["session/loaded"]()

			local tool_err = l_tools.team_create.execute(
				{ title = "Fail while faulted" },
				{ cancel = mare.task.token() }
			)
			expect.truthy(tool_err.is_error)
			expect.eq(tool_err.content, "Failed to load team journal: store IO error")
			expect.falsy(tool_err.content:find("stack traceback", 1, true))
			expect.falsy(tool_err.content:find("store%.lua:", 1, true))

			local ok_svc, svc_err = pcall(l_provided.create, l_provided, nil, { title = "Svc fail" })
			expect.falsy(ok_svc)
			local svc_msg = tostring(svc_err)
			expect.match(svc_msg, "Failed to load team journal: store IO error")
			expect.falsy(svc_msg:find("stack traceback", 1, true))
			expect.falsy(svc_msg:find("store%.lua:", 1, true))
			expect.eq(bad_ctx_records, nil)
		end
	)

	-- Codex thread-store/src/local/delete_thread.rs:449 delete_thread_removes_active_and_archived_rollouts:
	-- deleting a session removes the data it alone owns, here its shared board mirror.
	it("removes only the deleted session's board mirror and creates nothing for sessions without one", function()
		local orig_state_path, orig_log = mare.paths.state, mare.log
		local tmp_dir = orig_state_path .. "/team-delete-" .. mare.crypto.random_hex(4)
		local warned = {}
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.paths.state, mare.log = orig_state_path, orig_log
			end,
		})
		mare.fs.mkdir(tmp_dir)
		mare.paths.state = tmp_dir
		mare.log = function(level, msg)
			if level == "warn" then
				warned[#warned + 1] = msg
			end
		end
		local store_mod = require("team.store")
		local function session_store(sid)
			return store_mod.create({}, { shared_file = true, default_lease_ms = 5000 }, {
				session = {
					info = function()
						return { session_id = sid, session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						return { durable = true }
					end,
				},
			})
		end
		for _, sid in ipairs({ "s1", "s2" }) do
			local _, err = session_store(sid).create({ title = "Task of " .. sid })
			expect.falsy(err)
		end
		local team = tmp_dir .. "/team/"
		expect.truthy(mare.fs.exists(team .. "s1.json"))
		expect.truthy(mare.fs.exists(team .. "s1.json.lock"))
		local s2_before = mare.fs.read(team .. "s2.json")

		events["session/deleted"]({ session_id = "s1" })
		expect.falsy(mare.fs.exists(team .. "s1.json"))
		expect.falsy(mare.fs.exists(team .. "s1.json.lock"))
		expect.eq(mare.fs.read(team .. "s2.json"), s2_before)

		-- a user who never used team has no <state>/team directory: nothing is created or logged
		local fresh = tmp_dir .. "/fresh-state"
		mare.fs.mkdir(fresh)
		mare.paths.state = fresh
		events["session/deleted"]({ session_id = "never-had-a-board" })
		expect.falsy(mare.fs.exists(fresh .. "/team"))
		expect.eq(#warned, 0)
	end)

	it("places the summary widget below-editor so notifications do not cover it (#87)", function()
		expect.eq(widgets.team.slot, "below-editor")
	end)

	it("renders team_* tool results cleanly and skips lock creation on unused sessions (#88)", function()
		-- 1. render() formats each team_* tool cleanly without raw pretty JSON dumps
		local sample_task = {
			id = "t-1",
			seq = 1,
			title = "Wire team renderer",
			description = "Avoid raw JSON in transcript",
			status = "in_progress",
			priority = "high",
			owner = "worker-1",
			ready = false,
			blocked = false,
			blocked_by = {},
			blocks = {},
			unresolved_blockers = {},
			revision = 2,
			notes = { { author = "worker-1", text = "started" } },
			result = "done cleanly",
		}
		local cases = {
			{
				tool = tools.team_create,
				args = { title = "Wire team renderer" },
				val = sample_task,
				needle = "Wire team renderer",
			},
			{ tool = tools.team_claim, args = { id = "t-1" }, val = sample_task, needle = "worker-1" },
			{ tool = tools.team_update, args = { id = "t-1" }, val = sample_task, needle = "Wire team renderer" },
			{
				tool = tools.team_complete,
				args = { id = "t-1" },
				val = { task = sample_task, unblocked = { "t-2" } },
				needle = "t-2",
			},
			{
				tool = tools.team_list,
				args = {},
				val = {
					tasks = { sample_task },
					counts = {
						total = 1,
						pending = 0,
						ready = 0,
						blocked = 0,
						in_progress = 1,
						completed = 0,
						cancelled = 0,
					},
				},
				needle = "Wire team renderer",
			},
		}
		for _, tc in ipairs(cases) do
			expect.eq(type(tc.tool.render), "function")
			local res = { content = mare.json.encode(tc.val, { pretty = true }), details = tc.val }
			local compact = mare.json.encode(tc.tool.render(tc.args, res, false))
			expect.truthy(compact:find(tc.needle, 1, true))
			expect.falsy(compact:find('"revision"', 1, true))
			local expanded = mare.json.encode(tc.tool.render(tc.args, res, true))
			expect.truthy(expanded:find(tc.needle, 1, true))
			expect.falsy(expanded:find('"revision"', 1, true))
			expect.eq(tc.tool.render(tc.args, { content = "boom", is_error = true }, false), nil)
		end

		-- 2. restore() does not create <state>/team/<id>.json.lock when session has no mirror file & no team records
		local store_mod = require("team.store")
		local orig_lock = mare.lock
		local orig_exists = mare.fs.exists
		local orig_mkdir = mare.fs.mkdir
		local lock_calls = 0
		local _restore_fs <close> = setmetatable({}, {
			__close = function()
				mare.lock = orig_lock
				mare.fs.exists = orig_exists
				mare.fs.mkdir = orig_mkdir
			end,
		})
		mare.lock = {
			file = function()
				lock_calls = lock_calls + 1
				return { release = function() end }
			end,
		}
		mare.fs.exists = function()
			return false
		end
		mare.fs.mkdir = function() end
		local st_unused = store_mod.create({}, { shared_file = true, default_lease_ms = 5000 }, {
			session = {
				info = function()
					return { session_id = "s-unused", session_epoch = "ep-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
			},
		})
		local ok_res = st_unused.restore()
		expect.truthy(ok_res)
		expect.eq(lock_calls, 0)
	end)

	it("enforces lease_ms >= 1000 and distinguishes stale tasks in /team status (#119)", function()
		team_plugin.apply({
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			commands = {
				register = function(_, name, def)
					commands[name] = def
				end,
			},
			context = { section = function() end, invalidate = function() end },
			ui = { widget = function() end, invalidate = function() end },
			session = {
				info = function()
					return session_info
				end,
				identity = function()
					return "owner:" .. tostring(session_info.session_id) .. ":" .. tostring(session_info.session_epoch)
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			provide = function() end,
			on = function() end,
			emit = function() end,
			effect = function() end,
		}, { default_lease_ms = 5000, release_on_agent_end = true, widget = true, shared_file = false })

		local created = tools.team_create.execute({ title = "Short lease" })
		expect.falsy(created.is_error)
		local tid = created.details.id

		local bad_claim = tools.team_claim.execute({ id = tid, lease_ms = 500 })
		expect.truthy(bad_claim.is_error)
		expect.truthy(bad_claim.content:find("1000", 1, true))

		local ok_claim = tools.team_claim.execute({ id = tid, lease_ms = 1000 })
		expect.falsy(ok_claim.is_error)

		fake_now = fake_now + 2000
		notices = {}
		commands.team.run("status")
		expect.eq(notices[#notices].msg, "Team: 1 total (0 active, 1 stale, 0 ready, 0 blocked, 0 completed)")
	end)

	it("labels live leases active and expired ones stale in widget and tool summaries (#193)", function()
		local counts = {
			total = 3,
			pending = 0,
			ready = 0,
			blocked = 0,
			in_progress = 2,
			active = 1,
			stale = 1,
			completed = 1,
			cancelled = 0,
		}
		local store = {
			list = function()
				return { counts = counts, tasks = {} }
			end,
		}
		local widget = mare.json.encode(view_mod.widget_node(store, 120, true))
		expect.truthy(widget:find("Team: 1 active · 1 stale · 0 ready", 1, true), widget)
		local listed = mare.json.encode(view_mod.render_tool("list", {}, { details = { counts = counts, tasks = {} } }))
		expect.truthy(listed:find("Team: 3 total · 1 active · 1 stale · 0 ready", 1, true), listed)
		counts.stale = 0
		local no_stale = mare.json.encode(view_mod.widget_node(store, 120, true))
		expect.truthy(no_stale:find("Team: 1 active · 0 ready", 1, true), no_stale)
	end)

	it("clears stale task.result on force=true reopen in live state and journal replay (#157)", function()
		local board_mod = require("team.board")
		local journal_mod = require("team.journal")
		local cfg = { default_lease_ms = 5000 }

		local function replay_records(recs)
			local replayed = board_mod.new_board()
			for _, rec in ipairs(recs) do
				-- Round-trip through JSON to mirror real persisted session journal storage.
				local wire = mare.json.decode(mare.json.encode(rec))
				local ok, err = journal_mod.apply_record(replayed, wire)
				expect.truthy(ok, err)
			end
			return replayed
		end

		local board = board_mod.new_board()
		local records = {}

		-- 1. Reopen completed -> pending (force=true), then re-complete without args.result.
		local rec1 = assert(board_mod.create(board, { title = "Task 1" }, 1000, cfg))
		local t1 = rec1.task
		records[#records + 1] = rec1
		local rec2 = assert(board_mod.complete(board, { id = t1.id, result = "stale-result-1" }, 1100))
		records[#records + 1] = rec2
		expect.eq(board.tasks[t1.id].result, "stale-result-1")

		-- Updating a still-completed task preserves result (including legacy records without snapshot.result).
		local rec_note = assert(board_mod.update(board, { id = t1.id, note = "still done" }, 1150, cfg))
		records[#records + 1] = rec_note
		expect.eq(board.tasks[t1.id].result, "stale-result-1")
		local legacy_note = mare.json.decode(mare.json.encode(rec_note))
		legacy_note.snapshot.result = nil
		local legacy_replayed = replay_records({ rec1, rec2, legacy_note })
		expect.eq(legacy_replayed.tasks[t1.id].result, "stale-result-1")

		-- Reopen to pending -> clears result both live and on journal replay.
		local rec3 = assert(board_mod.update(board, { id = t1.id, status = "pending", force = true }, 1200, cfg))
		records[#records + 1] = rec3
		expect.eq(board.tasks[t1.id].status, "pending")
		expect.eq(board.tasks[t1.id].result, nil)
		expect.eq(board_mod.task_view(board, board.tasks[t1.id], 1200).result, nil)
		local replayed_pending = replay_records(records)
		expect.eq(replayed_pending.tasks[t1.id].status, "pending")
		expect.eq(replayed_pending.tasks[t1.id].result, nil)

		-- Re-completing without result keeps result nil rather than reviving stale result.
		local rec4 = assert(board_mod.complete(board, { id = t1.id }, 1300))
		records[#records + 1] = rec4
		expect.eq(board.tasks[t1.id].result, nil)
		local replayed_recomplete = replay_records(records)
		expect.eq(replayed_recomplete.tasks[t1.id].result, nil)

		-- 2. Reopen completed -> in_progress (force=true) clears result both live and on journal replay.
		local r2_1 = assert(board_mod.create(board, { title = "Task 2" }, 2000, cfg))
		local t2 = r2_1.task
		records[#records + 1] = r2_1
		local r2_2 = assert(board_mod.complete(board, { id = t2.id, result = "stale-result-2" }, 2100))
		records[#records + 1] = r2_2
		local r2_3 = assert(
			board_mod.update(board, { id = t2.id, status = "in_progress", owner = "worker-a", force = true }, 2200, cfg)
		)
		records[#records + 1] = r2_3
		expect.eq(board.tasks[t2.id].status, "in_progress")
		expect.eq(board.tasks[t2.id].result, nil)
		local replayed_in_prog = replay_records(records)
		expect.eq(replayed_in_prog.tasks[t2.id].status, "in_progress")
		expect.eq(replayed_in_prog.tasks[t2.id].result, nil)

		-- 3. Transition completed -> cancelled (force=true) clears result and completed_at_ms.
		local r3_1 = assert(board_mod.create(board, { title = "Task 3" }, 3000, cfg))
		local t3 = r3_1.task
		records[#records + 1] = r3_1
		local r3_2 = assert(board_mod.complete(board, { id = t3.id, result = "stale-result-3" }, 3100))
		records[#records + 1] = r3_2
		local r3_3 = assert(board_mod.update(board, { id = t3.id, status = "cancelled", force = true }, 3200, cfg))
		records[#records + 1] = r3_3
		expect.eq(board.tasks[t3.id].status, "cancelled")
		expect.eq(board.tasks[t3.id].result, nil)
		expect.eq(board.tasks[t3.id].completed_at_ms, nil)
		local replayed_cancelled = replay_records(records)
		expect.eq(replayed_cancelled.tasks[t3.id].status, "cancelled")
		expect.eq(replayed_cancelled.tasks[t3.id].result, nil)
		expect.eq(replayed_cancelled.tasks[t3.id].completed_at_ms, nil)
	end)

	it("emits confirmation notices for /team widget on and /team widget off (#856)", function()
		local created = tools.team_create.execute({ title = "Widget task" })
		expect.falsy(created.is_error)
		expect.truthy(widgets.team.render(80) ~= nil)

		notices = {}
		commands.team.run("widget off")
		expect.eq(#notices, 1)
		expect.eq(notices[1].level, "info")
		expect.eq(notices[1].msg, "Team widget: off")
		expect.eq(widgets.team.render(80), nil)

		notices = {}
		commands.team.run("widget on")
		expect.eq(#notices, 1)
		expect.eq(notices[1].level, "info")
		expect.eq(notices[1].msg, "Team widget: on")
		expect.truthy(widgets.team.render(80) ~= nil)
	end)
end)
