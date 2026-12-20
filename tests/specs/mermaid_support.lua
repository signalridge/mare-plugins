local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local plugin = support.load_plugin("mermaid", {
	"mermaid.adapter",
	"mermaid.png",
	"mermaid.profile",
	"mermaid.queue",
	"mermaid.runtime",
	"mermaid.viewer",
})

local M = {}

M.plugin = plugin
M.support = support

function M.make_png_bytes(w, h)
	w = w or 120
	h = h or 80
	return "\137PNG\r\n\26\n\0\0\0\13IHDR" .. string.pack(">I4I4", w, h) .. "\8\6\0\0\0rest"
end

function M.wait_until(pred, timeout_ms, step_ms)
	local deadline = timeout_ms or 3000
	local step = step_ms or 5
	local elapsed = 0
	while not pred() do
		if elapsed >= deadline then
			return false
		end
		mare.task.sleep(step)
		elapsed = elapsed + step
	end
	return true
end

function M.make_env(opts)
	opts = opts or {}
	local events = {}
	local emitted = {}
	local notifications = {}
	local commands = {}
	local keymap_actions = {}
	local keymap_bindings = {}
	local active_transcript = nil
	local presenters = {}
	local presenter_stacks = {}
	local presenter_hooks = {}
	local registered_tools = {}
	local session_records = {}
	local session_state = {
		session_id = "s1",
		session_epoch = "epoch-1",
		readonly = false,
		unstable = false,
		ephemeral = false,
	}
	local function current_identity()
		return session_state.identity
			or ("owner:" .. tostring(session_state.session_id) .. ":" .. tostring(session_state.session_epoch))
	end
	local outputs = {}
	local proc_runs = {}
	local proc_gate_factory = opts.proc_gate_factory
	local active_png = M.make_png_bytes(240, 160)
	local clipboard_calls = {}
	local clipboard_handler = opts.clipboard_copy
		or function(text)
			return { ok = true, method = "native", verified = true, bytes = #text }
		end
	local select_handler = opts.select_fn
	local images_mode = opts.images_mode ~= nil and opts.images_mode or "kitty"
	local connected = opts.connected ~= nil and opts.connected or true

	local orig = {
		proc = mare.proc,
		proc_run = mare.proc and mare.proc.run,
		ui_caps = mare.ui.caps,
		ui_connected = mare.ui.connected,
		ui_width = mare.ui.width,
		ui_height = mare.ui.height,
		ui_style = mare.ui.style,
		ui_renderer = mare.ui.renderer,
		ui_notify = mare.ui.notify,
		ui_transcript = mare.ui.transcript,
		ui_transcript_title = mare.ui.transcript_title,
		ui_transcript_close = mare.ui.transcript_close,
		ui_select = mare.ui.select,
		clipboard = mare.clipboard,
		clipboard_copy = mare.clipboard and mare.clipboard.copy,
		clipboard_max_osc52_bytes = mare.clipboard and mare.clipboard.max_osc52_bytes,
		keymap = mare.keymap,
		keymap_action = mare.keymap and mare.keymap.action,
		keymap_set = mare.keymap and mare.keymap.set,
		spill = mare.spill,
	}

	-- artifacts go to core mare.spill (no ctx.output service)
	mare.spill = {
		save_bytes = function(session_id, raw, popts)
			local spill_id = "out-" .. (#outputs + 1)
			outputs[#outputs + 1] = { spill_id = spill_id, session_id = session_id, raw = raw, opts = popts }
			return { spill_id = spill_id, size = #raw, backend = "mem" }
		end,
		read_bytes = function(spill_id, opts)
			local session_id = opts and opts.session_id
			for _, o in ipairs(outputs) do
				if o.session_id == session_id and o.spill_id == spill_id then
					return { bytes = o.raw, more = false, next_byte = #o.raw, size = #o.raw }
				end
			end
			error("spill object does not belong to this session", 0)
		end,
		delete = function(spill_id, opts)
			local session_id = opts and opts.session_id
			for i, o in ipairs(outputs) do
				if o.session_id == session_id and o.spill_id == spill_id then
					table.remove(outputs, i)
					return true
				end
			end
			return false
		end,
	}

	mare.proc = mare.proc or {}
	mare.proc.run = function(spec)
		proc_runs[#proc_runs + 1] = spec
		if proc_gate_factory then
			local gate = proc_gate_factory(spec, #proc_runs)
			if gate then
				if spec.cancel then
					mare.task.select(function()
						gate:wait()
					end, function()
						spec.cancel:wait()
					end)
					if spec.cancel:is_cancelled() then
						return { success = false, cancelled = true, code = -1, stdout = "", stderr = "" }
					end
				else
					gate:wait()
				end
			end
		end
		local payload = mare.json.encode({
			png = mare.crypto.base64_encode(active_png),
			version = "12.0.0",
			width = 240,
			height = 160,
		})
		return { success = true, code = 0, stdout = payload, stderr = "" }
	end

	mare.ui.caps = function()
		return { images = images_mode, cell_px = { 8, 16 } }
	end
	mare.ui.connected = function()
		return connected
	end
	mare.ui.width = function()
		return opts.width or 80
	end
	mare.ui.height = function()
		return opts.height or 24
	end
	mare.ui.style = function()
		return { bg = "#1e1e2e" }
	end
	mare.ui.renderer = function()
		return function() end
	end
	mare.ui.notify = function(msg, level)
		notifications[#notifications + 1] = { msg = msg, level = level }
	end
	mare.ui.transcript = function(title, node, topts)
		active_transcript = { title = title, node = node, opts = topts }
	end
	mare.ui.transcript_title = function()
		return active_transcript and active_transcript.title or nil
	end
	mare.ui.transcript_close = function(title)
		if not title or (active_transcript and active_transcript.title == title) then
			active_transcript = nil
		end
	end
	mare.ui.select = function(sopts)
		if select_handler then
			return select_handler(sopts)
		end
		return nil
	end

	mare.clipboard = mare.clipboard or {}
	mare.clipboard.max_osc52_bytes = 100000
	mare.clipboard.copy = function(text)
		clipboard_calls[#clipboard_calls + 1] = text
		return clipboard_handler(text)
	end

	mare.keymap = mare.keymap or {}
	mare.keymap.action = function(name, fn, kopts)
		local entry = { name = name, fn = fn, opts = kopts }
		keymap_actions[name] = entry
		return {
			name = name,
			remove = function()
				if keymap_actions[name] == entry then
					keymap_actions[name] = nil
				end
			end,
		}
	end
	mare.keymap.set = function(mode, key, action, kopts)
		local entry = { mode = mode, key = key, action = action, opts = kopts }
		keymap_bindings[#keymap_bindings + 1] = entry
		return {
			remove = function()
				entry.removed = true
			end,
		}
	end

	local next_effect_id = 0
	local dispose_cbs = {}
	local function add_effect(list, setup)
		next_effect_id = next_effect_id + 1
		local entry = { id = next_effect_id, fn = nil, active = true }
		list[#list + 1] = entry
		entry.fn = setup()
		return function()
			if not entry.active then
				return
			end
			entry.active = false
			for i, item in ipairs(list) do
				if item == entry then
					table.remove(list, i)
					break
				end
			end
		end
	end
	local function run_effects(list)
		local copy = {}
		for i = 1, #list do
			copy[i] = list[i]
		end
		local pending_futures = {}
		for i = #copy, 1, -1 do
			local entry = copy[i]
			if entry.active then
				entry.active = false
				for idx, cur in ipairs(list) do
					if cur == entry then
						table.remove(list, idx)
						break
					end
				end
				if type(entry.fn) == "function" then
					local res = entry.fn()
					if type(res) == "table" and type(res.await) == "function" then
						pending_futures[#pending_futures + 1] = res
					end
				end
			end
		end
		for _, fut in ipairs(pending_futures) do
			fut:await()
		end
	end
	local ctx
	local function register_presenter(caller_ctx, lang, def)
		presenter_stacks[lang] = presenter_stacks[lang] or {}
		local reg = { lang = lang, def = def, active = true }
		table.insert(presenter_stacks[lang], reg)
		presenters[lang] = def
		local function remove()
			if not reg.active then
				return
			end
			reg.active = false
			local stack = presenter_stacks[lang]
			if stack then
				for i, item in ipairs(stack) do
					if item == reg then
						table.remove(stack, i)
						break
					end
				end
				if #stack == 0 then
					presenter_stacks[lang] = nil
					presenters[lang] = nil
				else
					presenters[lang] = stack[#stack].def
				end
			end
			if presenter_hooks.on_remove then
				presenter_hooks.on_remove(lang, def)
			end
		end
		caller_ctx:effect(function()
			return remove
		end)
		if presenter_hooks.on_register then
			presenter_hooks.on_register(lang, def)
		end
		return remove
	end
	ctx = {
		tools = {
			capabilities = function()
				return { result_pipeline = 1 }
			end,
			register = function(_, name, def)
				registered_tools[name] = def
			end,
			execute = function(_, call, eopts)
				if eopts and eopts.on_state then
					local def = registered_tools[call.name]
					assert(eopts.on_state(call, "prepared", def) == true)
					assert(eopts.on_state(call, "started", def) == true)
				end
				local res = registered_tools[call.name].execute(
					call.arguments,
					{ cancel = eopts and eopts.cancel, tool_call_id = call.id }
				)
				return res, call, res
			end,
		},
		ui = {
			-- like the core image reader: resolve the artifact by its (opaque) handle through
			-- mare.spill and check the bytes; a failure falls back to text in the viewer
			artifact_image = function(_, artifact, aopts)
				local page = mare.spill.read_bytes(artifact.spill_id, { session_id = artifact.session_id })
				assert(mare.crypto.sha256(page.bytes) == artifact.sha256, "artifact bytes do not match")
				return {
					kind = "artifact_image",
					artifact = artifact,
					read_bytes = #page.bytes,
					max_rows = aopts.max_rows,
					max_cols = aopts.max_cols,
					fallback = aopts.fallback,
				}
			end,
			markdown_presenter = function(self, lang, def)
				return register_presenter(ctx, lang, def)
			end,
		},
		session = {
			info = function()
				return {
					session_id = session_state.session_id,
					session_epoch = session_state.session_epoch,
					readonly = session_state.readonly,
					unstable = session_state.unstable,
					ephemeral = session_state.ephemeral,
				}
			end,
			identity = function()
				return current_identity()
			end,
			switching = function()
				return false
			end,
			add_record = function(_, kind, data, sopts)
				assert(
					not (sopts and (sopts.session_id ~= nil or sopts.session_epoch ~= nil)),
					"legacy session_id/session_epoch forbidden on add_record"
				)
				if sopts and sopts.owner ~= nil and sopts.owner ~= current_identity() then
					return nil, "stale_session"
				end
				session_records[#session_records + 1] = {
					kind = kind,
					data = data,
					owner = sopts and sopts.owner or current_identity(),
				}
				return { durable = true }
			end,
			list_records = function(_, kind, lopts)
				assert(
					not (lopts and (lopts.session_id ~= nil or lopts.session_epoch ~= nil)),
					"legacy session_id/session_epoch forbidden on list_records"
				)
				if lopts and lopts.owner ~= nil and lopts.owner ~= current_identity() then
					return nil, "stale_session"
				end
				local target_owner = lopts and lopts.owner or current_identity()
				local out = {}
				for _, r in ipairs(session_records) do
					if r.kind == kind and r.owner == target_owner then
						out[#out + 1] = r.data
					end
				end
				return { data = out }
			end,
			record_tool_state = function(_, rec_opts)
				assert(
					not (rec_opts and (rec_opts.session_id ~= nil or rec_opts.session_epoch ~= nil)),
					"legacy session_id/session_epoch forbidden on record_tool_state"
				)
				if rec_opts and rec_opts.owner ~= nil and rec_opts.owner ~= current_identity() then
					return nil, "stale_session"
				end
				return "entry-1"
			end,
		},
		commands = {
			register = function(_, name, def)
				commands[name] = def
			end,
		},
		inject = function(self, names, fn)
			if names[1] == "commands" then
				fn(setmetatable({
					commands = {
						register = function(_, cname, def)
							commands[cname] = def
						end,
					},
				}, { __index = self }))
			end
		end,
		emit = function(_, name, payload)
			emitted[#emitted + 1] = { name = name, payload = payload }
		end,
		on = function(_, name, fn)
			events[name] = events[name] or {}
			events[name][#events[name] + 1] = fn
		end,
		effect = function(_, setup)
			return add_effect(dispose_cbs, setup)
		end,
		plugin = function(self, component)
			local child_effects = {}
			local child_disposed = false
			local child_err = nil
			local child_sub
			child_sub = setmetatable({
				effect = function(_, setup)
					if child_disposed then
						error("INACTIVE_EFFECT", 0)
					end
					return add_effect(child_effects, setup)
				end,
			}, { __index = self })
			child_sub.ui = setmetatable({
				markdown_presenter = function(_, lang, def)
					if child_disposed then
						error("ui.markdown_presenter: the caller's context was disposed", 0)
					end
					return register_presenter(child_sub, lang, def)
				end,
			}, { __index = self.ui })
			local unregister_parent
			local done = false
			local waiters = {}
			local function wake_waiters()
				local list = waiters
				waiters = {}
				for _, ch in ipairs(list) do
					ch:send(true)
				end
			end
			local function wait_settled()
				if done then
					return
				end
				local tx, rx = mare.task.channel()
				waiters[#waiters + 1] = tx
				rx:recv()
			end
			local fiber
			local function dispose_child()
				if not child_disposed then
					child_disposed = true
					if unregister_parent then
						unregister_parent()
						unregister_parent = nil
					end
					run_effects(child_effects)
				end
				if presenter_hooks.on_dispose_enter then
					presenter_hooks.on_dispose_enter(child_disposed)
				end
				return {
					await = function()
						wait_settled()
						run_effects(child_effects)
					end,
				}
			end
			unregister_parent = add_effect(dispose_cbs, function()
				return dispose_child
			end)
			local function run_component()
				local ok, err = pcall(function()
					if not child_disposed then
						component(child_sub)
					end
				end)
				if not ok then
					child_err = err
					run_effects(child_effects)
				elseif child_disposed then
					run_effects(child_effects)
				end
				done = true
				wake_waiters()
			end
			if opts.async_plugin then
				mare.task.spawn(run_component)
			else
				run_component()
			end
			fiber = {
				dispose = dispose_child,
				await = function()
					-- Matches Cordis Fiber:await(): returns a Future without blocking here.
					return {
						await = function()
							wait_settled()
							if child_err ~= nil then
								error(child_err, 0)
							end
							return fiber
						end,
					}
				end,
			}
			return fiber
		end,
		bail = function()
			return true
		end,
	}

	return {
		ctx = ctx,
		presenters = presenters,
		presenter_stacks = presenter_stacks,
		presenter_count = function()
			local count = 0
			for _, stack in pairs(presenter_stacks) do
				count = count + #stack
			end
			return count
		end,
		parent_effect_count = function()
			return #dispose_cbs
		end,
		set_presenter_hooks = function(hooks)
			presenter_hooks = hooks or {}
		end,
		tools = registered_tools,
		proc_runs = proc_runs,
		outputs = outputs,
		session_records = session_records,
		commands = commands,
		emitted = emitted,
		emit_event = function(name, payload)
			for _, fn in ipairs(events[name] or {}) do
				fn(payload)
			end
		end,
		notifications = notifications,
		clipboard_calls = clipboard_calls,
		set_clipboard_handler = function(fn)
			clipboard_handler = fn
		end,
		set_select_handler = function(fn)
			select_handler = fn
		end,
		keymap_actions = keymap_actions,
		keymap_bindings = keymap_bindings,
		set_transcript = function(title)
			active_transcript = title and { title = title } or nil
		end,
		get_transcript = function()
			return active_transcript
		end,
		dispose = function()
			run_effects(dispose_cbs)
		end,
		restore = function()
			mare.spill = orig.spill
			if orig.proc then
				mare.proc.run = orig.proc_run
			else
				mare.proc = nil
			end
			mare.ui.caps = orig.ui_caps
			mare.ui.connected = orig.ui_connected
			mare.ui.width = orig.ui_width
			mare.ui.height = orig.ui_height
			mare.ui.style = orig.ui_style
			mare.ui.renderer = orig.ui_renderer
			mare.ui.notify = orig.ui_notify
			mare.ui.transcript = orig.ui_transcript
			mare.ui.transcript_title = orig.ui_transcript_title
			mare.ui.transcript_close = orig.ui_transcript_close
			mare.ui.select = orig.ui_select
			if orig.clipboard then
				mare.clipboard.copy = orig.clipboard_copy
				mare.clipboard.max_osc52_bytes = orig.clipboard_max_osc52_bytes
			else
				mare.clipboard = nil
			end
			if orig.keymap then
				mare.keymap.action = orig.keymap_action
				mare.keymap.set = orig.keymap_set
			else
				mare.keymap = nil
			end
		end,
	}
end

function M.apply_plugin(env, overrides)
	local cfg = support.default_config(plugin)
	if overrides then
		for k, v in pairs(overrides) do
			cfg[k] = v
		end
	end
	plugin.apply(env.ctx, cfg)
	return plugin, cfg
end

function M.render_request(overrides)
	local req = {
		source = "graph TD\nA-->B",
		phase = "closed",
		block_id = "blk-1",
		width = 80,
		height = 24,
		supports_images = true,
		supports_artifact_images = true,
		session_id = "s1",
		session_epoch = "epoch-1",
		cancel = mare.task.token(),
	}
	if overrides then
		for k, v in pairs(overrides) do
			req[k] = v
		end
	end
	return req
end

return M
