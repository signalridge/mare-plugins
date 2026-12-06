-- Plan-mode scoped reasoning effort management.
return function(ctx, cfg, is_active, current_view)
	local M = {}
	local scope_override = nil
	local override_efforts = {}
	local scope_preserved_effort = {}
	local cleared_models = {}
	local applied_config_effort = {}
	local config_generation = 1
	local global_applied_generation = 0
	local last_owner = nil
	local internal_plan_write = 0
	local sync_running = false
	local sync_dirty = false
	local pending_config_clear = false
	local desired_active = nil
	local disposed = false
	local warned_clamps = {}

	local function notify_clamped(model, target, clamped, from_config)
		if not from_config or not target or not clamped then
			return
		end
		local t = tostring(target):lower()
		local c = tostring(clamped):lower()
		if c == t or (t == "none" and c == "off") then
			return
		end
		local ref = model and model.ref or "current model"
		local key = ref .. "\0" .. t .. "\0" .. c
		if warned_clamps[key] then
			return
		end
		warned_clamps[key] = true
		if mare and mare.ui and type(mare.ui.notify) == "function" then
			mare.ui.notify(
				("Plan effort %q is not supported by %s; clamped to %q."):format(target, ref, clamped),
				"warning"
			)
		end
	end

	local function current_scope()
		if scope_override ~= nil then
			return scope_override
		end
		return cfg.effort_scope == "global" and "global" or "plan"
	end

	local function configured_effort_value()
		if type(cfg.plan_effort) ~= "string" then
			return nil
		end
		local trimmed = cfg.plan_effort:match("^%s*(.-)%s*$")
		return trimmed ~= "" and trimmed:lower() or nil
	end

	local function get_llm()
		return ctx.llm -- A required dependency keeps the service available for this plugin.
	end

	local function supports_scoped(llm)
		return llm
			and require("mare_lib").callable(llm.set_active_scope)
			and require("mare_lib").callable(llm.scoped_effort)
			and require("mare_lib").callable(llm.clear_scope)
			and require("mare_lib").callable(llm.set_effort)
	end

	local function model_supports_effort(llm, model)
		if not model then
			return false
		end
		if require("mare_lib").callable(llm.effort_options) then
			local opts = llm:effort_options(model)
			return type(opts) == "table" and #opts > 0
		end
		if require("mare_lib").callable(llm.clamp_effort) then
			return llm:clamp_effort(model, "medium") ~= nil
		end
		return true
	end

	local function clamp(llm, model, wanted)
		if not model or not wanted then
			return nil
		end
		if require("mare_lib").callable(llm.clamp_effort) then
			return llm:clamp_effort(model, wanted)
		end
		return wanted
	end

	local function wanted_effort(model)
		local ref = model and model.ref or nil
		if ref and override_efforts[ref] ~= nil then
			return override_efforts[ref]
		end
		if not (ref and cleared_models[ref]) then
			local configured = configured_effort_value()
			if configured ~= nil then
				return configured
			end
			if ref and scope_preserved_effort[ref] ~= nil then
				return scope_preserved_effort[ref]
			end
		end
		return nil
	end

	local function clear_active_plan_scope(llm)
		if supports_scoped(llm) and require("mare_lib").callable(llm.active_scope) and llm:active_scope() == "plan" then
			internal_plan_write = internal_plan_write + 1
			pcall(llm.set_active_scope, llm, nil)
			internal_plan_write = internal_plan_write - 1
		end
	end

	local function clear_config_applied(llm, target_ref)
		if not supports_scoped(llm) then
			if target_ref then
				applied_config_effort[target_ref] = nil
			else
				applied_config_effort = {}
			end
			return
		end
		for ref, entry in pairs(applied_config_effort) do
			if (target_ref == nil or ref == target_ref) and override_efforts[ref] == nil then
				local cur_scoped = llm:scoped_effort("plan", entry.model)
				if cur_scoped == entry.value then
					internal_plan_write = internal_plan_write + 1
					pcall(llm.clear_scope, llm, "plan", entry.model, { save = false })
					internal_plan_write = internal_plan_write - 1
				end
				applied_config_effort[ref] = nil
			end
		end
	end

	local function sync_once(active)
		local llm = get_llm()
		if not llm then
			return false
		end
		local info = ctx.session and require("mare_lib").callable(ctx.session.info) and ctx.session:info() or nil
		local owner = info and (tostring(info.session_id or "") .. "\0" .. tostring(info.session_epoch or "")) or nil
		if owner ~= last_owner then
			last_owner = owner
			config_generation = config_generation + 1
			global_applied_generation = 0
		end
		if pending_config_clear then
			pending_config_clear = false
			clear_config_applied(llm, nil)
		end
		if not active then
			global_applied_generation = 0
			clear_active_plan_scope(llm)
			return false
		end
		local model = require("mare_lib").callable(llm.current) and llm:current() or nil
		local has_effort_param = model_supports_effort(llm, model)
		local attempted_plan_effort = cfg.plan_effort
		local attempted_scope_cfg = cfg.effort_scope
		local target = wanted_effort(model)
		local scope = current_scope()
		local ref = model and model.ref or nil
		local has_override = ref ~= nil and override_efforts[ref] ~= nil
		local is_cleared = ref ~= nil and cleared_models[ref] == true
		local from_config = not has_override and not is_cleared and configured_effort_value() ~= nil
		local applied_entry = ref ~= nil and applied_config_effort[ref] or nil
		local applied_cfg = applied_entry and applied_entry.value or nil
		if scope == "plan" then
			if not supports_scoped(llm) then
				return false
			end
			local scoped = has_effort_param and llm:scoped_effort("plan", model) or nil
			if not has_override and not is_cleared and applied_cfg ~= nil and scoped == applied_cfg then
				local desired = target ~= nil and has_effort_param and clamp(llm, model, target) or nil
				if desired ~= applied_cfg then
					if desired == nil then
						internal_plan_write = internal_plan_write + 1
						pcall(llm.clear_scope, llm, "plan", model, { save = false })
						internal_plan_write = internal_plan_write - 1
						if ref ~= nil then
							applied_config_effort[ref] = nil
						end
						scoped = nil
					else
						scoped = nil
					end
				end
			end
			if scoped == nil and target ~= nil and has_effort_param then
				local clamped = clamp(llm, model, target)
				if clamped ~= nil then
					notify_clamped(model, target, clamped, from_config)
					local prev_entry = ref ~= nil and applied_config_effort[ref] or nil
					if from_config and ref ~= nil then
						applied_config_effort[ref] = { value = clamped, model = model }
					end
					internal_plan_write = internal_plan_write + 1
					local ok = pcall(llm.set_effort, llm, clamped, { scope_name = "plan", save = false })
					internal_plan_write = internal_plan_write - 1
					if ok then
						scoped = llm:scoped_effort("plan", model) or clamped
					elseif ref ~= nil then
						applied_config_effort[ref] = prev_entry
					end
				end
			end
			if scoped ~= nil then
				if not require("mare_lib").callable(llm.active_scope) or llm:active_scope() ~= "plan" then
					internal_plan_write = internal_plan_write + 1
					pcall(llm.set_active_scope, llm, "plan")
					internal_plan_write = internal_plan_write - 1
				end
			else
				clear_active_plan_scope(llm)
			end
			local plan_cfg_changed = from_config and attempted_plan_effort ~= cfg.plan_effort
			local scope_cfg_changed = scope_override == nil and attempted_scope_cfg ~= cfg.effort_scope
			if plan_cfg_changed or scope_cfg_changed then
				config_generation = config_generation + 1
				return true
			end
			return false
		end
		-- Global scope: keep global active scope and apply plan effort globally once per activation/generation.
		-- Never overwrite a host-saved or externally owned plan-scoped effort.
		clear_active_plan_scope(llm)
		local gen = config_generation
		if
			target ~= nil
			and has_effort_param
			and global_applied_generation ~= gen
			and require("mare_lib").callable(llm.set_effort)
		then
			local clamped = clamp(llm, model, target)
			if clamped ~= nil then
				notify_clamped(model, target, clamped, from_config)
				local pre_scoped = supports_scoped(llm) and llm:scoped_effort("plan", model) or nil
				local owns_plan_scope = supports_scoped(llm)
					and from_config
					and ref ~= nil
					and (pre_scoped == nil or (applied_cfg ~= nil and pre_scoped == applied_cfg))
				local prev_entry = ref ~= nil and applied_config_effort[ref] or nil
				if owns_plan_scope and ref ~= nil then
					applied_config_effort[ref] = { value = clamped, model = model }
				end
				local opts = owns_plan_scope and { scope_name = "plan", also_global = true, save = false }
					or { save = false }
				internal_plan_write = internal_plan_write + 1
				local ok = pcall(llm.set_effort, llm, clamped, opts)
				internal_plan_write = internal_plan_write - 1
				local plan_cfg_changed = from_config and attempted_plan_effort ~= cfg.plan_effort
				local scope_cfg_changed = scope_override == nil and attempted_scope_cfg ~= cfg.effort_scope
				if ok then
					if config_generation == gen and not plan_cfg_changed and not scope_cfg_changed then
						global_applied_generation = gen
					end
				elseif owns_plan_scope and ref ~= nil then
					applied_config_effort[ref] = prev_entry
				end
			end
		end
		if
			(from_config and attempted_plan_effort ~= cfg.plan_effort)
			or (scope_override == nil and attempted_scope_cfg ~= cfg.effort_scope)
		then
			config_generation = config_generation + 1
			return true
		end
		return false
	end

	function M.sync(active)
		if disposed then
			return
		end
		desired_active = active
		if sync_running then
			sync_dirty = true
			return
		end
		sync_running = true
		local ok, err = pcall(function()
			repeat
				sync_dirty = false
				local active_now = desired_active ~= nil and desired_active or is_active()
				if sync_once(active_now) then
					pending_config_clear = true
					sync_dirty = true
				end
			until disposed or not sync_dirty
		end)
		sync_running = false
		if disposed then
			local llm = get_llm()
			clear_active_plan_scope(llm)
			clear_config_applied(llm, nil)
		end
		if not ok then
			error(err, 0)
		end
	end

	function M.dispose()
		disposed = true
		sync_dirty = false
		local llm = get_llm()
		clear_active_plan_scope(llm)
		clear_config_applied(llm, nil)
	end

	function M.state()
		local llm = get_llm()
		local model = llm and require("mare_lib").callable(llm.current) and llm:current() or nil
		local scoped = supports_scoped(llm) and model and llm:scoped_effort("plan", model) or nil
		local current = llm and require("mare_lib").callable(llm.effort) and llm:effort() or nil
		local active_scope = llm and require("mare_lib").callable(llm.active_scope) and llm:active_scope() or nil
		return {
			scope = current_scope(),
			configured_effort = configured_effort_value(),
			scoped_effort = scoped,
			current_effort = current,
			active_scope = active_scope,
		}
	end

	local function is_temp_flag(tok)
		return tok == "session" or tok == "--session" or tok == "temp" or tok == "--temp"
	end

	local function current_wanted()
		local llm = get_llm()
		local model = llm and require("mare_lib").callable(llm.current) and llm:current() or nil
		return wanted_effort(model)
	end

	function M.summary()
		local st = M.state()
		local parts = {}
		local target = st.scoped_effort or current_wanted()
		if target then
			parts[#parts + 1] = "effort: " .. target .. " (" .. st.scope .. ")"
		elseif st.scope == "global" then
			parts[#parts + 1] = "effort scope: global"
		end
		if st.current_effort then
			parts[#parts + 1] = "current: " .. st.current_effort
		end
		return #parts > 0 and table.concat(parts, ", ") or nil
	end

	function M.command(rest)
		local function reject(reason)
			if mare and mare.ui and type(mare.ui.notify) == "function" then
				mare.ui.notify(reason, "warning")
			end
			return { status = "rejected", reason = reason }
		end
		local tokens = {}
		for tok in tostring(rest or ""):gmatch("%S+") do
			tokens[#tokens + 1] = tok:lower()
		end
		local llm = get_llm()
		if #tokens == 0 or tokens[1] == "status" then
			if #tokens > 1 then
				return reject(
					"Usage: /plan effort [status|clear|scope <plan|global>|<level> [plan|global] [--session]]"
				)
			end
			local st = M.state()
			local target = st.scoped_effort or current_wanted() or "none"
			mare.ui.notify(
				("Plan effort: %s (scope: %s, active scope: %s, current: %s)"):format(
					tostring(target),
					tostring(st.scope),
					tostring(st.active_scope or "global"),
					tostring(st.current_effort or "n/a")
				)
			)
			return nil
		end
		if tokens[1] == "scope" then
			local next_scope = tokens[2]
			if #tokens ~= 2 or (next_scope ~= "plan" and next_scope ~= "global") then
				return reject("Plan effort scope must be 'plan' or 'global'")
			end
			if next_scope == "plan" and llm and not supports_scoped(llm) then
				return reject("Plan-scoped effort is not supported by this runtime")
			end
			local previous = current_scope()
			scope_override = next_scope
			if next_scope == "global" and previous == "plan" and is_active() then
				local model = llm and require("mare_lib").callable(llm.current) and llm:current() or nil
				local ref = model and model.ref or nil
				local scoped = supports_scoped(llm) and model and llm:scoped_effort("plan", model) or nil
				local applied_entry = ref and applied_config_effort[ref] or nil
				local is_config_origin = applied_entry ~= nil and scoped == applied_entry.value
				if scoped and ref and not is_config_origin and override_efforts[ref] == nil then
					scope_preserved_effort[ref] = scoped
				end
				config_generation = config_generation + 1
				global_applied_generation = 0
			end
			M.sync(is_active())
			mare.ui.notify("Plan effort scope: " .. current_scope())
			return nil
		end
		if tokens[1] == "clear" or tokens[1] == "off" or tokens[1] == "reset" then
			if #tokens > 2 or (#tokens == 2 and not is_temp_flag(tokens[2])) then
				return reject("Usage: /plan effort clear [--session]")
			end
			local temporary = #tokens == 2
			local model = llm and require("mare_lib").callable(llm.current) and llm:current() or nil
			local ref = model and model.ref or nil
			if ref then
				cleared_models[ref] = true
				override_efforts[ref] = nil
				scope_preserved_effort[ref] = nil
				applied_config_effort[ref] = nil
			end
			config_generation = config_generation + 1
			global_applied_generation = 0
			if supports_scoped(llm) then
				internal_plan_write = internal_plan_write + 1
				pcall(llm.clear_scope, llm, "plan", model, { save = not temporary })
				internal_plan_write = internal_plan_write - 1
			end
			M.sync(is_active())
			mare.ui.notify("Plan effort override cleared" .. (temporary and " (this session)" or ""))
			return nil
		end
		if #tokens > 3 then
			return reject("Usage: /plan effort <level> [plan|global] [--session]")
		end
		local level = tokens[1]
		local explicit_scope, temporary = nil, false
		for i = 2, #tokens do
			local tok = tokens[i]
			if is_temp_flag(tok) then
				if temporary then
					return reject("Usage: /plan effort <level> [plan|global] [--session]")
				end
				temporary = true
			elseif tok == "plan" or tok == "global" then
				if explicit_scope ~= nil or temporary then
					return reject("Plan effort scope must be 'plan' or 'global'")
				end
				explicit_scope = tok
			else
				return reject("Plan effort scope must be 'plan' or 'global'")
			end
		end
		local target_scope = explicit_scope or current_scope()
		if not llm or not require("mare_lib").callable(llm.set_effort) then
			return reject("LLM effort control is unavailable")
		end
		if target_scope == "plan" and not supports_scoped(llm) then
			return reject("Plan-scoped effort is not supported by this runtime")
		end
		local model = require("mare_lib").callable(llm.current) and llm:current() or nil
		if not model then
			return reject("No model selected")
		end
		if not model_supports_effort(llm, model) then
			return reject((model.ref or "current model") .. " has no effort parameter")
		end
		local save = not temporary
		local set_opts = target_scope == "plan" and { scope_name = "plan", save = save }
			or (supports_scoped(llm) and { scope_name = "plan", also_global = true, save = save } or { save = save })
		internal_plan_write = internal_plan_write + 1
		local ok, err = pcall(llm.set_effort, llm, level, set_opts)
		internal_plan_write = internal_plan_write - 1
		if not ok then
			return reject(require("mare_lib").clean_error(err))
		end
		if explicit_scope ~= nil then
			scope_override = explicit_scope
		end
		if model.ref then
			cleared_models[model.ref] = nil
			override_efforts[model.ref] = level
			scope_preserved_effort[model.ref] = nil
			applied_config_effort[model.ref] = nil
		end
		config_generation = config_generation + 1
		global_applied_generation = target_scope == "global" and config_generation or 0
		M.sync(is_active())
		mare.ui.notify(
			("Plan effort set to %s (scope: %s%s)"):format(level, current_scope(), temporary and ", this session" or "")
		)
		return nil
	end

	ctx:on("llm/model-changed", function(ev)
		if internal_plan_write > 0 or type(ev) ~= "table" or not ev.params_only then
			return
		end
		local ref = type(ev.model) == "table" and ev.model.ref or nil
		if ref and (ev.scoped_only or ev.scope == "plan") then
			applied_config_effort[ref] = nil
		end
	end)

	ctx:on("option/changed", function(ev)
		if disposed or type(ev) ~= "table" or type(ev.name) ~= "string" then
			return
		end
		if ev.name == "plugins.plan-mode.plan_effort" then
			local llm = get_llm()
			local model = llm and require("mare_lib").callable(llm.current) and llm:current() or nil
			local ref = model and model.ref or nil
			local has_override = ref ~= nil and override_efforts[ref] ~= nil
			if not has_override then
				config_generation = config_generation + 1
				global_applied_generation = 0
			end
			pending_config_clear = true
			if not sync_running then
				if is_active() then
					M.sync(true)
				else
					pending_config_clear = false
					clear_config_applied(llm, nil)
				end
			else
				sync_dirty = true
			end
		elseif ev.name == "plugins.plan-mode.effort_scope" then
			if scope_override == nil then
				config_generation = config_generation + 1
				if current_scope() == "global" then
					global_applied_generation = 0
				end
				if sync_running then
					sync_dirty = true
				elseif is_active() then
					M.sync(true)
				end
			end
		end
	end)

	ctx:on("model/changed", function()
		local lib = require("mare_lib")
		if ctx.session and lib.callable(ctx.session.switching) and ctx.session:switching() then
			return
		end
		local info = ctx.session and lib.callable(ctx.session.info) and ctx.session:info() or nil
		local view = current_view and current_view() or nil
		if
			info
			and view
			and view.generation ~= nil
			and (view.generation ~= info.session_epoch or (view.id ~= nil and view.id ~= info.session_id))
		then
			return
		end
		if is_active() then
			config_generation = config_generation + 1
			global_applied_generation = 0
			M.sync(true)
		end
	end)

	return M
end
