-- The workflow VM's agent() callback: validate the call, resolve the agent type and the
-- child's sandbox, permission and tool policy, then spawn and settle the child.
local canon = require("workflow.canon")
local schema = require("workflow.schema")
local events = require("workflow.events")
local vm = require("workflow.vm")
local policy = require("workflow.policy")
local runner = require("workflow.runner")

local M = {}

-- Kept verbatim with core preset/plugins/subagent.lua READ_ONLY_SANDBOX_NOTE (mare v1.2.1).
local READ_ONLY_SANDBOX_NOTE =
	"You run in a non-interactive read-only sandbox (no file writes, temp directories, or network; operations requiring approval are denied automatically). Do not retry denied write or escalation calls—report the limitation instead."

local ALLOWED_AGENT_OPTS = policy.ALLOWED_AGENT_OPTS
local AGENT_OPT_ALIASES = policy.AGENT_OPT_ALIASES
local ALLOWED_AGENT_OPTS_LIST = policy.ALLOWED_AGENT_OPTS_LIST
local EFFORT_ENUM = policy.EFFORT_ENUM
local FALLBACK_AGENT_TYPES = policy.FALLBACK_AGENT_TYPES

local normalize_optional_string = policy.normalize_optional_string
local is_read_only_type = policy.is_read_only_type
local now_ms = policy.now_ms
local is_plain_object = policy.is_plain_object
local copy_value = policy.copy_value
local to_json_array = policy.to_json_array
local path_within = policy.path_within
local effective_read_roots = policy.effective_read_roots
local current_live_sandbox = policy.current_live_sandbox
local preserves_read_ceiling = policy.preserves_read_ceiling
local first_nonempty_line = policy.first_nonempty_line
local resolve_agent_cwd = policy.resolve_agent_cwd

local extract_subagent_id = runner.extract_subagent_id
local default_spawn_runner = runner.default_spawn_runner

local function normalize_agent_opts(raw_opts)
	if raw_opts == nil then
		return nil, nil
	end
	local norm = {}
	for k, v in pairs(raw_opts) do
		if type(k) ~= "string" then
			return nil, ("agent() unknown option: %s (allowed: %s)"):format(tostring(k), ALLOWED_AGENT_OPTS_LIST)
		end
		local canonical = ALLOWED_AGENT_OPTS[k] and k or AGENT_OPT_ALIASES[k]
		if not canonical then
			return nil, ("agent() unknown option: %s (allowed: %s)"):format(k, ALLOWED_AGENT_OPTS_LIST)
		end
		if norm[canonical] ~= nil and v ~= nil then
			return nil, ("agent() conflicting options for %s"):format(canonical)
		end
		norm[canonical] = v
	end
	return norm, nil
end

local function validate_agent_call(prompt, agent_opts, total_agents, cfg, phase_meta, current_phase)
	if type(prompt) ~= "string" or not prompt:find("%S") then
		return false, "agent() prompt must be a non-empty string"
	end
	local norm_opts = nil
	if agent_opts ~= nil then
		if not is_plain_object(agent_opts) then
			return false, "agent() opts must be an object"
		end
		local norm_err
		norm_opts, norm_err = normalize_agent_opts(agent_opts)
		if norm_err or not norm_opts then
			return false, norm_err
		end
		for _, sk in ipairs({ "label", "type", "phase", "model", "effort", "system", "cwd" }) do
			if norm_opts[sk] ~= nil and type(norm_opts[sk]) ~= "string" then
				return false, ("agent() opts.%s must be a string"):format(sk)
			end
		end
		if norm_opts.type ~= nil and not norm_opts.type:find("%S") then
			return false, "agent() opts.type must be a non-empty string"
		end
		for _, sk in ipairs({ "model", "effort", "system" }) do
			norm_opts[sk] = normalize_optional_string(norm_opts[sk])
		end
		if norm_opts.effort ~= nil and not EFFORT_ENUM[norm_opts.effort] then
			return false, "agent() opts.effort must be one of: off, minimal, low, medium, high, xhigh, max"
		end
		if norm_opts.tools ~= nil then
			if type(norm_opts.tools) ~= "table" then
				return false, "agent() opts.tools must be a string array"
			end
			for i, tname in ipairs(norm_opts.tools) do
				if type(tname) ~= "string" then
					return false, ("agent() opts.tools[%d] must be a string"):format(i)
				end
			end
		end
		if norm_opts.schema ~= nil then
			local ok_s, compiled_or_err = pcall(schema.compile, norm_opts.schema)
			if not ok_s then
				return false, vm.clean_error(compiled_or_err)
			end
			norm_opts._compiled_schema = compiled_or_err
		end
	end
	if total_agents >= (cfg.max_total_agents or 1000) then
		return false, ("max_total_agents limit exceeded (%d)"):format(cfg.max_total_agents or 1000)
	end
	return true, nil, norm_opts
end

function M.new(rs)
	local ctx = rs.ctx
	local svc = rs.svc
	local cfg = rs.cfg
	local custom_runner = rs.custom_runner
	local exec_opts = rs.exec_opts
	local run = rs.run
	local run_id = rs.run_id
	local cancel = rs.cancel
	local pause_stop = rs.pause_stop or cancel
	local is_paused = rs.is_paused
	local origin_session = rs.origin_session
	local phase_meta = rs.phase_meta
	local tool_ceiling = rs.tool_ceiling
	local eff_stop_grace_ms = rs.eff_stop_grace_ms
	local session_switched = rs.session_switched
	local ensure_stop_deadline = rs.ensure_stop_deadline
	local resolve_child_tool_policy = rs.resolve_child_tool_policy
	local sem = rs.sem
	local writer = rs.writer
	local inflight_tasks = rs.inflight_tasks
	local active_handles = rs.active_handles
	local task_disposers = rs.task_disposers
	local members = rs.members
	local tasks_call = members.tasks_call
	---@type fun(fn: fun()): mare.Task?
	local track_spawned_write = members.track_spawned_write
	local ensure_phase = members.ensure_phase
	local job_log = members.job_log
	local settle_member = members.settle_member
	local settle_reused = members.settle_reused
	local replay = exec_opts.replay

	local function resolve_agent_type(raw_type_name)
		local omitted = raw_type_name == nil
		local type_name = raw_type_name or "general"
		if svc and svc.subagent and type(svc.subagent.list_types) == "function" then
			local ok_defs, defs = pcall(svc.subagent.list_types, svc.subagent)
			local list = ok_defs and type(defs) == "table" and type(defs.data) == "table" and defs.data or nil
			if list and #list > 0 then
				local names = {}
				for _, def in ipairs(list) do
					if type(def) == "table" and type(def.name) == "string" then
						if def.name == type_name then
							return def, nil
						end
						names[#names + 1] = def.name
					end
				end
				if omitted and FALLBACK_AGENT_TYPES[type_name] then
					return FALLBACK_AGENT_TYPES[type_name], nil
				end
				return nil, ("agent() unknown type %q (available: %s)"):format(type_name, table.concat(names, ", "))
			end
		end
		local fb = FALLBACK_AGENT_TYPES[type_name]
		if fb then
			return fb, nil
		end
		return nil, ("agent() unknown type %q (available: explore, general, plan)"):format(type_name)
	end

	local seq_counter = 0

	return function(prompt, agent_opts)
		local ok_arg, arg_err, norm_opts =
			validate_agent_call(prompt, agent_opts, run.total, cfg, phase_meta, run.current_phase)
		if not ok_arg then
			return { fatal = true, error = arg_err }
		end
		agent_opts = norm_opts or {}
		local resolved_cwd, cwd_err = resolve_agent_cwd(agent_opts.cwd, run.cwd)
		if agent_opts.cwd ~= nil and not resolved_cwd then
			return { fatal = true, error = cwd_err }
		end
		if session_switched() then
			cancel:cancel()
			return { ok = false, error = "session changed; workflow cancelled" }
		end
		if cancel:is_cancelled() then
			return { ok = false, error = "workflow run was cancelled" }
		end

		local type_name = agent_opts.type or "general"
		local type_def, type_err = resolve_agent_type(agent_opts.type)
		if type_err then
			return { fatal = true, error = type_err }
		end
		if exec_opts.background and exec_opts.origin_policy then
			if
				not preserves_read_ceiling(
					exec_opts.origin_policy.sandbox,
					exec_opts.origin_policy.permissions,
					current_live_sandbox(),
					resolved_cwd or run.cwd
				)
			then
				return {
					fatal = true,
					error = "background workflow child cannot preserve originating restricted read ceiling",
				}
			end
		end
		local phase = agent_opts.phase or run.current_phase
		local pmeta = phase and phase_meta[phase] or nil
		local model = agent_opts.model
			or normalize_optional_string(pmeta and pmeta.model)
			or normalize_optional_string(type_def and type_def.model)
			or nil
		local effort = agent_opts.effort or normalize_optional_string(type_def and type_def.effort) or nil
		local system = agent_opts.system or normalize_optional_string(type_def and type_def.system) or nil
		local input_hash = canon.input_hash({
			prompt = prompt,
			type = type_name,
			model = model,
			effort = effort,
			system = system,
			tools = agent_opts.tools,
			cwd = agent_opts.cwd,
			schema = agent_opts.schema,
		})
		local function park_if_paused()
			if is_paused and is_paused() then
				pause_stop:wait()
				if cancel:is_cancelled() then
					return { ok = false, error = "workflow run was cancelled" }
				end
				return { ok = false, error = "workflow run was paused" }
			end
			return nil
		end
		local parked = park_if_paused()
		if parked then
			return parked
		end
		local reused = replay and replay.take(input_hash)
		-- a reused call starts no child, so its directory may be gone by now
		if not reused and not custom_runner and agent_opts.cwd ~= nil and type(resolved_cwd) == "string" then
			local st = mare.fs.stat(resolved_cwd)
			if not st or st.kind ~= "dir" then
				return {
					fatal = true,
					error = ("agent() opts.cwd is not an accessible directory: %s"):format(resolved_cwd),
				}
			end
		end
		-- Recheck after fs.stat so a pause that began during the yield allocates no seq.
		if not reused then
			parked = park_if_paused()
			if parked then
				return parked
			end
		end
		seq_counter = seq_counter + 1
		local seq = seq_counter
		local member_id = ("%s#%d"):format(run_id, seq)
		local label = agent_opts.label or ("agent-" .. seq)
		if phase then
			ensure_phase(phase)
		end
		local member = {
			seq = seq,
			label = label,
			phase = phase,
			model = model,
			effort = effort,
			prompt = prompt,
			input_hash = input_hash,
			status = "queued",
			started_at_ms = now_ms(),
			started_clock = mare.task.clock(),
			tool_calls = 0,
			preview = "queued…",
		}
		run.total = run.total + 1
		run.agents[#run.agents + 1] = member
		run.by_seq[seq] = member
		if phase and run.phases[phase] then
			table.insert(run.phases[phase].agents, member)
		end
		if reused then
			return { ok = true, value = settle_reused(member, reused) }
		end

		local member_cancel = cancel:child()
		local wait_cancel = member_cancel:child()
		local task_entry = {
			seq = seq,
			settled = false,
			sem_acquired = false,
			running = false,
			wait_cancel = wait_cancel,
			write_pending = false,
			start_write = nil,
			orphaned = false,
			schema = agent_opts._compiled_schema or agent_opts.schema,
		}
		inflight_tasks[seq] = task_entry
		local _agent_guard <close> = setmetatable({}, {
			__close = function()
				if not task_entry.settled then
					task_entry.orphaned = true
				end
			end,
		})

		local ok_mreg, m_disp = tasks_call("register", {
			task_id = member_id,
			kind = "subagent",
			parent_id = run_id,
			type = type_name,
			label = label,
			description = first_nonempty_line(prompt),
			run_id = run_id,
			seq = seq,
			phase = phase,
			started_at_ms = member.started_at_ms,
			last_action = "queued",
			cancellable = true,
			cancel = function()
				member_cancel:cancel()
			end,
		})
		if ok_mreg and m_disp ~= nil then
			task_disposers.members[seq] = m_disp
		end

		task_entry.start_write = track_spawned_write(function()
			writer.agent_start(seq, {
				run_id = run_id,
				seq = seq,
				label = label,
				phase = phase,
				model = model,
				started_at_ms = member.started_at_ms,
				input_hash = input_hash,
			})
			events.emit(ctx, "workflow/agent-started", {
				run_id = run_id,
				member_id = member_id,
				seq = seq,
				label = label,
				phase = phase,
				total = run.total,
			})
		end)
		if task_entry.start_write and type(task_entry.start_write.wait) == "function" then
			task_entry.start_write:wait()
		end
		job_log(("[#%d %s] queued"):format(seq, label))

		local acquired, acq_err = sem.acquire(wait_cancel)
		task_entry.sem_acquired = acquired == true
		task_entry.wait_cancel = nil
		local paused_while_queued = is_paused and is_paused() or false
		if
			paused_while_queued
			or not acquired
			or member_cancel:is_cancelled()
			or cancel:is_cancelled()
			or session_switched()
		then
			if session_switched() then
				cancel:cancel()
			end
			local cancelled_by_pause = paused_while_queued
				and not member_cancel:is_cancelled()
				and not cancel:is_cancelled()
				and not session_switched()
			local is_exhausted = acq_err == "exhausted"
				and not paused_while_queued
				and not member_cancel:is_cancelled()
				and not cancel:is_cancelled()
				and not session_switched()
			local pre_err = session_switched() and "session changed; workflow cancelled"
				or (is_exhausted and "concurrency slots exhausted by stop_unconfirmed children")
				or (cancelled_by_pause and "paused")
				or "cancelled"
			local _, _, final_err, final_status = settle_member(seq, {
				ok = false,
				status = is_exhausted and "failed" or "cancelled",
				error = pre_err,
			})
			if cancelled_by_pause then
				pause_stop:wait()
				if cancel:is_cancelled() then
					return { ok = false, error = "workflow run was cancelled" }
				end
				return { ok = false, error = "workflow run was paused" }
			end
			return { ok = false, error = final_err or final_status or pre_err }
		end

		task_entry.running = true
		member.status = "running"
		member.preview = "running…"
		tasks_call("update", { task_id = member_id, last_action = "running" })
		job_log(("[#%d %s] started"):format(seq, label))

		local child_cwd = resolved_cwd
		local child_plugins_cfg = {
			subagent = { enabled = false },
			workflow = { enabled = false },
		}
		if origin_session.id and not origin_session.ephemeral then
			child_plugins_cfg.team = { session_id = origin_session.id }
		end
		local child_permission, child_permission_ceiling = nil, nil
		local child_approval_policy, child_approval_policy_ceilings = nil, nil
		if exec_opts.background and exec_opts.origin_policy then
			local op = exec_opts.origin_policy
			local live_sb = current_live_sandbox()
			if not preserves_read_ceiling(op.sandbox, op.permissions, live_sb, child_cwd) then
				local _, _, final_err, final_status = settle_member(seq, {
					ok = false,
					status = "failed",
					error = "background workflow child cannot preserve originating restricted read ceiling",
				})
				return { ok = false, error = final_err or final_status }
			end
			local eff_sb = op.sandbox
			if type(eff_sb) == "table" then
				local ok_int, intersected = pcall(mare.proc.sandbox.intersect, eff_sb, nil, child_cwd)
				if ok_int and type(intersected) == "table" then
					eff_sb = intersected
				end
			elseif eff_sb == nil and type(live_sb) == "table" then
				eff_sb = live_sb
			end

			local perms = op.permissions
			local perm_cfg = {}
			if type(eff_sb) == "table" then
				local preset = eff_sb.level == "read-only" and "read-only"
					or (eff_sb.level == "workspace-write" and "auto" or nil)
				if preset == "auto" then
					if type(eff_sb.write) == "table" then
						local write_roots = eff_sb.roots or eff_sb.write
						if #write_roots == 0 or (child_cwd and not path_within(child_cwd, write_roots, child_cwd)) then
							preset = "read-only"
						end
					end
					if eff_sb.restrict_read == true then
						local read_roots = eff_sb.reads_pinned == true and (eff_sb.readable or {})
							or (effective_read_roots(eff_sb, child_cwd) or {})
						if #read_roots == 0 or (child_cwd and not path_within(child_cwd, read_roots, child_cwd)) then
							preset = "read-only"
						end
					end
				end
				if preset and perms then
					if
						perms.write == false
						or (
							type(perms.write) == "table"
							and (
								#perms.write == 0
								or (child_cwd and not path_within(child_cwd, perms.write, child_cwd))
							)
						)
					then
						preset = "read-only"
					end
				end
				if preset then
					child_permission = preset
					child_permission_ceiling = preset
				end
				if eff_sb.network ~= nil then
					perm_cfg.network = copy_value(eff_sb.network)
				end
				if perms and perms.network == false then
					perm_cfg.network = false
				end
				if type(eff_sb.deny_read) == "table" and #eff_sb.deny_read > 0 then
					perm_cfg.deny_read = to_json_array(eff_sb.deny_read)
				end
				if type(eff_sb.readable) == "table" and (#eff_sb.readable > 0 or eff_sb.restrict_read == true) then
					perm_cfg.readable = to_json_array(eff_sb.readable)
				end
				if child_permission ~= "read-only" then
					local write_roots = type(eff_sb.write) == "table" and eff_sb.write or eff_sb.writable
					if type(write_roots) == "table" and #write_roots > 0 then
						perm_cfg.writable = to_json_array(write_roots)
					end
				end
				if type(eff_sb.unix_sockets) == "table" and #eff_sb.unix_sockets > 0 then
					perm_cfg.unix_sockets = to_json_array(eff_sb.unix_sockets)
				end
				if type(eff_sb.accept_partial) == "table" then
					perm_cfg.accept_partial = to_json_array(eff_sb.accept_partial)
				end
			elseif type(perms) == "table" then
				if
					perms.write == false
					or (
						type(perms.write) == "table"
						and (#perms.write == 0 or not path_within(child_cwd, perms.write, child_cwd))
					)
				then
					child_permission = "read-only"
					child_permission_ceiling = "read-only"
				end
				if perms.network ~= nil then
					perm_cfg.network = copy_value(perms.network)
				end
				if perms.read == false then
					perm_cfg.readable = to_json_array({})
				elseif type(perms.read) == "table" and #perms.read > 0 then
					perm_cfg.readable = to_json_array(perms.read)
				end
				if next(perm_cfg) ~= nil and not child_permission then
					child_permission = "auto"
					child_permission_ceiling = "auto"
				end
			end
			if next(perm_cfg) ~= nil then
				child_plugins_cfg.permissions = perm_cfg
			end
		end
		if is_read_only_type(type_name, type_def) then
			child_permission = "read-only"
			child_permission_ceiling = "read-only"
			-- Mirror core subagent.lua (mare >= 1.2.1, #1105): read-only children are
			-- non-interactive, so approval requests are denied instead of reaching the parent.
			child_approval_policy = "never"
			child_approval_policy_ceilings = { "never" }
			if type(system) == "string" and system ~= "" then
				system = system .. " " .. READ_ONLY_SANDBOX_NOTE
			end
			local perm_cfg = type(child_plugins_cfg.permissions) == "table" and child_plugins_cfg.permissions or {}
			perm_cfg.enabled = true
			perm_cfg.preset = "read-only"
			child_plugins_cfg.permissions = perm_cfg
		end
		local tool_policy = resolve_child_tool_policy(agent_opts.tools, cfg.tool_name, tool_ceiling, type_def)
		local spawn_spec = {
			prompt = prompt,
			type = type_name,
			agent_type = type_name,
			run_id = run_id,
			seq = seq,
			label = label,
			phase = phase,
			task = first_nonempty_line(prompt),
			model = model,
			effort = effort,
			tools = tool_policy.tools,
			tool_discovery_sources = tool_policy.tool_discovery_sources,
			tool_discovery_names = tool_policy.tool_discovery_names,
			tool_explicit_declarations = tool_policy.tool_explicit_declarations,
			tool_ceiling_denied = tool_policy.tool_ceiling_denied,
			system = system,
			cwd = child_cwd,
			output_schema = agent_opts.schema,
			permission = child_permission,
			permission_ceiling = child_permission_ceiling,
			approval_policy = child_approval_policy,
			approval_policy_ceilings = child_approval_policy_ceilings,
			config = {
				plugins = child_plugins_cfg,
			},
		}
		local runner_fn = custom_runner or default_spawn_runner
		local r_ok, r_res = pcall(runner_fn, spawn_spec, {
			timeout_ms = cfg.child_timeout_ms,
			stop_grace_ms = eff_stop_grace_ms,
			get_stop_deadline = function()
				if cancel:is_cancelled() then
					return ensure_stop_deadline()
				end
				return mare.task.clock() + eff_stop_grace_ms
			end,
			cancel = member_cancel,
			on_handle = function(h)
				active_handles[seq] = h
				local sid = extract_subagent_id(h)
				if sid then
					member.subagent_id = sid
					tasks_call("update", { task_id = member_id, subagent_id = sid })
				end
			end,
			on_event = function(ev)
				if type(ev) ~= "table" then
					return
				end
				if ev.name == "item/started" and type(ev.payload) == "table" then
					local item = ev.payload.item
					if type(item) == "table" and item.type == "tool_call" then
						member.tool_calls = member.tool_calls + 1
						member.preview = "● " .. tostring(item.name or "tool")
						tasks_call("update", {
							task_id = member_id,
							tool_count = member.tool_calls,
							last_action = member.preview,
						})
					end
				elseif ev.name == "item/delta" and type(ev.payload) == "table" then
					if ev.payload.kind == "text" and type(ev.payload.delta) == "string" then
						local line = first_nonempty_line(ev.payload.delta)
						if line then
							member.preview = line
							tasks_call("update", {
								task_id = member_id,
								last_action = member.preview,
							})
						end
					end
				end
			end,
		})
		local outcome = r_ok and type(r_res) == "table" and r_res
			or { ok = false, status = "failed", error = vm.clean_error(r_res) }
		local final_value, final_ok, final_err, final_status = settle_member(seq, outcome)
		if final_status == nil then
			return { ok = false, error = member.error or member.status or "cancelled" }
		end
		if not final_ok then
			return { ok = false, error = final_err or final_status }
		end
		return { ok = true, value = final_value }
	end
end

return M
