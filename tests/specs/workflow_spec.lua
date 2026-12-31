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
local schema = require("workflow.schema")
local records = require("workflow.records")
local engine_mod = require("workflow.engine")

local function test_cfg(overrides)
	local base = support.default_config(wf_plugin)
	for k, v in pairs(overrides or {}) do
		base[k] = v
	end
	return config.normalize(base)
end

describe("workflow", function()
	local orig_state_read, orig_state_set, orig_notify, orig_mode
	local saved_state, notices

	before_each(function()
		orig_state_read = mare.state.read
		orig_state_set = mare.state.set
		orig_notify = mare.ui.notify
		orig_mode = mare.mode

		saved_state = {}
		notices = {}
		mare.state.read = function()
			return saved_state
		end
		mare.state.set = function(k, v)
			saved_state[k] = v
		end
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
	end)

	after_each(function()
		mare.state.read = orig_state_read
		mare.state.set = orig_state_set
		mare.ui.notify = orig_notify
		mare.mode = orig_mode
	end)

	it("toggles /workflow on|off via state.json, updates prompt guidance and events", function()
		local tools, commands, sections, emitted, services, events = {}, {}, {}, {}, {}, {}
		local invalidations = 0
		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
				touch = function() end,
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
				invalidate = function()
					invalidations = invalidations + 1
				end,
			},
			ui = {
				widget = function() end,
				invalidate = function() end,
				register_entry_renderer = function() end,
			},
			session = {
				info = function()
					return { session_id = "s-1", session_epoch = "g-1", ephemeral = false, readonly = false }
				end,
				list_records = function()
					return { data = {} }
				end,
			},
			emit = function(_, name, payload)
				emitted[#emitted + 1] = { name = name, payload = payload }
			end,
			on = function(_, ev, fn)
				events[ev] = events[ev] or {}
				events[ev][#events[ev] + 1] = fn
			end,
			provide = function(_, name, impl)
				services[name] = impl
			end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}

		wf_plugin.apply(ctx, support.default_config(wf_plugin))

		expect.truthy(tools.workflow)
		expect.truthy(services.workflows)
		expect.eq(services.workflows:tool_name(), "workflow")
		-- An un-reloaded option/changed for tool_name updates cfg without changing the registered tool name.
		for _, fn in ipairs(events["option/changed"] or {}) do
			fn({ name = "plugins.workflow.tool_name", value = "pending_wf" })
		end
		expect.eq(services.workflows:tool_name(), "workflow")
		expect.eq(tools.workflow.enabled(), false)
		expect.eq(sections["workflow:guidance"].text(), nil)
		expect.eq(emitted[#emitted].name, "workflow/changed")
		expect.eq(emitted[#emitted].payload.enabled, false)

		commands.workflow.run("on")
		expect.eq(saved_state.workflow_enabled, true)
		expect.eq(tools.workflow.enabled(), true)
		expect.match(sections["workflow:guidance"].text(), "workflow")
		expect.eq(emitted[#emitted].payload.enabled, true)
		expect.truthy(invalidations >= 1)

		commands.workflow.run("off")
		expect.eq(saved_state.workflow_enabled, false)
		expect.eq(tools.workflow.enabled(), false)
		expect.eq(sections["workflow:guidance"].text(), nil)
		expect.eq(emitted[#emitted].payload.enabled, false)

		-- Reloading plugin restores saved state from state.json
		saved_state.workflow_enabled = true
		expect.eq(config.load_enabled(test_cfg()), true)
	end)

	it("resolves auto concurrency and validates restricted JSON schemas and meta", function()
		local orig_fs_read = mare.fs.read
		local _restore_fs <close> = setmetatable({}, {
			__close = function()
				mare.fs.read = orig_fs_read
			end,
		})
		local function stub_cpus(n)
			local lines = {}
			for i = 0, n - 1 do
				lines[#lines + 1] = "processor\t: " .. tostring(i)
			end
			local text = table.concat(lines, "\n")
			mare.fs.read = function(path, ...)
				if path == "/proc/cpuinfo" then
					return text
				end
				return orig_fs_read(path, ...)
			end
		end
		-- auto concurrency must not depend on the host CPU probe: /proc/cpuinfo is missing on
		-- macOS and Windows, and Linux containers see every host core
		mare.fs.read = function(path, ...)
			if path == "/proc/cpuinfo" then
				error("no such file: /proc/cpuinfo")
			end
			return orig_fs_read(path, ...)
		end
		local without_probe = config.resolve_concurrency({ max_concurrent_agents = 0 })
		stub_cpus(32)
		expect.eq(config.resolve_concurrency({ max_concurrent_agents = 0 }), without_probe)
		expect.eq(config.resolve_concurrency({ max_concurrent_agents = 5 }), 5)

		local valid_schema = {
			type = "object",
			additionalProperties = false,
			required = { "verdict", "tags" },
			properties = {
				verdict = { enum = { "pass", "fail" } },
				tags = { type = "array", items = { type = "string" } },
				detail = { oneOf = { { type = "string" }, { const = false } } },
			},
		}
		expect.truthy(schema.validate_schema(valid_schema))
		expect.truthy(schema.validate_value(valid_schema, {
			verdict = "pass",
			tags = mare.json.array({ "a", "b" }),
			detail = false,
		}))
		local ok_bad, err_bad = schema.validate_value(valid_schema, {
			verdict = "maybe",
			tags = mare.json.array({ "a" }),
		})
		expect.falsy(ok_bad)
		expect.match(err_bad, "not one of")

		expect.error(function()
			schema.validate_schema({ type = "string" })
		end, "type = 'object'")

		expect.truthy(schema.validate_schema({
			type = "object",
			properties = { x = { type = "string", pattern = "^a" } },
		}))
		expect.error(function()
			schema.validate_schema({
				type = "object",
				properties = { x = { type = "invalid_type" } },
			})
		end)
		expect.error(function()
			schema.validate_schema({
				type = "object",
				["$ref"] = "#/$defs/missing",
			})
		end)

		local ok_m = schema.validate_meta({
			name = "ui-audit",
			description = "Audit UI files",
			phases = mare.json.array({ { title = "Review", model = "gpt-5" } }),
		})
		expect.truthy(ok_m)

		local ok_m_bad, err_m = schema.validate_meta({ name = "BadName", description = "x" })
		expect.falsy(ok_m_bad)
		expect.match(err_m, "kebab%-case")
	end)

	it("enforces monotonic prefix invariant in session records and reconstructs interrupted runs", function()
		local stored = {}
		local fail_next = false
		local cur_sess_id, cur_sess_epoch = "sess-1", "gen-1"
		local session_mock = {
			info = function()
				return { session_id = cur_sess_id, session_epoch = cur_sess_epoch, ephemeral = false, readonly = false }
			end,
			identity = function()
				return "owner:" .. tostring(cur_sess_id) .. ":" .. tostring(cur_sess_epoch)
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
				if fail_next then
					error("disk full", 0)
				end
				stored[#stored + 1] = { kind = kind, data = data }
				return { durable = true }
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
				for _, r in ipairs(stored) do
					if r.kind == kind then
						out[#out + 1] = r.data
					end
				end
				return { data = out }
			end,
		}

		local w = records.new_writer(function()
			return session_mock
		end)
		expect.truthy(w.run_start({ run_id = "r1", name = "audit", description = "desc", started_at_ms = 10 }))
		expect.falsy(w.run_start({ run_id = "r1" })) -- at most one run-start
		expect.truthy(w.agent_start(1, { run_id = "r1", seq = 1, label = "a1", started_at_ms = 11 }))
		expect.falsy(w.agent_start(1, { run_id = "r1", seq = 1, label = "dup" })) -- unique seq
		expect.falsy(w.run_end({ run_id = "r1" })) -- cannot write run-end while seq 1 open
		expect.truthy(w.agent_end(1, { run_id = "r1", seq = 1, status = "completed", ok = true, duration_ms = 5 }))
		expect.truthy(w.run_end({ run_id = "r1", status = "completed", total = 1, duration_ms = 10 }))
		expect.eq(#stored, 4)

		-- Stop writing on first failure
		local w2 = records.new_writer(function()
			return session_mock
		end)
		expect.truthy(w2.run_start({ run_id = "r2", name = "broken", description = "desc", started_at_ms = 20 }))
		expect.truthy(w2.agent_start(1, { run_id = "r2", seq = 1, label = "b1", started_at_ms = 21 }))
		fail_next = true
		expect.falsy(w2.agent_end(1, { run_id = "r2", seq = 1, status = "completed", ok = true }))
		fail_next = false
		expect.falsy(w2.run_end({ run_id = "r2", status = "completed" })) -- stopped after failure

		local reconstructed = records.reconstruct(session_mock)
		expect.eq(#reconstructed, 2)
		expect.eq(reconstructed[1].status, "completed")
		expect.eq(reconstructed[2].status, "interrupted")

		-- Stale writer after session switch refuses write without touching B
		local before_stale = #stored
		local w_stale = records.new_writer(function()
			return session_mock
		end)
		expect.truthy(w_stale.run_start({ run_id = "r-stale", name = "s", description = "d", started_at_ms = 30 }))
		cur_sess_id, cur_sess_epoch = "sess-2", "gen-1"
		expect.falsy(w_stale.agent_start(1, { run_id = "r-stale", seq = 1, label = "a", started_at_ms = 31 }))
		expect.eq(#stored, before_stale + 1)
		cur_sess_id, cur_sess_epoch = "sess-1", "gen-1"
		expect.eq(reconstructed[2].agents[1].status, "interrupted")
	end)

	it(
		"runs parallel, pipeline, schema validation, error/limit discipline, and concurrency cap in real sandbox VM",
		function()
			local emitted, session_recs = {}, {}
			local active_count, peak_active = 0, 0
			local cfg = test_cfg({
				max_concurrent_agents = 2,
				max_total_agents = 10,
				max_items_per_call = 5,
				child_result_chars = 40,
				max_result_chars = 5000,
				sync_timeout_ms = 5000,
			})
			local ctx = {
				emit = function(_, name, payload)
					emitted[#emitted + 1] = { name = name, payload = payload }
				end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local sess = {
				info = function()
					return {
						session_id = "s-vm",
						session_epoch = "epoch-vm",
						ephemeral = false,
						readonly = false,
					}
				end,
				add_record = function(_, kind, data)
					session_recs[#session_recs + 1] = { kind = kind, data = data }
					return { durable = true }
				end,
			}
			local eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = { session = sess },
				runner = function(spec)
					active_count = active_count + 1
					if active_count > peak_active then
						peak_active = active_count
					end
					mare.task.sleep(25)
					active_count = active_count - 1
					if spec.prompt:find("FAIL_ME", 1, true) then
						return { ok = false, status = "failed", error = "boom" }
					end
					if spec.output_schema then
						if spec.prompt:find("BAD_JSON", 1, true) then
							return { ok = true, status = "completed", text = "not json" }
						end
						return { ok = true, status = "completed", structured = { refuted = false, note = spec.label } }
					end
					return {
						ok = true,
						status = "completed",
						text = "reply:" .. spec.prompt .. ":" .. string.rep("x", 50),
					}
				end,
			})

			local res = eng.run({
				meta = { name = "demo-run", description = "Run parallel and pipeline" },
				args = { items = mare.json.array({ "one", "two", "FAIL_ME", "four" }) },
				script = [[
				local S = {
					type = "object",
					additionalProperties = false,
					required = { "refuted", "note" },
					properties = {
						refuted = { type = "boolean" },
						note = { type = "string" },
					},
				}
				phase("Gather")
				local p = parallel({
					function() return agent("p1", { label = "a1" }) end,
					function() return agent("FAIL_ME", { label = "a2" }) end,
					function() error("stage crash") end,
					function() return agent("p4", { label = "a4" }) end,
				})
				assert(p.n == 4)
				assert(p[1] and p[2] == nil and p[3] == nil and p[4])
				assert(p.errors[2].kind == "agent")
				assert(p.errors[3].kind == "stage")
				phase("Verify")
				local pipe = pipeline(args.items,
					function(item)
						if item == "FAIL_ME" then
							return agent("FAIL_ME", { label = "v-" .. item, schema = S })
						end
						return agent("verify " .. item, { label = "v-" .. item, schema = S })
					end,
					function(verdict, item)
						if verdict and not verdict.refuted then
							return { item = item, note = verdict.note }
						end
						return nil
					end
				)
				log("done")
				return { p = p, pipe = pipe, p_err_2 = p.errors[2].kind, p_err_3 = p.errors[3].kind }
			]],
			})

			expect.falsy(res.is_error, res.content)
			expect.truthy(peak_active <= 2)
			expect.match(res.content, 'workflow "demo%-run" %(run wf%-%x+%) completed %(7 agents%)')
			expect.eq(#res.details.result.p, 4)
			expect.eq(res.details.result.p[2], mare.json.null)
			expect.eq(res.details.result.p[3], mare.json.null)
			expect.eq(#res.details.result.p[1], 40) -- capped by child_result_chars = 40
			expect.eq(res.details.result.pipe[3], mare.json.null)
			expect.eq(res.details.result.pipe[4].item, "four")

			-- Verify listener snapshot isolation & single canonical event names
			local saw = {}
			local started_payload = nil
			for _, e in ipairs(emitted) do
				saw[e.name] = (saw[e.name] or 0) + 1
				if e.name == "workflow/started" then
					started_payload = e.payload
				end
			end
			expect.truthy(
				saw["workflow/started"]
					and saw["workflow/phase"]
					and saw["workflow/log"]
					and saw["workflow/agent-started"]
					and saw["workflow/agent-completed"]
					and saw["workflow/completed"]
			)
			expect.eq(started_payload.parent_session_id, "s-vm")
			expect.eq(started_payload.parent_session_epoch, "epoch-vm")
			expect.eq(started_payload.parent_session, nil)
			expect.eq(saw["workflow/start"], nil)
			expect.eq(saw["workflow/agent-start"], nil)
			expect.eq(saw["workflow/agent-end"], nil)
			expect.eq(saw["workflow/end"], nil)

			-- Bad argument / unsupported schema / limit errors abort the entire run
			local bad_schema_res = eng.run({
				meta = { name = "bad-schema", description = "Should abort" },
				script = [[
				local r = parallel({
					function() return agent("ok", { schema = { type = "string" } }) end,
				})
				return r
			]],
			})
			expect.truthy(bad_schema_res.is_error)
			expect.match(bad_schema_res.content, '^Error: workflow "[%w-]+" %(run wf%-%x+%) failed')

			local items_limit_res = eng.run({
				meta = { name = "too-many", description = "Should abort" },
				script = [[
				return pipeline({ 1, 2, 3, 4, 5, 6 }, function(x) return x end)
			]],
			})
			expect.truthy(items_limit_res.is_error)
			expect.match(items_limit_res.content, "max_items_per_call")

			-- Depth-1 guard in child mode
			mare.mode = "child"
			local child_res = eng.run({
				meta = { name = "nested", description = "Must refuse" },
				script = [[ return 1 ]],
			})
			expect.truthy(child_res.is_error)
			expect.match(child_res.content, "depth limit 1")
			mare.mode = orig_mode
		end
	)

	it("handles cooperative cancellation, sync_timeout_ms watchdog, and run_in_background jobs", function()
		local tracked_jobs = {}
		local cfg = test_cfg({
			stop_grace_ms = 80,
			sync_timeout_ms = 120,
			max_result_chars = 60,
		})
		local ctx = {
			emit = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local jobs_svc = {
			track = function(_, spec)
				local j = {
					job_id = "workflow-" .. tostring(#tracked_jobs + 1),
					kind = spec.kind,
					label = spec.label,
					description = spec.description,
					handle = spec.handle,
					background = spec.background,
				}
				tracked_jobs[#tracked_jobs + 1] = j
				return j
			end,
		}
		local eng = engine_mod.new({
			ctx = ctx,
			get_cfg = function()
				return cfg
			end,
			svc = { jobs = jobs_svc },
			runner = function(spec, opts)
				if spec.prompt == "hang" then
					opts.cancel:wait()
					return { ok = false, status = "cancelled", error = "cancelled" }
				end
				return { ok = true, status = "completed", text = string.rep("A", 120) }
			end,
		})

		-- Sync timeout watchdog
		local sync_res = eng.run({
			meta = { name = "spin", description = "Infinite loop" },
			script = [[
				while true do end
				return 1
			]],
		})
		expect.truthy(sync_res.is_error)
		expect.match(sync_res.content, "sync_timeout_ms")

		-- Cancellation
		local tok = mare.task.token()
		local cancel_task = mare.task.spawn(function()
			mare.task.sleep(40)
			tok:cancel()
		end)
		local cancel_res = eng.run({
			meta = { name = "cancel-me", description = "Cancelled" },
			script = [[ return agent("hang") ]],
		}, { cancel = tok })
		cancel_task:wait()
		expect.truthy(cancel_res.is_error)
		expect.match(cancel_res.content, '^Error: workflow "cancel%-me" %(run wf%-%x+%) was cancelled')
		expect.truthy(cancel_res.cancelled)

		-- Truncation notice on max_result_chars
		local trunc_res = eng.run({
			meta = { name = "trunc", description = "Truncated output" },
			script = [[ return agent("ok") ]],
		})
		expect.falsy(trunc_res.is_error)
		expect.match(trunc_res.content, "%[truncated: omitted %d+ characters%]")

		-- Background job integration
		local bg_res = eng.run({
			meta = { name = "bg-run", description = "Background workflow" },
			run_in_background = true,
			script = [[
				phase("BgPhase")
				log("working in background")
				return { value = agent("ok") }
			]],
		})
		expect.falsy(bg_res.is_error)
		expect.match(bg_res.content, "started in the background as job workflow%-1")
		expect.eq(#tracked_jobs, 1)
		local st = tracked_jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(st.state, "exited")
		expect.eq(st.code, 0)
		local out = tracked_jobs[1].handle:read({})
		expect.match(out.text, "%[phase%] BgPhase")
		expect.match(out.text, "%[log%] working in background")
		expect.match(out.text, 'workflow "bg%-run" %(run wf%-%x+%) completed')
		expect.eq(out.done, true)

		-- Capped read must report done = false until cursor reaches end
		local bg2 = eng.run({
			meta = { name = "bg-cap", description = "Capped read test" },
			run_in_background = true,
			script = [[ log("hello world from background"); return { ok = true } ]],
		})
		expect.falsy(bg2.is_error)
		tracked_jobs[2].handle:wait({ timeout_ms = 5000 })
		local slice1 = tracked_jobs[2].handle:read({ max_bytes = 8 })
		expect.eq(#slice1.text, 8)
		expect.eq(slice1.done, false)
		local slice_rest = tracked_jobs[2].handle:read({})
		expect.eq(slice_rest.done, true)
	end)

	it(
		"enforces workflow invariants: nested [[[1]]] array, {} vs [] vs null schema, serialized writer, pipeline short-circuit, per-slice watchdog, stop_unconfirmed, session switch, and child restrictions",
		function()
			-- 1. Serialized records.new_writer: concurrent agent_start where 1st fails blocks 2nd on dequeue
			local append_calls = 0
			local conc_sess = {
				info = function()
					return { session_id = "s-ser", session_epoch = "g1", ephemeral = false, readonly = false }
				end,
				add_record = function(_, kind)
					if kind == "workflow/agent-start" then
						append_calls = append_calls + 1
						mare.task.sleep(30)
						error("append boom", 0)
					end
					return { durable = true }
				end,
			}
			local sw = records.new_writer(function()
				return conc_sess
			end)
			expect.truthy(sw.run_start({ run_id = "r-ser", name = "ser", description = "d", started_at_ms = 1 }))
			local a1_ok, a2_ok
			local f1 = mare.task.spawn(function()
				a1_ok = sw.agent_start(1, { run_id = "r-ser", seq = 1, label = "a1" })
			end)
			local f2 = mare.task.spawn(function()
				a2_ok = sw.agent_start(2, { run_id = "r-ser", seq = 2, label = "a2" })
			end)
			f1:wait()
			f2:wait()
			expect.falsy(a1_ok)
			expect.falsy(a2_ok)
			expect.eq(append_calls, 1)
			expect.truthy(sw.status().failed)

			-- 2. Empty {} vs [] vs null in schema validator
			local shape_schema = {
				type = "object",
				additionalProperties = false,
				required = { "obj", "arr", "nilv" },
				properties = {
					obj = { oneOf = { { type = "object" }, { type = "array" } } },
					arr = { type = "array" },
					nilv = { type = "null" },
				},
			}
			expect.truthy(schema.validate_value(shape_schema, {
				obj = mare.json.decode_lossless("{}"),
				arr = mare.json.decode_lossless("[]"),
				nilv = mare.json.null,
			}))
			local bad_arr_ok = schema.validate_value({
				type = "object",
				properties = { arr = { type = "array" } },
			}, { arr = mare.json.decode_lossless("{}") })
			expect.falsy(bad_arr_ok)

			-- 3. VM + Engine P1/P2s
			local seen_specs = {}
			local cur_sess = { session_id = "sess-a", session_epoch = "gen-1", ephemeral = false, readonly = false }
			local recorded_runs = {}
			local cfg = test_cfg({
				max_concurrent_agents = 2,
				child_result_chars = 40,
				sync_timeout_ms = 2000,
				stop_grace_ms = 80,
			})
			local ctx = {
				emit = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						add_record = function(_, kind, data)
							recorded_runs[#recorded_runs + 1] = { kind = kind, data = data }
							return { durable = true }
						end,
					},
				},
				runner = function(spec, opts)
					seen_specs[#seen_specs + 1] = spec
					if spec.prompt == "fail-stage" then
						return { ok = false, status = "failed", error = "agent failed" }
					end
					if spec.prompt == "big-json" then
						return { ok = true, status = "completed", structured = { msg = string.rep("Z", 100) } }
					end
					if spec.prompt == "slow-ok" then
						mare.task.sleep(250, opts.cancel)
						return { ok = true, status = "completed", text = "slow" }
					end
					if spec.prompt == "stubborn" then
						mare.task.sleep(400) -- ignores opts.cancel past stop_grace_ms = 80
						return { ok = true, status = "completed", text = "too late" }
					end
					return { ok = true, status = "completed", text = "ok:" .. spec.prompt }
				end,
			})

			-- Nested [[[1]]] returns fast without recursion, hidden timers, pipeline stops on failed agent(), parallel populates stage, and child specs enforce depth-1
			local nested_args = mare.json.decode_lossless('{"values":[[[1]]]}')
			local p1_res = eng.run({
				meta = { name = "vm-fixes", description = "Test nested arrays, pipeline stop, child config" },
				args = nested_args,
				script = [[
				assert(setTimeout == nil and sleep == nil, "timers must be hidden")
				local pipe = pipeline({ "fail-stage", "good" },
					function(item) return agent(item, { tools = { "read", "subagent", "subagent_resume", "workflow" } }) end,
					function(val) return "STAGE2:" .. tostring(val) end
				)
				assert(pipe[1] == nil and pipe.errors[1].kind == "agent" and pipe.errors[1].stage == 1)
				assert(pipe[2] == "STAGE2:ok:good")
				local par = parallel({ function() return agent("fail-stage") end })
				assert(par.errors[1].stage == 1)
				return { values = args.values, pipe = pipe }
			]],
			})
			expect.falsy(p1_res.is_error, p1_res.content)
			expect.eq(p1_res.details.result.values[1][1][1], 1)
			expect.eq(p1_res.details.result.pipe[1], mare.json.null)
			expect.eq(p1_res.details.result.pipe[2], "STAGE2:ok:good")

			-- Verify child spawn_spec disables subagent & workflow plugins and strips them (and subagent_resume, #185) from tools
			local saw_stripped = false
			for _, sp in ipairs(seen_specs) do
				if sp.tools then
					saw_stripped = true
					expect.eq(#sp.tools, 1)
					expect.eq(sp.tools[1], "read")
				end
				expect.eq(sp.config.plugins.subagent.enabled, false)
				expect.eq(sp.config.plugins.workflow.enabled, false)
			end
			expect.truthy(saw_stripped)

			-- opts = false is fatal abort
			local bad_opts = eng.run({
				meta = { name = "bad-opts", description = "opts=false" },
				script = [[ return agent("ok", false) ]],
			})
			expect.truthy(bad_opts.is_error)
			expect.match(bad_opts.content, "agent%(%) opts must be an object")

			-- child_result_chars enforced on structured output
			local big_struct = eng.run({
				meta = { name = "big-struct", description = "Oversized structured" },
				script = [[
				local S = { type = "object", properties = { msg = { type = "string" } }, required = { "msg" } }
				local v = parallel({ function() return agent("big-json", { schema = S }) end })
				return { val = v[1], err = v.errors[1] and v.errors[1].message }
			]],
			})
			expect.falsy(big_struct.is_error)
			expect.eq(big_struct.details.result.val, nil)
			expect.match(big_struct.details.result.err, "child_result_chars")

			-- Per-slice watchdog catches infinite sync loop in worker 2 even while worker 1 awaits agent()
			local saved_sync_timeout = cfg.sync_timeout_ms
			cfg.sync_timeout_ms = 150
			local spin_with_sibling = eng.run({
				meta = { name = "sibling-spin", description = "Watchdog with active sibling" },
				script = [[
				return parallel({
					function() return agent("slow-ok") end,
					function() while true do end end,
				})
			]],
			})
			cfg.sync_timeout_ms = saved_sync_timeout
			expect.truthy(spin_with_sibling.is_error)
			expect.match(spin_with_sibling.content, "sync_timeout_ms")

			-- Stop unconfirmed propagates when child handle ignores cancel beyond stop_grace_ms
			local tok2 = mare.task.token()
			local started_tx, started_rx = mare.task.channel()
			local t_can = mare.task.spawn(function()
				started_rx:recv()
				tok2:cancel()
			end)
			local unconf_eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						add_record = function(_, kind, data)
							recorded_runs[#recorded_runs + 1] = { kind = kind, data = data }
							return { durable = true }
						end,
					},
				},
				runner = nil, -- use default_spawn_runner with mocked mare.subagent.start
			})
			local orig_subagent = mare.subagent
			mare.subagent = {
				start = function()
					started_tx:send(true)
					return {
						wait = function()
							mare.task.sleep(300)
							return { text = "late" }
						end,
						cancel = function() end,
					}
				end,
			}
			local unconf_res = unconf_eng.run({
				meta = { name = "unconf", description = "Stubborn child" },
				script = [[ return agent("stubborn") ]],
			}, { cancel = tok2 })
			t_can:wait()
			mare.subagent = orig_subagent
			expect.truthy(unconf_res.is_error)
			expect.truthy(unconf_res.cancelled)
			expect.truthy(unconf_res.stop_unconfirmed)
			local last_rec = recorded_runs[#recorded_runs]
			expect.eq(last_rec.kind, "workflow/run-end")
			expect.eq(last_rec.data.stop_unconfirmed, true)

			-- Session switch mid-run cancels workflow
			local sw_task = mare.task.spawn(function()
				mare.task.sleep(30)
				cur_sess = { session_id = "sess-b", session_epoch = "gen-2", ephemeral = false, readonly = false }
				eng.on_session_changed()
			end)
			local sw_res = eng.run({
				meta = { name = "sess-switch", description = "Switch mid-run" },
				script = [[ return agent("slow-ok") ]],
			})
			sw_task:wait()
			expect.truthy(sw_res.is_error)
			expect.truthy(sw_res.cancelled)

			-- FIFO write queue keeps strict 1 -> 2 -> 3 order when writer 2 fails
			local order_log = {}
			local seq_seen = {}
			local q_w = records.new_writer(function()
				return {
					info = function()
						return { session_id = "fifo-s", session_epoch = "g1", ephemeral = false, readonly = false }
					end,
					add_record = function(_, kind, data)
						order_log[#order_log + 1] = kind
						if kind == "workflow/run-start" then
							return { durable = true }
						end
						seq_seen[#seq_seen + 1] = data.seq
						mare.task.sleep(25)
						if #order_log == 3 then
							error("second failed", 0)
						end
						return { durable = true }
					end,
				}
			end)
			expect.truthy(q_w.run_start({ run_id = "fifo-1" }))
			local f1 = mare.task.spawn(function()
				q_w.agent_start(1, { run_id = "fifo-1", seq = 1 })
			end)
			mare.task.sleep(3)
			local f2 = mare.task.spawn(function()
				q_w.agent_start(2, { run_id = "fifo-1", seq = 2 })
			end)
			mare.task.sleep(3)
			local f3 = mare.task.spawn(function()
				q_w.agent_start(3, { run_id = "fifo-1", seq = 3 })
			end)
			f1:wait()
			f2:wait()
			f3:wait()
			-- Caller 1 succeeded (#2), caller 2 failed (#3), caller 3 saw failed=true and did not append
			expect.eq(#order_log, 3)
			expect.eq(seq_seen[1], 1)
			expect.eq(seq_seen[2], 2)

			-- stop_unconfirmed holds semaphore slot (concurrency=1 does not admit second child over unconfirmed stop)
			local sem_cap_seen = 0
			local conc_cfg = test_cfg({ max_concurrent_agents = 1, sync_timeout_ms = 2000, stop_grace_ms = 50 })
			local tok_sem = mare.task.token()
			local t_sem_cancel = mare.task.spawn(function()
				mare.task.sleep(60)
				tok_sem:cancel()
			end)
			local unconf_sem_eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return conc_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s-sem", session_epoch = "g1", ephemeral = false, readonly = false }
						end,
					},
				},
				runner = function()
					sem_cap_seen = sem_cap_seen + 1
					return { ok = false, status = "stop_unconfirmed", stop_unconfirmed = true, error = "hung" }
				end,
			})
			local cap_res = unconf_sem_eng.run({
				meta = { name = "unconf-cap", description = "Capacity retained" },
				script = [[
					return parallel({
						function() return agent("first") end,
						function() return agent("second") end,
					})
				]],
			}, { cancel = tok_sem })
			t_sem_cancel:wait()
			-- Because first child returned stop_unconfirmed, semaphore slot stays held and second child never runs
			expect.eq(sem_cap_seen, 1)
			expect.truthy(cap_res.stop_unconfirmed)
			local tracked_job = nil
			local bg_eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return conc_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s-bg", session_epoch = "g1", ephemeral = false, readonly = false }
						end,
					},
					jobs = {
						track = function(_, j)
							tracked_job = j
							return { job_id = "job-bg-1" }
						end,
					},
				},
				runner = function()
					return { ok = false, status = "stop_unconfirmed", stop_unconfirmed = true, error = "stuck" }
				end,
			})
			bg_eng.run({
				meta = { name = "bg-unconf", description = "Propagates stop_unconfirmed" },
				script = [[ return agent("hung") ]],
				run_in_background = true,
			})
			local bg_waited = tracked_job.handle:wait({ timeout_ms = 1000 })
			expect.eq(bg_waited.state, "exited")
			expect.eq(bg_waited.code, 1)
			expect.eq(bg_waited.stop_unconfirmed, true)
			expect.eq(tracked_job.handle:stop().stop_unconfirmed, true)

			-- ctx:spawn failure finalizes tracked job handle & pre-worker session switch writes 0 records to session B
			local spawn_fail_job = nil
			local bad_spawn_ctx = {
				spawn = function()
					error("spawn queue full")
				end,
			}
			local bad_bg_eng = engine_mod.new({
				ctx = bad_spawn_ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s-sp", session_epoch = "g1", ephemeral = false, readonly = false }
						end,
					},
					jobs = {
						track = function(_, j)
							spawn_fail_job = j
							return { job_id = "job-fail-1" }
						end,
					},
				},
			})
			local sp_fail_res = bad_bg_eng.run({
				meta = { name = "bg-spawn-fail", description = "Spawn throws" },
				script = [[ return 1 ]],
				run_in_background = true,
			})
			expect.truthy(sp_fail_res.is_error)
			expect.eq(spawn_fail_job.handle:status().state, "exited")
			expect.eq(spawn_fail_job.handle:status().code, 1)

			-- Pre-worker session switch writes zero records to B
			local pre_recs = {}
			local pre_sess = { session_id = "sess-A", session_epoch = "g1", ephemeral = false, readonly = false }
			local tracked_sw = nil
			local delayed_ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(function()
						mare.task.sleep(25)
						fn()
					end)
				end,
			}
			local pre_eng = engine_mod.new({
				ctx = delayed_ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return pre_sess
						end,
						identity = function()
							return "owner:" .. tostring(pre_sess.session_id) .. ":" .. tostring(pre_sess.session_epoch)
						end,
						add_record = function(self, k, d, opts)
							assert(
								not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
								"legacy session_id/session_epoch forbidden"
							)
							assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner required")
							if opts.owner ~= self:identity() then
								return nil, "stale_session"
							end
							pre_recs[#pre_recs + 1] = { k = k, d = d }
							return { durable = true }
						end,
					},
					jobs = {
						track = function(_, j)
							tracked_sw = j
							return { job_id = "job-sw-1" }
						end,
					},
				},
				runner = runner,
			})
			pre_eng.run({
				meta = { name = "pre-sw", description = "Switch before spawn runs" },
				script = [[ return agent("a") ]],
				run_in_background = true,
			})
			pre_sess = { session_id = "sess-B", session_epoch = "g2", ephemeral = false, readonly = false }
			local pre_wait = tracked_sw.handle:wait({ timeout_ms = 1000 })
			expect.eq(pre_wait.state, "exited")
			expect.eq(pre_wait.code, 1)
			expect.eq(#pre_recs, 0)

			-- Recheck P2s: mixed table in log() inside parallel is fatal; implicit phase provider rejected; structured null preserved via lossless decode
			local mixed_log = eng.run({
				meta = { name = "mixed-log", description = "Mixed table fatal" },
				script = [[
					return parallel({
						function()
							log({ "a", foo = "bar" })
							return "ok"
						end,
					})
				]],
			})
			expect.truthy(mixed_log.is_error)
			expect.match(mixed_log.content, "mix array and object")

			local default_prov_eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
					},
				},
			})
			local imp_prov = default_prov_eng.run({
				meta = {
					name = "imp-prov",
					description = "Implicit phase provider",
					phases = { { title = "Bad", provider = "claude" } },
				},
				script = [[
					phase("Bad")
					return agent("x")
				]],
			})
			expect.truthy(imp_prov.is_error)
			expect.match(imp_prov.content, "unknown field: provider")

			local bad_agent_prov = default_prov_eng.run({
				meta = { name = "bad-agent-prov", description = "Unknown agent provider option" },
				script = [[ return agent("x", { provider = "claude" }) ]],
			})
			expect.truthy(bad_agent_prov.is_error)
			expect.match(bad_agent_prov.content, "unknown option: provider")

			local null_eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
					},
				},
				runner = function()
					-- Simulate structured decoding dropping a null key while lossless JSON text preserves it
					return { ok = true, text = '{"val": null}', structured = {} }
				end,
			})
			local null_res = null_eng.run({
				meta = { name = "null-field", description = "Nullable required field" },
				script = [[
					local S = {
						type = "object",
						properties = { val = { type = { "string", "null" } } },
						required = { "val" },
					}
					local r = agent("n", { schema = S })
					return { is_null = r.val == json.null }
				]],
			})
			expect.falsy(null_res.is_error)
			expect.eq(null_res.details.result.is_null, true)
		end
	)

	it(
		"enforces bus isolation, stop_unconfirmed waiter wake, over_limit, tool ceiling, vm breakout, live config, and log guards",
		function()
			support.preload_modules("workflow", {
				"workflow.config",
				"workflow.schema",
				"workflow.events",
				"workflow.records",
				"workflow.canon",
				"workflow.replay",
				"workflow.resume",
				"workflow.notice",
				"workflow.vm",
				"workflow.policy",
				"workflow.runner",
				"workflow.child_tools",
				"workflow.members",
				"workflow.agent_spawn",
				"workflow.background",
				"workflow.pause",
				"workflow.engine",
			})
			local events_mod = require("workflow.events")
			local vm_mod = require("workflow.vm")
			local engine_mod = require("workflow.engine")
			local config_mod = require("workflow.config")
			local wf_plugin = dofile("plugins/workflow/init.lua")

			-- ctx.bus emits canonical workflow/* once, never falls back to workflow-orch/* or bare ctx:emit
			local bus_calls = {}
			local bare_emit_calls = 0
			events_mod.emit({
				emit = function()
					bare_emit_calls = bare_emit_calls + 1
				end,
				bus = {
					emit = function(_, name, payload)
						bus_calls[#bus_calls + 1] = name
						if name:sub(1, 9) == "workflow/" then
							error("event `" .. name .. "` rejected", 0)
						end
						return true
					end,
				},
			}, "workflow/started", { run_id = "r1" })
			expect.eq(bare_emit_calls, 0)
			expect.eq(#bus_calls, 1)
			expect.eq(bus_calls[1], "workflow/started")

			-- Syntactic breakout & upvalue capture attempt on __wf_finish rejected cleanly
			local breakout = vm_mod.run({
				script = [[ end; __wf_finish = function() return "pwned" end; local function f() ]],
				cfg = test_cfg(),
				concurrency = 1,
				callbacks = {
					phase = function()
						return true
					end,
					log = function()
						return true
					end,
					check_items = function()
						return { ok = true }
					end,
					agent = function()
						return { ok = true }
					end,
				},
			})
			expect.falsy(breakout.ok)

			-- Setting global __wf_finish or calling error cannot replace __wf_finish
			local tamper = vm_mod.run({
				script = [[ __wf_finish = function() return "hijacked" end; return { ok = 42 } ]],
				cfg = test_cfg(),
				concurrency = 1,
				callbacks = {
					phase = function()
						return true
					end,
					log = function()
						return true
					end,
					check_items = function()
						return { ok = true }
					end,
					agent = function()
						return { ok = true }
					end,
				},
			})
			expect.truthy(tamper.ok)
			expect.eq(tamper.result.ok, 42)

			-- log(nil) is guarded & tight log() loop cannot starve sync_timeout_ms
			local starved = vm_mod.run({
				script = [[
				while true do
					log(nil)
				end
			]],
				cfg = test_cfg({ sync_timeout_ms = 60, stop_grace_ms = 100 }),
				concurrency = 1,
				callbacks = {
					phase = function()
						return true
					end,
					log = function()
						mare.task.sleep(10)
						return true
					end,
					check_items = function()
						return { ok = true }
					end,
					agent = function()
						return { ok = true }
					end,
				},
			})
			expect.falsy(starved.ok)
			expect.match(starved.error, "sync_timeout_ms")

			-- stop_unconfirmed with concurrency = 1 wakes queued waiter instead of hanging forever; tool ceiling and bounded logs
			local spawned_specs = {}
			local base_cfg = test_cfg({ max_concurrent_agents = 1, stop_grace_ms = 50, sync_timeout_ms = 2000 })
			local eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return base_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s1", session_epoch = "g1" }
						end,
					},
					subagent = {
						list_types = function()
							return { data = { { name = "restricted", tools = { "read" } } } }
						end,
					},
					jobs = {
						track = function(_, spec)
							return { job_id = "job-over", over_limit = 2 }
						end,
						cancel = function() end,
					},
				},
				runner = function(spec)
					spawned_specs[#spawned_specs + 1] = spec
					if #spawned_specs == 1 then
						return { ok = false, status = "timeout", error = "timed out", stop_unconfirmed = true }
					end
					return { ok = true, text = "ok" }
				end,
			})

			local unconf_res = eng.run({
				meta = { name = "unconf-hang", description = "Wakes queued waiter on stop_unconfirmed" },
				script = [[
				local r = parallel({
					function() return agent("first") end,
					function() return agent("second") end,
				})
				return r
			]],
			}, { declared_tools = { "read", "grep", "workflow", "subagent" } })
			expect.truthy(unconf_res.stop_unconfirmed)
			-- Only worker 1 started; worker 2 rejected cleanly without hanging!
			expect.eq(#spawned_specs, 1)
			-- Child tools exclude disallowed tools, workflow tool, and obey parent declared_tools
			expect.eq(table.concat(spawned_specs[1].tools, ","), "read,grep")

			-- over_limit check rejects background workflow before spawning
			local over_res = eng.run({
				meta = { name = "over-bg", description = "Over limit" },
				script = [[ return agent("a") ]],
				run_in_background = true,
			})
			expect.truthy(over_res.is_error)
			expect.match(over_res.content, "too many background jobs")

			-- job.id fallback works for both background job start and over_limit cleanup via jobs.cancel
			local cancelled_ids = {}
			local cancelled_opts = {}
			local tracked_fallback = {}
			local fallback_cfg = test_cfg({ max_concurrent_agents = 1, stop_grace_ms = 50, sync_timeout_ms = 30000 })
			local fallback_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return fallback_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s1", session_epoch = "g1" }
						end,
					},
					jobs = {
						track = function(_, spec)
							if spec.label == "fallback-over" then
								return { id = "job-id-over", over_limit = 2 }
							end
							tracked_fallback[#tracked_fallback + 1] = spec
							return { id = "job-id-bg" }
						end,
						cancel = function(_, id, reason, opts)
							cancelled_ids[#cancelled_ids + 1] = id
							cancelled_opts[#cancelled_opts + 1] = { reason = reason, opts = opts }
						end,
					},
				},
				runner = function()
					return { ok = true, text = "ok" }
				end,
			})
			local fallback_over = fallback_eng.run({
				meta = { name = "fallback-over", description = "Over limit id fallback" },
				script = [[ return agent("a") ]],
				run_in_background = true,
			})
			expect.truthy(fallback_over.is_error)
			expect.eq(cancelled_ids[1], "job-id-over")
			expect.eq(cancelled_opts[1].opts.silent, true)

			local fallback_bg = fallback_eng.run({
				meta = { name = "fallback-bg", description = "Background id fallback" },
				script = [[ return agent("a") ]],
				run_in_background = true,
			})
			expect.falsy(fallback_bg.is_error)
			expect.eq(fallback_bg.details.job_id, "job-id-bg")
			expect.match(fallback_bg.content, "started in the background as job job%-id%-bg")
			tracked_fallback[1].handle:wait({ timeout_ms = 5000 })

			-- log(nil) and bounded run.logs (cap enforced)
			local log_cfg = test_cfg({ max_concurrent_agents = 1, stop_grace_ms = 50, sync_timeout_ms = 30000 })
			local log_eng = engine_mod.new({
				ctx = { bus = {
					emit = function()
						return true
					end,
				} },
				max_run_logs = 10,
				get_cfg = function()
					return log_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s1", session_epoch = "g1" }
						end,
					},
				},
				runner = function()
					return { ok = true, text = "done" }
				end,
			})
			local log_res = log_eng.run({
				meta = { name = "logs-bound", description = "Bounded logs" },
				script = [[
				log(nil)
				for i = 1, 15 do
					log("line-" .. i)
				end
				return "ok"
			]],
			})
			expect.eq(log_res.is_error and log_res.content or false, false)
			expect.eq(#log_res.details.run.logs, 10)
			expect.eq(log_res.details.run.logs[10].message, "line-15")

			-- stop_grace_ms schema max = 600000
			expect.eq(wf_plugin.config_schema.stop_grace_ms.max, 600000)

			-- make_job_buffer keeps UTF-8 boundaries across overflow trim, read_at max_bytes, and tail
			local buf = engine_mod.make_job_buffer(14)
			buf.append("中文字")
			buf.append("测试行")
			local r1 = buf.read_at(0, { max_bytes = 5 })
			expect.truthy(utf8.len(r1.text) ~= nil)
			local t = buf.tail(5)
			expect.truthy(utf8.len(t) ~= nil)

			-- Small max_bytes (1..3) is accepted per contracts/jobs.lua and interior UTF-8 offset reports dropped = 0
			local cbuf = engine_mod.make_job_buffer(64)
			cbuf.append("a中文字")
			local s1 = cbuf.read_at(0, { max_bytes = 1 })
			expect.eq(s1.text, "a")
			expect.eq(s1.next, 1)
			expect.eq(s1.dropped, 0)
			local s2 = cbuf.read_at(1, { max_bytes = 2 })
			expect.eq(s2.text, "")
			expect.eq(s2.next, 1)
			expect.eq(s2.dropped, 0)
			-- Interior offset inside '中' (byte 2) aligns forward to '文' (byte 4) with dropped = 0
			local s_mid = cbuf.read_at(2, { max_bytes = 3 })
			expect.eq(s_mid.text, "文")
			expect.eq(s_mid.next, 7)
			expect.eq(s_mid.dropped, 0)
			local c0 = cbuf.read_consuming({ max_bytes = 1 })
			expect.eq(c0.text, "a")
			local c_small = cbuf.read_consuming({ max_bytes = 2 })
			expect.eq(c_small.text, "")
			local c1 = cbuf.read_consuming({ max_bytes = 3 })
			expect.eq(c1.text, "中")
			local total1, unread1 = cbuf.stats()
			expect.eq(total1, 11)
			expect.eq(unread1, 7)
			local c2 = cbuf.read_consuming({ max_bytes = 16 })
			expect.eq(c2.text, "文字\n")
			local _, unread2 = cbuf.stats()
			expect.eq(unread2, 0)

			-- Chunked append avoids O(N^2) table.concat per append while keeping UTF-8/cursor/dropped parity
			local orig_concat = table.concat
			local concat_calls = 0
			local _restore_concat <close> = setmetatable({}, {
				__close = function()
					table.concat = orig_concat
				end,
			})
			table.concat = function(...)
				concat_calls = concat_calls + 1
				return orig_concat(...)
			end

			local pbuf = engine_mod.make_job_buffer(64)
			for i = 1, 200 do
				pbuf.append(string.format("l%06d", i))
			end
			expect.eq(concat_calls, 0)
			local pr1 = pbuf.read_at(0)
			expect.eq(concat_calls, 1)
			expect.eq(pr1.dropped, 200 * 8 - 64)
			expect.eq(#pr1.text, 64)
			expect.eq(pr1.next, 200 * 8)
			local pr2 = pbuf.read_at(pr1.next - 16)
			expect.eq(concat_calls, 1)
			expect.eq(pr2.text, "l000199\nl000200\n")
			expect.eq(pr2.dropped, 0)
			expect.eq(pr2.next, 200 * 8)
			expect.eq(pbuf.tail(8), "l000200\n")
			expect.eq(concat_calls, 1)

			-- Whole-chunk and partial-head UTF-8 trim preserve dropped and next cursors
			local ubuf = engine_mod.make_job_buffer(14)
			ubuf.append("中文字")
			ubuf.append("测试行")
			ubuf.append("ab")
			local ur1 = ubuf.read_at(0)
			expect.eq(ur1.text, "\n测试行\nab\n")
			expect.eq(ur1.dropped, 9)
			expect.eq(ur1.next, 23)
			local ur2 = ubuf.read_at(5)
			expect.eq(ur2.text, "\n测试行\nab\n")
			expect.eq(ur2.dropped, 4)
			expect.eq(ur2.next, 23)
			local ur3 = ubuf.read_at(9, { max_bytes = 5 })
			expect.eq(ur3.text, "\n测")
			expect.eq(ur3.dropped, 0)
			expect.eq(ur3.next, 13)
			local ur4 = ubuf.read_at(ur3.next)
			expect.eq(ur4.text, "试行\nab\n")
			expect.eq(ur4.dropped, 0)
			expect.eq(ur4.next, 23)

			-- Whole-chunk drops + >256 head-drop index rebase + zero-limit buffer
			local wbuf = engine_mod.make_job_buffer(10)
			for i = 1, 300 do
				wbuf.append(string.format("k%03d", i))
			end
			local wr = wbuf.read_at(0)
			expect.eq(wr.text, "k299\nk300\n")
			expect.eq(wr.dropped, 298 * 5)
			expect.eq(wr.next, 300 * 5)

			local zbuf = engine_mod.make_job_buffer(0)
			zbuf.append("abc")
			local zr = zbuf.read_at(0)
			expect.eq(zr.text, "")
			expect.eq(zr.dropped, 4)
			expect.eq(zr.next, 4)
		end
	)

	it(
		"releases interrupted job waiters, honors stop grace_ms, clears panel on abort, and counts stop_unconfirmed in failed",
		function()
			-- 1. Interrupted wait cleanup + stop(opts.grace_ms) honoring supplied grace option
			local bg_handles = {}
			local runner_gate = mare.task.token()
			local runner_entered = mare.task.token()
			local cfg = test_cfg({ stop_grace_ms = 10000, sync_timeout_ms = 5000 })
			local eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {
					jobs = {
						track = function(_, spec)
							bg_handles[#bg_handles + 1] = spec.handle
							return { job_id = "job-wait-" .. tostring(#bg_handles) }
						end,
					},
				},
				runner = function(_, opts)
					if opts and opts.on_handle then
						opts.on_handle({
							cancel = function() end,
							wait = function()
								runner_gate:wait()
								return { ok = true, text = "released" }
							end,
						})
					end
					runner_entered:cancel()
					runner_gate:wait()
					return { ok = true, text = "released" }
				end,
			})

			local bg = eng.run({
				meta = { name = "waiter-leak", description = "Waiter cleanup & stop grace" },
				run_in_background = true,
				script = [[ return agent("hold") ]],
			})
			expect.falsy(bg.is_error)
			local h = bg_handles[1]

			-- Repeated timed-out/cancelled/aborted waits must not retain dead channel entries or slow down.
			-- Track channel senders weakly to verify <close> actually removes them from waiters while job runs.
			local weak_waiters = setmetatable({}, { __mode = "v" })
			local orig_channel = mare.task.channel
			local num_tracked_channels = 0
			mare.task.channel = function(...)
				local tx, rx = orig_channel(...)
				num_tracked_channels = num_tracked_channels + 1
				weak_waiters[num_tracked_channels] = tx
				return tx, rx
			end

			local wtok = mare.task.token()
			wtok:cancel()
			h:wait({ cancel = wtok })

			local cancel_mid = mare.task.token()
			local mid_cancel_wait = mare.task.spawn(function()
				h:wait({ cancel = cancel_mid })
			end)
			mare.task.sleep(5)
			cancel_mid:cancel()
			mid_cancel_wait:wait()
			mid_cancel_wait = nil

			h:wait({ timeout_ms = 5 })

			local aborted_wait = mare.task.spawn(function()
				h:wait({})
			end)
			mare.task.sleep(5)
			aborted_wait:abort()
			pcall(aborted_wait.wait, aborted_wait)
			aborted_wait = nil

			mare.task.channel = orig_channel
			expect.truthy(num_tracked_channels >= 3, "expected at least 3 interrupted wait channels")
			collectgarbage("collect")
			collectgarbage("collect")
			for idx = 1, num_tracked_channels do
				expect.eq(weak_waiters[idx], nil, "interrupted waiter channel must be removed from waiters list")
			end
			expect.eq(h:status().state, "running")

			mare.task.timeout(5000, function()
				runner_entered:wait()
			end)
			expect.truthy(runner_entered:is_cancelled(), "background workflow runner must enter gate before stop test")

			-- stop({ grace_ms = 0 }) returns immediately without waiting for cfg.stop_grace_ms
			local zero_res = h:stop({ grace_ms = 0 })
			expect.truthy(zero_res.stop_unconfirmed)
			expect.eq(zero_res.stopped, false)

			-- stop({ grace_ms = 20 }) must honor 20ms instead of blocking for cfg.stop_grace_ms = 10000ms
			local t0 = mare.task.clock()
			local stop_res = h:stop({ grace_ms = 20 })
			local elapsed = mare.task.clock() - t0
			expect.truthy(stop_res.stop_unconfirmed)
			expect.truthy(elapsed < 4000, "stop should honor 20ms grace_ms, took " .. tostring(elapsed))

			-- When job settles slightly later and caller supplies larger grace_ms = 400 while cfg.stop_grace_ms = 5,
			-- stop({ grace_ms = 400 }) waits for confirmation.
			local cfg2 = test_cfg({ stop_grace_ms = 5, sync_timeout_ms = 5000 })
			local eng2 = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg2
				end,
				svc = {
					jobs = {
						track = function(_, spec)
							bg_handles[#bg_handles + 1] = spec.handle
							return { job_id = "job-wait-2" }
						end,
					},
				},
				runner = function()
					mare.task.sleep(40)
					return { ok = true, text = "settled" }
				end,
			})
			eng2.run({
				meta = { name = "waiter-grace", description = "Honors larger stop grace_ms" },
				run_in_background = true,
				script = [[ return agent("delayed") ]],
			})
			local h2 = bg_handles[2]
			local stop2 = h2:stop({ grace_ms = 400 })
			expect.eq(stop2.stop_unconfirmed, false)
			expect.eq(stop2.stopped, true)
			runner_gate:cancel()
			h:wait({ timeout_ms = 1000 })

			-- 2. _run_guard:__close cancels handles and disposes registered task disposers on task abort
			local abort_handle_cancelled = 0
			local disposed_tasks = {}
			local handle_ready_tok = mare.task.token()
			local abort_hold = mare.task.token()
			local err_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function() end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {
					tasks = {
						register = function(_, spec)
							return function()
								disposed_tasks[spec.task_id] = (disposed_tasks[spec.task_id] or 0) + 1
							end
						end,
						update = function() end,
						finish = function() end,
					},
				},
				runner = function(_, opts)
					if opts.on_handle then
						opts.on_handle({
							cancel = function()
								abort_handle_cancelled = abort_handle_cancelled + 1
							end,
						})
					end
					handle_ready_tok:cancel()
					abort_hold:wait()
					return { ok = true, text = "ok" }
				end,
			})
			local aborted_run_task = mare.task.spawn(function()
				err_eng.run({
					meta = { name = "abort-guard", description = "Task abort cleans up handles and disposers" },
					script = [[ return agent("a") ]],
				})
			end)
			handle_ready_tok:wait()
			mare.task.sleep(10)
			aborted_run_task:abort()
			pcall(aborted_run_task.wait, aborted_run_task)
			abort_hold:cancel()
			expect.eq(abort_handle_cancelled, 1)
			local total_disposed = 0
			for _, cnt in pairs(disposed_tasks) do
				total_disposed = total_disposed + cnt
			end
			expect.eq(total_disposed, 2)

			-- 3. Unconfirmed stop via timeout settlement path counts in run.failed (matching normal path), not run.cancelled
			local stuck_cfg = test_cfg({ stop_grace_ms = 20, sync_timeout_ms = 2000 })
			local tok_u = mare.task.token()
			local started_u = mare.task.token()
			local hold_u = mare.task.token()
			local cancel_u = mare.task.spawn(function()
				started_u:wait()
				tok_u:cancel()
			end)
			local u_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return stuck_cfg
				end,
				svc = {},
				runner = function(_, opts)
					if opts.on_handle then
						opts.on_handle({ cancel = function() end })
					end
					started_u:cancel()
					hold_u:wait()
					return { ok = true, text = "late" }
				end,
			})
			local u_res = u_eng.run({
				meta = { name = "unconf-timeout-path", description = "Inflight active_handle stop_unconfirmed" },
				script = [[ return agent("stuck") ]],
			}, { cancel = tok_u })
			cancel_u:wait()
			hold_u:cancel()
			expect.truthy(u_res.stop_unconfirmed)
			expect.eq(u_res.details.run.failed, 1)
			expect.eq(u_res.details.run.cancelled, 0)

			-- 4. Multiple concurrent waiters (>= 3) with interleaved timeout/cancel/abort + yielding fanout
			-- a) Native Mare runtime: 5 concurrent waiters (1 timeout, 1 aborted, 3 active) all settle cleanly
			local fan_handles = {}
			local fan_gate = mare.task.token()
			local fan_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {
					jobs = {
						track = function(_, spec)
							fan_handles[#fan_handles + 1] = spec.handle
							return { job_id = "job-fan-" .. tostring(#fan_handles) }
						end,
					},
				},
				runner = function()
					fan_gate:wait()
					return { ok = true, text = "fanout-done" }
				end,
			})
			fan_eng.run({
				meta = { name = "multi-waiter", description = "Multi-waiter fanout" },
				run_in_background = true,
				script = [[ return agent("fan") ]],
			})
			local fh = fan_handles[1]
			local results = {}
			local t_abort = mare.task.spawn(function()
				fh:wait({})
			end)
			local t_timeout = mare.task.spawn(function()
				results.timeout = fh:wait({ timeout_ms = 10 })
			end)
			local active_tasks = {}
			for idx = 1, 3 do
				active_tasks[idx] = mare.task.spawn(function()
					results[idx] = fh:wait({})
				end)
			end
			mare.task.sleep(5)
			t_abort:abort()
			pcall(t_abort.wait, t_abort)
			t_timeout:wait()
			expect.eq(results.timeout.state, "running")
			fan_gate:cancel()
			for idx = 1, 3 do
				local ok, err = mare.task.timeout(2000, function()
					active_tasks[idx]:wait()
				end)
				expect.truthy(ok, "concurrent waiter " .. tostring(idx) .. " timed out: " .. tostring(err))
				expect.eq(results[idx].state, "exited")
				expect.eq(results[idx].code, 0)
			end

			-- b) Simulated yielding send fanout: if waiter A's <close> runs while waiter B's send yields,
			-- waiter C must still receive completion instead of being skipped by array shifting.
			local orig_ch_fan = mare.task.channel
			mare.task.channel = function(cap)
				local tx, rx = orig_ch_fan(cap)
				return {
					send = function(_, v)
						local ok = tx:send(v)
						mare.task.yield()
						return ok
					end,
				},
					rx
			end
			local fan2_gate = mare.task.token()
			local fan2_handles = {}
			local fan2_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {
					jobs = {
						track = function(_, spec)
							fan2_handles[#fan2_handles + 1] = spec.handle
							return { job_id = "job-fan2-" .. tostring(#fan2_handles) }
						end,
					},
				},
				runner = function()
					fan2_gate:wait()
					return { ok = true, text = "fan2-done" }
				end,
			})
			fan2_eng.run({
				meta = { name = "yield-fanout", description = "Yielding send fanout" },
				run_in_background = true,
				script = [[ return agent("fan2") ]],
			})
			local fh2 = fan2_handles[1]
			local fan2_res = {}
			local fan2_tasks = {}
			for idx = 1, 3 do
				fan2_tasks[idx] = mare.task.spawn(function()
					fan2_res[idx] = fh2:wait({})
				end)
			end
			mare.task.sleep(10)
			fan2_gate:cancel()
			for idx = 1, 3 do
				local ok = mare.task.timeout(2000, function()
					fan2_tasks[idx]:wait()
				end)
				expect.truthy(ok, "yielding-send fanout skipped waiter " .. tostring(idx))
				expect.eq(fan2_res[idx].state, "exited")
				expect.eq(fan2_res[idx].code, 0)
			end
			mare.task.channel = orig_ch_fan

			-- 5. over_limit invokes jobs_svc:cancel(job_id, ..., { silent = true }) BEFORE finalize_job exits the handle,
			-- matching Core registry.lua where cancel ignores jobs whose status is no longer "running".
			local ol_handle = nil
			local ol_cancel_while_running = nil
			local ol_silent = nil
			local ol_eng = engine_mod.new({
				ctx = {
					bus = {
						emit = function()
							return true
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {
					jobs = {
						track = function(_, spec)
							ol_handle = spec.handle
							return { job_id = "job-ol-seq", over_limit = 2 }
						end,
						cancel = function(_, id, reason, opts)
							if id == "job-ol-seq" and ol_handle and ol_handle:status().state == "running" then
								ol_cancel_while_running = true
								ol_silent = opts and opts.silent == true
							else
								ol_cancel_while_running = false
							end
							return {}
						end,
					},
				},
				runner = function()
					return { ok = true, text = "never" }
				end,
			})
			local ol_res = ol_eng.run({
				meta = { name = "over-limit-order", description = "Cancel before finalize" },
				run_in_background = true,
				script = [[ return agent("ol") ]],
			})
			expect.truthy(ol_res.is_error)
			expect.eq(ol_cancel_while_running, true)
			expect.eq(ol_silent, true)
			expect.eq(ol_handle:status().state, "exited")
		end
	)

	it(
		"returns error from records.reconstruct when list_records fails instead of faking empty/interrupted state",
		function()
			local stored = {
				{ kind = "workflow/run-start", data = { run_id = "r-ok", name = "audit", started_at_ms = 10 } },
				{ kind = "workflow/run-end", data = { run_id = "r-ok", status = "completed", duration_ms = 5 } },
			}
			local fail_kind = nil
			local session_mock = {
				list_records = function(_, kind)
					if kind == fail_kind then
						return nil, "query failed for " .. kind
					end
					local out = {}
					for _, r in ipairs(stored) do
						if r.kind == kind then
							out[#out + 1] = r.data
						end
					end
					return { data = out }
				end,
			}
			local ok_runs = assert(records.reconstruct(session_mock))
			expect.eq(#ok_runs, 1)
			expect.eq(ok_runs[1].status, "completed")

			fail_kind = "workflow/run-end"
			local res, err = records.reconstruct(session_mock)
			expect.eq(res, nil)
			expect.truthy(err)
			expect.truthy(tostring(err):find("workflow/run-end", 1, true))

			fail_kind = "workflow/run-start"
			local res2, err2 = records.reconstruct(session_mock)
			expect.eq(res2, nil)
			expect.truthy(err2)

			-- P2-4: semantically corrupt records fail closed instead of dropping history,
			-- while legitimately interrupted runs (no end record) still reconstruct as interrupted.
			fail_kind = nil
			stored = {
				{ kind = "workflow/run-start", data = { run_id = "r-int", name = "interrupted", started_at_ms = 20 } },
				{
					kind = "workflow/agent-start",
					data = { run_id = "r-int", seq = 1, label = "a1", started_at_ms = 21 },
				},
			}
			local int_runs = assert(records.reconstruct(session_mock))
			expect.eq(#int_runs, 1)
			expect.eq(int_runs[1].status, "interrupted")
			expect.eq(int_runs[1].agents[1].status, "interrupted")

			local bad_cases = {
				{
					{ kind = "workflow/run-start", data = { run_id = "" } },
				},
				{
					{ kind = "workflow/run-start", data = { run_id = "dup" } },
					{ kind = "workflow/run-start", data = { run_id = "dup" } },
				},
				{
					{ kind = "workflow/agent-start", data = { run_id = "missing-run", seq = 1 } },
				},
				{
					{ kind = "workflow/run-start", data = { run_id = "r1" } },
					{ kind = "workflow/agent-start", data = { run_id = "r1", seq = 1 } },
					{ kind = "workflow/agent-start", data = { run_id = "r1", seq = 1 } },
				},
				{
					{ kind = "workflow/run-start", data = { run_id = "r1" } },
					{ kind = "workflow/agent-end", data = { run_id = "r1", seq = 99 } },
				},
				{
					{ kind = "workflow/run-end", data = { run_id = "orphan-run", status = "completed" } },
				},
				{
					{ kind = "workflow/run-start", data = { run_id = "r1" } },
					{ kind = "workflow/run-end", data = { run_id = "r1", status = 123 } },
				},
			}
			for _, bad_recs in ipairs(bad_cases) do
				stored = bad_recs
				local bad_res, bad_err = records.reconstruct(session_mock)
				expect.eq(bad_res, nil)
				expect.truthy(bad_err)
			end
		end
	)

	it(
		"strips __wf_fatal Lua tracebacks from tool/summary errors and gives results.errors[i] readable __tostring (#75)",
		function()
			local vm_mod = require("workflow.vm")
			local logged_msgs = {}
			local ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local cur_cfg = test_cfg({ max_total_agents = 1, sync_timeout_ms = 2000 })
			local eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cur_cfg
				end,
				svc = {
					session = {
						info = function()
							return { session_id = "s-tb", session_epoch = "g-1", ephemeral = false, readonly = false }
						end,
					},
				},
				runner = function(spec)
					if spec.task == "fail-child" then
						return { ok = false, status = "failed", error = "child boom" }
					end
					return { ok = true, text = "ok" }
				end,
			})

			-- 1. results.errors[i] has readable __tostring, and log(res.errors[i]) stays JSON-safe with strict encoder
			local str_res = eng.run({
				meta = { name = "err-tostring", description = "Error record formatting" },
				script = [[
					local res = parallel({
						function() return agent("fail-child") end,
						function() error("stage boom") end,
					})
					local s1 = tostring(res.errors[1])
					local s2 = tostring(res.errors[2])
					assert(not s1:find("table:", 1, true), s1)
					assert(not s2:find("table:", 1, true), s2)
					log(res.errors[1])
					log(s1)
					return { s1 = s1, s2 = s2, e1 = res.errors[1], e2 = res.errors[2] }
				]],
			})
			expect.falsy(str_res.is_error, str_res.content)
			expect.match(str_res.details.result.s1, "child boom")
			expect.match(str_res.details.result.s2, "stage boom")
			expect.falsy(str_res.details.result.s2:find("stack traceback", 1, true))
			expect.truthy(mare.json.encode_strict(str_res.details.result.e1))

			-- 2. Fatal __wf_fatal aborts strip Lua stack traceback frames from content and run.error
			local tb_res = eng.run({
				meta = { name = "fatal-tb", description = "Strip traceback on fatal error" },
				script = [[
					local function deep()
						parallel({
							function() return agent("one") end,
							function() return agent("two") end,
						})
					end
					deep()
					return true
				]],
			})
			expect.truthy(tb_res.is_error)
			expect.match(tb_res.content, "max_total_agents")
			expect.falsy(tb_res.content:find("stack traceback", 1, true))
			expect.falsy(tb_res.content:find("__WF_FATAL__", 1, true))
			expect.falsy(tostring(tb_res.details.run.error):find("stack traceback", 1, true))

			-- 3. Simulated raw mlua traceback from vm.run is stripped cleanly for user output while diagnostics keep raw
			local diag_logged = nil
			local clean_out = vm_mod.run({
				script = "return 1",
				cfg = cur_cfg,
				callbacks = {
					phase = function() end,
					log = function(m)
						logged_msgs[#logged_msgs + 1] = m
					end,
					check_items = function() end,
					agent = function()
						return { ok = true, value = "ok" }
					end,
				},
				sandbox_new = function()
					return {
						run = function()
							return nil,
								'runtime error: __WF_FATAL__:[string "=workflow"]:9: budget reached\nstack traceback:\n\t[C]: in function error\n\tworkflow:9: in main chunk'
						end,
					}
				end,
			})
			expect.falsy(clean_out.ok)
			expect.eq(clean_out.error, "budget reached")
			expect.truthy(tostring(clean_out.raw_error):find("stack traceback", 1, true))
			local orig_log = mare.log
			mare.log = function(_, msg)
				diag_logged = msg
			end
			local _restore_log <close> = setmetatable({}, {
				__close = function()
					mare.log = orig_log
				end,
			})
			expect.eq(
				vm_mod.strip_fatal_prefix(
					"runtime error: __WF_FATAL__:plugins/workflow/lua/workflow/vm.lua:350: internal boom\nstack traceback:\n\tx"
				),
				"internal boom"
			)
		end
	)

	it(
		"decouples background workflows from foreground exec_ctx, preserves narrowed policy, handles mid-queue switch, and exits non-zero on all-agent failure (#72)",
		function()
			local cur_sess = { session_id = "bg-s1", session_epoch = "bg-e1", ephemeral = false, readonly = false }
			local cur_owner = "owner:bg-s1:bg-e1"
			local cur_records = {}
			local seen_specs = {}
			local tracked_jobs = {}
			local fg_cancel = mare.task.token()
			local fg_exec_ctx = {
				sandbox = {
					level = "read-only",
					network = false,
					deny_read = { "/secret/key" },
					accept_partial = { "fs_deny_read" },
				},
				cancel = fg_cancel,
			}

			local orig_exec = mare.exec
			local orig_proc_sandbox = mare.proc and mare.proc.sandbox or nil
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.exec = orig_exec
					if mare.proc then
						mare.proc.sandbox = orig_proc_sandbox
					end
				end,
			})

			local live_exec = nil
			mare.exec = {
				current = function()
					return live_exec
				end,
			}

			-- Mock ctx.spawn verifying it runs outside foreground exec_ctx and survives fg_cancel:cancel()
			local apply_exec_at_spawn = nil
			local ctx = {
				spawn = function(_, fn)
					local spawned_during_exec = mare.exec.current()
					return mare.task.spawn(function()
						if spawned_during_exec == nil then
							local saved = live_exec
							live_exec = nil
							local _g <close> = setmetatable({}, {
								__close = function()
									live_exec = saved
								end,
							})
							apply_exec_at_spawn = true
							fn()
						else
							-- Simulate foreground exec_ctx cancellation killing any coupled task
							apply_exec_at_spawn = false
							fg_cancel:wait()
							error("foreground exec_ctx cancelled", 0)
						end
					end)
				end,
			}

			local cfg = test_cfg({ sync_timeout_ms = 2000, stop_grace_ms = 50 })
			local fail_agent = false
			-- Constructed outside any tool exec_ctx (like plugin apply())
			local eng = engine_mod.new({
				ctx = ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						identity = function()
							return cur_owner
						end,
						add_record = function(self, kind, data, opts)
							if opts and opts.owner ~= cur_owner then
								return nil, "stale_session"
							end
							cur_records[#cur_records + 1] = { kind = kind, data = data }
							return { durable = true }
						end,
					},
					jobs = {
						track = function(_, j)
							tracked_jobs[#tracked_jobs + 1] = j
							return { job_id = "bg-job-" .. #tracked_jobs }
						end,
					},
				},
				runner = function(spec)
					seen_specs[#seen_specs + 1] = spec
					mare.task.sleep(20)
					if fail_agent then
						return { ok = false, status = "failed", error = "agent failed in bg" }
					end
					return { ok = true, text = "bg-ok" }
				end,
			})

			-- 1. Launch background workflow under narrowed foreground exec_ctx, then cancel fg_cancel immediately
			live_exec = fg_exec_ctx
			local bg1 = eng.run({
				meta = { name = "bg-decoupled", description = "Decoupled & policy preserved" },
				script = [[
					local r = parallel({ function() return agent("work") end })
					return r[1]
				]],
				run_in_background = true,
			}, {
				cwd = "/repo",
				cancel = fg_cancel,
				permissions = { network = false, write = false },
			})
			live_exec = nil
			expect.falsy(bg1.is_error, bg1.content)
			expect.truthy(bg1.details.background)
			fg_cancel:cancel()

			local st1 = tracked_jobs[1].handle:wait({ timeout_ms = 2000 })
			expect.eq(st1.state, "exited")
			expect.eq(st1.code, 0)
			expect.eq(apply_exec_at_spawn, true)
			expect.eq(#seen_specs, 1)
			expect.eq(seen_specs[1].permission, "read-only")
			expect.eq(seen_specs[1].permission_ceiling, "read-only")
			expect.eq(seen_specs[1].config.plugins.permissions.network, false)
			expect.eq(seen_specs[1].config.plugins.permissions.deny_read[1], "/secret/key")

			-- 2. All-agent failure (completed=0, failed>0) in background propagates exit code 1 even without throwing
			fail_agent = true
			local fg2 = mare.task.token()
			local fg2_exec = {
				sandbox = { level = "workspace-write", network = true },
				cancel = fg2,
			}
			live_exec = fg2_exec
			local bg2 = eng.run({
				meta = { name = "bg-all-fail", description = "All agents fail" },
				script = [[
					local r = parallel({ function() return agent("fail") end })
					return { failed = 1 }
				]],
				run_in_background = true,
			}, { cwd = "/repo", cancel = fg2 })
			live_exec = nil
			fg2:cancel()
			expect.falsy(bg2.is_error)
			local st2 = tracked_jobs[2].handle:wait({ timeout_ms = 2000 })
			expect.eq(st2.state, "exited")
			expect.eq(st2.code, 1)

			-- 3. Mid-queue session switch detected by owner identity change (even if session_id/epoch match!)
			fail_agent = false
			local recs_before_sw = #cur_records
			local delayed_spawn_gate = mare.task.token()
			local slow_ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(function()
						delayed_spawn_gate:wait()
						fn()
					end)
				end,
			}
			local sw_job = nil
			local sw_eng = engine_mod.new({
				ctx = slow_ctx,
				get_cfg = function()
					return cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						identity = function()
							return cur_owner
						end,
						add_record = function(_, k, d)
							cur_records[#cur_records + 1] = { k = k, d = d }
							return { durable = true }
						end,
					},
					jobs = {
						track = function(_, j)
							sw_job = j
							return { job_id = "bg-sw-owner" }
						end,
					},
				},
				runner = function()
					return { ok = true, text = "should not run" }
				end,
			})
			sw_eng.run({
				meta = { name = "bg-owner-switch", description = "Owner switch mid-queue" },
				script = [[ return agent("never") ]],
				run_in_background = true,
			})
			cur_owner = "owner:bg-s1:different-identity"
			sw_eng.on_session_changed()
			delayed_spawn_gate:cancel()
			local st3 = sw_job.handle:wait({ timeout_ms = 2000 })
			expect.eq(st3.state, "exited")
			expect.eq(st3.code, 1)
			expect.eq(#cur_records, recs_before_sw)
		end
	)

	it("reports 1-based user script lines without double runtime error prefixes (#86)", function()
		local vm_mod = require("workflow.vm")
		local cfg = test_cfg({ sync_timeout_ms = 2000, stop_grace_ms = 1000 })
		local cb = {
			phase = function() end,
			log = function() end,
			check_items = function() end,
			agent = function()
				return { ok = true, value = "ok" }
			end,
		}

		local r1 = vm_mod.run({ script = 'error("boom")', cfg = cfg, callbacks = cb })
		expect.falsy(r1.ok)
		expect.match(r1.error, "sandbox:1:")
		expect.match(r1.error, "boom")
		expect.falsy(tostring(r1.raw_error):find("runtime error: runtime error:", 1, true))

		local r2 = vm_mod.run({ script = "\n\n\nerror('boom4')", cfg = cfg, callbacks = cb })
		expect.falsy(r2.ok)
		expect.match(r2.error, "sandbox:4:")
		expect.match(r2.error, "boom4")
		expect.falsy(tostring(r2.raw_error):find("runtime error: runtime error:", 1, true))

		local r3 = vm_mod.run({
			script = 'local p = parallel({ function() error("pboom") end }); return tostring(p.errors[1])',
			cfg = cfg,
			callbacks = cb,
		})
		expect.truthy(r3.ok)
		expect.match(r3.result, "sandbox:1:")
		expect.match(r3.result, "pboom")
	end)

	it(
		"resolves relative agent cwd against workflow cwd and rejects unresolvable relative cwd clearly (#86)",
		function()
			local spawned = {}
			local cfg = test_cfg({ sync_timeout_ms = 2000 })
			local eng = engine_mod.new({
				ctx = {
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = {},
				runner = function(spec)
					spawned[#spawned + 1] = spec
					return { ok = true, text = tostring(spec.cwd) }
				end,
			})

			local res = eng.run({
				meta = { name = "rel-cwd", description = "Resolve relative cwd" },
				script = [[
				local a = agent("sub", { cwd = "sub3" })
				local b = agent("norm", { cwd = "./sub1/../sub2" })
				return { a = a, b = b }
			]],
			}, { cwd = "/repo" })
			expect.falsy(res.is_error, res.content)
			expect.eq(#spawned, 2)
			expect.eq(spawned[1].cwd, "/repo/sub3")
			expect.eq(spawned[2].cwd, "/repo/sub2")

			local bad_res = eng.run({
				meta = { name = "bad-cwd", description = "Reject empty/unresolvable cwd" },
				script = [[ return agent("sub", { cwd = "   " }) ]],
			}, { cwd = "/repo" })
			expect.truthy(bad_res.is_error)
			expect.match(bad_res.content, "cwd")

			local orig_mare_cwd = mare.cwd
			mare.cwd = nil
			local no_base_res = eng.run({
				meta = { name = "no-base-cwd", description = "Reject relative cwd without base" },
				script = [[ return agent("sub", { cwd = "sub3" }) ]],
			}, { cwd = "" })
			mare.cwd = orig_mare_cwd
			expect.truthy(no_base_res.is_error)
			expect.match(no_base_res.content, "cwd")
		end
	)

	it(
		"settles foreground cancellation and persists agent-end/run-end strictly inside core cancel_grace_ms (#85)",
		function()
			local persisted = {}
			local cur_sess = { session_id = "s-fg-cancel", session_epoch = "e1", ephemeral = false, readonly = false }
			local default_cfg = test_cfg() -- stop_grace_ms = 3000 > core cancel_grace_ms = 2000
			local orig_subagent = mare.subagent
			local started_count = 0
			local both_started = mare.task.token()
			local release_children = mare.task.token()
			local _restore_subagent <close> = setmetatable({}, {
				__close = function()
					release_children:cancel()
					mare.subagent = orig_subagent
				end,
			})

			mare.subagent = {
				start = function()
					started_count = started_count + 1
					if started_count == 2 then
						both_started:cancel()
					end
					return {
						subagent_id = function()
							return "sub-slow-" .. tostring(started_count)
						end,
						wait = function()
							-- Simulates child work taking longer than core's 2000ms cancel grace
							release_children:wait()
							return { text = "too late" }
						end,
						cancel = function() end,
					}
				end,
			}

			local eng = engine_mod.new({
				ctx = {
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return default_cfg
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						identity = function()
							return "owner-fg-cancel"
						end,
						add_record = function(_, kind, data)
							persisted[#persisted + 1] = { kind = kind, data = data }
							return { durable = true }
						end,
						list_records = function(_, kind)
							local out = {}
							for _, rec in ipairs(persisted) do
								if rec.kind == kind then
									out[#out + 1] = rec.data
								end
							end
							return { data = out }
						end,
					},
				},
			})

			local fg_tok = mare.task.token()
			local cancel_at_ms = nil
			mare.task.spawn(function()
				both_started:wait()
				mare.task.sleep(30)
				cancel_at_ms = mare.task.clock()
				fg_tok:cancel()
			end)

			local settled_ok, fg_res = mare.task.timeout(1800, function()
				return eng.run({
					meta = { name = "fg-esc", description = "Slow children beyond core grace" },
					script = [[
					return parallel({
						function() return agent("slow-1") end,
						function() return agent("slow-2") end,
					})
				]],
				}, { cancel = fg_tok, cwd = "/repo" })
			end)
			local cancel_elapsed = cancel_at_ms and (mare.task.clock() - cancel_at_ms) or 9999
			expect.truthy(
				settled_ok,
				"foreground workflow must settle inside core 2000ms cancel grace (took "
					.. tostring(cancel_elapsed)
					.. "ms)"
			)
			expect.truthy(fg_res and fg_res.cancelled)

			local kinds = {}
			for _, rec in ipairs(persisted) do
				kinds[rec.kind] = (kinds[rec.kind] or 0) + 1
			end
			expect.eq(kinds["workflow/run-start"], 1)
			expect.eq(kinds["workflow/agent-start"], 2)
			expect.eq(kinds["workflow/agent-end"], 2)
			expect.eq(kinds["workflow/run-end"], 1)

			local reconstructed = assert(records.reconstruct({
				info = function()
					return cur_sess
				end,
				identity = function()
					return "owner-fg-cancel"
				end,
				list_records = function(_, kind)
					local out = {}
					for _, rec in ipairs(persisted) do
						if rec.kind == kind then
							out[#out + 1] = rec.data
						end
					end
					return { data = out }
				end,
			}))
			expect.eq(#reconstructed, 1)
			expect.eq(reconstructed[1].status, "cancelled")
			expect.truthy((reconstructed[1].duration_ms or 0) >= 20)
			expect.eq(reconstructed[1].counts.failed, 0)

			-- Also verify cooperative clean-cancel path writes cancelled agent-end & run-end
			persisted = {}
			started_count = 0
			both_started = mare.task.token()
			local clean_children = {}
			mare.subagent = {
				start = function()
					started_count = started_count + 1
					local idx = started_count
					local c_tok = mare.task.token()
					clean_children[idx] = c_tok
					if idx == 2 then
						both_started:cancel()
					end
					return {
						subagent_id = function()
							return "sub-clean-" .. tostring(idx)
						end,
						wait = function()
							c_tok:wait()
							return { error = "cancelled", error_kind = "cancelled" }
						end,
						cancel = function()
							mare.task.spawn(function()
								mare.task.sleep(25)
								c_tok:cancel()
							end)
						end,
					}
				end,
			}
			local clean_tok = mare.task.token()
			mare.task.spawn(function()
				both_started:wait()
				mare.task.sleep(30)
				clean_tok:cancel()
			end)
			local ok_clean, clean_res = mare.task.timeout(1800, function()
				return eng.run({
					meta = { name = "fg-esc-clean", description = "Clean child cancel" },
					script = [[
					return parallel({
						function() return agent("c1") end,
						function() return agent("c2") end,
					})
				]],
				}, { cancel = clean_tok, cwd = "/repo" })
			end)
			expect.truthy(ok_clean)
			expect.truthy(clean_res and clean_res.cancelled)
			local recon_clean = assert(records.reconstruct({
				info = function()
					return cur_sess
				end,
				identity = function()
					return "owner-fg-cancel"
				end,
				list_records = function(_, kind)
					local out = {}
					for _, rec in ipairs(persisted) do
						if rec.kind == kind then
							out[#out + 1] = rec.data
						end
					end
					return { data = out }
				end,
			}))
			expect.eq(#recon_clean, 1)
			expect.eq(recon_clean[1].status, "cancelled")
			expect.eq(recon_clean[1].counts.cancelled, 2)
			expect.eq(recon_clean[1].counts.failed, 0)
			expect.truthy((recon_clean[1].duration_ms or 0) >= 20)
		end
	)

	it(
		"registers workflow runs and phase-grouped members with core tasks service without above-editor widgets (#81)",
		function()
			local registered = {}
			local updates = {}
			local finishes = {}
			local disposed = {}
			local widgets_created = {}

			local tasks_svc = {
				register = function(_, spec)
					registered[#registered + 1] = spec
					return function()
						disposed[spec.task_id] = (disposed[spec.task_id] or 0) + 1
					end
				end,
				update = function(_, spec)
					updates[#updates + 1] = spec
				end,
				finish = function(_, task_id, status, opts)
					finishes[#finishes + 1] = { task_id = task_id, status = status, opts = opts }
				end,
			}

			wf_plugin.apply({
				tools = { register = function() end, touch = function() end },
				commands = { register = function() end },
				context = { section = function() end, invalidate = function() end },
				ui = {
					widget = function(_, name, def)
						widgets_created[name] = def
					end,
					invalidate = function() end,
					register_entry_renderer = function() end,
				},
				session = {
					info = function()
						return { session_id = "wf-s-81", session_epoch = "e-1", ephemeral = false, readonly = false }
					end,
					list_records = function()
						return { data = {} }
					end,
				},
				provide = function() end,
				on = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}, support.default_config(wf_plugin))
			expect.eq(widgets_created.workflow, nil)

			local cfg = test_cfg({ sync_timeout_ms = 2000 })
			local eng = engine_mod.new({
				ctx = {
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return cfg
				end,
				svc = { tasks = tasks_svc },
				runner = function(spec, opts)
					if opts.on_handle then
						opts.on_handle({
							subagent_id = function()
								return "sa-" .. tostring(spec.seq)
							end,
							cancel = function() end,
						})
					end
					if opts.on_event then
						opts.on_event({
							name = "item/started",
							payload = { item = { type = "tool_call", name = "grep" } },
						})
					end
					return { ok = true, text = "done-" .. tostring(spec.seq) }
				end,
			})

			local res = eng.run({
				meta = {
					name = "tasks-sync",
					description = "Sync run & members into core tasks",
					phases = { { title = "Plan" }, { title = "Build" } },
				},
				script = [[
				local a = agent("first", { label = "planner" })
				phase("Build")
				local b = agent("second", { label = "builder" })
				return { a = a, b = b }
			]],
			}, { cwd = "/repo" })
			expect.falsy(res.is_error, res.content)

			expect.eq(#registered, 3)
			expect.eq(registered[1].kind, "workflow")
			expect.eq(registered[1].type, "workflow")
			expect.eq(registered[1].label, "tasks-sync")
			expect.eq(registered[1].phase, "Plan")
			expect.eq(type(registered[1].cancel), "function")

			local run_id = registered[1].task_id
			expect.eq(registered[2].kind, "subagent")
			expect.eq(registered[2].parent_id, run_id)
			expect.eq(registered[2].phase, "Plan")
			expect.eq(type(registered[2].cancel), "function")
			expect.eq(registered[3].kind, "subagent")
			expect.eq(registered[3].parent_id, run_id)
			expect.eq(registered[3].phase, "Build")

			local bound_sa1, phase_build, saw_tool = false, false, false
			for _, u in ipairs(updates) do
				if u.task_id == registered[2].task_id and u.subagent_id == "sa-1" then
					bound_sa1 = true
				end
				if u.task_id == run_id and u.phase == "Build" then
					phase_build = true
				end
				if u.task_id == registered[2].task_id and u.tool_count == 1 then
					saw_tool = true
				end
			end
			expect.truthy(bound_sa1)
			expect.truthy(phase_build)
			expect.truthy(saw_tool)

			expect.eq(#finishes, 3)
			expect.eq(finishes[3].task_id, run_id)
			expect.eq(finishes[3].status, "completed")
			expect.truthy((disposed[run_id] or 0) >= 1)
			expect.truthy((disposed[registered[2].task_id] or 0) >= 1)
			expect.truthy((disposed[registered[3].task_id] or 0) >= 1)

			-- Individual member cancel stops only that member without aborting sibling, and stop_unconfirmed maps to interrupted
			registered, updates, finishes, disposed = {}, {}, {}, {}
			local member_eng = engine_mod.new({
				ctx = {
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return test_cfg({ sync_timeout_ms = 2000, stop_grace_ms = 50 })
				end,
				svc = { tasks = tasks_svc },
				runner = function(spec, opts)
					if spec.task == "stop-me" then
						opts.cancel:wait()
						return { ok = false, status = "cancelled", error = "cancelled" }
					elseif spec.task == "stuck" then
						return { ok = false, status = "stop_unconfirmed", stop_unconfirmed = true, error = "stuck" }
					end
					mare.task.sleep(20)
					return { ok = true, text = "sibling-ok" }
				end,
			})
			mare.task.spawn(function()
				while #registered < 3 do
					mare.task.sleep(5)
				end
				registered[2].cancel(registered[2].task_id)
			end)
			local mres = member_eng.run({
				meta = { name = "member-stop", description = "Single member cancel + unconfirmed mapping" },
				script = [[
				local r = parallel({
					function() return agent("stop-me", { label = "m1" }) end,
					function() return agent("keep-going", { label = "m2" }) end,
					function() return agent("stuck", { label = "m3" }) end,
				})
				return { ok2 = r[2], e1 = r.errors[1] and tostring(r.errors[1]), e3 = r.errors[3] and tostring(r.errors[3]) }
			]],
			}, { cwd = "/repo" })
			expect.falsy(mres.is_error, mres.content)
			expect.eq(mres.details.result.ok2, "sibling-ok")
			local m_finishes = {}
			for _, f in ipairs(finishes) do
				m_finishes[f.task_id] = f.status
			end
			expect.eq(m_finishes[registered[2].task_id], "cancelled")
			expect.eq(m_finishes[registered[3].task_id], "completed")
			expect.eq(m_finishes[registered[4].task_id], "interrupted")
			expect.eq(m_finishes[registered[1].task_id], "completed")
		end
	)

	it("preserves genuine child failure racing foreground cancellation and settles each member once", function()
		local persisted = {}
		local completed_events = {}
		local task_finishes = {}
		local cur_sess = { session_id = "s-fg-race", session_epoch = "e1", ephemeral = false, readonly = false }
		local default_cfg = test_cfg()
		local orig_subagent = mare.subagent
		local both_started = mare.task.token()
		local release_fail = mare.task.token()
		local _restore_subagent <close> = setmetatable({}, {
			__close = function()
				release_fail:cancel()
				mare.subagent = orig_subagent
			end,
		})

		local started = 0
		mare.subagent = {
			start = function(opts)
				started = started + 1
				local idx = started
				local prompt = opts and opts.prompt or ""
				local child_tok = mare.task.token()
				if started == 2 then
					both_started:cancel()
				end
				return {
					subagent_id = function()
						return "sub-race-" .. tostring(idx)
					end,
					wait = function()
						if prompt == "fail-on-race" then
							-- Fail genuinely right after foreground Esc triggers cleanup wait
							release_fail:wait()
							error("child exploded", 0)
						elseif prompt == "table-err-on-race" then
							release_fail:wait()
							return { error = "provider 503" }
						end
						child_tok:wait()
						error("cancelled", 0)
					end,
					cancel = function()
						if prompt == "fail-on-race" or prompt == "table-err-on-race" then
							mare.task.spawn(function()
								mare.task.sleep(15)
								release_fail:cancel()
							end)
							return
						end
						mare.task.spawn(function()
							mare.task.sleep(15)
							child_tok:cancel()
						end)
					end,
				}
			end,
		}

		local eng = engine_mod.new({
			ctx = {
				emit = function(_, name, payload)
					if name == "workflow/agent-completed" then
						completed_events[#completed_events + 1] = payload
					end
				end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			},
			get_cfg = function()
				return default_cfg
			end,
			svc = {
				tasks = {
					register = function()
						return function() end
					end,
					update = function() end,
					finish = function(_, task_id, status, extra)
						task_finishes[#task_finishes + 1] = {
							task_id = task_id,
							status = status,
							error = extra and extra.error,
						}
					end,
				},
				session = {
					info = function()
						return cur_sess
					end,
					identity = function()
						return "owner-fg-race"
					end,
					add_record = function(_, kind, data)
						persisted[#persisted + 1] = { kind = kind, data = data }
						return { durable = true }
					end,
					list_records = function(_, kind)
						local out = {}
						for _, rec in ipairs(persisted) do
							if rec.kind == kind then
								out[#out + 1] = rec.data
							end
						end
						return { data = out }
					end,
				},
			},
		})

		local fg_tok = mare.task.token()
		mare.task.spawn(function()
			both_started:wait()
			mare.task.sleep(20)
			fg_tok:cancel()
		end)

		local settled_ok, fg_res = mare.task.timeout(1800, function()
			return eng.run({
				meta = { name = "fg-race-fail", description = "Child failure racing foreground cancel" },
				script = [[
					return parallel({
						function() return agent("fail-on-race", { label = "failing" }) end,
						function() return agent("cancel-clean", { label = "cancelling" }) end,
					})
				]],
			}, { cancel = fg_tok, cwd = "/repo" })
		end)
		expect.truthy(settled_ok)
		expect.truthy(fg_res and fg_res.cancelled)
		expect.eq(fg_res.details.run.failed, 1)
		expect.eq(fg_res.details.run.cancelled, 1)
		expect.eq(fg_res.details.run.completed, 0)

		local by_label = {}
		for _, m in ipairs(fg_res.details.run.agents) do
			by_label[m.label] = m
		end
		expect.eq(by_label.failing.status, "failed")
		expect.eq(by_label.failing.ok, false)
		expect.eq(by_label.failing.error, "child exploded")
		expect.eq(by_label.cancelling.status, "cancelled")
		expect.eq(by_label.cancelling.ok, false)
		expect.eq(by_label.cancelling.error, "cancelled")

		-- Each member was settled once (exact count of agent-completed events and agent-end records)
		expect.eq(#completed_events, 2)
		local agent_end_count = 0
		for _, rec in ipairs(persisted) do
			if rec.kind == "workflow/agent-end" then
				agent_end_count = agent_end_count + 1
			end
		end
		expect.eq(agent_end_count, 2)

		local recon = assert(records.reconstruct({
			info = function()
				return cur_sess
			end,
			identity = function()
				return "owner-fg-race"
			end,
			list_records = function(_, kind)
				local out = {}
				for _, rec in ipairs(persisted) do
					if rec.kind == kind then
						out[#out + 1] = rec.data
					end
				end
				return { data = out }
			end,
		}))
		expect.eq(#recon, 1)
		expect.eq(recon[1].status, "cancelled")
		expect.eq(recon[1].counts.failed, 1)
		expect.eq(recon[1].counts.cancelled, 1)

		-- Also verify table-shaped error returned by h.wait() racing foreground cancellation
		persisted = {}
		completed_events = {}
		task_finishes = {}
		started = 0
		both_started = mare.task.token()
		release_fail = mare.task.token()
		local fg_tok2 = mare.task.token()
		mare.task.spawn(function()
			both_started:wait()
			mare.task.sleep(20)
			fg_tok2:cancel()
		end)
		local settled_ok2, fg_res2 = mare.task.timeout(1800, function()
			return eng.run({
				meta = { name = "fg-race-table-err", description = "Table error racing foreground cancel" },
				script = [[
					return parallel({
						function() return agent("table-err-on-race", { label = "tblfail" }) end,
						function() return agent("cancel-clean", { label = "cancelling" }) end,
					})
				]],
			}, { cancel = fg_tok2, cwd = "/repo" })
		end)
		expect.truthy(settled_ok2)
		expect.truthy(fg_res2 and fg_res2.cancelled)
		expect.eq(fg_res2.details.run.failed, 1)
		expect.eq(fg_res2.details.run.cancelled, 1)
		expect.eq(#completed_events, 2)
		local by_label2 = {}
		for _, m in ipairs(fg_res2.details.run.agents) do
			by_label2[m.label] = m
		end
		expect.eq(by_label2.tblfail.status, "failed")
		expect.eq(by_label2.tblfail.error, "provider 503")
		expect.eq(by_label2.cancelling.status, "cancelled")
	end)

	it("classifies wait outcomes strictly without substring-matching cancelled", function()
		local cur_sess = { session_id = "s-wait-cls", session_epoch = "e1", ephemeral = false, readonly = false }
		local default_cfg = test_cfg()
		local orig_subagent = mare.subagent
		local _restore_subagent <close> = setmetatable({}, {
			__close = function()
				mare.subagent = orig_subagent
			end,
		})

		mare.subagent = {
			start = function(opts)
				local prompt = opts and opts.prompt or ""
				return {
					subagent_id = function()
						return "sub-cls-" .. prompt
					end,
					wait = function()
						if prompt == "upstream-cancelled-failure" then
							error("provider request was cancelled upstream", 0)
						elseif prompt == "coded-provider-failed-cancelled" then
							error({ code = "provider_failed", message = "cancelled" }, 0)
						elseif prompt == "table-cancelled" then
							error({ code = "cancelled", message = "cancelled" }, 0)
						elseif prompt == "exact-cancelled" then
							error("cancelled", 0)
						elseif prompt == "returned-aborted-table" then
							return { error = "interrupted", error_kind = "aborted" }
						elseif prompt == "thrown-aborted-table" then
							error({ error_kind = "aborted", message = "aborted" }, 0)
						end
						return { text = "ok" }
					end,
					cancel = function() end,
				}
			end,
		}

		local eng = engine_mod.new({
			ctx = {
				emit = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			},
			get_cfg = function()
				return default_cfg
			end,
			svc = {
				session = {
					info = function()
						return cur_sess
					end,
					identity = function()
						return "owner-wait-cls"
					end,
					add_record = function()
						return { durable = true }
					end,
				},
			},
		})

		-- (a) Provider failure containing "cancelled" classifies as "failed", not "cancelled"
		local fail_res = eng.run({
			meta = { name = "wait-cls-fail", description = "Provider error containing cancelled" },
			script = [[
				return parallel({
					function() return agent("upstream-cancelled-failure", { label = "upstream_fail" }) end,
				})
			]],
		}, { cwd = "/repo" })
		expect.eq(fail_res.details.run.failed, 1)
		expect.eq(fail_res.details.run.cancelled, 0)
		expect.eq(fail_res.details.run.agents[1].status, "failed")
		expect.eq(fail_res.details.run.agents[1].error, "provider request was cancelled upstream")

		-- (b) Table { code = "cancelled", message = "cancelled" }, exact "cancelled", and aborted classify as "cancelled"
		local cancel_res = eng.run({
			meta = { name = "wait-cls-cancel", description = "Exact, coded cancelled, and aborted errors" },
			script = [[
				return parallel({
					function() return agent("table-cancelled", { label = "coded" }) end,
					function() return agent("exact-cancelled", { label = "exact" }) end,
					function() return agent("returned-aborted-table", { label = "ret_aborted" }) end,
					function() return agent("thrown-aborted-table", { label = "err_aborted" }) end,
				})
			]],
		}, { cwd = "/repo" })
		expect.eq(cancel_res.details.run.failed, 0)
		expect.eq(cancel_res.details.run.cancelled, 4)
		local by_label = {}
		for _, m in ipairs(cancel_res.details.run.agents) do
			by_label[m.label] = m
		end
		expect.eq(by_label.coded.status, "cancelled")
		expect.eq(by_label.coded.error, "cancelled")
		expect.eq(by_label.exact.status, "cancelled")
		expect.eq(by_label.exact.error, "cancelled")
		expect.eq(by_label.ret_aborted.status, "cancelled")
		expect.eq(by_label.ret_aborted.error, "interrupted")
		expect.eq(by_label.err_aborted.status, "cancelled")
		expect.eq(by_label.err_aborted.error, "aborted")

		-- (c) Explicit non-cancelled error code takes precedence over exact "cancelled" message text
		local coded_fail_res = eng.run({
			meta = { name = "wait-cls-coded-fail", description = "Explicit code beats cancelled message" },
			script = [[
				return parallel({
					function() return agent("coded-provider-failed-cancelled", { label = "coded_fail" }) end,
				})
			]],
		}, { cwd = "/repo" })
		expect.eq(coded_fail_res.details.run.failed, 1)
		expect.eq(coded_fail_res.details.run.cancelled, 0)
		expect.eq(coded_fail_res.details.run.agents[1].status, "failed")
		expect.eq(coded_fail_res.details.run.agents[1].error, "cancelled")
	end)

	it(
		"persists all agent-end records and run-end when foreground cancellation hits during yielding writes (#85)",
		function()
			local persisted = {}
			local counts = {}
			local cur_sess = { session_id = "wf-fg-yield", session_epoch = "e-1", ephemeral = false, readonly = false }
			local started_agents = 0
			local two_started = mare.task.token()
			local cancel_tok = mare.task.token()

			local orig_subagent = mare.subagent
			local _restore_subagent <close> = setmetatable({}, {
				__close = function()
					mare.subagent = orig_subagent
				end,
			})
			local child_seq = 0
			mare.subagent = {
				start = function()
					child_seq = child_seq + 1
					local idx = child_seq
					local stopped_tok = mare.task.token()
					started_agents = started_agents + 1
					if started_agents == 2 then
						two_started:cancel()
					end
					return {
						subagent_id = function()
							return "sa-yield-" .. tostring(idx)
						end,
						cancel = function()
							mare.task.spawn(function()
								mare.task.sleep(15)
								stopped_tok:cancel()
							end)
						end,
						wait = function()
							stopped_tok:wait()
							return { error = "cancelled", error_kind = "cancelled" }
						end,
					}
				end,
			}

			local eng = engine_mod.new({
				ctx = {
					emit = function() end,
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					-- Sandbox worker exit + child cancel finish within stop_grace_ms (200ms), while serialized
					-- yielding agent-end writes (3 x 120ms = 360ms) exceed stop_grace_ms mid-write.
					return test_cfg({ max_concurrent_agents = 2, stop_grace_ms = 200, sync_timeout_ms = 5000 })
				end,
				svc = {
					session = {
						info = function()
							return cur_sess
						end,
						identity = function()
							return "owner-fg-yield"
						end,
						add_record = function(_, kind, data)
							if kind == "workflow/agent-end" then
								mare.task.sleep(120)
							end
							persisted[#persisted + 1] = { kind = kind, data = data }
							counts[kind] = (counts[kind] or 0) + 1
							return { durable = true }
						end,
						list_records = function(_, kind)
							local out = {}
							for _, rec in ipairs(persisted) do
								if rec.kind == kind then
									out[#out + 1] = rec.data
								end
							end
							return { data = out }
						end,
					},
				},
			})

			mare.task.spawn(function()
				two_started:wait()
				mare.task.sleep(15)
				cancel_tok:cancel()
			end)

			local res = eng.run({
				meta = { name = "fg-yield-esc", description = "Foreground cancel during yielding agent-end" },
				script = [[
					return parallel({
						function() return agent("one", { label = "m1" }) end,
						function() return agent("two", { label = "m2" }) end,
						function() return agent("three", { label = "m3" }) end,
					})
				]],
			}, { cwd = "/repo", cancel = cancel_tok })

			expect.truthy(res.cancelled)
			expect.eq(counts["workflow/run-start"], 1)
			expect.eq(counts["workflow/agent-start"], 3)
			expect.eq(counts["workflow/agent-end"], 3)
			expect.eq(counts["workflow/run-end"], 1)

			local recon = select(
				1,
				records.reconstruct({
					info = function()
						return cur_sess
					end,
					identity = function()
						return "owner-fg-yield"
					end,
					list_records = function(_, kind)
						local out = {}
						for _, rec in ipairs(persisted) do
							if rec.kind == kind then
								out[#out + 1] = rec.data
							end
						end
						return { data = out }
					end,
				})
			)
			expect.eq(#recon, 1)
			expect.eq(recon[1].status, "cancelled")
			expect.eq(recon[1].counts.cancelled, 3)

			-- Verify writer.run_end logs a clear warning when called with open sequences.
			local orig_log = mare.log
			local logs = {}
			local _restore_log <close> = setmetatable({}, {
				__close = function()
					mare.log = orig_log
				end,
			})
			mare.log = function(level, msg)
				logs[#logs + 1] = { level = level, msg = msg }
			end

			local w_records = {}
			local w = records.new_writer(function()
				return {
					info = function()
						return cur_sess
					end,
					identity = function()
						return "owner-open-warn"
					end,
					add_record = function(_, kind, data)
						w_records[#w_records + 1] = { kind = kind, data = data }
						return { durable = true }
					end,
				}
			end, {
				id = cur_sess.session_id,
				generation = cur_sess.session_epoch,
				ephemeral = false,
				owner = "owner-open-warn",
			})

			expect.truthy(w.run_start({ run_id = "r-open", name = "open-warn", started_at_ms = 1 }))
			expect.truthy(w.agent_start(2, { run_id = "r-open", seq = 2, label = "a2", started_at_ms = 2 }))
			local early_end = w.run_end({ run_id = "r-open", name = "open-warn", status = "cancelled", total = 1 })
			expect.eq(early_end, false)
			expect.truthy(#logs >= 1)
			expect.eq(logs[1].level, "warn")
			expect.match(logs[1].msg, "2")

			expect.truthy(w.agent_end(2, { run_id = "r-open", seq = 2, status = "cancelled", ok = false }))
			expect.truthy(w.run_end({ run_id = "r-open", name = "open-warn", status = "cancelled", total = 1 }))
		end
	)

	it(
		"rejects background workflows when restricted read ceilings cannot be preserved and prevents widening",
		function()
			local orig_exec = mare.exec
			local orig_proc_sandbox = mare.proc and mare.proc.sandbox or nil
			local live_exec, live_sandbox = nil, nil
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.exec = orig_exec
					if mare.proc then
						mare.proc.sandbox = orig_proc_sandbox
					end
				end,
			})

			mare.exec = setmetatable({
				current = function()
					return live_exec
				end,
			}, { __index = orig_exec })
			local function normalize_root(p)
				return p:gsub("/+$", "")
			end
			mare.proc.sandbox = {
				current = function()
					return live_sandbox
				end,
				within = function(path, roots)
					local np = normalize_root(path)
					for _, r in ipairs(roots or {}) do
						local nr = normalize_root(r)
						if np == nr or np:sub(1, #nr + 1) == (nr .. "/") then
							return true
						end
					end
					return false
				end,
				intersect = function(a, b)
					return a or b
				end,
			}

			local tracked_jobs, seen_specs = {}, {}
			local eng = engine_mod.new({
				ctx = {
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return test_cfg({ sync_timeout_ms = 2000 })
				end,
				svc = {
					session = {
						info = function()
							return {
								session_id = "bg-read-s",
								session_epoch = "e-1",
								ephemeral = false,
								readonly = false,
							}
						end,
						identity = function()
							return "owner-bg-read"
						end,
						add_record = function()
							return { durable = true }
						end,
					},
					jobs = {
						track = function(_, j)
							tracked_jobs[#tracked_jobs + 1] = j
							return { job_id = "bg-rc-" .. #tracked_jobs }
						end,
					},
				},
				runner = function(spec)
					seen_specs[#seen_specs + 1] = spec
					return { ok = true, text = "ok" }
				end,
			})

			-- (a) Originating restrict_read + reads_pinned rejected when live host sandbox does not enforce it
			live_exec = {
				sandbox = {
					level = "workspace-write",
					restrict_read = true,
					reads_pinned = true,
					readable = { "/repo/sub" },
					write = { "/repo" },
				},
			}
			live_sandbox = { level = "workspace-write", restrict_read = false, write = { "/repo" } }
			local rej_unrestricted = eng.run({
				meta = { name = "bg-rej-unrestricted", description = "Reject unpreserved restrict_read" },
				script = [[ return agent("hi") ]],
				run_in_background = true,
			}, { cwd = "/repo" })
			expect.truthy(rej_unrestricted.is_error)
			expect.match(rej_unrestricted.content, "restricted read ceiling")
			expect.eq(#tracked_jobs, 0)

			-- (b) Originating permissions.read rejected when live sandbox allows wider read roots
			live_exec = nil
			live_sandbox = {
				level = "workspace-write",
				restrict_read = true,
				reads_pinned = true,
				readable = { "/repo" },
			}
			local rej_wider = eng.run({
				meta = { name = "bg-rej-wider", description = "Reject wider live read roots" },
				script = [[ return agent("hi") ]],
				run_in_background = true,
			}, { cwd = "/repo", permissions = { read = { "/repo/sub" } } })
			expect.truthy(rej_wider.is_error)
			expect.match(rej_wider.content, "restricted read ceiling")
			expect.eq(#tracked_jobs, 0)

			-- (c) When live sandbox enforces matching restrict_read + reads_pinned, background preserves readable roots
			live_exec = {
				sandbox = {
					level = "workspace-write",
					restrict_read = true,
					reads_pinned = true,
					readable = { "/repo/sub" },
					write = { "/repo" },
				},
			}
			live_sandbox = {
				level = "workspace-write",
				restrict_read = true,
				reads_pinned = true,
				readable = { "/repo/sub" },
				write = { "/repo" },
			}
			local ok_narrow = eng.run({
				meta = { name = "bg-keep-read", description = "Preserved read ceiling succeeds" },
				script = [[ return agent("hi", { cwd = "/repo/sub" }) ]],
				run_in_background = true,
			}, { cwd = "/repo" })
			expect.falsy(ok_narrow.is_error, ok_narrow.content)
			local st = tracked_jobs[1].handle:wait({ timeout_ms = 2000 })
			expect.eq(st.code, 0)
			expect.eq(#seen_specs, 1)
			expect.eq(seen_specs[1].permission, "auto")
			expect.eq(#seen_specs[1].config.plugins.permissions.readable, 1)
			expect.eq(seen_specs[1].config.plugins.permissions.readable[1], "/repo/sub")

			-- (d) Empty readable={} with restrict_read=true stays read-only and preserves empty readable array
			live_exec = {
				sandbox = {
					level = "read-only",
					restrict_read = true,
					reads_pinned = true,
					readable = {},
				},
			}
			live_sandbox = {
				level = "read-only",
				restrict_read = true,
				reads_pinned = true,
				readable = {},
			}
			local ok_empty = eng.run({
				meta = { name = "bg-empty-read", description = "Empty readable preserved" },
				script = [[ return agent("hi") ]],
				run_in_background = true,
			}, { cwd = "/repo" })
			expect.falsy(ok_empty.is_error, ok_empty.content)
			local st2 = tracked_jobs[2].handle:wait({ timeout_ms = 2000 })
			expect.eq(st2.code, 0)
			expect.eq(#seen_specs, 2)
			expect.eq(seen_specs[2].permission, "read-only")
			expect.eq(#seen_specs[2].config.plugins.permissions.readable, 0)
		end
	)

	it("projects run and member errors before tasks:finish so secrets cannot leak to stderr", function()
		local orig_projection = mare.projection
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.projection = orig_projection
			end,
		})

		local finishes = {}
		local eng = engine_mod.new({
			ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			},
			get_cfg = function()
				return test_cfg({ sync_timeout_ms = 2000 })
			end,
			svc = {
				tasks = {
					register = function()
						return function() end
					end,
					update = function() end,
					finish = function(_, task_id, status, opts)
						finishes[#finishes + 1] = { task_id = task_id, status = status, opts = opts }
					end,
				},
			},
			runner = function()
				return { ok = false, status = "failed", error = "member SECRET_API_KEY" }
			end,
		})

		local function redact(val)
			if type(val) == "string" then
				return (val:gsub("SECRET_API_KEY", "[REDACTED]"))
			end
			return val
		end
		mare.projection = {
			project = redact,
		}

		local fail_res = eng.run({
			meta = { name = "proj-err", description = "Project errors before tasks:finish" },
			script = [[
				agent("child")
				error("workflow SECRET_API_KEY failure")
			]],
		}, { cwd = "/repo" })
		expect.truthy(fail_res.is_error)
		expect.eq(#finishes, 2)
		for _, f in ipairs(finishes) do
			expect.falsy(tostring(f.opts.error or ""):find("SECRET_API_KEY", 1, true))
			expect.falsy(tostring(f.opts.summary or ""):find("SECRET_API_KEY", 1, true))
			expect.falsy(tostring(f.opts.last_action or ""):find("SECRET_API_KEY", 1, true))
		end
		expect.match(finishes[1].opts.error, "%[REDACTED%]")
		expect.match(finishes[2].opts.error, "%[REDACTED%]")

		-- Fail closed if projection raises an error.
		finishes = {}
		mare.projection = {
			project = function()
				error("projection blew up", 0)
			end,
		}
		local fail_closed = eng.run({
			meta = { name = "proj-fail-closed", description = "Projection error fails closed" },
			script = [[ error("SECRET_API_KEY") ]],
		}, { cwd = "/repo" })
		expect.truthy(fail_closed.is_error)
		expect.eq(#finishes, 1)
		expect.falsy(tostring(finishes[1].opts.error or ""):find("SECRET_API_KEY", 1, true))
		expect.match(finishes[1].opts.error, "projection failed")
	end)

	it("accepts agent() opts.type, enforces read-only ceilings for explore/plan, and rejects unknown types", function()
		local registered_types = {}
		local spawned = {}
		local eng = engine_mod.new({
			ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			},
			get_cfg = function()
				return test_cfg({ sync_timeout_ms = 2000 })
			end,
			svc = {
				session = {
					info = function()
						return { session_id = "s-type", session_epoch = "epoch-type" }
					end,
				},
				permissions = {
					preset = function()
						return "full-access"
					end,
					describe = function(_, name)
						return { like = name == "full-access" and "full-access" or "auto" }
					end,
				},
				subagent = {
					list_types = function()
						return {
							data = {
								{ name = "general" },
								{
									name = "explore",
									system = "Inspect without editing.",
									tools = { "read", "ls", "bash" },
								},
								{
									name = "plan",
									system = "Plan without editing.",
									tools = { "read", "ls", "bash" },
								},
							},
						}
					end,
				},
				tasks = {
					register = function(_, opts)
						registered_types[#registered_types + 1] = { task_id = opts.task_id, type = opts.type }
						return function() end
					end,
					update = function() end,
					finish = function() end,
				},
			},
			runner = function(spec)
				spawned[#spawned + 1] = spec
				return { ok = true, status = "completed", text = "done:" .. tostring(spec.type) }
			end,
		})

		local ok_res = eng.run({
			meta = { name = "typed-workers", description = "Run typed workflow children" },
			script = [[
				local a = agent("inspect code", { type = "explore", label = "exp", tools = { "read", "write" } })
				local b = agent("do work", { type = "general", label = "gen" })
				return { a = a, b = b }
			]],
		}, { cwd = "/repo" })
		expect.falsy(ok_res.is_error, ok_res.content)
		expect.eq(ok_res.details.result.a, "done:explore")
		expect.eq(ok_res.details.result.b, "done:general")
		expect.eq(#spawned, 2)
		expect.eq(spawned[1].type, "explore")
		expect.eq(spawned[1].permission, "read-only")
		expect.eq(spawned[1].permission_ceiling, "read-only")
		expect.eq(spawned[1].config.plugins.permissions.preset, "read-only")
		expect.eq(spawned[1].config.plugins.permissions.sensitive, nil)
		-- #186: read-only children are non-interactive like core subagent.lua (mare >= 1.2.1 #1105)
		expect.eq(spawned[1].approval_policy, "never")
		expect.eq(#spawned[1].approval_policy_ceilings, 1)
		expect.eq(spawned[1].approval_policy_ceilings[1], "never")
		expect.truthy(spawned[1].system:find("Inspect without editing.", 1, true) == 1)
		expect.truthy(spawned[1].system:find("non-interactive read-only sandbox", 1, true))
		expect.eq(#spawned[1].tools, 1)
		expect.eq(spawned[1].tools[1], "read")
		expect.eq(spawned[2].type, "general")
		expect.eq(spawned[2].permission, nil)
		expect.eq(spawned[2].approval_policy, nil)
		expect.eq(spawned[2].approval_policy_ceilings, nil)

		local saw_explore_task = false
		for _, r in ipairs(registered_types) do
			if r.type == "explore" then
				saw_explore_task = true
			end
		end
		expect.truthy(saw_explore_task)

		for _, bad_call in ipairs({
			[[ return agent("x", { type = "" }) ]],
			[[ return agent("x", { type = 123 }) ]],
			[[ return agent("x", { type = "does-not-exist" }) ]],
		}) do
			local bad_res = eng.run({
				meta = { name = "bad-type", description = "Reject invalid agent type" },
				script = bad_call,
			}, { cwd = "/repo" })
			expect.truthy(bad_res.is_error)
		end
	end)

	it(
		"normalizes aliases, omits empty overrides, prefers phase model, enforces tool ceilings/fallback, avoids child_handle leak, and handles shrink_run_to_fit overflow",
		function()
			_G.child_handle = nil
			local spawned = {}
			local list_types_mode = "present"
			local eng = engine_mod.new({
				ctx = { cwd = "/repo" },
				get_cfg = function()
					return {
						max_concurrent_agents = 2,
						max_total_agents = 10,
						max_items_per_call = 8,
						sync_timeout_ms = 2000,
						child_timeout_ms = 5000,
						stop_grace_ms = 50,
						max_result_chars = 50000,
						child_result_chars = 12000,
						tool_name = "workflow",
					}
				end,
				svc = {
					subagent = {
						list_types = function()
							if list_types_mode == "unavailable" then
								error("service down")
							end
							return {
								data = {
									{
										name = "general",
										model = "type-general-model",
										system = "General system",
										disallowed_tools = { "write" },
									},
									{
										name = "explore",
										read_only = true,
										model = "type-explore-model",
										system = "Built-in explore system",
										tools = { "read", "ls", "mcp__docs" },
										disallowed_tools = { "edit" },
									},
								},
							}
						end,
					},
				},
				runner = function(spec, opts)
					if opts and opts.on_handle then
						opts.on_handle({ cancel = function() end, wait = function() end })
					end
					spawned[#spawned + 1] = spec
					return { ok = true, status = "completed", text = "ok:" .. tostring(spec.agent_type) }
				end,
			})

			local res = eng.run({
				meta = {
					name = "audit-checks",
					description = "Verify workflow audit fixes",
					phases = {
						{ title = "P1", model = "phase-p1-model" },
					},
				},
				script = [[
					phase("P1")
					local r1 = agent("default type check")
					local r2 = agent("alias and empty check", {
						subagent_type = "explore",
						name = "exp-alias",
						system = "   ",
						model = "",
						effort = "   ",
						output_schema = {
							type = "object",
							properties = { ok = { type = "boolean" } },
							required = { "ok" },
							additionalProperties = false,
						},
					})
					return { r1 = r1, r2 = r2 }
				]],
			}, { cwd = "/repo" })
			expect.falsy(res.is_error, res.content)
			expect.eq(_G.child_handle, nil)
			expect.eq(#spawned, 2)
			expect.eq(spawned[1].agent_type, "general")
			expect.eq(spawned[1].model, "phase-p1-model")
			expect.eq(spawned[1].system, "General system")
			expect.eq(spawned[1].tool_ceiling_denied, { "write" })
			expect.eq(spawned[2].agent_type, "explore")
			expect.eq(spawned[2].label, "exp-alias")
			expect.eq(spawned[2].system:sub(1, #"Built-in explore system "), "Built-in explore system ")
			expect.truthy(spawned[2].system:find("non-interactive read-only sandbox", 1, true))
			expect.eq(spawned[2].model, "phase-p1-model")
			expect.eq(spawned[2].effort, nil)
			expect.eq(spawned[2].tool_ceiling_denied, { "edit" })

			-- Phase without model falls back to type default model; empty overrides stay stripped
			local res2 = eng.run({
				meta = { name = "type-model-fallback", description = "Type model fallback" },
				script = [[ return agent("use explore default", { agent_type = "explore", effort = "high" }) ]],
			}, { cwd = "/repo" })
			expect.falsy(res2.is_error, res2.content)
			expect.eq(spawned[3].model, "type-explore-model")
			expect.eq(spawned[3].effort, "high")

			-- Unknown option lists allowed options, invalid effort and conflicting aliases fail early
			for _, tc in ipairs({
				{ script = [[ return agent("x", { bogus_opt = 1 }) ]], match = "allowed:" },
				{ script = [[ return agent("x", { effort = "turbo" }) ]], match = "effort must be one of" },
				{
					script = [[ return agent("x", { type = "explore", subagent_type = "plan" }) ]],
					match = "conflicting options for type",
				},
			}) do
				local bad = eng.run({
					meta = { name = "bad-agent-arg", description = "Reject invalid opt" },
					script = tc.script,
				}, { cwd = "/repo" })
				expect.truthy(bad.is_error)
				expect.match(bad.content, tc.match)
			end

			-- When subagent service fails/unavailable, fallback keeps built-in system prompt and rejects unknown types
			list_types_mode = "unavailable"
			local fb_ok = eng.run({
				meta = { name = "fb-explore", description = "Fallback explore" },
				script = [[ return agent("inspect", { type = "explore" }) ]],
			}, { cwd = "/repo" })
			expect.falsy(fb_ok.is_error, fb_ok.content)
			expect.truthy(spawned[#spawned].system:find("Inspect the repository without modifying it", 1, true))
			expect.eq(spawned[#spawned].permission, "read-only")

			local fb_bad = eng.run({
				meta = { name = "fb-bad", description = "Fallback rejects unknown" },
				script = [[ return agent("inspect", { type = "reviewer" }) ]],
			}, { cwd = "/repo" })
			expect.truthy(fb_bad.is_error)
			expect.match(fb_bad.content, "unknown type")

			-- summary.shrink_run_to_fit overflow preserves stop_unconfirmed without undefined global 'run' crash
			local summary = require("workflow.summary")
			local sum = summary.create({
				ui = { register_entry_renderer = function() end },
			}, {})
			sum.track_run({
				run_id = "wf-overflow-1",
				name = "overflow",
				description = "overflow",
				status = "failed",
				stop_unconfirmed = true,
				started_at_ms = 1000,
				ended_at_ms = 2000,
				duration_ms = 1000,
				total = 0,
				completed = 0,
				failed = 0,
				cancelled = 0,
				phases = {},
				agents = {},
				logs = {},
			})
			local orig_encode_strict = mare.json.encode_strict
			local _restore_encode <close> = setmetatable({}, {
				__close = function()
					mare.json.encode_strict = orig_encode_strict
				end,
			})
			mare.json.encode_strict = function()
				return nil, "forced overflow"
			end
			local inspected = sum.inspect("wf-overflow-1")
			expect.eq(inspected.truncated, true)
			expect.eq(inspected.stop_unconfirmed, true)
			local snap = sum.snapshot(true, "workflow")
			expect.eq(snap.truncated, true)
			expect.eq(#snap.runs, 0)

			-- Overflow reset preserves background = true
			sum.track_run({
				run_id = "wf-overflow-bg",
				name = "bg-overflow",
				description = "bg-overflow",
				status = "running",
				background = true,
				started_at_ms = 1000,
				total = 0,
				completed = 0,
				failed = 0,
				cancelled = 0,
				phases = {},
				agents = {},
				logs = {},
			})
			local inspected_bg = sum.inspect("wf-overflow-bg")
			expect.eq(inspected_bg.truncated, true)
			expect.eq(inspected_bg.background, true)
		end
	)

	it(
		"aligns deferred-tool discovery ceiling with subagent contract, enforces built-in read-only precedence, normalizes empty phase models, and validates opts.cwd on real spawn path",
		function()
			local spawned = {}
			local tool_records = {
				read = { name = "read", exposure = "eager" },
				tool_search = { name = "tool_search", exposure = "eager" },
				call_tool = { name = "call_tool", exposure = "eager" },
				mcp__docs__search = { name = "mcp__docs__search", exposure = "deferred" },
				mcp__db__query = { name = "mcp__db__query", exposure = "deferred" },
			}
			local current_model = { ref = "openai/gpt-chat", tool_update = "full" }
			local eng = engine_mod.new({
				ctx = {
					cwd = "/repo",
					tools = {
						list = function()
							return {
								tool_records.read,
								tool_records.tool_search,
								tool_records.call_tool,
								tool_records.mcp__docs__search,
								tool_records.mcp__db__query,
							}
						end,
						get = function(_, name)
							return tool_records[name]
						end,
						is_disabled = function()
							return false
						end,
						discovery_sources = function()
							return { "mcp:docs", "mcp:cold" }
						end,
					},
				},
				get_cfg = function()
					return {
						max_concurrent_agents = 2,
						max_total_agents = 10,
						max_items_per_call = 8,
						sync_timeout_ms = 2000,
						child_timeout_ms = 5000,
						stop_grace_ms = 50,
						max_result_chars = 50000,
						child_result_chars = 12000,
						tool_name = "workflow",
					}
				end,
				svc = {
					llm = {
						current = function()
							return current_model
						end,
						resolve = function(_, ref)
							if ref == "anthropic/claude-native" then
								return { ref = ref, tool_update = "addition_only" }
							end
							return current_model
						end,
					},
					subagent = {
						list_types = function()
							return {
								data = {
									{
										name = "general",
										model = "type-general-model",
									},
									{
										name = "explore",
										-- Simulate override attempting to drop read-only + omitting read_only field
										read_only = false,
										model = "  ",
										tools = { "read", "tool_search", "mcp__docs__search" },
									},
								},
							}
						end,
					},
				},
				runner = function(spec, opts)
					if opts and opts.on_handle then
						opts.on_handle({ cancel = function() end, wait = function() end })
					end
					spawned[#spawned + 1] = spec
					return { ok = true, status = "completed", text = "ok" }
				end,
			})

			-- 1. Non-native parent with `call_tool`: expands deferred tools and propagates discovery/explicit fields
			local r1 = eng.run({
				meta = {
					name = "deferred-non-native",
					description = "Non-native deferred ceiling",
					phases = {
						{ title = "P1", model = "" },
					},
				},
				script = [[
					phase("P1")
					local a = agent("default deferred")
					local b = agent("scoped explore", { type = "explore" })
					return { a = a, b = b }
				]],
			}, {
				cwd = "/repo",
				declared_tools = { "read", "tool_search", "call_tool" },
				model = { ref = "openai/gpt-chat" },
			})
			expect.falsy(r1.is_error, r1.content)
			expect.eq(#spawned, 2)
			expect.eq(spawned[1].model, "type-general-model")
			expect.eq(spawned[1].tool_discovery_sources, { "mcp:docs", "mcp:cold" })
			expect.truthy(table.find(spawned[1].tools, "mcp__docs__search"))
			expect.truthy(table.find(spawned[1].tools, "mcp__db__query"))
			expect.eq(spawned[1].tool_explicit_declarations, mare.json.array({}))

			-- Built-in `explore` remains read-only even when `read_only = false`, empty `type_def.model` strips to nil,
			-- and disallowed deferred tool `mcp__db__query` is added to `tool_ceiling_denied`.
			expect.eq(spawned[2].permission, "read-only")
			expect.eq(spawned[2].model, nil)
			expect.truthy(table.find(spawned[2].tools, "mcp__docs__search"))
			expect.falsy(table.find(spawned[2].tools, "mcp__db__query"))
			expect.truthy(table.find(spawned[2].tool_ceiling_denied, "mcp__db__query"))
			expect.eq(spawned[2].tool_discovery_names, { "mcp__docs__search" })
			expect.eq(spawned[2].tool_explicit_declarations, { "mcp__docs__search" })

			-- 2. Native parent without `call_tool` injects `call_tool` proxy and preserves empty `tool_explicit_declarations`
			current_model = { ref = "anthropic/claude-native", tool_update = "addition_only" }
			local r2 = eng.run({
				meta = { name = "native-to-nonnative", description = "Native parent proxy grant" },
				script = [[
					return agent("cross model", { model = "openai/gpt-chat", tools = { "read", "tool_search", "mcp__cold__fetch" } })
				]],
			}, {
				cwd = "/repo",
				declared_tools = { "read", "tool_search", "mcp__docs__search" },
				model = { ref = "anthropic/claude-native" },
			})
			expect.falsy(r2.is_error, r2.content)
			expect.truthy(table.find(spawned[3].tools, "call_tool"))
			expect.truthy(table.find(spawned[3].tools, "mcp__cold__fetch"))
			expect.eq(spawned[3].tool_discovery_names, { "mcp__cold__fetch" })
			expect.eq(spawned[3].tool_explicit_declarations, mare.json.array({}))

			-- 3. Default spawn path (without custom_runner) validates non-directory `opts.cwd` before invoking `mare.subagent.start`
			local orig_stat = mare.fs.stat
			local orig_subagent = mare.subagent
			local real_eng = engine_mod.new({
				ctx = { cwd = "/repo" },
				get_cfg = function()
					return {
						max_concurrent_agents = 1,
						max_total_agents = 5,
						max_items_per_call = 8,
						sync_timeout_ms = 2000,
						child_timeout_ms = 5000,
						stop_grace_ms = 50,
						max_result_chars = 50000,
						child_result_chars = 12000,
						tool_name = "workflow",
					}
				end,
				svc = {
					subagent = {
						list_types = function()
							return { data = { { name = "general" } } }
						end,
					},
				},
			})
			mare.fs.stat = function()
				return nil
			end
			local ok_bad_cwd, bad_cwd_res = pcall(real_eng.run, {
				meta = { name = "bad-cwd", description = "Reject missing cwd" },
				script = [[ return agent("run", { cwd = "missing-dir" }) ]],
			}, { cwd = "/repo" })
			mare.fs.stat = orig_stat
			mare.subagent = orig_subagent
			expect.truthy(ok_bad_cwd)
			expect.truthy(bad_cwd_res.is_error)
			expect.match(bad_cwd_res.content, "not an accessible directory")
		end
	)

	it(
		"rejects invalid workflow tool_name values with a warning (#117) and honors llm:constrain_request when declared_tools is nil (#130)",
		function()
			local warnings = {}
			local bad_cfg = config.normalize({ tool_name = "Bad Name!" }, function(msg)
				warnings[#warnings + 1] = msg
			end)
			expect.eq(bad_cfg.tool_name, "workflow")
			expect.eq(#warnings, 1)
			expect.truthy(warnings[1]:find("Bad Name!", 1, true))

			local valid_cfg = config.normalize({ tool_name = "my_workflow-2" }, function(msg)
				warnings[#warnings + 1] = msg
			end)
			expect.eq(valid_cfg.tool_name, "my_workflow-2")
			expect.eq(#warnings, 1)

			local orig_args = mare.args
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.args = orig_args
				end,
			})

			local constrain_calls, spawned_specs = 0, {}
			local eng = engine_mod.new({
				ctx = {
					tools = {
						definitions = function()
							return { { name = "read" }, { name = "bash" }, { name = "write" } }
						end,
					},
					spawn = function(_, fn)
						return mare.task.spawn(fn)
					end,
				},
				get_cfg = function()
					return test_cfg({ sync_timeout_ms = 2000 })
				end,
				svc = {
					llm = {
						current = function()
							return { ref = "test/model" }
						end,
						resolve = function()
							return { ref = "test/model" }
						end,
						constrain_request = function(_, req)
							constrain_calls = constrain_calls + 1
							return { tools = { { name = "read" } } }
						end,
					},
					subagent = {
						list_types = function()
							return {
								data = {
									{ name = "general" },
									{ name = "custom-cli", disallowed_tools = { "write" } },
								},
							}
						end,
					},
				},
				runner = function(spec)
					spawned_specs[#spawned_specs + 1] = spec
					return { ok = true, text = "ok" }
				end,
			})

			-- Without mare.args.agent and with declared_tools == nil
			mare.args = {}
			local res1 = eng.run({
				meta = { name = "ceiling-no-agent", description = "d" },
				script = [[ return agent("a") ]],
			}, {})
			expect.falsy(res1.is_error, tostring(res1.content))
			expect.eq(constrain_calls, 1)
			expect.eq(spawned_specs[1].tools, { "read" })

			-- With mare.args.agent having disallowed_tools and declared_tools == nil
			mare.args = { agent = "custom-cli" }
			local res2 = eng.run({
				meta = { name = "ceiling-with-agent", description = "d" },
				script = [[ return agent("a") ]],
			}, {})
			expect.falsy(res2.is_error, tostring(res2.content))
			expect.eq(constrain_calls, 2)
			expect.eq(spawned_specs[2].tools, { "read" })
		end
	)

	it("records boolean false as 'false' instead of 'nil' in log() (#160)", function()
		local cfg = test_cfg({ max_concurrent_agents = 1, stop_grace_ms = 50, sync_timeout_ms = 30000 })
		local eng = engine_mod.new({
			ctx = { bus = {
				emit = function()
					return true
				end,
			} },
			get_cfg = function()
				return cfg
			end,
			svc = {
				session = {
					info = function()
						return { session_id = "s-log-bool", session_epoch = "g1" }
					end,
				},
			},
			runner = function()
				return { ok = true, text = "done" }
			end,
		})
		local res = eng.run({
			meta = { name = "log-booleans", description = "Boolean log preservation" },
			script = [[
				log(false)
				log(true)
				log(nil)
				return "ok"
			]],
		})
		expect.falsy(res.is_error, tostring(res.content))
		expect.eq(#res.details.run.logs, 3)
		expect.eq(res.details.run.logs[1].message, "false")
		expect.eq(res.details.run.logs[2].message, "true")
		expect.eq(res.details.run.logs[3].message, "nil")
	end)

	it("calls v1.1.0-guaranteed mare.o, mare.subagent.start, and mare.subagent.tool_allowed directly (#170)", function()
		local policy_mod = require("workflow.policy")
		local runner_mod = require("workflow.runner")

		-- 1. policy.resolve_effective_stop_grace reads mare.o directly without mare/mare.o guard.
		local orig_o = mare.o
		local orig_subagent = mare.subagent
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.o = orig_o
				mare.subagent = orig_subagent
			end,
		})
		mare.o = { plugins = { tools = { cancel_grace_ms = 800 } } }
		expect.eq(policy_mod.resolve_effective_stop_grace({ stop_grace_ms = 3000 }, {}), 400)
		mare.o = nil
		expect.error(function()
			policy_mod.resolve_effective_stop_grace({ stop_grace_ms = 3000 }, {})
		end)
		mare.o = orig_o

		-- 2. runner.default_spawn_runner calls mare.subagent.start directly without unavailable guard.
		mare.subagent = { start = nil }
		local r = runner_mod.default_spawn_runner({ prompt = "x" }, {})
		expect.falsy(r.ok)
		expect.eq(r.status, "failed")
		expect.falsy(r.error == "mare.subagent.start is unavailable")

		-- 3. engine calls mare.subagent.tool_allowed directly when checking call_tool fallback.
		mare.subagent = {
			start = orig_subagent.start,
			tool_allowed = nil,
		}
		local eng = engine_mod.new({
			ctx = {
				tools = {
					list = function()
						return {
							data = {
								{ name = "read", exposure = "always" },
								{ name = "tool_search", exposure = "always" },
								{ name = "call_tool", exposure = "always" },
							},
						}
					end,
					get = function(_, name)
						if name == "read" or name == "tool_search" or name == "call_tool" then
							return { name = name, exposure = "always" }
						end
						return nil
					end,
					is_disabled = function()
						return false
					end,
					discovery_sources = function()
						return { "mcp:cold" }
					end,
				},
			},
			get_cfg = function()
				return test_cfg({ max_concurrent_agents = 1, stop_grace_ms = 50, sync_timeout_ms = 5000 })
			end,
			svc = {
				llm = {
					current = function()
						return { ref = "anthropic/claude-native", tool_update = "addition_only" }
					end,
					resolve = function(_, ref)
						return { ref = ref, tool_update = "addition_only" }
					end,
				},
				subagent = {
					list_types = function()
						return { data = { { name = "general" } } }
					end,
				},
			},
			runner = function()
				return { ok = true, text = "ok" }
			end,
		})
		local res = eng.run({
			meta = { name = "direct-tool-allowed", description = "Require mare.subagent.tool_allowed" },
			script = [[ return agent("run", { tools = { "read", "tool_search", "mcp__cold__fetch" } }) ]],
		}, {
			declared_tools = { "read", "tool_search" },
		})
		expect.truthy(res.is_error)
		expect.truthy(tostring(res.content):find("tool_allowed", 1, true) ~= nil)
	end)

	it("declares target = 'local' on the workflow tool only when mare.target exists", function()
		local orig_target = (mare --[[@as { target?: table }]]).target
		local _restore <close> = setmetatable({}, {
			__close = function()
				(mare --[[@as { target?: table }]]).target = orig_target
			end,
		})
		local function register_with(target_val)
			(mare --[[@as { target?: table }]]).target = target_val
			local tools = {}
			wf_plugin.apply({
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				bus = { emit = function() end },
				on = function() end,
				inject = function() end,
				effect = function() end,
				provide = function() end,
			}, test_cfg({ tool_name = "workflow" }))
			return tools
		end

		expect.eq(register_with({}).workflow.target, "local")
		expect.eq(rawget(register_with(nil).workflow, "target"), nil)
	end)
end)
