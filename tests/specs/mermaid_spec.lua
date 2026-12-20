local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
local H = support.load_lua("tests/specs/mermaid_support.lua")
local Profile = require("mermaid.profile")

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

describe("mermaid", function()
	local env, gates

	before_each(function()
		gates = {}
	end)

	after_each(function()
		if env then
			env.dispose()
			env.restore()
			env = nil
		end
	end)

	it("validates config defaults, profile estimation, bucketing, and bounds", function()
		env = H.make_env()
		local plugin = H.plugin
		local cfg = H.support.default_config(plugin)

		expect.eq(cfg.streaming_preview, true)
		expect.eq(cfg.expanded_max_rows, 200)
		expect.eq(cfg.max_nodes, 100)
		expect.eq(cfg.max_edges, 200)
		expect.eq(cfg.max_heap_mb, 512)

		local est =
			Profile.estimate_diagram_size("%% comment\ngraph TD\nA[Start] --> B[End]\nB -.-> C{Done}\nD(Extra)\n")
		expect.eq(est.nodes, 4)
		expect.eq(est.edges, 2)

		expect.eq(Profile.bucket_width(77), 80)
		expect.eq(Profile.bucket_width(80), 80)
		expect.eq(Profile.bucket_width(81), 84)

		local g = Profile.inline_aspect_goal(80, 24, { 8, 16 })
		expect.truthy(g and g >= 4 / 3 and g <= 6.0)
		expect.eq((g * 4) % 1, 0)

		local p1 = Profile.new(cfg, { source = "graph TD\nA-->B", width = 77, height = 24 })
		local p2 = Profile.new(cfg, { source = "graph TD\nA-->B", width = 80, height = 24 })
		local p3 = Profile.new(cfg, { source = "graph TD\nA-->B", width = 81, height = 24 })
		expect.eq(Profile.key(cfg, "graph TD\nA-->B", p1), Profile.key(cfg, "graph TD\nA-->B", p2))
		expect.truthy(Profile.key(cfg, "graph TD\nA-->B", p2) ~= Profile.key(cfg, "graph TD\nA-->B", p3))

		local p_zoom = Profile.new(cfg, { source = "graph TD\nA-->B", width = 80, height = 24, zoom_percent = 200 })
		expect.truthy(p_zoom.size_px > p2.size_px and p_zoom.size_px <= cfg.max_pixels)

		local p_light = Profile.new(cfg, {
			source = "graph TD\nA-->B",
			width = 80,
			height = 24,
			theme = { code_background = "#ffffff", appearance = "light" },
		})
		expect.eq(p2.theme, "dark")
		expect.eq(p_light.theme, "default")

		expect.eq(plugin.config_schema.max_nodes.min, 1)
	end)

	it("isolates occurrences, dedups shared source, upgrades open->closed, and handles zoom & viewer", function()
		env = H.make_env({
			proc_gate_factory = function(_, idx)
				local g = mare.task.token()
				gates[idx] = g
				return g
			end,
		})
		H.apply_plugin(env)
		expect.truthy(env.presenters.mermaid)
		local presenter = env.presenters.mermaid
		expect.eq(presenter.preview, true)

		-- Trivial single-line open block skipped
		local trivial_res = "unset"
		local triv_tx, triv_rx = mare.task.channel()
		mare.task.spawn(function()
			trivial_res = presenter.render(H.render_request({
				source = "graph TD",
				phase = "open",
				block_id = "triv",
			}))
			triv_tx:send(true)
		end)
		triv_rx:recv()
		expect.eq(trivial_res, nil)
		expect.eq(#env.proc_runs, 0)

		-- Shared source dedup across two occurrences: cancelling occ1 leaves occ2 intact
		local res1, res2 = "unset", "unset"
		local c1, c2 = mare.task.token(), mare.task.token()
		local ch1_tx, ch1_rx = mare.task.channel()
		local ch2_tx, ch2_rx = mare.task.channel()
		mare.task.spawn(function()
			res1 = presenter.render(H.render_request({
				source = "graph TD\nA[Shared]-->B[Target]",
				block_id = "occ-1",
				cancel = c1,
			}))
			ch1_tx:send(true)
		end)
		mare.task.spawn(function()
			res2 = presenter.render(H.render_request({
				source = "graph TD\nA[Shared]-->B[Target]",
				block_id = "occ-2",
				cancel = c2,
			}))
			ch2_tx:send(true)
		end)
		expect.truthy(H.wait_until(function()
			return #env.proc_runs == 1
		end))
		mare.task.sleep(15)
		expect.eq(#env.proc_runs, 1)

		c1:cancel()
		ch1_rx:recv()
		expect.eq(res1, nil)
		expect.truthy(not gates[1]:is_cancelled() or res2 == "unset")

		gates[1]:cancel()
		ch2_rx:recv()
		expect.eq(type(res2), "table")
		expect.truthy(res2.compact and res2.expanded)
		expect.eq(res2.compact.max_rows, 20)
		expect.eq(res2.expanded.max_rows, 200)

		-- Verify --max-old-space-size and adapter timeout/heap input
		local run1 = env.proc_runs[1]
		expect.eq(run1.args[1], "--max-old-space-size=512")
		expect.match(run1.input, '"timeout_ms":15000')
		expect.match(run1.input, '"max_heap_mb":512')

		-- open -> closed transition on same occurrence upgrades cleanly
		local closed_res = "unset"
		local open_tx, open_rx = mare.task.channel()
		local closed_tx, closed_rx = mare.task.channel()
		mare.task.spawn(function()
			presenter.render(H.render_request({
				source = "graph TD\nStream1[Open]-->Stream2",
				phase = "open",
				block_id = "occ-stream",
			}))
			open_tx:send(true)
		end)
		expect.truthy(H.wait_until(function()
			return #env.proc_runs == 2
		end))

		mare.task.spawn(function()
			closed_res = presenter.render(H.render_request({
				source = "graph TD\nStream1[Open]-->Stream2",
				phase = "closed",
				block_id = "occ-stream",
			}))
			closed_tx:send(true)
		end)
		mare.task.sleep(20)
		expect.eq(#env.proc_runs, 2)
		gates[2]:cancel()
		open_rx:recv()
		closed_rx:recv()
		expect.eq(type(closed_res), "table")
		expect.truthy(closed_res.compact and closed_res.expanded)
		-- Read the saved PNG back by its handle.
		local function find_image(node, seen)
			seen = seen or {}
			if type(node) ~= "table" or seen[node] then
				return nil
			end
			seen[node] = true
			if node.kind == "artifact_image" then
				return node
			end
			for _, v in pairs(node) do
				local hit = find_image(v, seen)
				if hit then
					return hit
				end
			end
		end
		local image = find_image(closed_res.compact)
		expect.truthy(image)
		expect.truthy(image.read_bytes > 0)

		-- Zoom command + viewer + transcript-scoped keymaps
		expect.truthy(env.commands.mermaid)
		-- ui.invalidate_presentations takes no arguments (v1.2.1 contract); no bus fallback (#189)
		local invalidations = 0
		env.ctx.ui.invalidate_presentations = function(...)
			expect.eq(select("#", ...), 1)
			invalidations = invalidations + 1
			return {}
		end
		local emitted_before = #env.emitted
		env.commands.mermaid.run("zoom 150")
		expect.eq(invalidations, 1)
		for i = emitted_before + 1, #env.emitted do
			expect.falsy(env.emitted[i].name == "ui/presentation-invalidate")
		end

		local zoomed_res
		local zoom_tx, zoom_rx = mare.task.channel()
		mare.task.spawn(function()
			zoomed_res = presenter.render(H.render_request({
				source = "graph TD\nZ[Zoom]-->W",
				block_id = "occ-zoom",
			}))
			zoom_tx:send(true)
		end)
		expect.truthy(H.wait_until(function()
			return gates[3] ~= nil
		end))
		gates[3]:cancel()
		zoom_rx:recv()
		expect.truthy(zoomed_res)
		expect.eq(zoomed_res.compact.max_rows, 30)

		env.commands.mermaid.run("")
		expect.truthy(env.get_transcript())
		expect.eq(env.get_transcript().title, "Mermaid Viewer")

		env.set_transcript("Session Transcript")
		expect.eq(env.keymap_actions["mermaid.zoom_in"].fn(), false)
		env.set_transcript("Mermaid Viewer")
		env.keymap_actions["mermaid.zoom_in"].fn()
		expect.truthy(env.notifications[#env.notifications] or invalidations >= 2)
	end)

	it("enforces complexity bounds, queue backpressure, and immediate cancelled-waiter eviction", function()
		env = H.make_env({
			proc_gate_factory = function(_, idx)
				local g = mare.task.token()
				gates[idx] = g
				return g
			end,
		})
		H.apply_plugin(env, { max_nodes = 2, max_edges = 2 })
		expect.truthy(env.presenters.mermaid)
		local presenter = env.presenters.mermaid

		-- Complexity limit rejection in tool and presenter
		local tool_rej = env.tools.mermaid.execute({ source = "graph TD\nA[1]-->B[2]\nB-->C[3]\nC-->D[4]" }, {})
		expect.truthy(tool_rej.is_error)
		expect.match(tool_rej.content, "complexity limit")
		expect.eq(#env.proc_runs, 0)

		local pres_rej = "unset"
		local rej_tx, rej_rx = mare.task.channel()
		mare.task.spawn(function()
			pres_rej = presenter.render(H.render_request({
				source = "graph TD\nA[1]-->B[2]\nB-->C[3]\nC-->D[4]",
				block_id = "too-big",
			}))
			rej_tx:send(true)
		end)
		rej_rx:recv()
		expect.eq(pres_rej, nil)
		expect.eq(#env.proc_runs, 0)

		-- Queue capacity (2 active + 16 waiting = 18) + immediate cancelled-waiter eviction
		local results = {}
		local cancels = {}
		local rxs = {}
		for i = 1, 18 do
			cancels[i] = mare.task.token()
			local tx, rx = mare.task.channel()
			rxs[i] = rx
			mare.task.spawn(function()
				results[i] = presenter.render(H.render_request({
					source = "graph TD\nN" .. i .. "-->M" .. i,
					block_id = "q-" .. i,
					cancel = cancels[i],
				}))
				tx:send(true)
			end)
		end
		expect.truthy(H.wait_until(function()
			return #env.proc_runs == 2
		end))
		mare.task.sleep(20)
		expect.eq(#env.proc_runs, 2)

		-- 19th distinct request hits backpressure immediately
		local res19 = "unset"
		local ch19_tx, ch19_rx = mare.task.channel()
		mare.task.spawn(function()
			res19 = presenter.render(H.render_request({
				source = "graph TD\nN19-->M19",
				block_id = "q-19",
			}))
			ch19_tx:send(true)
		end)
		ch19_rx:recv()
		expect.eq(res19, nil)

		-- Cancel queued waiter #3 BEFORE releasing active workers 1 or 2 -> immediate eviction frees slot!
		cancels[3]:cancel()
		rxs[3]:recv()
		expect.eq(results[3], nil)

		local res20 = "unset"
		local ch20_tx, ch20_rx = mare.task.channel()
		mare.task.spawn(function()
			res20 = presenter.render(H.render_request({
				source = "graph TD\nN20-->M20",
				block_id = "q-20",
			}))
			ch20_tx:send(true)
		end)
		mare.task.sleep(20)
		expect.eq(res20, "unset")

		-- Release all active/subsequent gates
		local idx = 1
		while true do
			if not H.wait_until(function()
				return gates[idx] ~= nil
			end, 200) then
				break
			end
			gates[idx]:cancel()
			idx = idx + 1
		end
		ch20_rx:recv()
		for i = 1, 18 do
			if i ~= 3 then
				rxs[i]:recv()
			end
		end
		expect.eq(#env.proc_runs, 18)
		expect.eq(type(res20), "table")
		expect.truthy(res20.compact)
	end)

	it("degrades cleanly when result_pipeline or artifact_image is unavailable", function()
		env = H.make_env()
		env.ctx.tools.capabilities = nil
		H.apply_plugin(env)
		expect.eq(env.presenters.mermaid, nil)
		expect.truthy(#env.notifications >= 1)
		expect.truthy(env.notifications[#env.notifications].msg:find("result pipeline", 1, true))
		env.dispose()
		env.restore()

		env = H.make_env()
		env.ctx.ui.artifact_image = nil
		H.apply_plugin(env)
		expect.eq(env.presenters.mermaid, nil)
		expect.truthy(#env.notifications >= 1)
		expect.truthy(env.notifications[#env.notifications].msg:find("image resources", 1, true))
	end)

	it(
		"counts multi-node/edge diagrams, builds hardened mmdc config, uses ctx.ui:invalidate_presentations, and drops failed records",
		function()
			-- Diagram estimation covers ;, &, bare nodes, and sequence/class/ER/state edges
			local complex = Profile.estimate_diagram_size(table.concat({
				"graph TD",
				"A[One] & B[Two] --> C[Three]; D --> E",
				"sequenceDiagram",
				"Alice->>Bob: hi",
				"erDiagram",
				"CUSTOMER ||--o{ ORDER : places",
			}, "\n"))
			expect.truthy(complex.nodes >= 9)
			expect.truthy(complex.edges >= 5)

			-- Hardened config generation in adapter.lua
			local Adapter = require("mermaid.adapter")
			expect.truthy(type(Adapter) == "string")
			expect.truthy(Adapter:find("securityLevel:'strict'", 1, true))
			expect.truthy(Adapter:find("htmlLabels:false", 1, true))
			expect.truthy(Adapter:find("themeCSS:''", 1, true))
			expect.truthy(Adapter:find("maxEdges:maxEdges", 1, true))

			-- Invalidation via ctx.ui:invalidate_presentations and failed record cleanup
			env = H.make_env()
			local invalidate_calls = 0
			env.ctx.ui.invalidate_presentations = function(...)
				invalidate_calls = invalidate_calls + 1
				expect.eq(select("#", ...), 1)
			end
			local Viewer = require("mermaid.viewer")
			local v = Viewer.new(env.ctx, H.support.default_config(H.plugin), {
				get_automatic = function()
					return true
				end,
				is_disposed = function()
					return false
				end,
			})
			v:set_zoom(125, true)
			expect.eq(invalidate_calls, 1)

			-- Failed session:record must not cache artifact and must delete spill object
			local removed_handles = {}
			local orig_delete = mare.spill.delete
			mare.spill.delete = function(spill_id, opts)
				removed_handles[#removed_handles + 1] = { sid = opts and opts.session_id, spill_id = spill_id }
				return orig_delete(spill_id, opts)
			end
			env.ctx.session.add_record = function()
				error("disk full", 0)
			end
			H.apply_plugin(env)
			local tool_res = env.tools.mermaid.execute({ source = "graph TD\nX-->Y" }, { cancel = mare.task.token() })
			expect.truthy(tool_res.content:find("persistence failed", 1, true))
			expect.eq(#removed_handles, 1)
			expect.truthy(#env.proc_runs >= 1)
			local req_payload = mare.json.decode(env.proc_runs[#env.proc_runs].input)
			expect.eq(req_payload.max_edges, 200)
			-- Second attempt with recording restored must NOT hit stale cache
			local saved_count = 0
			env.ctx.session.add_record = function()
				saved_count = saved_count + 1
				return { durable = true }
			end
			local tool_res2 = env.tools.mermaid.execute({ source = "graph TD\nX-->Y" }, { cancel = mare.task.token() })
			expect.eq(saved_count, 1)
			expect.truthy(tool_res2.details and tool_res2.details.artifact)
			expect.truthy(tool_res2.value and tool_res2.value.artifact)
			expect.eq(tool_res2.for_program, nil)
		end
	)

	it("synchronizes automatic, streaming_preview, and presenter timeout_ms on live config updates", function()
		env = H.make_env()
		local _, cfg = H.apply_plugin(env)
		expect.truthy(env.presenters.mermaid and env.presenters.mmd)
		expect.eq(env.presenters.mermaid.preview, true)
		expect.eq(env.presenters.mermaid.timeout_ms, 25000)
		expect.eq(env.presenters.mmd.preview, true)
		expect.eq(env.presenters.mmd.timeout_ms, 25000)

		-- Live streaming_preview update re-registers presenters with preview = false.
		cfg.streaming_preview = false
		env.emit_event("option/changed", { name = "plugins.mermaid.streaming_preview", value = false })
		expect.eq(env.presenters.mermaid.preview, false)
		expect.eq(env.presenters.mmd.preview, false)
		expect.eq(env.presenters.mermaid.timeout_ms, 25000)

		-- Next-op timeout_ms update updates both presenter deadline (timeout_ms + 10000) and subprocess timeout.
		cfg.timeout_ms = 45000
		env.emit_event("option/changed", { name = "plugins.mermaid.timeout_ms", value = 45000 })
		expect.eq(env.presenters.mermaid.timeout_ms, 55000)
		expect.eq(env.presenters.mmd.timeout_ms, 55000)
		expect.eq(env.presenters.mermaid.preview, false)

		local tool_res = env.tools.mermaid.execute({ source = "graph TD\nT1-->T2" }, { cancel = mare.task.token() })
		expect.truthy(tool_res.details and tool_res.details.artifact)
		expect.eq(env.proc_runs[#env.proc_runs].timeout_ms, 45000)

		-- Live automatic = false unregisters presenters and flips status to off.
		cfg.automatic = false
		env.emit_event("option/changed", { name = "plugins.mermaid.automatic", value = false })
		expect.eq(env.presenters.mermaid, nil)
		expect.eq(env.presenters.mmd, nil)
		env.commands.mermaid.run("status")
		expect.truthy(env.notifications[#env.notifications].msg:find("auto=off", 1, true))

		-- Live automatic = true re-registers presenters with latest streaming_preview and timeout_ms.
		cfg.automatic = true
		env.emit_event("option/changed", { name = "plugins.mermaid.automatic", value = true })
		expect.truthy(env.presenters.mermaid and env.presenters.mmd)
		expect.eq(env.presenters.mermaid.preview, false)
		expect.eq(env.presenters.mermaid.timeout_ms, 55000)
		expect.eq(env.presenters.mmd.preview, false)
		expect.eq(env.presenters.mmd.timeout_ms, 55000)
		expect.eq(env.presenter_count(), 2)
	end)

	it("avoids leaking parent effects across presenter rebuilds and serializes interleaved updates", function()
		env = H.make_env({ async_plugin = true })
		local _, cfg = H.apply_plugin(env)
		expect.eq(env.presenter_count(), 2)
		local baseline_effects = env.parent_effect_count()

		-- Repeated live updates must not grow parent effects or leave duplicate stack entries.
		for i = 1, 5 do
			cfg.streaming_preview = (i % 2 == 0)
			env.emit_event(
				"option/changed",
				{ name = "plugins.mermaid.streaming_preview", value = cfg.streaming_preview }
			)
			cfg.timeout_ms = 20000 + i * 1000
			env.emit_event("option/changed", { name = "plugins.mermaid.timeout_ms", value = cfg.timeout_ms })
			expect.eq(env.presenter_count(), 2)
			expect.eq(env.parent_effect_count(), baseline_effects)
		end

		-- Interleaved option/changed arriving while a presenter registration is yielded
		-- must converge to exactly 2 active registrations matching the latest config.
		local paused_tx, paused_rx = mare.task.channel()
		local gate_tx, gate_rx = mare.task.channel()
		local armed_yield = true
		env.set_presenter_hooks({
			on_register = function(lang)
				if armed_yield and lang == "mermaid" then
					armed_yield = false
					paused_tx:send(true)
					gate_rx:recv()
				end
			end,
		})

		local first_done_tx, first_done_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg.streaming_preview = true
			env.emit_event("option/changed", { name = "plugins.mermaid.streaming_preview", value = true })
			first_done_tx:send(true)
		end)
		expect.truthy(paused_rx:recv())

		-- While the first rebuild is paused mid-registration, fire two interleaved updates.
		cfg.streaming_preview = false
		env.emit_event("option/changed", { name = "plugins.mermaid.streaming_preview", value = false })
		cfg.timeout_ms = 75000
		env.emit_event("option/changed", { name = "plugins.mermaid.timeout_ms", value = 75000 })

		gate_tx:send(true)
		first_done_rx:recv()

		expect.eq(env.presenter_count(), 2)
		expect.eq(env.parent_effect_count(), baseline_effects)
		expect.eq(env.presenters.mermaid.preview, false)
		expect.eq(env.presenters.mermaid.timeout_ms, 85000)
		expect.eq(env.presenters.mmd.preview, false)
		expect.eq(env.presenters.mmd.timeout_ms, 85000)

		-- Disposing plugin tears down presenters and leaves zero parent effects.
		env.dispose()
		expect.eq(env.presenter_count(), 0)
		expect.eq(env.parent_effect_count(), 0)
	end)

	it("handles child fiber registration failure and mid-registration dispose cleanly", function()
		-- 1. Failed child fiber registration rolls back partial presenter and recovers on next update.
		env = H.make_env({ async_plugin = true })
		local _, cfg = H.apply_plugin(env)
		expect.eq(env.presenter_count(), 2)
		local baseline_effects = env.parent_effect_count()

		local fail_second = true
		env.set_presenter_hooks({
			on_register = function(lang)
				if fail_second and lang == "mmd" then
					fail_second = false
					error("simulated presenter registration failure", 0)
				end
			end,
		})
		cfg.timeout_ms = 31000
		env.emit_event("option/changed", { name = "plugins.mermaid.timeout_ms", value = 31000 })
		expect.eq(env.presenter_count(), 0)
		expect.eq(env.parent_effect_count(), baseline_effects - 1)

		-- Subsequent valid config update with same or updated values recovers to 2 active presenters.
		cfg.timeout_ms = 32000
		env.emit_event("option/changed", { name = "plugins.mermaid.timeout_ms", value = 32000 })
		expect.eq(env.presenter_count(), 2)
		expect.eq(env.parent_effect_count(), baseline_effects)
		expect.eq(env.presenters.mermaid.timeout_ms, 42000)
		env.dispose()
		env.restore()

		-- 2. Disposing parent plugin WHILE child fiber registration is yielded leaves 0 presenters & 0 effects.
		env = H.make_env({ async_plugin = true })
		local _, cfg2 = H.apply_plugin(env)
		expect.eq(env.presenter_count(), 2)

		local mid_tx, mid_rx = mare.task.channel()
		local release_tx, release_rx = mare.task.channel()
		local disp_enter_tx, disp_enter_rx = mare.task.channel()
		local armed_mid = true
		local armed_dispose_enter = true
		env.set_presenter_hooks({
			on_register = function(lang)
				if armed_mid and lang == "mermaid" then
					armed_mid = false
					mid_tx:send(true)
					release_rx:recv()
				end
			end,
			on_dispose_enter = function(child_disposed)
				if armed_dispose_enter then
					armed_dispose_enter = false
					disp_enter_tx:send({
						child_disposed = child_disposed,
						presenter_count = env.presenter_count(),
					})
				end
			end,
		})

		local update_done = false
		local update_tx, update_rx = mare.task.channel()
		mare.task.spawn(function()
			cfg2.streaming_preview = false
			env.emit_event("option/changed", { name = "plugins.mermaid.streaming_preview", value = false })
			update_done = true
			update_tx:send(true)
		end)
		expect.truthy(mid_rx:recv())

		-- Dispose parent while child fiber registration is paused mid-flight.
		local disp_done = false
		local disp_tx, disp_rx = mare.task.channel()
		mare.task.spawn(function()
			env.dispose()
			disp_done = true
			disp_tx:send(true)
		end)
		local enter_info = disp_enter_rx:recv()
		expect.eq(enter_info.child_disposed, true)
		expect.eq(enter_info.presenter_count, 0)
		-- Both child registration and env.dispose() async future await remain blocked until release_tx unblocks:
		expect.eq(update_done, false)
		expect.eq(disp_done, false)

		release_tx:send(true)
		disp_rx:recv()
		update_rx:recv()

		expect.eq(disp_done, true)
		expect.eq(update_done, true)
		expect.eq(env.presenter_count(), 0)
		expect.eq(env.parent_effect_count(), 0)

		-- Also verify mid-registration disposal against real Cordis Fiber lifecycle (cordis.Context + plugin + dispose():await()).
		local booted = require("mare_kernel.test").boot()
		local cordis, host = booted.cordis, booted.host
		local real_root = cordis.Context.new({ host = host })
		local r_mid_tx, r_mid_rx = mare.task.channel()
		local r_rel_f, r_rel_resolve = cordis.Future.withResolvers(host)
		local r_enter_tx, r_enter_rx = mare.task.channel()
		local active_presenters = {}
		local mmd_registered = false
		local real_plugin_fiber
		real_plugin_fiber = cordis.await(real_root:use(function(pctx)
			local child = pctx:plugin(cordis.async(function(sub)
				pcall(function()
					for _, lang in ipairs({ "mermaid", "mmd" }) do
						sub:effect(function()
							return function()
								active_presenters[lang] = nil
							end
						end)
						active_presenters[lang] = { lang = lang }
						if lang == "mmd" then
							mmd_registered = true
						end
						if lang == "mermaid" then
							r_mid_tx:send(true)
							cordis.await(r_rel_f)
						end
					end
				end)
			end))
			pctx:effect(function()
				return function()
					local fut = child:dispose()
					r_enter_tx:send({ state = child.state, uid = child.uid })
					fut:await()
				end
			end)
		end))
		expect.truthy(r_mid_rx:recv())
		local real_close_done = false
		local r_close_tx, r_close_rx = mare.task.channel()
		mare.task.spawn(function()
			cordis.await(real_root:close())
			real_close_done = true
			r_close_tx:send(true)
		end)
		local entered = r_enter_rx:recv()
		expect.eq(entered.state, cordis.FiberState.UNLOADING)
		expect.eq(entered.uid, nil)
		r_rel_resolve(nil)
		r_close_rx:recv()
		expect.eq(real_close_done, true)
		expect.eq(mmd_registered, false)
		expect.eq(active_presenters.mermaid, nil)
		expect.eq(active_presenters.mmd, nil)
		expect.eq(real_plugin_fiber.state, cordis.FiberState.DISPOSED)
		expect.eq(real_root.fiber.state, cordis.FiberState.DISPOSED)
	end)

	it("honors explicit renderer command ahead of Windows PATH cli.js discovery", function()
		local Adapter = require("mermaid.adapter")
		local tmp_dir = mare.paths.state .. "/mermaid-win-cli-" .. mare.crypto.random_hex(4)
		local cli_dir = tmp_dir .. "/node_modules/@mermaid-js/mermaid-cli/src"
		mare.fs.mkdir(cli_dir)
		local cli_js = cli_dir .. "/cli.js"
		mare.fs.write(cli_js, "// fake cli.js\n")

		local probe_js = [=[
const vm = require('node:vm');
const path = require('node:path');
const { EventEmitter } = require('node:events');
const code = process.env.MARE_ADAPTER_SRC;
const fakeDir = process.env.MARE_FAKE_PATH;
const cliJs = process.env.MARE_CLI_JS;

function runCase(renderer, entry) {
  let captured = null;
  const stdin = new EventEmitter();
  const stdout = { write: () => {} };
  const stderr = { write: () => {} };
  const fakeProcess = {
    platform: 'win32',
    execPath: '/fake/node.exe',
    argv: ['node', renderer, entry],
    env: { PATH: fakeDir },
    stdin,
    stdout,
    stderr,
    on: () => {},
    exitCode: 0,
  };
  const fakeChild = {
    stdout: new EventEmitter(),
    stderr: new EventEmitter(),
    stdin: { on: () => {}, end: () => {
      fakeChild.stdout.emit('data', Buffer.from('12.0.0\n'));
      fakeChild.emit('close', 0, null);
    }},
    on: (ev, fn) => { fakeChild['on_' + ev] = fn; },
    kill: () => {},
  };
  fakeChild.on = function(ev, fn) {
    EventEmitter.prototype.on.call(this, ev, fn);
    return this;
  };
  const sandbox = {
    require: (id) => {
      if (id === 'node:child_process') {
        return {
          spawn: (exe, args) => {
            if (!captured) captured = { exe, args };
            throw new Error('stop_after_spawn');
          },
        };
      }
      return require(id);
    },
    process: fakeProcess,
    Buffer,
    setTimeout,
    clearTimeout,
  };
  vm.runInNewContext(code, sandbox);
  stdin.emit('data', Buffer.from(JSON.stringify({
    source: 'graph TD\nA-->B',
    profile: { size_px: 256, scale: 1, theme: 'dark', background: '#000000' },
    timeout_ms: 5000,
    max_heap_mb: 512,
  })));
  stdin.emit('end');
  return new Promise((resolve) => setImmediate(() => resolve(captured)));
}

(async () => {
  const explicitCmd = await runCase('C:\\tools\\custom-mmdc.exe', '');
  const defaultMmdc = await runCase('mmdc', '');
  const explicitEntry = await runCase('C:\\tools\\custom-mmdc.exe', 'C:\\custom\\cli.js');
  process.stdout.write(JSON.stringify({ explicitCmd, defaultMmdc, explicitEntry, cliJs }));
})();
]=]
		local res = mare.proc.run({
			cmd = "node",
			args = { "-e", probe_js },
			env = {
				MARE_ADAPTER_SRC = Adapter,
				MARE_FAKE_PATH = tmp_dir,
				MARE_CLI_JS = cli_js,
			},
			timeout_ms = 5000,
		})
		mare.fs.remove(tmp_dir, true)
		expect.truthy(res and res.success, res and res.stderr or "node failed")
		local out = mare.json.decode(res.stdout)
		expect.eq(out.explicitCmd.exe, "C:\\tools\\custom-mmdc.exe")
		expect.eq(out.defaultMmdc.exe, "/fake/node.exe")
		expect.eq(out.defaultMmdc.args[1], cli_js)
		expect.eq(out.explicitEntry.exe, "/fake/node.exe")
		expect.eq(out.explicitEntry.args[1], "C:\\custom\\cli.js")

		-- #69: SIGTERM/SIGINT while active cleans up mkdtempSync cfgDir before exiting.
		local sig_probe_js = [=[
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const { EventEmitter } = require('node:events');
const code = process.env.MARE_ADAPTER_SRC;
const tmpRoot = process.env.MARE_SIG_TMP;
const stdin = new EventEmitter();
const fakeProcess = new EventEmitter();
let finished = false;
const finish = () => {
  if (finished) return;
  finished = true;
  clearTimeout(fallbackTimer);
  const remaining = fs.readdirSync(tmpRoot);
  process.stdout.write(JSON.stringify({ killedSignal, exitedCode: fakeProcess.exitedCode, remaining }));
  process.exit(0);
};
const fallbackTimer = setTimeout(finish, 2000);
Object.assign(fakeProcess, {
  platform: 'linux',
  execPath: '/usr/bin/node',
  argv: ['node', 'mmdc', ''],
  env: { PATH: '' },
  stdin,
  stdout: { write: () => {} },
  stderr: { write: () => {} },
  exitCode: 0,
  exit: (c) => { fakeProcess.exitedCode = c; finish(); },
});
let childCount = 0;
let killedSignal = null;
const fakeChild = () => {
  childCount += 1;
  const idx = childCount;
  const c = new EventEmitter();
  c.stdout = new EventEmitter();
  c.stderr = new EventEmitter();
  c.kill = (sig) => { killedSignal = sig; };
  c.stdin = {
    on: () => {},
    end: () => {
      if (idx === 1) {
        c.stdout.emit('data', Buffer.from('12.0.0\n'));
        c.emit('close', 0, null);
      } else {
        setImmediate(() => fakeProcess.emit('SIGTERM'));
      }
    },
  };
  return c;
};
vm.runInNewContext(code, {
  require: (id) => {
    if (id === 'node:child_process') return { spawn: fakeChild };
    if (id === 'node:os') return { tmpdir: () => tmpRoot };
    return require(id);
  },
  process: fakeProcess,
  Buffer,
  setTimeout,
  clearTimeout,
});
stdin.emit('data', Buffer.from(JSON.stringify({
  source: 'graph TD\nA-->B',
  profile: { size_px: 256, scale: 1, theme: 'dark', background: '#000000' },
  timeout_ms: 5000,
  max_heap_mb: 512,
})));
stdin.emit('end');
]=]
		local sig_tmp = mare.paths.state .. "/mermaid-sig-tmp-" .. mare.crypto.random_hex(4)
		mare.fs.mkdir(sig_tmp)
		local sig_res = mare.proc.run({
			cmd = "node",
			args = { "-e", sig_probe_js },
			env = { MARE_ADAPTER_SRC = Adapter, MARE_SIG_TMP = sig_tmp },
			timeout_ms = 5000,
		})
		mare.fs.remove(sig_tmp, true)
		expect.truthy(sig_res and sig_res.success, sig_res and sig_res.stderr or "sig node failed")
		local sig_out = mare.json.decode(sig_res.stdout)
		expect.eq(sig_out.killedSignal, "SIGTERM")
		expect.eq(sig_out.exitedCode, 143)
		expect.eq(#sig_out.remaining, 0)
	end)

	it("passes caller-observed opts.owner into session:add_record even on ephemeral sessions (#78)", function()
		env = H.make_env()
		local seen_opts = {}
		local eph_info = {
			session_id = "eph-m1",
			session_epoch = "ep-9",
			readonly = false,
			unstable = false,
			ephemeral = true,
		}
		env.ctx.session.info = function()
			return eph_info
		end
		env.ctx.session.identity = function()
			return "owner:eph-m1:ep-9"
		end
		env.ctx.session.add_record = function(self, kind, data, sopts)
			seen_opts[#seen_opts + 1] = { kind = kind, opts = sopts }
			assert(sopts and sopts.owner == self:identity(), "expected opts.owner on add_record")
			return { durable = false }
		end
		H.apply_plugin(env)

		local tool_res = env.tools.mermaid.execute({ source = "graph TD\nE1-->E2" }, { cancel = mare.task.token() })
		expect.truthy(tool_res.details and tool_res.details.artifact, tool_res.content)
		expect.eq(#seen_opts, 1)
		expect.eq(seen_opts[1].kind, "mermaid/artifact")
		expect.eq(seen_opts[1].opts.persist, false)
		expect.eq(seen_opts[1].opts.sync, false)
		expect.eq(seen_opts[1].opts.owner, "owner:eph-m1:ep-9")
	end)

	it("exposes mermaid.summary (#122)", function()
		env = H.make_env()
		H.apply_plugin(env)
		expect.eq(env.tools.mermaid.summary({ source = "graph TD\nA-->B", format = "png" }), "Mermaid(png: graph TD)")
		-- #189: long CJK headers are cut by display width on a character boundary
		local cjk = "%% " .. ("流程图标题"):rep(10) .. "\ngraph TD\nA-->B"
		local summary = env.tools.mermaid.summary({ source = cjk })
		expect.truthy(utf8.len(summary) ~= nil, summary)
		local inner = summary:match("^Mermaid%((.*)%)$")
		expect.truthy(inner and mare.text.width(inner) <= 36, summary)
		expect.truthy(inner:find("…", 1, true))
	end)

	it("keeps streaming previews ephemeral and promotes them once the block closes (#189)", function()
		env = H.make_env()
		local list_calls, tool_states = 0, 0
		local orig_list = env.ctx.session.list_records
		env.ctx.session.list_records = function(...)
			list_calls = list_calls + 1
			return orig_list(...)
		end
		local orig_state = env.ctx.session.record_tool_state
		env.ctx.session.record_tool_state = function(...)
			tool_states = tool_states + 1
			return orig_state(...)
		end
		local images = {}
		local orig_image = mare.ui.image
		mare.ui.image = function(opts)
			images[#images + 1] = opts
			return { kind = "image", bytes = opts.bytes, max_rows = opts.max_rows }
		end
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.ui.image = orig_image
			end,
		})
		H.apply_plugin(env)
		local presenter = env.presenters.mermaid
		local function kinds()
			local out = {}
			for _, r in ipairs(env.session_records) do
				out[r.kind] = (out[r.kind] or 0) + 1
			end
			return out
		end

		local source = "graph TD\nLive1[Streaming]-->Live2"
		for revision = 1, 3 do
			local open_res = presenter.render(H.render_request({
				source = source,
				phase = "open",
				block_id = "live",
				revision = revision,
			}))
			expect.eq(type(open_res), "table")
			expect.eq(open_res.compact.kind, "image")
			expect.truthy(#open_res.compact.bytes > 0)
		end
		-- one render, reused from the in-memory preview cache
		expect.eq(#env.proc_runs, 1)
		expect.eq(#env.outputs, 0)
		expect.eq(kinds()["mermaid/artifact"], nil)
		expect.eq(kinds()["mermaid/result"], nil)
		expect.eq(tool_states, 0)
		expect.eq(list_calls, 0)

		-- the closed block reuses the preview bytes: one spill write, one durable artifact record
		local closed_res = presenter.render(H.render_request({ source = source, phase = "closed", block_id = "live" }))
		expect.eq(#env.proc_runs, 1)
		expect.eq(#env.outputs, 1)
		expect.eq(kinds()["mermaid/artifact"], 1)
		expect.eq(closed_res.compact.kind, "artifact_image")
		expect.truthy(closed_res.compact.read_bytes > 0)
		expect.eq(closed_res.expanded.max_rows, 200)

		-- the model-visible tool still persists normally
		local tool_res = env.tools.mermaid.execute({ source = "graph TD\nT1-->T2", format = "png" }, {})
		expect.falsy(tool_res.is_error, tool_res.content)
		expect.truthy(tool_res.details.artifact.spill_id)
		expect.eq(tool_res.details.artifact.preview, nil)
	end)

	it("promotes one cached preview once for concurrent closed occurrences (#189)", function()
		env = H.make_env()
		H.apply_plugin(env)
		local presenter = env.presenters.mermaid
		local source = "graph TD\nRace1[Preview]-->Race2"
		local open_res = presenter.render(H.render_request({ source = source, phase = "open", block_id = "race" }))
		expect.eq(type(open_res), "table")
		expect.eq(#env.outputs, 0)

		-- hold every spill write at a barrier so both closed occurrences overlap inside promotion
		local gate = mare.task.token()
		local saves = 0
		local orig_save = mare.spill.save_bytes
		mare.spill.save_bytes = function(...)
			saves = saves + 1
			while not gate:is_cancelled() do
				mare.task.sleep(5)
			end
			return orig_save(...)
		end
		local results = {}
		local done_tx, done_rx = mare.task.channel()
		for i, block in ipairs({ "race-a", "race-b" }) do
			mare.task.spawn(function()
				results[i] = presenter.render(H.render_request({ source = source, phase = "closed", block_id = block }))
				done_tx:send(i)
			end)
		end
		expect.truthy(H.wait_until(function()
			return saves == 1
		end))
		mare.task.sleep(30)
		expect.eq(saves, 1)
		gate:cancel()
		done_rx:recv()
		done_rx:recv()
		mare.spill.save_bytes = orig_save

		local artifacts = 0
		for _, r in ipairs(env.session_records) do
			if r.kind == "mermaid/artifact" then
				artifacts = artifacts + 1
			end
		end
		expect.eq(#env.outputs, 1)
		expect.eq(artifacts, 1)
		expect.eq(#env.proc_runs, 1)
		for i = 1, 2 do
			expect.eq(type(results[i]), "table")
			expect.eq(results[i].compact.kind, "artifact_image")
			expect.eq(results[i].compact.spill_id or env.outputs[1].spill_id, env.outputs[1].spill_id)
		end
	end)

	it("lets modal zoom-in grow past the 100% base rows (#189)", function()
		env = H.make_env()
		local Viewer = require("mermaid.viewer")
		local v = Viewer.new(env.ctx, H.support.default_config(H.plugin), {
			get_automatic = function()
				return true
			end,
			is_disposed = function()
				return false
			end,
		})
		local heights = {}
		for _, zoom in ipairs({ 100, 125, 150, 200 }) do
			v:set_zoom(zoom, true)
			heights[#heights + 1] = v:scaled_rows(40)
		end
		expect.eq(heights[1], 40)
		expect.eq(heights[2], 50)
		expect.eq(heights[3], 60)
		expect.eq(heights[4], 80)
	end)

	it("preserves PNG spill and committed record when cancelled right after add_record commits (#156)", function()
		env = H.make_env()
		local cancel = mare.task.token()
		local deleted = {}
		local orig_delete = mare.spill.delete
		mare.spill.delete = function(spill_id, opts)
			deleted[#deleted + 1] = spill_id
			return orig_delete(spill_id, opts)
		end
		local orig_add_record = env.ctx.session.add_record
		env.ctx.session.add_record = function(self, kind, data, sopts)
			local saved, err = orig_add_record(self, kind, data, sopts)
			if kind == "mermaid/artifact" and saved then
				cancel:cancel()
			end
			return saved, err
		end
		local _, cfg = H.apply_plugin(env)

		local source = "graph TD\nCommit1-->Commit2"
		local req = H.render_request({
			source = source,
			block_id = "after-cancel-commit",
			width = 80,
			height = 24,
			theme = { code_background = "#111111", appearance = "dark" },
		})
		local profile = Profile.new(cfg, {
			source = req.source,
			width = req.width,
			height = req.height,
			theme = req.theme,
			capabilities = req.capabilities,
			zoom_percent = 100,
		})
		local tool_res = env.tools.mermaid.execute({ source = source, profile = profile }, { cancel = cancel })
		expect.falsy(tool_res.is_error, tool_res.content)
		expect.eq(#deleted, 0)
		local artifact = assert(tool_res.details and tool_res.details.artifact)
		local read_back = mare.spill.read_bytes(artifact.spill_id, { session_id = "s1" })
		expect.truthy(read_back and read_back.size > 0)

		-- Cancellation skips viewer UI registration.
		env.commands.mermaid.run("")
		local transcript = assert(env.get_transcript())
		expect.truthy(mare.json.encode(transcript.node):find("No active Mermaid diagrams", 1, true))

		-- Committed artifact + preserved PNG remain usable by subsequent presenter renders without re-rendering.
		local runs_before = #env.proc_runs
		local presented = env.presenters.mermaid.render(req)
		expect.eq(#env.proc_runs, runs_before)
		expect.truthy(presented and presented.compact and presented.compact.read_bytes > 0)
	end)
end)
