local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("plan-mode", {
	"plan_mode.coordinator",
	"plan_mode.disclosure",
	"plan_mode.effort",
	"plan_mode.gate",
	"plan_mode.review",
	"plan_mode.state",
})

local function spawn(_, fn, ...)
	return mare.task.spawn(fn, ...)
end

describe("plan-mode", function()
	local orig_ui
	local orig_sandbox

	before_each(function()
		orig_ui = {
			notify = mare.ui.notify,
			can_respond = mare.ui.can_respond,
			select = mare.ui.select,
			input = mare.ui.input,
		}
		orig_sandbox = mare.proc.sandbox
	end)

	after_each(function()
		mare.ui.notify = orig_ui.notify
		mare.ui.can_respond = orig_ui.can_respond
		mare.ui.select = orig_ui.select
		mare.ui.input = orig_ui.input
		mare.proc.sandbox = orig_sandbox
	end)

	it("satisfies state, review, effort, and clean-context handoff contracts", function()
		local notices = {}
		mare.ui.notify = function(v)
			notices[#notices + 1] = v
		end
		mare.ui.can_respond = function()
			return false
		end
		local events, changes, records, staged, tools = {}, {}, {}, {}, {}
		local command, service, participant
		local preview, preview_id
		local busy, readonly, ephemeral, fail, switch_during_write = false, false, false, false, false
		local on_record = nil
		local generation, writes = "one", 0
		local ctx = {
			session = {
				info = function()
					return {
						session_id = "sess-main",
						session_epoch = generation,
						readonly = readonly,
						ephemeral = ephemeral,
					}
				end,
				identity = function()
					return "owner:sess-main:" .. tostring(generation)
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
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on add_record"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required on add_record")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					writes = writes + 1
					if on_record then
						local hook = on_record
						on_record = nil
						hook(value)
					end
					if fail then
						error("disk failure", 0)
					end
					if switch_during_write then
						generation = "other"
					end
					records[#records + 1] = value
					return { durable = true }
				end,
			},
			ui = { invalidate = function() end, widget = function() end },
			commands = {
				register = function(_, _, v)
					command = v
				end,
			},
			tools = {
				register = function(_, name, v)
					tools[name] = v
				end,
			},
			agent = {
				get = function()
					return { busy = busy, queued = 0 }
				end,
				step_preview = function(_, _, id)
					if id and id ~= preview_id then
						return nil, "inactive"
					end
					return preview
				end,
				step_state = function(_, name)
					return staged[name]
				end,
				step_participant = function(_, name, fn, opts)
					assert(opts.failure_policy == "defer")
					participant = fn
				end,
				register_activity = function() end,
				notify = function() end,
				steer = function() end,
				prompt = function() end,
			},
			on = function(_, name, fn)
				if not events[name] then
					events[name] = setmetatable({}, {
						__call = function(list, ...)
							for _, f in ipairs(list) do
								f(...)
							end
						end,
					})
				end
				table.insert(events[name], fn)
			end,
			emit = function(_, name, ev)
				assert(name == "plan-mode/changed")
				changes[#changes + 1] = ev
			end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function(_, name, v)
				assert(name == "plan_mode")
				service = v
			end,
		}
		-- Without session.transition, omit the clean-context option but still emit the approval card.
		local cards = {}
		ctx.ui.card = function(_, spec)
			cards[#cards + 1] = spec
			return true
		end
		plugin.apply(ctx, support.default_config(plugin))
		-- the participant discloses the policy only while plan mode is active
		local function policy_disclosed()
			return participant(nil, { messages = {} }) ~= nil
		end
		assert(service.state and not service.active() and not policy_disclosed())
		assert(command.availability == nil, "commands must support runtime pending selections")
		command.run("on")
		assert(service.active() and policy_disclosed() and writes == 1)
		assert(changes[#changes].active and changes[#changes].reason == "committed")
		command.run("on")
		assert(writes == 1 and notices[#notices]:find("already active", 1, true), "idempotent on must not write")
		readonly = true
		assert(command.run("off").status == "rejected")
		assert(service.active() and writes == 1)
		readonly = false
		-- A failed save leaves the outcome unknown: plan mode stays on and retries at the next step.
		fail = true
		local rejected = command.run("off")
		assert(rejected.reason:find("disk failure", 1, true) and rejected.reason:find("stays on", 1, true))
		assert(service.active() and service.state().unconfirmed and service.state().pending == false)
		fail = false
		busy = true
		events["step/started"]({})
		assert(writes == 3 and records[#records].revision == 3, "retry must use a newer revision")
		assert(not service.active() and service.state().pending == nil and not service.state().unconfirmed)
		local token = {
			is_cancelled = function()
				return false
			end,
		}
		assert(tools.exit_plan_mode.execute({ plan = "# plan" }, { cancel = token }).is_error)
		busy = false
		command.run("on")
		assert(tools.exit_plan_mode.execute({ plan = "bad" }, { cancel = token }).is_error)
		assert(
			tools.exit_plan_mode
				.execute({ plan = "# valid" }, { cancel = token }).content
				:find("No interactive", 1, true)
		)
		assert(tools.exit_plan_mode.admit({}), "entered session retains exit declaration")
		-- Restoring another session ignores bad records and emits even if active is unchanged.
		records = {
			{ version = 1, active = true },
			{ version = 8, active = false },
			{ version = 1, active = "bad" },
			{ version = 1, active = false, revision = -1 },
			{ version = 1, active = false, plan = 123 },
		}
		staged = {}
		generation = "two"
		events["session/changed"]()
		assert(service.active() and changes[#changes].generation == "two" and changes[#changes].reason == "restore")
		records = {}
		staged = {}
		generation = "three"
		events["session/changed"]()
		assert(not service.active() and not policy_disclosed())
		assert(not tools.exit_plan_mode.admit({}))
		ephemeral = true
		command.run("")
		assert(service.active() and notices[#notices]:find("This run only", 1, true))
		command.run("off")
		assert(not service.active())
		ephemeral = false
		busy = false
		command.run("on")
		local selected = 0
		mare.ui.can_respond = function()
			return true
		end
		mare.ui.select = function()
			selected = selected + 1
			events["queue/changed"]({ action = "steer", items = { { lane = "steer", text = "steer" } } })
			return 1
		end
		local stale = tools.exit_plan_mode.execute(
			{ plan = "# old" },
			{ cancel = token, tool_call_id = "old-completion" }
		)
		assert(stale.is_error and service.active(), "steer allowed approval of stale plan")
		local duplicate = tools.exit_plan_mode.execute(
			{ plan = "# old" },
			{ cancel = token, tool_call_id = "old-completion" }
		)
		assert(duplicate.is_error and selected == 1, "duplicate completion opened review again")
		mare.ui.select = function()
			selected = selected + 1
			return nil
		end
		local fresh = tools.exit_plan_mode.execute(
			{ plan = "# new" },
			{ cancel = token, tool_call_id = "new-completion" }
		)
		assert(fresh.terminate and selected == 2, "fresh plan after steer was not reviewed")
		busy = true
		mare.ui.select = function()
			command.run("off")
			return 1
		end
		local changed = tools.exit_plan_mode.execute(
			{ plan = "# mode change" },
			{ cancel = token, tool_call_id = "changed-mode" }
		)
		assert(changed.is_error and service.state().pending == false, "pending mode edit was overwritten by approval")
		-- Review checks committed batch state, not pending intent, in both directions.
		-- Direction 1: committed active=true + queued off -> current batch review is still allowed.
		mare.ui.select = function()
			selected = selected + 1
			return 1
		end
		local queued_off_review = tools.exit_plan_mode.execute(
			{ plan = "# queued off batch" },
			{ cancel = token, tool_call_id = "queued-off-batch" }
		)
		assert(not queued_off_review.is_error and queued_off_review.details.approved and selected == 3)
		assert(service.active() and service.state().pending == false)
		-- Direction 2: committed active=false + queued on -> current batch review is rejected.
		events["step/started"]({})
		assert(not service.active() and service.state().pending == nil)
		busy = true
		command.run("on")
		assert(not service.active() and service.state().pending == true)
		local queued_on_review = tools.exit_plan_mode.execute(
			{ plan = "# queued on batch" },
			{ cancel = token, tool_call_id = "queued-on-batch" }
		)
		assert(queued_on_review.is_error and queued_on_review.content:find("only available in plan mode", 1, true))
		assert(selected == 3, "queued on must not open review for inactive batch")
		busy = false
		local ok = pcall(plugin.apply, ctx, { section = "" })
		assert(not ok)

		-- Verify review and durable cards without session.transition.
		events["step/started"]({})
		assert(service.active())
		local seen_items
		mare.ui.select = function(spec)
			seen_items = spec.items
			return 1
		end
		local before_cards = #cards
		local compat_approve = tools.exit_plan_mode.execute(
			{ plan = "# Compat Plan\n\nStep 1" },
			{ cancel = token, tool_call_id = "compat-1" }
		)
		assert(not compat_approve.is_error and compat_approve.details.approved)
		assert(
			#seen_items == 2
				and seen_items[1].label == "Approve and implement"
				and seen_items[2].label == "Keep planning"
		)
		assert(
			#cards == before_cards + 1
				and cards[#cards].kind == "proposed_plan"
				and cards[#cards].persist == true
				and cards[#cards].id == "compat-1"
		)
		assert(not service.active())

		-- Exercise review, effort and durable cards with session.transition and a scoped llm.
		local function make_full_harness(cfg_overrides, persisted)
			persisted = persisted or { global = {}, scoped = {} }
			local l_events, l_changes, l_records, l_staged, l_tools, l_notices, l_cards, l_transitions, l_disposes =
				{}, {}, {}, {}, {}, {}, {}, {}, {}
			local l_notes, l_submits, l_command, l_service, l_participant = {}, {}, nil, nil, nil
			local st = {
				busy = false,
				readonly = false,
				generation = "g1",
				context_tokens = 25000,
				model = { ref = "faux/echo", context_window = 100000, options = { "low", "medium", "high" } },
				transition_result = nil,
				card_hook = nil,
			}
			local global_efforts, scoped_efforts, active_scope = {}, {}, nil
			local function emit_event(name, ev)
				for _, fn in ipairs(l_events[name] or {}) do
					fn(ev)
				end
			end
			local mock_llm = {
				current = function()
					return st.model
				end,
				effort_options = function(_, model)
					return model and model.options or nil
				end,
				clamp_effort = function(_, model, wanted)
					if not model or not model.options then
						return nil
					end
					if wanted == nil then
						if active_scope then
							local s = (scoped_efforts[active_scope] and scoped_efforts[active_scope][model.ref])
								or (persisted.scoped[active_scope] and persisted.scoped[active_scope][model.ref])
							if s then
								return s
							end
						end
						return global_efforts[model.ref] or persisted.global[model.ref] or "medium"
					end
					for _, v in ipairs(model.options) do
						if v == wanted then
							return v
						end
					end
					return wanted == "xhigh" and "high" or "medium"
				end,
				effort = function(self)
					return self:clamp_effort(st.model)
				end,
				set_effort = function(_, level, opts)
					if not st.model.options then
						error("no effort parameter")
					end
					if not ({ low = true, medium = true, high = true, xhigh = true })[level] then
						error("unknown effort: " .. tostring(level))
					end
					local save = not (opts and opts.save == false)
					if opts and opts.scope_name then
						scoped_efforts[opts.scope_name] = scoped_efforts[opts.scope_name] or {}
						scoped_efforts[opts.scope_name][st.model.ref] = level
						if save then
							persisted.scoped[opts.scope_name] = persisted.scoped[opts.scope_name] or {}
							persisted.scoped[opts.scope_name][st.model.ref] = level
						end
					end
					if not (opts and opts.scope_name) or (opts and opts.also_global) then
						global_efforts[st.model.ref] = level
						if save then
							persisted.global[st.model.ref] = level
						end
					end
				end,
				scoped_effort = function(self, scope, model)
					local m = model or st.model
					local raw = (scoped_efforts[scope] and scoped_efforts[scope][m.ref])
						or (persisted.scoped[scope] and persisted.scoped[scope][m.ref])
					return raw and self:clamp_effort(m, raw) or nil
				end,
				clear_scope = function(_, scope, model, opts)
					local m = model or st.model
					if m then
						if scoped_efforts[scope] then
							scoped_efforts[scope][m.ref] = nil
						end
						if not (opts and opts.save == false) and persisted.scoped[scope] then
							persisted.scoped[scope][m.ref] = nil
						end
					end
					if active_scope == scope then
						active_scope = nil
					end
				end,
				set_active_scope = function(_, scope)
					active_scope = scope
				end,
				active_scope = function()
					return active_scope
				end,
			}
			local l_ctx = {
				llm = mock_llm,
				usage = {
					context_tokens = function()
						return st.context_tokens
					end,
				},
				session = {
					info = function()
						return {
							session_id = st.session_id or "sess-1",
							session_epoch = st.generation,
							readonly = st.readonly,
							ephemeral = false,
						}
					end,
					identity = function()
						return "owner:" .. tostring(st.session_id or "sess-1") .. ":" .. tostring(st.generation)
					end,
					list_records = function(self, _, opts)
						assert(
							not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
							"legacy session_id/session_epoch forbidden on list_records"
						)
						if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
							return nil, "stale_session"
						end
						return { data = l_records }
					end,
					add_record = function(self, _, value, opts)
						assert(
							not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
							"legacy session_id/session_epoch forbidden on add_record"
						)
						assert(
							opts and type(opts.owner) == "string" and opts.owner ~= "",
							"owner required on add_record"
						)
						if opts.owner ~= self:identity() then
							return nil, "stale_session"
						end
						l_records[#l_records + 1] = value
						return { durable = true }
					end,
					transition = function(self, spec, opts)
						assert(
							not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
							"legacy session_id/session_epoch forbidden on transition"
						)
						assert(
							opts and type(opts.owner) == "string" and opts.owner ~= "",
							"transition owner is required"
						)
						if opts.owner ~= self:identity() then
							return { status = "stale", error = "transition owner mismatch" }
						end
						l_transitions[#l_transitions + 1] = { spec = spec, opts = opts }
						return st.transition_result
							or {
								status = "deferred",
								transition_id = "tr-" .. tostring(#l_transitions),
								mode = spec.mode,
							}
					end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = {
					invalidate = function() end,
					widget = function() end,
					card = function(_, spec)
						if st.card_hook then
							local ok, err = st.card_hook(spec)
							if not ok then
								return nil, err
							end
						end
						l_cards[#l_cards + 1] = spec
						return true
					end,
				},
				commands = {
					register = function(_, _, v)
						l_command = v
					end,
				},
				tools = {
					register = function(_, name, v)
						l_tools[name] = v
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = st.busy, queued = 0, turn_id = 1 }
					end,
					register_activity = function() end,
					notify = function(_, text)
						l_notes[#l_notes + 1] = text
					end,
					steer = function(_, text, opts)
						l_submits[#l_submits + 1] = {
							delivery = "steer",
							text = text,
							content = opts and opts.content or nil,
							opts = opts,
						}
					end,
					prompt = function(_, text, opts)
						l_submits[#l_submits + 1] = {
							delivery = (opts and opts.when_busy == "queue") and "follow_up" or "prompt",
							text = text,
							content = opts and opts.content or nil,
							opts = opts,
						}
						return {}
					end,
				},
				on = function(_, name, fn)
					l_events[name] = l_events[name] or {}
					table.insert(l_events[name], fn)
				end,
				emit = function(_, name, ev)
					assert(name == "plan-mode/changed")
					l_changes[#l_changes + 1] = ev
				end,
				effect = function(_, setup)
					local fn = setup()
					l_disposes[#l_disposes + 1] = fn
				end,
				spawn = spawn,
				provide = function(_, _, v)
					l_service = v
				end,
			}
			ui.notify = function(msg)
				l_notices[#l_notices + 1] = msg
			end
			local cfg = support.default_config(plugin)
			cfg.plan_effort = "high"
			cfg.effort_scope = "plan"
			for k, v in pairs(cfg_overrides or {}) do
				cfg[k] = v
			end
			plugin.apply(l_ctx, cfg)
			return {
				st = st,
				events = l_events,
				emit_event = emit_event,
				records = l_records,
				tools = l_tools,
				notices = l_notices,
				notes = l_notes,
				submits = l_submits,
				cards = l_cards,
				transitions = l_transitions,
				disposes = l_disposes,
				command = l_command,
				service = l_service,
				llm = mock_llm,
			}
		end

		local function exit_plan(harness, p, cid, tok)
			return harness.tools.exit_plan_mode.execute(
				{ plan = p },
				{ cancel = tok or mare.task.token(), tool_call_id = cid }
			)
		end

		-- Bad effort config rejected
		local bad_base = support.default_config(plugin)
		assert(not pcall(plugin.apply, ctx, { section = bad_base.section, plan_effort = "" }))
		assert(
			plugin.config_schema.effort_scope.choices[1] == "plan"
				and plugin.config_schema.effort_scope.choices[2] == "global"
		)

		-- Test plan-scoped effort activation, restoration, commands, models without effort, and disposal.
		local h = make_full_harness()
		assert(h.llm:effort() == "medium" and h.llm:active_scope() == nil)
		h.command.run("on")
		assert(h.service.active() and h.llm:active_scope() == "plan" and h.llm:effort() == "high")
		local n_before = #h.notices
		h.command.run("status")
		assert(h.notices[#h.notices]:find("effort: high", 1, true) and #h.notices == n_before + 1)
		assert(h.command.run("effort bogus").status == "rejected")
		assert(h.command.run("effort low") == nil and h.llm:effort() == "low")
		h.command.run("off")
		assert(not h.service.active() and h.llm:active_scope() == nil and h.llm:effort() == "medium")
		h.command.run("on")
		assert(h.llm:active_scope() == "plan" and h.llm:effort() == "low")
		-- No-effort model safety
		h.st.model = { ref = "faux/echo2", options = nil }
		h.emit_event("model/changed")
		assert(h.llm:effort() == nil and h.command.run("effort high").status == "rejected")
		h.st.model = { ref = "faux/echo", context_window = 100000, options = { "low", "medium", "high" } }
		h.emit_event("model/changed")
		assert(h.llm:effort() == "low")
		-- Dispose restores global scope
		for _, fn in ipairs(h.disposes) do
			fn()
		end
		assert(h.llm:active_scope() == nil and h.llm:effort() == "medium")

		-- Explicit plan and global effort persist across restart and stay isolated per model; --session stays temporary.
		local store = { global = {}, scoped = {} }
		local p8a = make_full_harness({ plan_effort = false }, store)
		p8a.command.run("on")
		assert(p8a.command.run("effort low") == nil and store.scoped.plan["faux/echo"] == "low")
		assert(p8a.command.run("effort high --session") == nil and p8a.llm:effort() == "high")
		assert(store.scoped.plan["faux/echo"] == "low")
		p8a.st.model = { ref = "faux/alt", context_window = 100000, options = { "low", "medium", "high" } }
		p8a.emit_event("model/changed")
		assert(p8a.llm:effort() == "medium" and p8a.command.run("effort high global") == nil)
		assert(store.scoped.plan["faux/alt"] == "high" and store.global["faux/alt"] == "high")
		assert(p8a.command.run("effort low global --session") == nil and p8a.llm:effort() == "low")
		assert(store.global["faux/alt"] == "high")
		-- Simulated restart with same persisted store
		local p8b = make_full_harness({ plan_effort = false }, store)
		p8b.command.run("on")
		assert(p8b.llm:effort() == "low")
		p8b.command.run("off")
		assert(p8b.llm:effort() == "medium")
		p8b.st.model = { ref = "faux/alt", context_window = 100000, options = { "low", "medium", "high" } }
		p8b.emit_event("model/changed")
		assert(p8b.llm:effort() == "high")
		p8b.command.run("on")
		assert(p8b.llm:effort() == "high")
		assert(p8b.command.run("effort clear --session") == nil and store.scoped.plan["faux/alt"] == "high")
		assert(p8b.command.run("effort clear") == nil and store.scoped.plan["faux/alt"] == nil)

		-- Global effort_scope preserves effort after leaving plan mode.
		local hg = make_full_harness({ plan_effort = "high", effort_scope = "global" })
		hg.command.run("on")
		assert(hg.llm:active_scope() == nil and hg.llm:effort() == "high")
		hg.command.run("off")
		assert(hg.llm:active_scope() == nil and hg.llm:effort() == "high")
		hg.command.run("effort clear")
		assert(hg.llm:scoped_effort("plan") == nil)

		-- Clean-context handoff: turn-scoped cancellation, read-only mode, card failure, session switch and recovery.
		local g1 = make_full_harness()
		g1.command.run("on")
		local full_plan = "# Clean Context Plan\n\n1. Inspect architecture\n2. Implement safely\n3. Validate everything"
		local g1_items, ro_items
		g1.st.readonly = true
		mare.ui.select = function(spec)
			ro_items = spec.items
			return 1
		end
		local ro_res = exit_plan(g1, full_plan, "ro-1")
		assert(ro_res.is_error and ro_res.error_code == "readonly_session" and #ro_items == 3)
		assert(ro_items[1].disabled and ro_items[2].disabled and not ro_items[3].disabled and #g1.cards == 0)
		g1.st.readonly = false
		g1.st.transition_result = { status = "stale", error = "session changed" }
		mare.ui.select = function(spec)
			g1_items = spec.items
			return 2
		end
		local tr_fail = exit_plan(g1, full_plan, "c-fail")
		assert(tr_fail.is_error and tr_fail.error_code == "transition_failed" and #g1.cards == 0)
		g1.st.transition_result = nil

		-- Turn-scoped cancellation survives per-call cancel after execute(), but not a turn interrupt before agent/settled.
		local run_tok, call_tok = mare.task.token(), mare.task.token()
		g1.emit_event("turn/started", { turn_id = "t1" })
		g1.emit_event("request/prepare", { cancel = run_tok })
		local tr_ok = exit_plan(g1, full_plan, "clean-ok", call_tok)
		assert(#g1_items == 3 and g1_items[2].label == "Implement plan cleanly (clear context)")
		assert(
			not tr_ok.is_error and tr_ok.terminate and tr_ok.details.clear_context and tr_ok.details.plan == full_plan
		)
		assert(#g1.cards == 1 and g1.cards[1].id == "clean-ok" and g1.cards[1].markdown == full_plan)
		local tr = g1.transitions[2]
		assert(
			tr.spec.mode == "new"
				and tr.opts.defer == true
				and tr.opts.owner == "owner:sess-1:g1"
				and tr.opts.session_id == nil
				and tr.opts.session_epoch == nil
				and tr.opts.cancel ~= nil
		)
		assert(
			tr.spec.records[1].kind == "plan-mode/state"
				and tr.spec.records[1].data.active == false
				and tr.spec.records[1].data.plan == full_plan
		)
		assert(tr.spec.initial.kind == "input" and tr.spec.initial.content:find(full_plan, 1, true))
		call_tok:cancel()
		assert(not tr.opts.cancel:is_cancelled(), "per-call cancel must not cancel deferred clean-context handoff")
		g1.emit_event("turn/completed", { status = "completed", termination_reason = "completed" })
		assert(not tr.opts.cancel:is_cancelled())
		g1.emit_event("agent/settled", { busy = false })
		g1.records[1] = tr.spec.records[1].data
		g1.emit_event("session/transition-completed")
		assert(not g1.service.active() and g1.service.state().plan == full_plan and g1.llm:active_scope() == nil)

		-- An abort or interrupted turn/completed before agent/settled cancels the approved handoff token.
		g1.command.run("on")
		g1.emit_event("turn/started", { turn_id = "t2" })
		g1.emit_event("request/prepare", { cancel = mare.task.token() })
		local tr_aborted = exit_plan(g1, full_plan, "c-ab")
		assert(not tr_aborted.is_error and tr_aborted.terminate and not g1.transitions[3].opts.cancel:is_cancelled())
		g1.emit_event(
			"turn/completed",
			{ status = "cancelled", termination_reason = "interrupted", cancellation_cause = "user" }
		)
		assert(
			g1.transitions[3].opts.cancel:is_cancelled(),
			"turn abort before agent/settled must cancel deferred handoff"
		)
		g1.emit_event("agent/settled", { busy = false })

		-- A failed clean-context card cancels the handoff and allows recovery; approval failure or a switch preserves active state.
		g1.st.card_hook = function()
			return nil, "card write failed"
		end
		g1.emit_event("turn/started", { turn_id = "t3" })
		local c_card_fail = exit_plan(g1, full_plan, "c-cf")
		assert(c_card_fail.is_error and c_card_fail.error_code == "persist_failed" and not c_card_fail.terminate)
		assert(g1.transitions[4].opts.cancel:is_cancelled() and g1.service.active())
		mare.ui.select = function()
			return 1
		end
		local a_card_fail = exit_plan(g1, full_plan, "a-cf")
		assert(a_card_fail.is_error and a_card_fail.error_code == "persist_failed" and g1.service.active())
		g1.st.card_hook = function()
			g1.st.generation = "g-switched"
			return nil, "session switched"
		end
		local a_switched = exit_plan(g1, full_plan, "a-sw")
		assert(a_switched.is_error and a_switched.error_code == "plan_review_stale" and g1.service.active())
		g1.st.generation = "g1"
		g1.emit_event("session/changed")
		g1.command.run("on")
		g1.st.card_hook = nil
		local recovered = exit_plan(g1, full_plan, "a-rec")
		assert(not recovered.is_error and recovered.details.approved and not g1.service.active())

		-- #63: clean-context handoff fails stale when session switches during mare.ui.select.
		g1.command.run("on")
		local switch_res = nil
		mare.ui.select = function()
			g1.st.session_id = "sess-2"
			g1.st.generation = "g2"
			return 2
		end
		switch_res = exit_plan(g1, full_plan, "clean-switch")
		assert(switch_res.is_error and switch_res.error_code == "plan_review_stale")
		g1.st.session_id = "sess-1"
		g1.st.generation = "g1"
		g1.emit_event("session/changed")
		g1.command.run("off")

		-- Parity coverage: distinct notices, completion, attachments, idle narration, error_codes, usage label, blank feedback
		local ph = make_full_harness({ plan_effort = false })
		local comp = ph.command.complete("o")
		assert(#comp == 2 and comp[1].label == "off" and comp[2].label == "on")
		ph.command.run("off")
		assert(ph.notices[#ph.notices] == "Plan mode is already inactive.")
		for _, bad in ipairs({ "status", "effort", "off" }) do
			assert(ph.command.run(bad, { content = { { type = "image", data = "x" } } }).status == "rejected")
		end
		for _, bad in ipairs({
			"effort status extra",
			"effort scope plan extra",
			"effort clear extra",
			"effort low plan extra",
			"effort low --session --session",
		}) do
			assert(ph.command.run(bad).status == "rejected")
		end
		ph.command.run("on", { content = { { type = "image", data = "abc" } } })
		assert(ph.service.active() and #ph.submits == 1 and ph.submits[1].content[1].type == "image" and #ph.notes == 0)
		ph.emit_event("request/build", {})
		ph.command.run("off")
		assert(#ph.notes == 1 and ph.notes[1]:find("switched plan mode off", 1, true))
		ph.emit_event("request/build", {})
		ph.command.run("on")
		assert(#ph.notes == 2 and ph.notes[2]:find("switched plan mode on", 1, true))
		ph.command.run("on")
		assert(ph.notices[#ph.notices]:find("already active", 1, true))
		ph.st.busy = true
		ph.command.run("off")
		assert(ph.notices[#ph.notices] == "Leaving plan mode (applies from the next step).")
		ph.command.run("on")
		assert(ph.notices[#ph.notices] == "Plan mode exit cancelled.")
		ph.st.busy = false
		ph.command.run("off")
		mare.ui.can_respond = function()
			return true
		end
		assert(exit_plan(ph, "# No").error_code == "plan_not_active")
		ph.command.run("on")
		assert(exit_plan(ph, "no heading").error_code == "invalid_args")
		mare.ui.can_respond = function()
			return false
		end
		assert(exit_plan(ph, "# Valid").error_code == "interaction_unavailable")
		mare.ui.can_respond = function()
			return true
		end
		local seen_clean_detail
		mare.ui.select = function(spec)
			seen_clean_detail = spec.items[2].detail
			return 3
		end
		mare.ui.input = function()
			return "   "
		end
		local blank_fb = exit_plan(ph, "# Valid", "fb-blank")
		assert(seen_clean_detail:find("25% used", 1, true) and blank_fb.error_code == "plan_revision_requested")
		assert(blank_fb.content == "The user chose to keep planning; revise the plan and present it again.")
		mare.ui.input = function()
			return "  Check rollback  "
		end
		local trim_fb = exit_plan(ph, "# Valid", "fb-trim")
		assert(
			trim_fb.error_code == "plan_revision_requested"
				and trim_fb.content == "The user chose to keep planning; their feedback: Check rollback"
		)
		for _, reason in ipairs({ "cancelled", "interrupted" }) do
			mare.ui.select = function()
				return nil, reason
			end
			local dismissed = exit_plan(ph, "# Valid", "sel-" .. reason)
			assert(
				not dismissed.is_error
					and dismissed.details
					and dismissed.details.approved == false
					and dismissed.terminate,
				"plan review select " .. reason .. " should decline without interaction_unavailable"
			)
			mare.ui.select = function()
				return 3
			end
			mare.ui.input = function()
				return nil, reason
			end
			local fb_cancel = exit_plan(ph, "# Valid", "fb-" .. reason)
			assert(
				fb_cancel.error_code == "plan_revision_requested",
				"plan feedback input " .. reason .. " should request revision, got " .. tostring(fb_cancel.error_code)
			)
		end
		mare.ui.select = function()
			return nil, "unavailable"
		end
		local unavail_res = exit_plan(ph, "# Valid", "sel-unavail")
		assert(unavail_res.is_error and unavail_res.error_code == "interaction_unavailable")
		-- unloading the plugin while the review dialog is open interrupts the review: the approve
		-- answer that comes back afterwards must not exit plan mode
		mare.ui.select = function()
			for _, fn in ipairs(ph.disposes) do
				fn()
			end
			return 1
		end
		local unloaded = exit_plan(ph, "# Valid", "unload-during-review")
		assert(
			unloaded.is_error and unloaded.error_code == "plan_review_interrupted",
			"unload during review should interrupt it, got " .. tostring(unloaded.error_code)
		)
	end)

	it("enforces plan-mode tool/before precedence and read-only sandbox narrowing", function()
		-- The hard gate defaults on and follows the tool/before policy voting order.
		assert(plugin.config_schema.enforce.default == true, "plan-mode enforce must default to true")
		local gate_events = {}
		local gate_widget
		local gate_notices = {}
		local gate_sandbox_current = nil
		mare.proc = mare.proc or {}
		mare.proc.sandbox = {
			current = function()
				return gate_sandbox_current
			end,
		}
		mare.ui.notify = function(msg)
			gate_notices[#gate_notices + 1] = msg
		end
		local gate_ctx = {
			session = {
				info = function()
					return { session_epoch = "g-gate", readonly = false, ephemeral = false }
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = {
				invalidate = function() end,
				widget = function(_, _, spec)
					gate_widget = spec
				end,
			},
			commands = {
				register = function(_, _, v)
					gate_events._cmd = v
				end,
			},
			tools = { register = function() end },
			agent = {
				get = function()
					return { busy = false, queued = 0 }
				end,
				step_preview = function()
					return nil
				end,
				step_state = function()
					return nil
				end,
				step_participant = function() end,
				register_activity = function() end,
				notify = function() end,
				steer = function() end,
				prompt = function() end,
			},
			on = function(_, name, fn)
				gate_events[name] = gate_events[name] or {}
				table.insert(gate_events[name], fn)
			end,
			emit = function() end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function() end,
		}
		local function vote_gate(call, info)
			for _, fn in ipairs(gate_events["tool/before"] or {}) do
				local v = fn(call, info)
				if v ~= nil then
					return v
				end
			end
			return nil
		end
		local gate_cfg = {
			section = plugin.config_schema.section.default,
			enforce = true,
			allow_tools = { "custom_allowed" },
		}
		plugin.apply(gate_ctx, gate_cfg)
		assert(#(gate_events["tool/before"] or {}) >= 1, "plan-mode must register tool/before listener")
		-- Inactive: no vote on anything
		assert(vote_gate({ name = "write", arguments = {} }, { side_effect = "write" }) == nil)
		-- Activate plan mode
		gate_events._cmd.run("on")
		assert(
			gate_notices[#gate_notices]:find("local writes blocked", 1, true),
			"enter notice must state local writes blocked"
		)
		local banner_lines = gate_widget.render(80, 1)
		assert(
			mare.json.encode(banner_lines):find("PLAN — local writes blocked", 1, true),
			"widget banner must say PLAN — local writes blocked"
		)
		-- Rule 1: exit_plan_mode & allow_tools (live update)
		assert(vote_gate({ name = "exit_plan_mode", arguments = {} }, { side_effect = "write" }) == nil)
		assert(vote_gate({ name = "custom_allowed", arguments = {} }, { side_effect = "write" }) == nil)
		gate_cfg.allow_tools = {}
		assert(vote_gate({ name = "custom_allowed", arguments = {} }, { side_effect = "write" }).decision == "deny")
		gate_cfg.allow_tools = { "custom_allowed" }
		-- Rule 2: escalation requests denied
		assert(
			vote_gate(
				{ name = "bash", arguments = { command = "ls", sandbox_permissions = "write:/tmp" } },
				{ side_effect = "external" }
			).decision == "deny"
		)
		assert(
			vote_gate(
				{ name = "request_permissions", arguments = { additional_permissions = { write = { "/tmp" } } } },
				{ side_effect = "external", permission_request = true }
			).decision == "deny"
		)
		-- Rule 3: subagent & subagent_steer denied
		assert(vote_gate({ name = "subagent", arguments = {} }, { side_effect = "external" }).decision == "deny")
		assert(vote_gate({ name = "subagent_steer", arguments = {} }, { side_effect = "external" }).decision == "deny")
		-- Rule 4: persistent terminal denied with exact reason
		local term_vote = vote_gate({ name = "terminal_open", arguments = {} }, { side_effect = "external" })
		assert(term_vote.decision == "deny" and term_vote.reason == "terminal is unavailable in plan mode")
		assert(vote_gate({ name = "terminal_send", arguments = {} }, { side_effect = "external" }).decision == "deny")
		-- Rule 5: unconfined asks without amendment (before side_effect check)
		local mcp_vote = vote_gate({ name = "mcp_read", arguments = {} }, { side_effect = "read", unconfined = true })
		assert(mcp_vote.decision == "ask" and mcp_vote.amendment == nil)
		-- Rule 6: todo_write gets a tool-specific denial; other local writes get generic denial
		local todo_vote = vote_gate({ name = "todo_write", arguments = {} }, { side_effect = "write" })
		assert(
			todo_vote.decision == "deny"
				and todo_vote.reason == "todo_write is a checklist tool and cannot run in plan mode"
		)
		assert(vote_gate({ name = "apply_patch", arguments = {} }, { side_effect = "write" }).decision == "deny")
		-- Rule 7: bash/powershell narrows only write dimension, leaves network open for intersection, preserves accept_partial/readable/deny_read
		gate_sandbox_current = nil
		local full_vote = vote_gate({ name = "bash", arguments = { command = "ls" } }, { side_effect = "external" })
		assert(
			full_vote.decision == "allow"
				and full_vote.sandbox.level == "read-only"
				and full_vote.sandbox.network == true
		)
		gate_sandbox_current = {
			level = "workspace-write",
			network = false,
			unix_sockets = { "/tmp/agent.sock" },
			accept_partial = { "fs_read" },
			readable = { "/opt" },
			deny_read = { "/etc/shadow" },
			writable = { "/ws" },
			roots = { "/ws" },
		}
		local ws_vote = vote_gate({ name = "bash", arguments = { command = "ls" } }, { side_effect = "external" })
		assert(
			ws_vote.decision == "allow"
				and ws_vote.sandbox.level == "read-only"
				and ws_vote.sandbox.network == true
				and ws_vote.sandbox.unix_sockets[1] == "/tmp/agent.sock"
				and ws_vote.sandbox.accept_partial[1] == "fs_read"
				and ws_vote.sandbox.readable[1] == "/opt"
				and ws_vote.sandbox.deny_read[1] == "/etc/shadow"
				and ws_vote.sandbox.writable == nil
				and ws_vote.sandbox.roots == nil
		)
		-- Rule 8: local read -> nil
		assert(vote_gate({ name = "read", arguments = {} }, { side_effect = "read" }) == nil)

		-- enforce = false falls back to soft guidance and abstains from voting
		local soft_events = {}
		local soft_widget
		local soft_ctx = {
			session = gate_ctx.session,
			context = gate_ctx.context,
			ui = {
				invalidate = function() end,
				widget = function(_, _, spec)
					soft_widget = spec
				end,
			},
			commands = {
				register = function(_, _, v)
					soft_events._cmd = v
				end,
			},
			tools = gate_ctx.tools,
			agent = gate_ctx.agent,
			on = function(_, name, fn)
				soft_events[name] = soft_events[name] or {}
				table.insert(soft_events[name], fn)
			end,
			emit = function() end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function() end,
		}
		plugin.apply(soft_ctx, { section = plugin.config_schema.section.default, enforce = false })
		soft_events._cmd.run("on")
		local soft_banner = soft_widget.render(80, 1)
		expect.match(mare.json.encode(soft_banner), "PLAN — soft guidance")
		for _, fn in ipairs(soft_events["tool/before"] or {}) do
			expect.eq(fn({ name = "write", arguments = {} }, { side_effect = "write" }), nil)
			expect.eq(fn({ name = "todo_write", arguments = {} }, { side_effect = "write" }), nil)
		end
	end)

	it(
		"routes todo_write through the real plan-mode gate for default enforce, allow_tools, and enforce = false",
		function()
			local todo_plugin = support.load_plugin("todo", { "todo.disclosure", "todo.model", "todo.view" })
			local function run_case(opts)
				local bus, tools, recs, todo_svc = {}, {}, {}, nil
				local cfg = {
					section = plugin.config_schema.section.default,
					enforce = opts.enforce,
					allow_tools = opts.allow_tools or {},
				}
				local session = {
					info = function()
						return { session_id = "s-gate-todo", session_epoch = "g1", readonly = false, ephemeral = false }
					end,
					list_records = function()
						return { data = recs }
					end,
					add_record = function(_, kind, data)
						table.insert(recs, { kind = kind, data = data })
						return { durable = true }
					end,
				}
				local shared_ctx = {
					session = session,
					context = { invalidate = function() end, section = function() end },
					ui = { invalidate = function() end, widget = function() end },
					commands = {
						register = function(_, name, def)
							bus["_cmd:" .. name] = def
						end,
					},
					tools = {
						register = function(_, name, def)
							tools[name] = def
						end,
					},
					agent = {
						get = function()
							return { busy = false, queued = 0 }
						end,
						step_preview = function()
							return nil
						end,
						step_state = function()
							return nil
						end,
						step_participant = function() end,
						register_activity = function() end,
						notify = function() end,
						steer = function() end,
						prompt = function() end,
					},
					on = function(_, name, fn)
						bus[name] = bus[name] or {}
						table.insert(bus[name], fn)
					end,
					emit = function() end,
					effect = function(_, setup)
						setup()
					end,
					spawn = spawn,
					provide = function(self, name, svc)
						self[name] = svc
						if name == "todo" then
							todo_svc = svc
						end
					end,
				}
				plugin.apply(shared_ctx, cfg)
				todo_plugin.apply(shared_ctx, { allow_parallel_in_progress = false })
				bus["_cmd:plan"].run("on")
				assert(shared_ctx.plan_mode:active())

				local todo_def = assert(tools.todo_write)
				local call = {
					id = "tc1",
					name = "todo_write",
					arguments = { todos = mare.json.array({ { content = opts.label, status = "pending" } }) },
				}
				local gate_verdict
				for _, voter in ipairs(bus["tool/before"] or {}) do
					local v = voter(call, { side_effect = todo_def.side_effect })
					if v ~= nil then
						gate_verdict = v
						break
					end
				end
				if gate_verdict and gate_verdict.decision == "deny" then
					return gate_verdict, todo_svc.snapshot()
				end
				local res = todo_def.execute(call.arguments, { cancel = mare.task.token() })
				return res, todo_svc.snapshot()
			end

			local deny_verdict, snap_denied = run_case({ enforce = true, allow_tools = {}, label = "blocked-task" })
			expect.eq(deny_verdict.decision, "deny")
			expect.eq(deny_verdict.reason, "todo_write is a checklist tool and cannot run in plan mode")
			expect.eq(snap_denied.todos, mare.json.null)

			local allow_list_res, snap_allow_list =
				run_case({ enforce = true, allow_tools = { "todo_write" }, label = "allowed-by-list" })
			expect.falsy(allow_list_res.is_error)
			expect.eq(snap_allow_list.todos[1].content, "allowed-by-list")

			local soft_res, snap_soft = run_case({ enforce = false, allow_tools = {}, label = "allowed-soft" })
			expect.falsy(soft_res.is_error)
			expect.eq(snap_soft.todos[1].content, "allowed-soft")
		end
	)

	it("skips ctx.session:entries() when committed.active is false on session build", function()
		local state_factory = require("plan_mode.state")
		local gen = "g1"
		local recs = {}
		local entry_calls = 0
		local p_events = {}
		local p_ctx = {
			session = {
				info = function()
					return { session_id = "s1", session_epoch = gen, readonly = false, ephemeral = false }
				end,
				list_records = function()
					return { data = recs }
				end,
				add_record = function()
					return { durable = true }
				end,
				entries = function()
					entry_calls = entry_calls + 1
					return { { id = "e1" } }
				end,
			},
			context = { invalidate = function() end },
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false }
				end,
				notify = function() end,
			},
			on = function(_, name, fn)
				p_events[name] = fn
			end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
		}
		local st = state_factory(p_ctx, function() end)
		-- Inactive restore (empty records -> committed.active == false): 0 entries() calls.
		st.restore()
		expect.eq(entry_calls, 0)
		expect.eq(st.current().active, false)

		-- Switch to new session identity with active = true record -> calls entries() once.
		gen = "g2"
		recs = { { version = 1, active = true, entered = true, revision = 1 } }
		st.restore()
		expect.eq(entry_calls, 1)
		expect.eq(st.current().active, true)
	end)

	it("does not overwrite target session effort when model/changed fires before session/changed", function()
		local sess_gen = "gen-a"
		local switching = false
		local recs = {}
		local effort_val, active_scope = "medium", nil
		local evs = {}
		local l_ctx = {
			llm = {
				current = function()
					return { ref = "m1", options = { "low", "medium", "high" } }
				end,
				effort_options = function()
					return { "low", "medium", "high" }
				end,
				clamp_effort = function(_, _, v)
					return v
				end,
				set_effort = function(_, v, opts)
					if not opts or opts.also_global or opts.scope_name == nil then
						effort_val = v
					end
					if opts and opts.scope_name == "plan" and not opts.also_global then
						effort_val = v
					end
				end,
				scoped_effort = function()
					return nil
				end,
				set_active_scope = function(_, s)
					active_scope = s
				end,
				active_scope = function()
					return active_scope
				end,
				effort = function()
					return effort_val
				end,
				clear_scope = function() end,
			},
			session = {
				info = function()
					return { session_id = "s1", session_epoch = sess_gen, readonly = false, ephemeral = false }
				end,
				switching = function()
					return switching
				end,
				list_records = function()
					return { data = recs }
				end,
				add_record = function(_, _, v)
					recs[#recs + 1] = v
					return { durable = true }
				end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end, widget = function() end },
			commands = { register = function() end },
			tools = { register = function() end },
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false }
				end,
				register_activity = function() end,
				notify = function() end,
			},
			on = function(_, name, fn)
				evs[name] = evs[name] or {}
				table.insert(evs[name], fn)
			end,
			emit = function() end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function() end,
		}
		local cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "global"
		local orig_policy = l_ctx.policy
		l_ctx.policy = { voter = function() end }
		plugin.apply(l_ctx, cfg)
		local p_svc
		l_ctx.provide = function(_, _, v)
			p_svc = v
		end
		-- Select plan mode active in Session A via /plan on
		local cmd_run
		l_ctx.commands = {
			register = function(_, _, def)
				cmd_run = def
			end,
		}
		evs = {}
		plugin.apply(l_ctx, cfg)
		cmd_run.run("on")
		expect.eq(p_svc.active(), true)
		expect.eq(effort_val, "high")

		-- Simulate /resume to Session B (inactive plan mode, restored effort = "low"):
		-- core emits model/changed BEFORE session/changed.
		switching = true
		sess_gen = "gen-b"
		recs = {}
		effort_val = "low"
		for _, fn in ipairs(evs["model/changed"] or {}) do
			fn()
		end
		expect.eq(effort_val, "low")
		for _, fn in ipairs(evs["session/changed"] or {}) do
			fn({ reason = "resume" })
		end
		switching = false
		expect.eq(p_svc.active(), false)
		expect.eq(effort_val, "low")
	end)

	it("blocks configured workflow tool_name via options service and formats structured agent errors", function()
		local evs = {}
		local wf_name = "custom_wf"
		local tool_before_voter, plan_cmd
		local function stub_options_service()
			return {
				get = function(_, keys)
					assert(type(keys) == "table" and keys.keys == nil, "options:get expects string[] keys")
					assert(#keys == 1 and type(keys[1]) == "string", "options:get expects non-empty string[]")
					if keys[1] == "plugins.workflow.tool_name" then
						return { ["plugins.workflow.tool_name"] = wf_name }
					end
					return {}
				end,
			}
		end
		local g_ctx = {
			session = {
				info = function()
					return { session_id = "s-gate", session_epoch = "g-gate", ephemeral = true, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
				add_record = function()
					return { durable = true }
				end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end, widget = function() end },
			commands = {
				register = function(_, _, def)
					plan_cmd = def
				end,
			},
			tools = { register = function() end },
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false }
				end,
				prompt = function()
					return { status = "started", turn_id = "t-err" }
				end,
				wait = function()
					return {
						status = "failed",
						error = { code = "provider_error", message = "rate limited" },
					}
				end,
				register_activity = function() end,
			},
			llm = {
				current = function()
					return nil
				end,
				raw_effort = function()
					return nil
				end,
				effort_options = function()
					return nil
				end,
				select_effort = function() end,
				scoped_effort = function()
					return nil
				end,
				active_scope = function()
					return nil
				end,
			},
			policy = {
				voter = function(_, ev, fn)
					if ev == "tool/before" then
						tool_before_voter = fn
					end
				end,
			},
			bus = { emit = function() end },
			on = function(_, ev, fn)
				evs[ev] = evs[ev] or {}
				evs[ev][#evs[ev] + 1] = fn
			end,
			after = function()
				return { cancel = function() end }
			end,
			effect = function() end,
			provide = function() end,
			spawn = spawn,
			options = stub_options_service(),
			get = function(_, name)
				if name == "options" then
					return stub_options_service()
				end
				return nil
			end,
		}
		local cfg =
			assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))().default_config(plugin)
		plugin.apply(g_ctx, cfg)
		plan_cmd.run("on")

		local blocked = tool_before_voter({ name = "custom_wf", arguments = {} }, { side_effect = "external" })
		expect.eq(blocked.decision, "deny")

		wf_name = "renamed_wf"
		for _, fn in ipairs(evs["option/changed"] or {}) do
			fn({ name = "plugins.workflow.tool_name", value = wf_name })
		end
		local blocked_after = tool_before_voter({ name = "renamed_wf", arguments = {} }, { side_effect = "external" })
		expect.eq(blocked_after.decision, "deny")

		local failed = plan_cmd.run("do something")
		expect.eq(failed.status, "rejected")
		expect.eq(failed.reason, "rate limited")
	end)

	it("restores plan-mode state recorded before a compaction boundary on load and refresh", function()
		local evs = {}
		local seen_reqs = {}
		local pre_compaction = {
			{ version = 1, active = true, entered = true, revision = 1, plan = "# Pre-compact plan" },
		}
		local post_compaction_tail = {}
		local epoch = "compact-e1"
		local service, participant, tool_before_voter
		local tools = {}

		local c_ctx = {
			session = {
				info = function()
					return { session_id = "s-compact", session_epoch = epoch, ephemeral = false, readonly = false }
				end,
				list_records = function(_, kind, req)
					expect.eq(kind, "plan-mode/state")
					seen_reqs[#seen_reqs + 1] = req
					if req and req.loaded_only then
						return { data = post_compaction_tail }
					end
					if req and req.cursor == "tail-page" then
						return { data = post_compaction_tail }
					end
					return { data = pre_compaction, next_cursor = "tail-page" }
				end,
				add_record = function(_, _, value)
					post_compaction_tail[#post_compaction_tail + 1] = value
					return { durable = true }
				end,
			},
			ui = { invalidate = function() end, widget = function() end },
			commands = { register = function() end },
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			agent = {
				step_participant = function(_, _, fn)
					participant = fn
				end,
				get = function()
					return { busy = false }
				end,
				register_activity = function() end,
			},
			llm = {
				current = function()
					return nil
				end,
				raw_effort = function()
					return nil
				end,
				effort_options = function()
					return nil
				end,
				select_effort = function() end,
				scoped_effort = function()
					return nil
				end,
				active_scope = function()
					return nil
				end,
			},
			policy = {
				voter = function(_, ev, fn)
					if ev == "tool/before" then
						tool_before_voter = fn
					end
				end,
			},
			bus = { emit = function() end },
			on = function(_, ev, fn)
				evs[ev] = evs[ev] or {}
				evs[ev][#evs[ev] + 1] = fn
			end,
			after = function()
				return { cancel = function() end }
			end,
			effect = function() end,
			provide = function(_, name, svc)
				if name == "plan_mode" then
					service = svc
				end
			end,
			spawn = spawn,
		}

		-- Negative contrast: tail-only read misses pre-compaction state.
		local tail_only = require("mare_lib").all_records(c_ctx.session, "plan-mode/state", { loaded_only = true })
		expect.eq(#tail_only, 0)

		-- 1. Initial load (`build`) on a compacted session with state only before compaction.
		seen_reqs = {}
		plugin.apply(c_ctx, support.default_config(plugin))
		expect.eq(#seen_reqs, 2)
		expect.eq(seen_reqs[1].branch, "all")
		expect.eq(seen_reqs[1].loaded_only, false)
		expect.eq(seen_reqs[2].loaded_only, false)
		expect.eq(service.active(), true)
		expect.eq(service.state().entered, true)
		expect.eq(service.state().revision, 1)
		expect.truthy(participant(nil, { messages = {} }))
		expect.eq(tools.exit_plan_mode.admit({}), true)
		local blocked = tool_before_voter({ name = "write", arguments = {} }, { side_effect = "write" })
		expect.eq(blocked.decision, "deny")

		-- 2. In-place refresh (`M.restore` same session identity) sees pre-compaction `entered = true`
		--    combined with post-compaction `active = false`.
		post_compaction_tail = {
			{ version = 1, active = false, entered = false, revision = 2 },
		}
		seen_reqs = {}
		for _, fn in ipairs(evs["session/changed"] or {}) do
			fn()
		end
		expect.eq(#seen_reqs, 2)
		expect.eq(seen_reqs[1].loaded_only, false)
		expect.eq(seen_reqs[2].loaded_only, false)
		expect.eq(service.active(), false)
		expect.eq(service.state().revision, 2)
		expect.eq(service.state().entered, true)
		expect.eq(tools.exit_plan_mode.admit({}), true)

		-- 3. Switching to another compacted session with only pre-compaction `active = true`.
		post_compaction_tail = {}
		epoch = "compact-e2"
		seen_reqs = {}
		for _, fn in ipairs(evs["session/changed"] or {}) do
			fn()
		end
		expect.eq(#seen_reqs, 2)
		expect.eq(seen_reqs[1].loaded_only, false)
		expect.eq(seen_reqs[2].loaded_only, false)
		expect.eq(service.active(), true)
		expect.eq(service.state().revision, 1)
		expect.eq(service.state().entered, true)
	end)

	it("applies live plan_effort and effort_scope config updates while preserving command overrides", function()
		local notices = {}
		mare.ui.notify = function(v)
			notices[#notices + 1] = v
		end
		mare.ui.can_respond = function()
			return false
		end
		local events = {}
		local command, service
		local global_efforts, scoped_efforts, active_scope = {}, {}, nil
		local model = { ref = "faux/echo", context_window = 100000, options = { "low", "medium", "high" } }
		local mock_llm = {
			current = function()
				return model
			end,
			effort_options = function(_, m)
				return m and m.options or nil
			end,
			clamp_effort = function(_, m, wanted)
				if not m or not m.options then
					return nil
				end
				if wanted then
					for _, opt in ipairs(m.options) do
						if opt == wanted then
							return opt
						end
					end
					return nil
				end
				if active_scope and scoped_efforts[active_scope] and scoped_efforts[active_scope][m.ref] then
					return scoped_efforts[active_scope][m.ref]
				end
				return global_efforts[m.ref] or "medium"
			end,
			effort = function(self)
				return self:clamp_effort(model)
			end,
			set_effort = function(_, level, opts)
				opts = opts or {}
				if opts.scope_name then
					scoped_efforts[opts.scope_name] = scoped_efforts[opts.scope_name] or {}
					scoped_efforts[opts.scope_name][model.ref] = level
				end
				if not opts.scope_name or opts.also_global then
					global_efforts[model.ref] = level
				end
			end,
			scoped_effort = function(_, scope, m)
				local target = m or model
				return target and scoped_efforts[scope] and scoped_efforts[scope][target.ref] or nil
			end,
			clear_scope = function(_, scope, m)
				local target = m or model
				if target and scoped_efforts[scope] then
					scoped_efforts[scope][target.ref] = nil
				end
			end,
			active_scope = function()
				return active_scope
			end,
			set_active_scope = function(_, s)
				active_scope = s
			end,
		}
		local records = {}
		local l_ctx = {
			session = {
				info = function()
					return { session_id = "s-live-effort", session_epoch = "e1", ephemeral = true, readonly = false }
				end,
				list_records = function()
					return { data = records }
				end,
				add_record = function(_, _, value)
					records[#records + 1] = value
					return { durable = true }
				end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end, widget = function() end },
			commands = {
				register = function(_, _, def)
					command = def
				end,
			},
			tools = { register = function() end },
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				register_activity = function() end,
				notify = function() end,
				steer = function() end,
				prompt = function() end,
			},
			llm = mock_llm,
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				events[name] = events[name] or {}
				events[name][#events[name] + 1] = fn
			end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function(_, name, svc)
				if name == "plan_mode" then
					service = svc
				end
			end,
		}
		local function emit_option(key, val)
			for _, fn in ipairs(events["option/changed"] or {}) do
				fn({ name = key, value = val })
			end
		end

		local cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "plan"
		plugin.apply(l_ctx, cfg)

		command.run("on")
		expect.eq(service.active(), true)
		expect.eq(service.effort().scope, "plan")
		expect.eq(service.effort().configured_effort, "high")
		expect.eq(mock_llm:active_scope(), "plan")
		expect.eq(mock_llm:effort(), "high")

		-- Live update to plan_effort while active updates effort, state, and /plan status.
		cfg.plan_effort = "low"
		emit_option("plugins.plan-mode.plan_effort", "low")
		expect.eq(service.effort().configured_effort, "low")
		expect.eq(service.effort().scoped_effort, "low")
		expect.eq(mock_llm:effort(), "low")
		command.run("status")
		expect.truthy(notices[#notices]:find("effort: low (plan)", 1, true))

		-- Clearing plan_effort at runtime clears the config-applied plan scope.
		cfg.plan_effort = nil
		emit_option("plugins.plan-mode.plan_effort", nil)
		expect.eq(service.effort().configured_effort, nil)
		expect.eq(service.effort().scoped_effort, nil)
		expect.eq(mock_llm:active_scope(), nil)
		expect.eq(mock_llm:effort(), "medium")

		-- Setting plan_effort and switching effort_scope to global applies globally.
		cfg.plan_effort = "high"
		emit_option("plugins.plan-mode.plan_effort", "high")
		expect.eq(mock_llm:active_scope(), "plan")
		expect.eq(mock_llm:effort(), "high")

		cfg.effort_scope = "global"
		emit_option("plugins.plan-mode.effort_scope", "global")
		expect.eq(service.effort().scope, "global")
		expect.eq(mock_llm:active_scope(), nil)
		expect.eq(mock_llm:effort(), "high")
		command.run("off")
		expect.eq(mock_llm:effort(), "high")

		-- Switching effort_scope back to plan applies plan scope on next activation.
		cfg.effort_scope = "plan"
		emit_option("plugins.plan-mode.effort_scope", "plan")
		expect.eq(service.effort().scope, "plan")
		command.run("on")
		expect.eq(mock_llm:active_scope(), "plan")
		expect.eq(mock_llm:effort(), "high")

		-- Explicit /plan effort and /plan effort scope overrides are preserved across live cfg updates.
		expect.eq(command.run("effort low"), nil)
		expect.eq(command.run("effort scope global"), nil)
		expect.eq(service.effort().scope, "global")
		expect.eq(mock_llm:effort(), "low")

		cfg.plan_effort = "high"
		emit_option("plugins.plan-mode.plan_effort", "high")
		cfg.effort_scope = "plan"
		emit_option("plugins.plan-mode.effort_scope", "plan")
		expect.eq(service.effort().scope, "global")
		expect.eq(mock_llm:effort(), "low")
	end)

	it("tracks config provenance across global scope, scope-only command, and plugin reload", function()
		mare.ui.notify = function() end
		mare.ui.can_respond = function()
			return false
		end
		local model = { ref = "faux/echo", context_window = 100000, options = { "low", "medium", "high" } }
		local global_efforts, scoped_efforts, scoped_cleared, persisted_scoped, active_scope = {}, {}, {}, {}, nil
		local active_events = nil
		local mock_llm = {
			current = function()
				return model
			end,
			effort_options = function(_, m)
				return m and m.options or nil
			end,
			clamp_effort = function(_, m, wanted)
				if not m or not m.options then
					return nil
				end
				if wanted then
					for _, opt in ipairs(m.options) do
						if opt == wanted then
							return opt
						end
					end
					return nil
				end
				if active_scope then
					local s = not (scoped_cleared[active_scope] and scoped_cleared[active_scope][m.ref])
						and (
							(scoped_efforts[active_scope] and scoped_efforts[active_scope][m.ref])
							or (persisted_scoped[active_scope] and persisted_scoped[active_scope][m.ref])
						)
					if s then
						return s
					end
				end
				return global_efforts[m.ref] or "medium"
			end,
			effort = function(self)
				return self:clamp_effort(model)
			end,
			set_effort = function(_, level, opts)
				opts = opts or {}
				if opts.scope_name then
					scoped_efforts[opts.scope_name] = scoped_efforts[opts.scope_name] or {}
					scoped_efforts[opts.scope_name][model.ref] = level
					if scoped_cleared[opts.scope_name] then
						scoped_cleared[opts.scope_name][model.ref] = nil
					end
					if opts.save ~= false then
						persisted_scoped[opts.scope_name] = persisted_scoped[opts.scope_name] or {}
						persisted_scoped[opts.scope_name][model.ref] = level
					end
				end
				if not opts.scope_name or opts.also_global then
					global_efforts[model.ref] = level
				end
			end,
			scoped_effort = function(_, scope, m)
				local target = m or model
				if not target or (scoped_cleared[scope] and scoped_cleared[scope][target.ref]) then
					return nil
				end
				return (scoped_efforts[scope] and scoped_efforts[scope][target.ref])
					or (persisted_scoped[scope] and persisted_scoped[scope][target.ref])
					or nil
			end,
			clear_scope = function(self, scope, m, opts)
				local target = m or model
				if not target then
					return
				end
				if scoped_efforts[scope] then
					scoped_efforts[scope][target.ref] = nil
				end
				if opts and opts.save == false then
					scoped_cleared[scope] = scoped_cleared[scope] or {}
					scoped_cleared[scope][target.ref] = true
				else
					if scoped_cleared[scope] then
						scoped_cleared[scope][target.ref] = nil
					end
					if persisted_scoped[scope] then
						persisted_scoped[scope][target.ref] = nil
					end
				end
				if active_scope == scope then
					active_scope = nil
					if active_events then
						local ev = {
							model = target,
							effort = self:effort(),
							global_effort = global_efforts[target.ref] or "medium",
							scope = active_scope,
							scoped_only = true,
							params_only = true,
						}
						for _, fn in ipairs(active_events["llm/model-changed"] or {}) do
							fn(ev)
						end
					end
				end
			end,
			active_scope = function()
				return active_scope
			end,
			set_active_scope = function(self, s)
				active_scope = s
				if model and active_events then
					local ev = {
						model = model,
						effort = self:effort(),
						global_effort = global_efforts[model.ref] or "medium",
						scope = active_scope,
						scoped_only = true,
						params_only = true,
					}
					for _, fn in ipairs(active_events["llm/model-changed"] or {}) do
						fn(ev)
					end
				end
			end,
		}
		local records = {}
		local function mount_instance(cfg_overrides)
			local events, disposes = {}, {}
			active_events = events
			local command, service
			local l_ctx = {
				session = {
					info = function()
						return { session_id = "s-prov", session_epoch = "e1", ephemeral = true, readonly = false }
					end,
					list_records = function()
						return { data = records }
					end,
					add_record = function(_, _, value)
						records[#records + 1] = value
						return { durable = true }
					end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = { invalidate = function() end, widget = function() end },
				commands = {
					register = function(_, _, def)
						command = def
					end,
				},
				tools = { register = function() end },
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false, queued = 0 }
					end,
					register_activity = function() end,
					notify = function() end,
					steer = function() end,
					prompt = function() end,
				},
				llm = mock_llm,
				policy = { voter = function() end },
				bus = { emit = function() end },
				on = function(_, name, fn)
					events[name] = events[name] or {}
					events[name][#events[name] + 1] = fn
				end,
				effect = function(_, setup)
					disposes[#disposes + 1] = setup()
				end,
				spawn = spawn,
				provide = function(_, name, svc)
					if name == "plan_mode" then
						service = svc
					end
				end,
			}
			local cfg = support.default_config(plugin)
			for k, v in pairs(cfg_overrides or {}) do
				cfg[k] = v
			end
			plugin.apply(l_ctx, cfg)
			return {
				cfg = cfg,
				command = command,
				service = service,
				emit_option = function(key, val)
					for _, fn in ipairs(events["option/changed"] or {}) do
						fn({ name = key, value = val })
					end
				end,
				dispose = function()
					for i = #disposes, 1, -1 do
						if type(disposes[i]) == "function" then
							disposes[i]()
						end
					end
				end,
			}
		end

		-- 1. Start in global scope -> switch effort_scope to plan -> update/clear plan_effort.
		local inst1 = mount_instance({ plan_effort = "high", effort_scope = "global" })
		inst1.command.run("on")
		expect.eq(mock_llm:effort(), "high")
		expect.eq(mock_llm:scoped_effort("plan", model), "high")

		inst1.cfg.effort_scope = "plan"
		inst1.emit_option("plugins.plan-mode.effort_scope", "plan")
		expect.eq(mock_llm:active_scope(), "plan")
		expect.eq(mock_llm:effort(), "high")

		inst1.cfg.plan_effort = "low"
		inst1.emit_option("plugins.plan-mode.plan_effort", "low")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		expect.eq(mock_llm:effort(), "low")

		inst1.cfg.plan_effort = nil
		inst1.emit_option("plugins.plan-mode.plan_effort", nil)
		expect.eq(mock_llm:scoped_effort("plan", model), nil)
		expect.eq(mock_llm:active_scope(), nil)

		-- 2. Scope-only `/plan effort scope global` must NOT freeze config effort into an override.
		inst1.cfg.plan_effort = "high"
		inst1.emit_option("plugins.plan-mode.plan_effort", "high")
		expect.eq(mock_llm:effort(), "high")
		expect.eq(inst1.command.run("effort scope global"), nil)
		expect.eq(inst1.service.effort().scope, "global")
		expect.eq(mock_llm:effort(), "high")

		inst1.cfg.plan_effort = "low"
		inst1.emit_option("plugins.plan-mode.plan_effort", "low")
		expect.eq(mock_llm:effort(), "low")

		-- 3. Reloading plugin reconciles config-applied plan effort to the new config (or clears it).
		inst1.dispose()
		local inst2 = mount_instance({ plan_effort = "high", effort_scope = "plan" })
		expect.eq(mock_llm:scoped_effort("plan", model), "high")
		expect.eq(mock_llm:effort(), "high")

		-- Reload again with plan_effort cleared: config-applied value must NOT remain stuck as "high".
		inst2.dispose()
		local inst3 = mount_instance({ plan_effort = false, effort_scope = "plan" })
		expect.eq(mock_llm:scoped_effort("plan", model), nil)
		expect.eq(mock_llm:active_scope(), nil)

		-- 4. Host-saved persisted scoped effort survives reload untouched when config has no plan_effort.
		inst3.dispose()
		persisted_scoped.plan = { [model.ref] = "low" }
		scoped_cleared.plan = {}
		local inst4 = mount_instance({ plan_effort = false, effort_scope = "plan" })
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		expect.eq(mock_llm:effort(), "low")
		inst4.dispose()
		local inst5 = mount_instance({ plan_effort = false, effort_scope = "plan" })
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		expect.eq(mock_llm:effort(), "low")
		inst5.dispose()

		-- 5. Host-saved persisted scoped effort + global config (plan_effort = high, effort_scope = global):
		--    global path must NOT overwrite host-saved "low" in plan scope!
		persisted_scoped.plan = { [model.ref] = "low" }
		scoped_efforts.plan = {}
		scoped_cleared.plan = {}
		global_efforts = {}
		active_scope = nil
		records = {}
		local inst6 = mount_instance({ plan_effort = "high", effort_scope = "global" })
		inst6.command.run("on")
		expect.eq(mock_llm:effort(), "high")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		inst6.cfg.effort_scope = "plan"
		inst6.emit_option("plugins.plan-mode.effort_scope", "plan")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		expect.eq(mock_llm:effort(), "low")
		inst6.cfg.plan_effort = "medium"
		inst6.emit_option("plugins.plan-mode.plan_effort", "medium")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		inst6.dispose()
		local inst7 = mount_instance({ plan_effort = false, effort_scope = "plan" })
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		inst7.dispose()
	end)

	it("preserves external matching set_effort and converges interleaved option/changed updates", function()
		mare.ui.notify = function() end
		mare.ui.can_respond = function()
			return false
		end
		local model = { ref = "faux/echo", context_window = 100000, options = { "low", "medium", "high" } }
		local global_efforts, scoped_efforts, scoped_cleared, persisted_scoped, active_scope = {}, {}, {}, {}, nil
		local events = {}
		local on_set_effort_hook = nil
		local mock_llm = {
			current = function()
				return model
			end,
			effort_options = function(_, m)
				return m and m.options or nil
			end,
			clamp_effort = function(_, m, wanted)
				if not m or not m.options then
					return nil
				end
				if wanted then
					for _, opt in ipairs(m.options) do
						if opt == wanted then
							return opt
						end
					end
					return nil
				end
				if active_scope then
					local s = not (scoped_cleared[active_scope] and scoped_cleared[active_scope][m.ref])
						and (
							(scoped_efforts[active_scope] and scoped_efforts[active_scope][m.ref])
							or (persisted_scoped[active_scope] and persisted_scoped[active_scope][m.ref])
						)
					if s then
						return s
					end
				end
				return global_efforts[m.ref] or "medium"
			end,
			effort = function(self)
				return self:clamp_effort(model)
			end,
			set_effort = function(self, level, opts)
				opts = opts or {}
				if opts.scope_name then
					scoped_efforts[opts.scope_name] = scoped_efforts[opts.scope_name] or {}
					scoped_efforts[opts.scope_name][model.ref] = level
					if scoped_cleared[opts.scope_name] then
						scoped_cleared[opts.scope_name][model.ref] = nil
					end
					if opts.save ~= false then
						persisted_scoped[opts.scope_name] = persisted_scoped[opts.scope_name] or {}
						persisted_scoped[opts.scope_name][model.ref] = level
					end
				end
				if not opts.scope_name or opts.also_global then
					global_efforts[model.ref] = level
				end
				local ev = {
					model = model,
					effort = self:effort(),
					global_effort = global_efforts[model.ref] or "medium",
					scope = active_scope,
					scoped_only = (opts.scope_name ~= nil and not opts.also_global),
					params_only = true,
				}
				for _, fn in ipairs(events["llm/model-changed"] or {}) do
					fn(ev)
				end
				if on_set_effort_hook then
					on_set_effort_hook(level, opts)
				end
			end,
			global_effort = function(_, m)
				local target = m or model
				if not target then
					return nil
				end
				return global_efforts[target.ref] or "medium"
			end,
			scoped_effort = function(_, scope, m)
				local target = m or model
				if not target or (scoped_cleared[scope] and scoped_cleared[scope][target.ref]) then
					return nil
				end
				return (scoped_efforts[scope] and scoped_efforts[scope][target.ref])
					or (persisted_scoped[scope] and persisted_scoped[scope][target.ref])
					or nil
			end,
			clear_scope = function(self, scope, m, opts)
				local target = m or model
				if not target then
					return
				end
				if scoped_efforts[scope] then
					scoped_efforts[scope][target.ref] = nil
				end
				if opts and opts.save == false then
					scoped_cleared[scope] = scoped_cleared[scope] or {}
					scoped_cleared[scope][target.ref] = true
				else
					if scoped_cleared[scope] then
						scoped_cleared[scope][target.ref] = nil
					end
					if persisted_scoped[scope] then
						persisted_scoped[scope][target.ref] = nil
					end
				end
				if active_scope == scope then
					active_scope = nil
					local ev = {
						model = target,
						effort = self:effort(),
						global_effort = global_efforts[target.ref] or "medium",
						scope = active_scope,
						scoped_only = true,
						params_only = true,
					}
					for _, fn in ipairs(events["llm/model-changed"] or {}) do
						fn(ev)
					end
				end
			end,
			active_scope = function()
				return active_scope
			end,
			set_active_scope = function(self, s)
				active_scope = s
				if model then
					local ev = {
						model = model,
						effort = self:effort(),
						global_effort = global_efforts[model.ref] or "medium",
						scope = active_scope,
						scoped_only = true,
						params_only = true,
					}
					for _, fn in ipairs(events["llm/model-changed"] or {}) do
						fn(ev)
					end
				end
			end,
		}
		local records, disposes, command, service = {}, {}, nil, nil
		local function dispose_current()
			for i = #disposes, 1, -1 do
				if type(disposes[i]) == "function" then
					disposes[i]()
				end
			end
			disposes = {}
		end
		local l_ctx = {
			session = {
				info = function()
					return { session_id = "s-race", session_epoch = "e1", ephemeral = true, readonly = false }
				end,
				list_records = function()
					return { data = records }
				end,
				add_record = function(_, _, value)
					records[#records + 1] = value
					return { durable = true }
				end,
			},
			context = { invalidate = function() end, section = function() end },
			ui = { invalidate = function() end, widget = function() end },
			commands = {
				register = function(_, _, def)
					command = def
				end,
			},
			tools = { register = function() end },
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false, queued = 0 }
				end,
				register_activity = function() end,
				notify = function() end,
				steer = function() end,
				prompt = function() end,
			},
			llm = mock_llm,
			policy = { voter = function() end },
			bus = { emit = function() end },
			on = function(_, name, fn)
				events[name] = events[name] or {}
				events[name][#events[name] + 1] = fn
			end,
			effect = function(_, setup)
				disposes[#disposes + 1] = setup()
			end,
			spawn = spawn,
			provide = function(_, name, svc)
				if name == "plan_mode" then
					service = svc
				end
			end,
		}
		local cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "plan"
		plugin.apply(l_ctx, cfg)
		command.run("on")
		expect.eq(mock_llm:effort(), "high")

		-- 0. Non-concurrent plan_mode lifecycle: set_active_scope("plan") and set_active_scope(nil)
		--    emit llm/model-changed { scoped_only = true, params_only = true } in Mare host, which must
		--    NOT wipe applied_config_effort before live config updates or unload cleanup.
		cfg.plan_effort = "medium"
		for _, fn in ipairs(events["option/changed"] or {}) do
			fn({ name = "plugins.plan-mode.plan_effort", value = "medium" })
		end
		expect.eq(mock_llm:scoped_effort("plan", model), "medium")
		expect.eq(mock_llm:effort(), "medium")
		dispose_current()
		expect.eq(mock_llm:scoped_effort("plan", model), nil)

		-- Reset clean instance for external matching test:
		events, disposes = {}, {}
		scoped_efforts, scoped_cleared, persisted_scoped, global_efforts, active_scope = {}, {}, {}, {}, nil
		records = {}
		cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "plan"
		plugin.apply(l_ctx, cfg)
		command.run("on")
		expect.eq(mock_llm:effort(), "high")

		-- 1. External caller explicitly saves the SAME effort level ("high") via llm:set_effort:
		--    subsequent config change to "medium" must NOT clear or overwrite external caller's "high".
		mock_llm:set_effort("high", { scope_name = "plan", save = true })
		cfg.plan_effort = "medium"
		for _, fn in ipairs(events["option/changed"] or {}) do
			fn({ name = "plugins.plan-mode.plan_effort", value = "medium" })
		end
		expect.eq(mock_llm:scoped_effort("plan", model), "high")
		expect.eq(mock_llm:effort(), "high")

		-- Clear external override back to config-managed "medium"
		expect.eq(command.run("effort clear"), nil)
		mock_llm:clear_scope("plan", model, { save = true })
		-- Reset test to fresh config-managed state via /plan effort clear + fresh cfg
		expect.eq(command.run("off"), nil)
		dispose_current()
		-- Re-mount clean instance for interleaved barrier test in plan scope: high -> low -> medium
		events, disposes = {}, {}
		scoped_efforts, scoped_cleared, persisted_scoped, global_efforts, active_scope = {}, {}, {}, {}, nil
		records = {}
		plugin.apply(l_ctx, cfg)
		cfg.plan_effort = "high"
		cfg.effort_scope = "plan"
		command.run("on")
		expect.eq(mock_llm:effort(), "high")

		local entered_tx, entered_rx = mare.task.channel()
		local gate_tx, gate_rx = mare.task.channel()
		local armed = true
		on_set_effort_hook = function(level)
			if armed and level == "low" then
				armed = false
				entered_tx:send(true)
				gate_rx:recv()
			end
		end

		local t1_tx, t1_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg.plan_effort = "low"
			for _, fn in ipairs(events["option/changed"] or {}) do
				fn({ name = "plugins.plan-mode.plan_effort", value = "low" })
			end
			t1_tx:send(true)
		end)
		expect.truthy(entered_rx:recv())

		-- Notification B fires while A is yielded inside llm:set_effort("low"):
		local t2_tx, t2_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg.plan_effort = "medium"
			for _, fn in ipairs(events["option/changed"] or {}) do
				fn({ name = "plugins.plan-mode.plan_effort", value = "medium" })
			end
			t2_tx:send(true)
		end)
		expect.truthy(t2_rx:recv())
		gate_tx:send(true)
		t1_rx:recv()

		expect.eq(service.effort().configured_effort, "medium")
		expect.eq(mock_llm:scoped_effort("plan", model), "medium")
		expect.eq(mock_llm:effort(), "medium")
		dispose_current()

		-- 3. Deterministic barrier-interleaved test in GLOBAL scope: high -> low -> medium must converge to "medium".
		events, disposes = {}, {}
		scoped_efforts, scoped_cleared, persisted_scoped, global_efforts, active_scope = {}, {}, {}, {}, nil
		records = {}
		on_set_effort_hook = nil
		cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "global"
		plugin.apply(l_ctx, cfg)
		command.run("on")
		expect.eq(mock_llm:effort(), "high")
		expect.eq(mock_llm:global_effort(), "high")

		local g_entered_tx, g_entered_rx = mare.task.channel()
		local g_gate_tx, g_gate_rx = mare.task.channel()
		local g_armed = true
		on_set_effort_hook = function(level)
			if g_armed and level == "low" then
				g_armed = false
				g_entered_tx:send(true)
				g_gate_rx:recv()
			end
		end

		local gt1_tx, gt1_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg.plan_effort = "low"
			for _, fn in ipairs(events["option/changed"] or {}) do
				fn({ name = "plugins.plan-mode.plan_effort", value = "low" })
			end
			gt1_tx:send(true)
		end)
		expect.truthy(g_entered_rx:recv())

		local gt2_tx, gt2_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg.plan_effort = "medium"
			for _, fn in ipairs(events["option/changed"] or {}) do
				fn({ name = "plugins.plan-mode.plan_effort", value = "medium" })
			end
			gt2_tx:send(true)
		end)
		expect.truthy(gt2_rx:recv())
		g_gate_tx:send(true)
		gt1_rx:recv()

		expect.eq(service.effort().configured_effort, "medium")
		expect.eq(service.effort().scope, "global")
		expect.eq(mock_llm:global_effort(), "medium")
		expect.eq(mock_llm:scoped_effort("plan", model), "medium")
		expect.eq(mock_llm:effort(), "medium")
		dispose_current()

		-- 4. Shadowed plan_effort config update while an explicit /plan effort override is active in global scope
		--    must NOT invalidate global_applied_generation or overwrite external global effort.
		events, disposes = {}, {}
		scoped_efforts, scoped_cleared, persisted_scoped, global_efforts, active_scope = {}, {}, {}, {}, nil
		records = {}
		local set_effort_calls = 0
		on_set_effort_hook = function()
			set_effort_calls = set_effort_calls + 1
		end
		cfg = support.default_config(plugin)
		cfg.plan_effort = "high"
		cfg.effort_scope = "global"
		plugin.apply(l_ctx, cfg)
		command.run("on")
		expect.eq(mock_llm:global_effort(), "high")

		expect.eq(command.run("effort low global"), nil)
		expect.eq(mock_llm:global_effort(), "low")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")

		-- External user update to global effort while plan-mode stays active with explicit override:
		mock_llm:set_effort("high", { save = true })
		expect.eq(mock_llm:global_effort(), "high")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")

		local calls_before = set_effort_calls
		cfg.plan_effort = "medium"
		for _, fn in ipairs(events["option/changed"] or {}) do
			fn({ name = "plugins.plan-mode.plan_effort", value = "medium" })
		end
		expect.eq(set_effort_calls, calls_before)
		expect.eq(mock_llm:global_effort(), "high")
		expect.eq(mock_llm:effort(), "high")
		expect.eq(mock_llm:scoped_effort("plan", model), "low")
		dispose_current()
	end)

	it("detects and refreshes custom workflow tool_name via real options and option/changed contracts", function()
		local make_gate = support.load_lua("plugins/plan-mode/lua/plan_mode/gate.lua")
		local function new_gate_harness(opts)
			opts = opts or {}
			local events = {}
			local active = opts.active ~= false
			local cfg = {
				enforce = opts.enforce ~= false,
				allow_tools = opts.allow_tools or {},
			}
			local state = {
				current = function()
					return { active = active }
				end,
			}
			local options_service = opts.options_service
			local ctx = {
				on = function(_, ev, fn)
					events[ev] = events[ev] or {}
					events[ev][#events[ev] + 1] = fn
				end,
			}
			local gate = make_gate(cfg, state, function()
				return options_service
			end, ctx)
			return {
				gate = gate,
				set_options_service = function(svc)
					options_service = svc
				end,
				emit_option_changed = function(payload)
					for _, fn in ipairs(events["option/changed"] or {}) do
						fn(payload)
					end
				end,
			}
		end

		local function make_callable_options(get_impl)
			return {
				get = setmetatable({}, {
					__call = function(_, self, keys, opts)
						assert(type(keys) == "table" and keys.keys == nil, "options:get expects string[] keys")
						for i = 1, #keys do
							assert(type(keys[i]) == "string", "options:get keys must be strings")
						end
						return get_impl(self, keys, opts)
					end,
				}),
			}
		end

		-- 1a. Default gate settings with default "workflow" tool name.
		local default_h = new_gate_harness({
			options_service = make_callable_options(function(_, keys)
				expect.eq(keys[1], "plugins.workflow.tool_name")
				return { ["plugins.workflow.tool_name"] = "workflow" }
			end),
		})
		local default_deny = default_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" })
		expect.eq(default_deny.decision, "deny")
		expect.eq(default_deny.reason, "Subagents cannot be spawned or steered in plan mode")

		-- 1b. Default gate settings with startup custom workflow tool name.
		local current_wf = "custom_wf"
		local custom_h = new_gate_harness({
			options_service = make_callable_options(function(_, keys)
				if keys[1] == "plugins.workflow.tool_name" and current_wf ~= nil then
					return { ["plugins.workflow.tool_name"] = current_wf }
				end
				return {}
			end),
		})
		local custom_deny = custom_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" })
		expect.eq(custom_deny.decision, "deny")
		expect.eq(custom_deny.reason, "Subagents cannot be spawned or steered in plan mode")
		-- Non-active "workflow" name gets normal external classification while custom_wf is configured.
		local normal_ext = custom_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" })
		expect.eq(normal_ext.decision, "allow")
		expect.eq(normal_ext.sandbox.level, "read-only")

		-- 2. Live rename via real option/changed { name, value } + workflow reload updates running gate;
		--    old name falls back to normal external classification while new name gets workflow deny.
		current_wf = "renamed_wf"
		-- Unrelated option/changed or legacy { key = ... } must not invalidate or break resolution.
		custom_h.emit_option_changed({ name = "effort", value = "high" })
		custom_h.emit_option_changed({ key = "plugins.workflow.tool_name" })
		expect.eq(
			custom_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" }).decision,
			"deny"
		)

		custom_h.emit_option_changed({ name = "plugins.workflow.tool_name", value = "renamed_wf" })
		local renamed_deny = custom_h.gate.vote({ name = "renamed_wf", arguments = {} }, { side_effect = "external" })
		expect.eq(renamed_deny.decision, "deny")
		expect.eq(renamed_deny.reason, "Subagents cannot be spawned or steered in plan mode")
		local old_as_external = custom_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" })
		expect.eq(old_as_external.decision, "allow")
		expect.eq(old_as_external.sandbox.level, "read-only")

		-- Clearing back to default "workflow" restores denying "workflow" and treating "renamed_wf" as external.
		current_wf = nil
		custom_h.emit_option_changed({ name = "plugins.workflow.tool_name", value = nil })
		local restored_deny = custom_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" })
		expect.eq(restored_deny.decision, "deny")
		expect.eq(restored_deny.reason, "Subagents cannot be spawned or steered in plan mode")
		local renamed_as_external = custom_h.gate.vote(
			{ name = "renamed_wf", arguments = {} },
			{ side_effect = "external" }
		)
		expect.eq(renamed_as_external.decision, "allow")

		-- 3. Lookup failure or temporarily unavailable options service must not cache "workflow" permanently.
		local flaky_wf = "flaky_custom_wf"
		local should_fail = true
		local flaky_h = new_gate_harness({ options_service = nil })
		-- Service initially unavailable -> falls back to "workflow", does not cache failure.
		expect.eq(
			flaky_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" }).decision,
			"deny"
		)
		flaky_h.set_options_service(make_callable_options(function(_, keys)
			if should_fail then
				error("transient options failure")
			end
			if keys[1] == "plugins.workflow.tool_name" then
				return { ["plugins.workflow.tool_name"] = flaky_wf }
			end
			return {}
		end))
		-- Error during lookup -> falls back to "workflow", does not cache failure.
		expect.eq(
			flaky_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" }).decision,
			"deny"
		)
		-- Once lookup recovers, custom workflow tool name is resolved and denied.
		should_fail = false
		local recovered_deny = flaky_h.gate.vote(
			{ name = "flaky_custom_wf", arguments = {} },
			{ side_effect = "external" }
		)
		expect.eq(recovered_deny.decision, "deny")
		expect.eq(recovered_deny.reason, "Subagents cannot be spawned or steered in plan mode")

		-- 4. Explicit allowlist behavior remains preserved.
		local allow_wf = "custom_wf"
		local allow_h = new_gate_harness({
			allow_tools = { "custom_wf" },
			options_service = make_callable_options(function(_, keys)
				if keys[1] == "plugins.workflow.tool_name" then
					return { ["plugins.workflow.tool_name"] = allow_wf }
				end
				return {}
			end),
		})
		expect.eq(allow_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" }), nil)
		expect.eq(
			allow_h.gate.vote({ name = "subagent", arguments = {} }, { side_effect = "external" }).decision,
			"deny"
		)
		allow_wf = "renamed_wf"
		allow_h.emit_option_changed({ name = "plugins.workflow.tool_name", value = "renamed_wf" })
		expect.eq(allow_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" }), nil)
		expect.eq(
			allow_h.gate.vote({ name = "renamed_wf", arguments = {} }, { side_effect = "external" }).decision,
			"deny"
		)
	end)

	it(
		"normalizes blank workflow tool names, handles parent/concurrent invalidation, and prefers live workflow service",
		function()
			local make_gate = support.load_lua("plugins/plan-mode/lua/plan_mode/gate.lua")
			local function new_harness(opts)
				opts = opts or {}
				local events = {}
				local cfg = { enforce = true, allow_tools = opts.allow_tools or {} }
				local state = {
					current = function()
						return { active = true }
					end,
				}
				local options_svc = opts.options_service
				local workflow_svc = opts.workflow_service
				local ctx = {
					on = function(_, ev, fn)
						events[ev] = events[ev] or {}
						events[ev][#events[ev] + 1] = fn
					end,
				}
				local gate = make_gate(
					cfg,
					state,
					function()
						return options_svc
					end,
					ctx,
					function()
						return workflow_svc
					end
				)
				return {
					gate = gate,
					set_workflow_service = function(svc)
						workflow_svc = svc
					end,
					emit = function(ev, payload)
						for _, fn in ipairs(events[ev] or {}) do
							fn(payload)
						end
					end,
				}
			end

			-- 1. Whitespace-only values ("", "   ", "\t\n") normalize to "workflow".
			for _, blank in ipairs({ "", "   ", "\t\n" }) do
				local current = blank
				local h = new_harness({
					options_service = {
						get = function(_, keys)
							assert(type(keys) == "table" and keys.keys == nil)
							return { ["plugins.workflow.tool_name"] = current }
						end,
					},
				})
				local deny_default = h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" })
				expect.eq(deny_default.decision, "deny")
				expect.eq(deny_default.reason, "Subagents cannot be spawned or steered in plan mode")
				local allow_blank = h.gate.vote({ name = blank, arguments = {} }, { side_effect = "external" })
				expect.eq(allow_blank.decision, "allow")
			end

			-- 2. Parent option invalidation (ev.name == "plugins.workflow") refreshes cached name.
			local parent_wf = "wf_before_parent"
			local parent_h = new_harness({
				options_service = {
					get = function(_, keys)
						assert(type(keys) == "table" and keys.keys == nil)
						return { ["plugins.workflow.tool_name"] = parent_wf }
					end,
				},
			})
			expect.eq(
				parent_h.gate.vote({ name = "wf_before_parent", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			parent_wf = "wf_after_parent"
			parent_h.emit("option/changed", { name = "plugins.workflow", value = { tool_name = "wf_after_parent" } })
			expect.eq(
				parent_h.gate.vote({ name = "wf_after_parent", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(
				parent_h.gate.vote({ name = "wf_before_parent", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)

			-- 3. Concurrent option/changed or reload/completed firing while options:get is in flight
			--    must prevent stale value write-back AND retry so the current caller never gets a stale result.
			local conc_wf = "stale_wf"
			local conc_calls = 0
			local conc_h
			conc_h = new_harness({
				options_service = {
					get = function()
						conc_calls = conc_calls + 1
						if conc_calls == 1 then
							-- Simulate concurrent option/changed arriving before the in-flight get returns.
							conc_wf = "fresh_wf"
							conc_h.emit("option/changed", { name = "plugins.workflow.tool_name", value = "fresh_wf" })
							return { ["plugins.workflow.tool_name"] = "stale_wf" }
						end
						if conc_calls == 2 then
							-- Simulate concurrent reload/completed arriving while second get is in flight.
							conc_wf = "reloaded_wf"
							conc_h.emit("reload/completed", { reloaded = { "workflow" } })
							return { ["plugins.workflow.tool_name"] = "fresh_wf" }
						end
						return { ["plugins.workflow.tool_name"] = conc_wf }
					end,
				},
			})
			-- On the very first vote call, the gate retries across both concurrent invalidations
			-- and converges on "reloaded_wf" (never returning "stale_wf" or "fresh_wf").
			expect.eq(
				conc_h.gate.vote({ name = "stale_wf", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(conc_calls, 3)
			-- Subsequent calls hit the converged cache ("reloaded_wf") without re-querying options:get.
			expect.eq(
				conc_h.gate.vote({ name = "fresh_wf", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(
				conc_h.gate.vote({ name = "reloaded_wf", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(conc_calls, 3)

			-- Also verify immediate convergence to the post-invalidation name on a direct call for the new name.
			local one_hop_wf = "before_hop"
			local one_hop_calls = 0
			local one_hop_h
			one_hop_h = new_harness({
				options_service = {
					get = function()
						one_hop_calls = one_hop_calls + 1
						if one_hop_calls == 1 then
							one_hop_wf = "after_hop"
							one_hop_h.emit(
								"option/changed",
								{ name = "plugins.workflow.tool_name", value = "after_hop" }
							)
							return { ["plugins.workflow.tool_name"] = "before_hop" }
						end
						return { ["plugins.workflow.tool_name"] = one_hop_wf }
					end,
				},
			})
			local hop_deny = one_hop_h.gate.vote({ name = "after_hop", arguments = {} }, { side_effect = "external" })
			expect.eq(hop_deny.decision, "deny")
			expect.eq(hop_deny.reason, "Subagents cannot be spawned or steered in plan mode")
			expect.eq(one_hop_calls, 2)
			expect.eq(
				one_hop_h.gate.vote({ name = "before_hop", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(one_hop_calls, 2)

			-- Succeeding on the 4th (final) attempt within the retry bound.
			local fourth_calls = 0
			local fourth_h
			fourth_h = new_harness({
				options_service = {
					get = function()
						fourth_calls = fourth_calls + 1
						if fourth_calls <= 3 then
							fourth_h.emit(
								"option/changed",
								{ name = "plugins.workflow.tool_name", value = "wf_" .. tostring(fourth_calls + 1) }
							)
							return { ["plugins.workflow.tool_name"] = "stale_" .. tostring(fourth_calls) }
						end
						return { ["plugins.workflow.tool_name"] = "wf_4" }
					end,
				},
			})
			expect.eq(
				fourth_h.gate.vote({ name = "wf_4", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(fourth_calls, 4)
			expect.eq(
				fourth_h.gate.vote({ name = "stale_3", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(fourth_calls, 4)

			-- Retry exhaustion (4/4 attempts invalidated concurrently) must NOT return any known-stale
			-- invalidated value, must leave cache unpoisoned, and next clean query must recover and cache.
			local exh_calls = 0
			local exh_stable = false
			local exh_h
			exh_h = new_harness({
				options_service = {
					get = function()
						exh_calls = exh_calls + 1
						if not exh_stable then
							exh_h.emit(
								"option/changed",
								{ name = "plugins.workflow.tool_name", value = "next_" .. tostring(exh_calls) }
							)
							return { ["plugins.workflow.tool_name"] = "stale_exh_" .. tostring(exh_calls) }
						end
						return { ["plugins.workflow.tool_name"] = "after_exhaust" }
					end,
				},
			})
			expect.eq(
				exh_h.gate.vote({ name = "stale_exh_4", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(exh_calls, 4)
			-- Next clean call recovers, caches "after_exhaust", and denies it without extra queries afterwards.
			exh_stable = true
			expect.eq(
				exh_h.gate.vote({ name = "after_exhaust", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(exh_calls, 5)
			expect.eq(
				exh_h.gate.vote({ name = "stale_exh_4", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(exh_calls, 5)

			-- Error / non-table during retry:
			-- (a) With concurrent invalidation: continues retrying instead of aborting early.
			local err_race_calls = 0
			local err_race_h
			err_race_h = new_harness({
				options_service = {
					get = function()
						err_race_calls = err_race_calls + 1
						if err_race_calls == 1 then
							err_race_h.emit("option/changed", { name = "plugins.workflow.tool_name", value = "r1" })
							error("transient error during invalidation")
						end
						if err_race_calls == 2 then
							err_race_h.emit("reload/completed", { reloaded = { "workflow" } })
							return nil
						end
						return { ["plugins.workflow.tool_name"] = "recovered_after_race" }
					end,
				},
			})
			expect.eq(
				err_race_h.gate.vote({ name = "recovered_after_race", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(err_race_calls, 3)
			expect.eq(
				err_race_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(err_race_calls, 3)

			-- (b) Without concurrent invalidation: stops immediately, returns fallback without poisoning cache, and recovers on next call.
			local err_clean_calls = 0
			local err_clean_fail = true
			local err_clean_h = new_harness({
				options_service = {
					get = function()
						err_clean_calls = err_clean_calls + 1
						if err_clean_fail then
							error("clean lookup failure")
						end
						return { ["plugins.workflow.tool_name"] = "recovered_clean" }
					end,
				},
			})
			expect.eq(
				err_clean_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(err_clean_calls, 1)
			err_clean_fail = false
			expect.eq(
				err_clean_h.gate.vote({ name = "recovered_clean", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(err_clean_calls, 2)
			expect.eq(
				err_clean_h.gate.vote({ name = "workflow", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(err_clean_calls, 2)

			-- Live `workflows` service coming online mid-retry after concurrent reload/completed.
			local mid_live_calls = 0
			local mid_live_h
			mid_live_h = new_harness({
				options_service = {
					get = function()
						mid_live_calls = mid_live_calls + 1
						mid_live_h.set_workflow_service({
							tool_name = function()
								return "live_reloaded_wf"
							end,
						})
						mid_live_h.emit("reload/completed", { reloaded = { "workflow" } })
						return { ["plugins.workflow.tool_name"] = "stale_opt_wf" }
					end,
				},
			})
			expect.eq(
				mid_live_h.gate.vote({ name = "live_reloaded_wf", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)
			expect.eq(mid_live_calls, 1)
			expect.eq(
				mid_live_h.gate.vote({ name = "stale_opt_wf", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
			expect.eq(mid_live_calls, 1)

			-- 4. Reload failure / busy divergence: config committed "renamed_wf", but live workflow service
			--    still runs with registered "custom_wf" -> gate must follow active registered name ("custom_wf").
			local cfg_wf = "custom_wf"
			local live_wf = "custom_wf"
			local div_h = new_harness({
				options_service = {
					get = function()
						return { ["plugins.workflow.tool_name"] = cfg_wf }
					end,
				},
				workflow_service = {
					tool_name = function()
						return live_wf
					end,
				},
			})
			expect.eq(
				div_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" }).decision,
				"deny"
			)

			-- Config updates to "renamed_wf" and option/changed fires, but workflow reload fails/is busy so live_wf remains "custom_wf".
			cfg_wf = "renamed_wf"
			div_h.emit("option/changed", { name = "plugins.workflow.tool_name", value = "renamed_wf" })
			local still_custom = div_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" })
			expect.eq(still_custom.decision, "deny")
			expect.eq(still_custom.reason, "Subagents cannot be spawned or steered in plan mode")
			local premature_new = div_h.gate.vote({ name = "renamed_wf", arguments = {} }, { side_effect = "external" })
			expect.eq(premature_new.decision, "allow")

			-- Once workflow finally reloads with "renamed_wf", gate immediately denies "renamed_wf" and allows "custom_wf".
			live_wf = "renamed_wf"
			div_h.emit("reload/completed", { reloaded = { "workflow" } })
			local now_new = div_h.gate.vote({ name = "renamed_wf", arguments = {} }, { side_effect = "external" })
			expect.eq(now_new.decision, "deny")
			expect.eq(now_new.reason, "Subagents cannot be spawned or steered in plan mode")
			expect.eq(
				div_h.gate.vote({ name = "custom_wf", arguments = {} }, { side_effect = "external" }).decision,
				"allow"
			)
		end
	)

	it("preserves confirmed prior state and surfaces error when all_records fails on restore", function()
		local recs = { { version = 1, active = true, entered = true, revision = 2, plan = "# Saved plan" } }
		local fail_query = false
		local info = { session_id = "pm-err-1", session_epoch = "ep-1", ephemeral = false, readonly = false }
		local listeners, services, sections, widgets, notices, commands, voters = {}, {}, {}, {}, {}, {}, {}
		local logs = {}
		local orig_log, orig_notify = mare.log, mare.ui.notify
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.log = orig_log
				mare.ui.notify = orig_notify
			end,
		})
		mare.log = function(level, msg)
			logs[#logs + 1] = { level = level, msg = msg }
		end
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end

		local ctx = support.adapt_mock({
			session = {
				info = function()
					return info
				end,
				identity = function()
					return "owner:" .. tostring(info.session_id) .. ":" .. tostring(info.session_epoch)
				end,
				entries = function()
					return { { type = "message" } }
				end,
				list_records = function(self, _, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden"
					)
					if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if fail_query then
						return nil, "session store unavailable"
					end
					return { data = recs }
				end,
				add_record = function(self, _, val, opts)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					recs[#recs + 1] = val
					return true
				end,
			},
			context = {
				invalidate = function() end,
				section = function(_, def)
					sections[def.name] = def
				end,
			},
			ui = {
				invalidate = function() end,
				widget = function(_, name, def)
					widgets[name] = def
				end,
			},
			tools = { register = function() end },
			commands = {
				register = function(_, name, def)
					commands[name] = def
				end,
			},
			agent = {
				step_participant = function() end,
				get = function()
					return { busy = false }
				end,
				notify = function() end,
				register_activity = function() end,
			},
			policy = {
				voter = function(_, ev, fn)
					voters[ev] = fn
				end,
				rewriter = function() end,
			},
			bus = { emit = function() end },
			on = function(_, name, fn)
				listeners[name] = listeners[name] or {}
				listeners[name][#listeners[name] + 1] = fn
			end,
			provide = function(_, name, svc)
				services[name] = svc
			end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}, true)
		local function fire(name)
			for _, fn in ipairs(listeners[name] or {}) do
				fn()
			end
		end
		local function widget_text()
			local w = assert(widgets["plan-mode"])
			local lines = w.render(80, 2)
			if type(lines) == "table" and type(lines.items) == "table" then
				lines = lines.items
			end
			if type(lines) ~= "table" or #lines == 0 then
				return ""
			end
			return mare.json.encode(lines)
		end

		plugin.apply(ctx, support.default_config(plugin))
		local svc = assert(services.plan_mode)
		local cmd = assert(commands.plan)
		local gate_vote = assert(voters["tool/before"])
		expect.eq(svc.active(), true)
		expect.eq(svc.state().revision, 2)

		-- Same-session restore failure must surface error, preserve confirmed active plan mode,
		-- show fault in widget + /plan status, and warn once per faulted identity.
		fail_query = true
		local warn_before_same = #notices
		fire("session/transition-completed")
		expect.eq(svc.active(), true)
		expect.eq(svc.state().revision, 2)
		expect.truthy(svc.state().fault)
		expect.truthy(#logs >= 1)
		expect.eq(#notices, warn_before_same + 1)
		expect.eq(notices[#notices].level, "warning")
		expect.truthy(widget_text():find("restore fault", 1, true))
		expect.eq(gate_vote({ name = "write" }, { side_effect = "write" }).decision, "deny")
		-- Repeated restore with same faulted identity does NOT spam duplicate warnings.
		fire("session/transition-completed")
		expect.eq(#notices, warn_before_same + 1)
		local st_before = #notices
		cmd.run("status")
		expect.eq(#notices, st_before + 1)
		expect.truthy(notices[#notices].msg:find("fault (writes blocked)", 1, true))
		expect.truthy(notices[#notices].msg:find("session store unavailable", 1, true))

		-- Recovery on subsequent restore clears fault, clears banner, and loads latest records.
		fail_query = false
		recs[#recs + 1] = { version = 1, active = false, entered = true, revision = 3 }
		fire("session/transition-completed")
		expect.eq(svc.active(), false)
		expect.eq(svc.state().revision, 3)
		expect.eq(svc.state().fault, nil)
		expect.eq(widget_text(), "")

		-- New session restore failure clears previous session state, surfaces fault without blanket write-lock,
		-- renders fault in widget even when active == false, surfaces in /plan status, and warns once.
		logs = {}
		fail_query = true
		local warn_before_new = #notices
		info = { session_id = "pm-err-2", session_epoch = "ep-1", ephemeral = false, readonly = false }
		fire("session/changed")
		expect.eq(svc.active(), false)
		expect.truthy(svc.state().fault)
		expect.truthy(#logs >= 1)
		expect.eq(gate_vote({ name = "write" }, { side_effect = "write" }), nil)
		expect.truthy(widget_text():find("PLAN WARNING", 1, true))
		expect.truthy(widget_text():find("writes unblocked", 1, true))
		expect.eq(#notices, warn_before_new + 1)
		expect.eq(notices[#notices].level, "warning")
		cmd.run("status")
		expect.truthy(notices[#notices].msg:find("fault (writes unblocked)", 1, true))

		-- P2-4 targeted: when valid_count == 0 and corrupt current-format records exist,
		-- same-session restore preserves confirmed state and surfaces fault;
		-- pure unknown/future schema versions still degrade to inactive without faulting.
		fail_query = false
		recs = { { version = 1, active = true, entered = true, revision = 1 } }
		info = { session_id = "pm-err-3", session_epoch = "ep-1", ephemeral = false, readonly = false }
		fire("session/changed")
		expect.eq(svc.active(), true)
		expect.eq(svc.state().fault, nil)

		recs = { { version = 1, active = "corrupt" } }
		fire("session/transition-completed")
		expect.eq(svc.active(), true)
		expect.eq(svc.state().revision, 1)
		expect.truthy(svc.state().fault)

		recs = { "bad" }
		fire("session/transition-completed")
		expect.eq(svc.active(), true)
		expect.eq(svc.state().revision, 1)
		expect.truthy(svc.state().fault)

		recs = { { version = 9, active = true } }
		info = { session_id = "pm-err-4", session_epoch = "ep-1", ephemeral = false, readonly = false }
		fire("session/changed")
		expect.eq(svc.active(), false)
		expect.eq(svc.state().fault, nil)
		expect.eq(widget_text(), "")

		-- #71: fresh session with corrupt_current records keeps conservative write gate (blocks writes),
		-- renders fault in widget + /plan status + once-per-identity warning, rejects /plan on,
		-- and recovers cleanly via /plan off persisting active = false and clearing fault & banner.
		recs = { { version = 1, active = "corrupt" } }
		info = { session_id = "pm-err-5", session_epoch = "ep-1", ephemeral = false, readonly = false }
		local warn_before_corrupt = #notices
		fire("session/changed")
		expect.eq(svc.active(), false)
		expect.truthy(svc.state().fault)
		expect.eq(svc.state().fault_kind, "corrupt_current")
		expect.truthy(svc.state().writes_blocked)
		expect.eq(gate_vote({ name = "write" }, { side_effect = "write" }).decision, "deny")
		expect.truthy(widget_text():find("PLAN WARNING", 1, true))
		expect.truthy(widget_text():find("writes blocked", 1, true))
		expect.eq(#notices, warn_before_corrupt + 1)
		expect.eq(notices[#notices].level, "warning")
		cmd.run("status")
		expect.truthy(notices[#notices].msg:find("fault (writes blocked)", 1, true))
		expect.eq(cmd.run("on").status, "rejected")
		local off_res = cmd.run("off")
		expect.eq(off_res, nil)
		expect.eq(svc.active(), false)
		expect.eq(svc.state().fault, nil)
		expect.eq(svc.state().writes_blocked, false)
		expect.eq(gate_vote({ name = "write" }, { side_effect = "write" }), nil)
		expect.eq(widget_text(), "")
		expect.eq(recs[#recs].version, 1)
		expect.eq(recs[#recs].active, false)

		-- #88: Plan mode off status & exit notices must not say "(local writes blocked)" or "(soft guidance)".
		cmd.run("status")
		local off_status = notices[#notices].msg
		expect.truthy(off_status:find("Plan mode off", 1, true))
		expect.falsy(off_status:find("local writes blocked", 1, true))
		expect.falsy(off_status:find("soft guidance", 1, true))

		cmd.run("on")
		expect.eq(svc.active(), true)
		cmd.run("off")
		local exit_notice = notices[#notices].msg
		expect.truthy(exit_notice:find("Plan mode off", 1, true))
		expect.falsy(exit_notice:find("local writes blocked", 1, true))
		expect.falsy(exit_notice:find("soft guidance", 1, true))
	end)

	it(
		"keeps Plan review body concise, adds exit_plan_mode summary/render, validates/warns plan_effort, and notifies on /plan effort reject (#128, #122, #118, #109)",
		function()
			expect.eq(plugin.config_schema.plan_effort.type, "union")
			local notices = {}
			mare.ui.notify = function(msg, level)
				notices[#notices + 1] = { msg = msg, level = level }
			end
			local selected_opts = nil
			mare.ui.can_respond = function()
				return true
			end
			mare.ui.select = function(opts)
				selected_opts = opts
				return 1
			end
			local tools, cmd = {}, nil
			local model = { ref = "m/1", options = { "low", "medium", "high" } }
			local ctx = {
				llm = {
					current = function()
						return model
					end,
					effort_options = function(_, m)
						return m.options
					end,
					clamp_effort = function(_, m, wanted)
						for _, o in ipairs(m.options) do
							if o == wanted then
								return o
							end
						end
						return "high"
					end,
					effort = function()
						return "medium"
					end,
					set_effort = function()
						error("llm.unknown_effort: bogus")
					end,
					active_scope = function()
						return nil
					end,
					scoped_effort = function()
						return nil
					end,
					set_active_scope = function() end,
					clear_scope = function() end,
				},
				session = {
					info = function()
						return { session_id = "s-p2", session_epoch = "g-1", readonly = false, ephemeral = false }
					end,
					identity = function()
						return "owner:s-p2:g-1"
					end,
					list_records = function()
						return { data = {} }
					end,
					add_record = function()
						return { durable = true }
					end,
				},
				context = { invalidate = function() end, section = function() end },
				ui = {
					invalidate = function() end,
					widget = function() end,
					card = function()
						return true
					end,
				},
				policy = {
					voter = function()
						return function() end
					end,
				},
				commands = {
					register = function(_, _, def)
						cmd = def
					end,
				},
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				agent = {
					step_participant = function() end,
					get = function()
						return { busy = false, queued = 0, turn_id = 1 }
					end,
					register_activity = function() end,
					notify = function() end,
				},
				on = function() end,
				emit = function() end,
				effect = function() end,
				spawn = spawn,
				provide = function() end,
			}

			local bad_cfg = support.default_config(plugin)
			bad_cfg.plan_effort = "bogus"
			local ok_bad = pcall(plugin.apply, ctx, bad_cfg)
			expect.eq(ok_bad, false)

			local cfg = support.default_config(plugin)
			cfg.plan_effort = "max"
			plugin.apply(ctx, cfg)
			cmd.run("on")
			-- Clamping "max" to "high" emits a one-time warning toast (#118)
			local clamp_warn = false
			for _, n in ipairs(notices) do
				if n.level == "warning" and n.msg:find("clamped", 1, true) then
					clamp_warn = true
				end
			end
			expect.truthy(clamp_warn)

			-- Rejected /plan effort emits visible warning toast (#109)
			notices = {}
			local rej = cmd.run("effort bogus")
			expect.eq(rej.status, "rejected")
			expect.eq(notices[#notices].level, "warning")

			-- Plan review uses concise summary body while keeping full Markdown preview (#128) and exit_plan_mode has summary/render (#122)
			local long_plan = "# Build Feature\n\n" .. string.rep("- Step item\n", 40)
			expect.eq(tools.exit_plan_mode.summary({ plan = long_plan }), "ExitPlanMode(Build Feature)")
			local res = tools.exit_plan_mode.execute(
				{ plan = long_plan },
				{ cancel = mare.task.token(), tool_call_id = "c-p2" }
			)
			expect.falsy(res.is_error)
			expect.truthy(selected_opts and type(selected_opts.body) == "string")
			expect.falsy(selected_opts.body:find("- Step item", 1, true))
			expect.truthy(selected_opts.body:find("Build Feature", 1, true))
			expect.truthy(selected_opts.items[1].preview ~= nil)
			expect.truthy(tools.exit_plan_mode.render({ plan = long_plan }, res, false) ~= nil)
			-- #193: review emits clear_context = true for a fresh-session approval
			local fresh = mare.json.encode(tools.exit_plan_mode.render({ plan = "# Ship it" }, {
				content = '{"approved":true,"clear_context":true}',
				details = { approved = true, clear_context = true },
			}, false))
			expect.truthy(fresh:find("Plan approved (fresh session): Ship it", 1, true), fresh)
			local plain = mare.json.encode(tools.exit_plan_mode.render({ plan = "# Ship it" }, {
				content = '{"approved":true}',
				details = { approved = true },
			}, false))
			expect.truthy(plain:find("Plan approved: Ship it", 1, true), plain)

			-- Block-array res.content error/fallback render (#122)
			local err_render = mare.json.encode(tools.exit_plan_mode.render({ plan = long_plan }, {
				content = { { type = "text", text = "Plan review cancelled" } },
				is_error = true,
			}, false))
			expect.falsy(err_render:find("table:", 1, true))
			expect.truthy(err_render:find("Plan review cancelled", 1, true))

			-- Ultra-short 40x10 terminal omits body so bottom key-hint bar remains visible (#128)
			local orig_w, orig_h = mare.ui.width, mare.ui.height
			mare.ui.width = function()
				return 40
			end
			mare.ui.height = function()
				return 10
			end
			local ok_tiny, err_tiny = pcall(function()
				selected_opts = nil
				tools.exit_plan_mode.execute(
					{ plan = long_plan },
					{ cancel = mare.task.token(), tool_call_id = "c-p2b" }
				)
				expect.eq(selected_opts and selected_opts.body, nil)
			end)
			mare.ui.width, mare.ui.height = orig_w, orig_h
			assert(ok_tiny, err_tiny)
		end
	)
	-- Ports Codex core/src/context/world_state/collaboration_mode_tests.rs:40 (an update is applied
	-- once and not again while it stays in history) and dsh packages/plan/plan-mode/tests/
	-- integration.spec.ts:277 (policy on entry, a short status on exit).
	it("keeps the system prompt unchanged and discloses the plan policy once per transition", function()
		local evs, sections, recs = {}, {}, {}
		local participant, participant_opts, cmd
		local orig_notify = mare.ui.notify
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.ui.notify = orig_notify
			end,
		})
		mare.ui.notify = function() end
		local ctx = {
			session = {
				info = function()
					return { session_id = "s-policy", session_epoch = "g1", readonly = false, ephemeral = false }
				end,
				list_records = function()
					return { data = recs }
				end,
				add_record = function(_, _, v)
					recs[#recs + 1] = v
					return { durable = true }
				end,
			},
			context = {
				invalidate = function() end,
				section = function(_, def)
					sections[#sections + 1] = def
				end,
			},
			ui = { invalidate = function() end, widget = function() end },
			commands = {
				register = function(_, _, def)
					cmd = def
				end,
			},
			tools = { register = function() end },
			agent = {
				step_participant = function(_, name, fn, opts)
					expect.eq(name, "plan-mode")
					participant, participant_opts = fn, opts
				end,
				get = function()
					return { busy = false }
				end,
				register_activity = function() end,
				notify = function() end,
			},
			on = function(_, name, fn)
				evs[name] = evs[name] or {}
				table.insert(evs[name], fn)
			end,
			emit = function() end,
			effect = function(_, setup)
				setup()
			end,
			spawn = spawn,
			provide = function() end,
		}
		local cfg = support.default_config(plugin)
		plugin.apply(ctx, cfg)
		expect.eq(participant_opts.output, "transaction")
		local function prompt_text()
			local parts = {}
			for _, def in ipairs(sections) do
				parts[#parts + 1] = tostring(def.text() or "")
			end
			return table.concat(parts, "\0")
		end
		local function step(messages)
			return participant(nil, { messages = messages, turn_id = "t1", step = 1 })
		end
		local function shown(out)
			return {
				role = "user",
				notification = true,
				content = { { type = "text", text = out.disclosures[1].text } },
				context_disclosure = { namespace = "plan-mode", state = out.state },
			}
		end
		local user = { role = "user", content = { { type = "text", text = "plan the change" } } }
		local before = prompt_text()

		expect.eq(step({ user }), nil)
		cmd.run("on")
		expect.eq(prompt_text(), before)
		local entered = step({ user })
		expect.eq(#entered.disclosures, 1)
		expect.eq(entered.disclosures[1].text, cfg.section)
		local history = { user, shown(entered) }
		expect.eq(step(history), nil)
		-- compaction removed the notice while plan mode is still on: the policy comes back once
		expect.eq(step({ user }).disclosures[1].text, cfg.section)

		cmd.run("off")
		expect.eq(prompt_text(), before)
		local left = step(history)
		expect.eq(left.state.active, false)
		expect.match(left.disclosures[1].text, "^Plan mode ended%.")
		history[#history + 1] = shown(left)
		expect.eq(step(history), nil)
		expect.eq(step({ user }), nil)
		-- the user-switch narration already told the model that plan mode is off
		local narrated = {
			role = "user",
			notification = true,
			content = { { type = "text", text = "The user switched plan mode off." } },
		}
		expect.eq(step({ user, shown(entered), narrated }), nil)

		cmd.run("on")
		expect.eq(step(history).disclosures[1].text, cfg.section)
	end)
end)
