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

local config = require("workflow.config")
local summary = require("workflow.summary")

describe("workflow ui", function()
	local orig_get_renderer, orig_hint

	before_each(function()
		orig_get_renderer = mare.ui.get_renderer
		orig_hint = mare.keymap and mare.keymap.hint
	end)

	after_each(function()
		mare.ui.get_renderer = orig_get_renderer
		if mare.keymap then
			mare.keymap.hint = orig_hint
		end
	end)

	it("renders compact and expanded transcript summaries and rebuilds on /resume", function()
		local run = {
			run_id = "wf-sum",
			name = "ui-audit",
			description = "UI/UX audit",
			status = "completed",
			duration_ms = 252000,
			agents = {
				{
					seq = 1,
					label = "a1",
					phase = "Review",
					status = "completed",
					duration_ms = 60000,
					summary = "Looks good",
					usage = { input = 800, output = 400 },
				},
				{ seq = 2, label = "a2", phase = "Verify", status = "failed", duration_ms = 5000, error = "Timed out" },
				{ seq = 3, label = "a3", phase = "Verify", status = "interrupted", duration_ms = 1000 },
			},
		}
		local compact_line = summary.compact_text(run)
		expect.match(compact_line, "✓ ui%-audit")
		expect.match(compact_line, "3 agents")
		expect.match(compact_line, "4m12s")

		local compact_node = mare.json.encode(summary.render_run(run, false))
		expect.match(compact_node, "ui%-audit")
		expect.falsy(compact_node:find("Timed out", 1, true))

		local expanded_node = mare.json.encode(summary.render_run(run, true))
		expect.match(expanded_node, "Review")
		expect.match(expanded_node, "Verify")
		expect.match(expanded_node, "1.2k tok")
		expect.match(expanded_node, "Timed out")
		expect.match(expanded_node, "interrupted")

		-- /resume rebuild via session records
		local entry_renderers = {}
		local ctx = {
			session = {
				list_records = function(_, kind)
					if kind == "workflow/run-start" then
						return {
							data = {
								{ run_id = "wf-res", name = "resumed", description = "From disk", started_at_ms = 10 },
							},
						}
					elseif kind == "workflow/agent-start" then
						return { data = { { run_id = "wf-res", seq = 1, label = "worker", started_at_ms = 11 } } }
					end
					return { data = {} }
				end,
			},
			ui = {
				register_entry_renderer = function(_, kind, def)
					entry_renderers[kind] = def
				end,
				invalidate = function() end,
			},
			on = function() end,
		}
		local sum_inst = summary.create(ctx, { session = ctx.session })
		sum_inst.rebuild()
		expect.eq(#sum_inst.list(), 1)
		expect.eq(sum_inst.list()[1].status, "interrupted")
		expect.truthy(entry_renderers["workflow/run-start"])
		local entry_compact =
			mare.json.encode(entry_renderers["workflow/run-start"].compact({ data = { run_id = "wf-res" } }))
		expect.match(entry_compact, "resumed")
		expect.match(entry_compact, "interrupted")

		-- Live running run does NOT commit a permanent transcript summary at run-start;
		-- render_tool handles completed runs cleanly and rebuilds lazily if transcript rebuilds out of order.
		local live_run = {
			run_id = "wf-live-1",
			name = "live-audit",
			description = "Live",
			status = "running",
			recorded_in_session = true,
			agents = { { seq = 1, label = "w1", status = "running" } },
		}
		sum_inst.track_run(live_run)
		expect.eq(entry_renderers["workflow/run-start"].compact({ data = { run_id = "wf-live-1" } }), nil)
		expect.eq(entry_renderers["workflow/run-start"].expanded({ data = { run_id = "wf-live-1" } }), nil)
		live_run.status = "completed"
		live_run.completed = 1
		live_run.duration_ms = 1200
		local done_tool_compact = mare.json.encode(
			sum_inst.render_tool({ meta = { name = "live-audit" } }, { details = { run = live_run } }, false)
		)
		expect.match(done_tool_compact, "live%-audit")
		expect.match(done_tool_compact, "1 agent")

		-- engine tracks run BEFORE writer.run_start records so live scrollback finds by_id immediately
		local cfg = config.normalize(support.default_config(wf_plugin))
		local engine_mod = require("workflow.engine")
		local saw_live_during_record = nil
		local live_sum = summary.create({
			ui = {
				register_entry_renderer = function() end,
				invalidate = function() end,
			},
		}, {})
		local live_eng = engine_mod.new({
			ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			},
			get_cfg = function()
				return cfg
			end,
			svc = {
				session = {
					info = function()
						return { session_id = "s-live", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					add_record = function(_, kind, data)
						if kind == "workflow/run-start" then
							local found = false
							for _, item in ipairs(live_sum.list()) do
								if item.run_id == data.run_id then
									found = true
								end
							end
							saw_live_during_record = found
						end
						return { durable = true }
					end,
				},
			},
			summary = live_sum,
			runner = function()
				return { ok = true, text = "ok" }
			end,
		})
		live_eng.run({
			meta = { name = "live-idx", description = "Indexed before run-start record" },
			script = [[ return agent("a") ]],
		})
		expect.eq(saw_live_during_record, true)
	end)

	it("renders background workflow/run-end cleanly and rebuilds lazily on /tree order mismatch", function()
		local sum_mod = require("workflow.summary")
		local renderers = {}
		local lazy_records = {}
		local lazy_ctx = {
			ui = {
				register_entry_renderer = function(_, kind, spec)
					renderers[kind] = spec
				end,
			},
			session = {
				list_records = function(_, kind)
					return { data = lazy_records[kind] or {} }
				end,
			},
		}
		local s = sum_mod.create(lazy_ctx, {
			session = {
				list_records = function(_, kind)
					return { data = lazy_records[kind] or {} }
				end,
			},
		})
		expect.truthy(s)
		lazy_records = {
			["workflow/run-start"] = {
				{ run_id = "wf-bg-1", name = "bg", description = "BG", background = true, started_at_ms = 1000 },
			},
			["workflow/agent-start"] = {
				{ run_id = "wf-bg-1", seq = 1, label = "a1", started_at_ms = 1001 },
				{ run_id = "wf-bg-1", seq = 2, label = "a2", started_at_ms = 1002 },
			},
			["workflow/agent-end"] = {
				{ run_id = "wf-bg-1", seq = 1, status = "completed", ok = true, duration_ms = 200 },
				{ run_id = "wf-bg-1", seq = 2, status = "completed", ok = true, duration_ms = 250 },
			},
			["workflow/run-end"] = {
				{
					run_id = "wf-bg-1",
					name = "bg",
					background = true,
					status = "completed",
					total = 2,
					completed = 2,
					duration_ms = 500,
				},
			},
		}
		-- Calling entry renderer directly before explicit s.rebuild() lazily rebuilds from session entries
		expect.eq(renderers["workflow/run-start"].compact({ data = { run_id = "wf-bg-1" } }), nil)
		local end_node = renderers["workflow/run-end"].compact({ data = { run_id = "wf-bg-1" } })
		expect.truthy(end_node)
		expect.match(mare.json.encode(end_node), "bg")
		expect.match(mare.json.encode(end_node), "2 agents")
	end)

	it("does not expose panel config options or register an above-editor workflow widget (#81, #86)", function()
		expect.eq(wf_plugin.config_schema.panel, nil)

		local widgets = {}
		local spawn_calls = 0
		local invalidations = 0
		local w_ctx = {
			tools = { register = function() end, touch = function() end },
			commands = { register = function() end },
			context = { section = function() end, invalidate = function() end },
			ui = {
				widget = function(_, name, def)
					widgets[name] = def
				end,
				invalidate = function()
					invalidations = invalidations + 1
				end,
				register_entry_renderer = function() end,
			},
			session = {
				info = function()
					return { session_id = "wf-s-ui", session_epoch = "e-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
			},
			provide = function() end,
			on = function() end,
			effect = function() end,
			spawn = function(_, fn)
				spawn_calls = spawn_calls + 1
				return mare.task.spawn(fn)
			end,
		}

		wf_plugin.apply(w_ctx, support.default_config(wf_plugin))
		expect.eq(widgets.workflow, nil)
		expect.eq(invalidations, 0)
		-- Only the background dispatcher task should be spawned, never a panel polling loop.
		expect.eq(spawn_calls, 1)
	end)

	it("preserves prior workflow summary history when rebuild fails in the same session", function()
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

		local fail_records = false
		local sess_info = { session_id = "wf-s1", session_epoch = "ep-1" }
		local ctx = {
			session = {
				info = function()
					return sess_info
				end,
				list_records = function(_, kind)
					if fail_records then
						return nil, "session unavailable"
					end
					if kind == "workflow/run-start" then
						return { data = { { run_id = "wf-keep-1", name = "kept", started_at_ms = 100 } } }
					elseif kind == "workflow/run-end" then
						return { data = { { run_id = "wf-keep-1", status = "completed", duration_ms = 50 } } }
					end
					return { data = {} }
				end,
			},
			ui = { register_entry_renderer = function() end, invalidate = function() end },
			on = function() end,
		}
		local sum_inst = summary.create(ctx, { session = ctx.session })
		sum_inst.rebuild()
		expect.eq(#sum_inst.list(), 1)
		expect.eq(sum_inst.list()[1].run_id, "wf-keep-1")

		fail_records = true
		local rebuilt, err = sum_inst.rebuild()
		expect.eq(rebuilt, nil)
		expect.truthy(err)
		expect.truthy(#logs >= 1)
		expect.eq(#sum_inst.list(), 1)
		expect.eq(sum_inst.list()[1].run_id, "wf-keep-1")

		-- Corrupt workflow records on same-session rebuild also preserve prior history instead of wiping it.
		local inject_corrupt = false
		local orig_list = ctx.session.list_records
		ctx.session.list_records = function(self, kind)
			if inject_corrupt and kind == "workflow/run-end" then
				return { data = { { run_id = "orphan-run", status = "completed" } } }
			end
			return orig_list(self, kind)
		end
		fail_records = false
		sess_info = { session_id = "wf-s1", session_epoch = "ep-1" }
		expect.truthy(sum_inst.rebuild())
		expect.eq(#sum_inst.list(), 1)

		inject_corrupt = true
		local bad_rebuilt, bad_err = sum_inst.rebuild()
		expect.eq(bad_rebuilt, nil)
		expect.truthy(bad_err)
		expect.eq(#sum_inst.list(), 1)
		expect.eq(sum_inst.list()[1].run_id, "wf-keep-1")
		inject_corrupt = false

		-- Session switch while unavailable clears prior session history.
		fail_records = true
		sess_info = { session_id = "wf-s2", session_epoch = "ep-1" }
		sum_inst.rebuild()
		expect.eq(#sum_inst.list(), 0)
	end)

	it("strips legacy stack tracebacks from run.error in summary cards (#75)", function()
		local cfg = config.normalize(support.default_config(wf_plugin))
		local node = summary.render_run({
			run_id = "wf-tb-card",
			name = "tb-card",
			status = "failed",
			total = 1,
			completed = 0,
			failed = 1,
			cancelled = 0,
			error = "runtime error: __WF_FATAL__:budget exceeded\nstack traceback:\n\tworkflow:10: in main chunk",
			agents = {},
			phase_order = {},
			phases = {},
		}, cfg)
		local encoded = mare.json.encode(node)
		expect.match(encoded, "budget exceeded")
		expect.falsy(encoded:find("stack traceback", 1, true))
		expect.falsy(encoded:find("__WF_FATAL__", 1, true))
	end)

	it(
		"advertises /workflow on|off|status (#127), removes panel doc/type drift (#105), and renders non-run errors in render_tool (#103)",
		function()
			local orig_notify = mare.ui.notify
			local orig_read = mare.state.read
			local notices = {}
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.ui.notify = orig_notify
					mare.state.read = orig_read
				end,
			})
			mare.ui.notify = function(msg, level)
				notices[#notices + 1] = { msg = msg, level = level }
			end
			mare.state.read = function()
				return {}
			end

			local cmds = {}
			local ctx = {
				tools = { register = function() end, touch = function() end },
				commands = {
					register = function(_, name, def)
						cmds[name] = def
					end,
				},
				context = { section = function() end, invalidate = function() end },
				ui = { register_entry_renderer = function() end, invalidate = function() end },
				session = {
					info = function()
						return { session_id = "s-wf-ui", session_epoch = "e1" }
					end,
					list_records = function()
						return { data = {} }
					end,
				},
				provide = function() end,
				on = function() end,
				effect = function() end,
				spawn = function() end,
			}
			wf_plugin.apply(ctx, support.default_config(wf_plugin))
			cmds.workflow.run("status")
			expect.truthy(#notices >= 1)
			expect.truthy(notices[#notices].msg:find("Usage: /workflow on|off|status", 1, true), notices[#notices].msg)

			-- #105: types/workflow.lua and docs/plugins.md no longer document WorkflowPanelConfig / panel.*
			local types_wf = assert(mare.fs.read("types/workflow.lua"))
			local docs_plugins = assert(mare.fs.read("docs/plugins.md"))
			expect.eq(types_wf:find("WorkflowPanelConfig", 1, true), nil)
			expect.eq(docs_plugins:find("Progress panel (`panel`)", 1, true), nil)

			-- #103: render_tool renders non-run errors (including schema-invalid / error / denied) cleanly
			local sum = summary.create({ ui = { register_entry_renderer = function() end } }, {})
			local err_node = mare.json.encode(
				sum.render_tool(
					{ meta = { name = "demo-flow" } },
					{ is_error = true, content = "Invalid arguments: $/meta/phases/0" },
					false
				)
			)
			expect.truthy(err_node:find("demo-flow", 1, true), err_node)
			expect.truthy(err_node:find("Invalid arguments", 1, true), err_node)

			local status_err_compact = mare.json.encode(sum.render_tool({ meta = { name = "demo-flow" } }, {
				_mare_result_status = "error",
				content = 'Invalid arguments: $/meta/phases/0: "x" is not of type "object"',
			}, false))
			expect.truthy(status_err_compact:find("demo-flow", 1, true), status_err_compact)
			expect.truthy(status_err_compact:find("Invalid arguments:", 1, true), status_err_compact)

			local denied_status = mare.json.encode(sum.render_tool({ meta = { name = "demo-flow" } }, {
				_mare_result_status = "denied",
				content = { { type = "text", text = "Invalid arguments: $/meta/phases/0" } },
			}, true))
			expect.truthy(denied_status:find("demo-flow", 1, true), denied_status)
			expect.truthy(denied_status:find("Invalid arguments:", 1, true), denied_status)

			local details_denied = mare.json.encode(sum.render_tool({ meta = { name = "demo-flow" } }, {
				details = { denied = true },
				content = "Denied by permission policy",
			}, false))
			expect.truthy(details_denied:find("demo-flow", 1, true), details_denied)
			expect.truthy(details_denied:find("Denied by permission policy", 1, true), details_denied)

			local persist_failed = mare.json.encode(sum.render_tool({ meta = { name = "demo-flow" } }, {
				_mare_result_status = "persist_failed",
				content = "Not run: the session can't be saved",
			}, false))
			expect.truthy(persist_failed:find("demo-flow", 1, true), persist_failed)
			expect.truthy(persist_failed:find("the session can't be saved", 1, true), persist_failed)
		end
	)
end)
