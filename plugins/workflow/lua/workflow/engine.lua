-- Workflow engine: tracks active runs and drives one run through the VM, wiring member
-- bookkeeping, the agent() callback and background jobs from their own modules.
local config = require("workflow.config")
local schema = require("workflow.schema")
local events = require("workflow.events")
local records = require("workflow.records")
local vm = require("workflow.vm")
local policy = require("workflow.policy")
local runner = require("workflow.runner")
local child_tools_mod = require("workflow.child_tools")
local members_mod = require("workflow.members")
local agent_spawn = require("workflow.agent_spawn")
local background = require("workflow.background")
local pause_mod = require("workflow.pause")
local resume_mod = require("workflow.resume")

local M = {}

local is_plain_object = policy.is_plain_object
local now_ms = policy.now_ms
local copy_value = policy.copy_value
local truncate_chars = policy.truncate_chars
local run_ref = policy.run_ref
local resolve_effective_stop_grace = policy.resolve_effective_stop_grace

local MAX_RUN_LOGS = runner.MAX_RUN_LOGS
local MAX_LOG_CHARS = runner.MAX_LOG_CHARS
local make_semaphore = runner.make_semaphore
local make_job_buffer = runner.make_job_buffer
local classify_wait_outcome = runner.classify_wait_outcome

function M.new(deps)
	local ctx = deps.ctx
	local get_cfg = deps.get_cfg
	local svc = deps.svc
	local summary = deps.summary
	local custom_runner = deps.runner

	local E = {}
	local active_runs = {}

	local function current_session_info()
		local sess = svc.session
		if not sess or type(sess.info) ~= "function" then
			return {}
		end
		local ok, info = pcall(sess.info, sess)
		return ok and type(info) == "table" and info or {}
	end

	local function current_session_owner()
		local sess = svc.session
		if not (sess and require("mare_lib").callable(sess.identity)) then
			return nil
		end
		local ok, owner = pcall(sess.identity, sess)
		return ok and type(owner) == "string" and owner ~= "" and owner or nil
	end

	local function session_matches_origin(origin, cur, cur_owner)
		if not origin then
			return true
		end
		if origin.owner ~= nil and cur_owner ~= nil and cur_owner ~= origin.owner then
			return false
		end
		if origin.id ~= nil or origin.generation ~= nil then
			cur = cur or current_session_info()
			if cur.session_id ~= origin.id or cur.session_epoch ~= origin.generation then
				return false
			end
		end
		return true
	end

	local bg = background.new({
		ctx = ctx,
		svc = svc,
		current_session_info = current_session_info,
		current_session_owner = current_session_owner,
		session_matches_origin = session_matches_origin,
	})
	local pending_bg = bg.pending_bg

	--- Whether this process still executes the run, or has it queued for the background.
	function E.is_active(run_id)
		if active_runs[run_id] then
			return true
		end
		for _, entry in pairs(pending_bg) do
			if entry.run_id == run_id then
				return true
			end
		end
		return false
	end

	--- Run ids currently executing in this process, sorted for stable display.
	function E.active_ids()
		local ids = {}
		for run_id in pairs(active_runs) do
			ids[#ids + 1] = run_id
		end
		table.sort(ids)
		return ids
	end

	--- Request a cooperative pause: new agent() calls park, in-flight children finish and record,
	--- and the run ends with status "paused". Cancel (Esc / job_kill) stays immediate.
	function E.pause(run_id)
		local state = active_runs[run_id]
		if not state then
			for _, entry in pairs(pending_bg) do
				if entry.run_id == run_id then
					return false, ("run %s is still starting"):format(run_id)
				end
			end
			return false, ("run %s is not running"):format(run_id)
		end
		if state.pause then
			return state.pause.request()
		end
		return false, ("run %s is not running"):format(run_id)
	end

	local resume = resume_mod.new({ svc = svc, is_active = E.is_active })

	if ctx and type(ctx.effect) == "function" then
		ctx:effect(function()
			return function()
				bg.dispose()
				for _, entry in pairs(active_runs) do
					entry.cancel:cancel()
				end
			end
		end)
	end

	function E.on_session_changed()
		local cur = current_session_info()
		local cur_owner = current_session_owner()
		for _, entry in pairs(pending_bg) do
			if not session_matches_origin(entry.origin, cur, cur_owner) then
				entry.session_switched = true
				entry.cancel:cancel()
			end
		end
		for _, entry in pairs(active_runs) do
			if not session_matches_origin(entry.origin, cur, cur_owner) then
				entry.session_switched = true
				entry.cancel:cancel()
			end
		end
	end

	local child_tools = child_tools_mod.new(ctx, svc)
	local resolve_tool_ceiling = child_tools.resolve_tool_ceiling

	local function refusal(reason)
		return { is_error = true, content = "Error: workflow run failed: " .. tostring(reason) }
	end

	--- A run starts from exactly one of `script` and `resume`; a resume takes its script, args and
	--- meta from the recorded run.
	local function validate_run_params(params)
		if mare.mode == "child" then
			return "subagents cannot start nested workflows (depth limit 1)"
		end
		if type(params) ~= "table" then
			return "arguments must be an object"
		end
		if params.resume ~= nil then
			if type(params.resume) ~= "string" or not params.resume:find("%S") then
				return "resume must be the run_id of a recorded run"
			end
			for _, key in ipairs({ "script", "meta", "args" }) do
				if params[key] ~= nil then
					return ("resume uses the recorded script, meta and args; do not pass %s"):format(key)
				end
			end
			return nil
		end
		if type(params.script) ~= "string" or not params.script:find("%S") then
			return "script must be a non-empty string (or pass resume)"
		end
		local ok_meta, meta_err = schema.validate_meta(params.meta)
		if not ok_meta then
			return tostring(meta_err)
		end
		if params.args ~= nil and not is_plain_object(params.args) then
			return "args must be a JSON object"
		end
	end

	--- `exec_opts.run_id` names the run; `resume_of` and `replay` are set when it resumes another one.
	local function execute_run(params, exec_opts)
		local cfg = get_cfg()
		local meta = params.meta
		local concurrency = config.resolve_concurrency(cfg)
		local sem = make_semaphore(concurrency)
		local cancel = exec_opts.cancel and exec_opts.cancel:child() or mare.task.token()
		local pause_stop = cancel:child()
		local run_done = mare.task.token()
		local run_id = exec_opts.run_id
		local resume_of = exec_opts.resume_of
		local run_label = ('workflow "%s" (%s)'):format(meta.name, run_ref(run_id, resume_of))
		local sess_info = current_session_info()
		local sess_owner = (svc.session and require("mare_lib").callable(svc.session.identity))
				and select(
					2,
					pcall(function()
						return svc.session:identity()
					end)
				)
			or nil
		local origin_session = exec_opts.origin_session
			or {
				id = sess_info.session_id,
				generation = sess_info.session_epoch,
				ephemeral = sess_info.ephemeral == true,
				owner = type(sess_owner) == "string" and sess_owner or nil,
			}
		local active_handles = {}
		local inflight_tasks = {}
		local pending_writes = {}
		local task_disposers = { root = nil, members = {} }
		local finished_normally = false
		local tool_ceiling = exec_opts.tool_ceiling or {}
		local eff_stop_grace_ms = resolve_effective_stop_grace(cfg, exec_opts)
		local pause = pause_mod.new({
			run_id = run_id,
			cancel = cancel,
			pause_stop = pause_stop,
			run_done = run_done,
			inflight_tasks = inflight_tasks,
			active_handles = active_handles,
			deadline_ms = (cfg.child_timeout_ms or 7200000) + eff_stop_grace_ms,
		})
		local run_state = { cancel = cancel, origin = origin_session, session_switched = false, pause = pause }
		active_runs[run_id] = run_state

		local function session_switched()
			if run_state.session_switched then
				return true
			end
			if not session_matches_origin(origin_session, current_session_info(), current_session_owner()) then
				run_state.session_switched = true
				return true
			end
			return false
		end

		if session_switched() then
			active_runs[run_id] = nil
			return {
				content = ("Error: %s was cancelled"):format(run_label),
				is_error = true,
				cancelled = true,
				stop_unconfirmed = false,
			}
		end

		local stop_deadline_clock = nil
		local function ensure_stop_deadline()
			if not stop_deadline_clock then
				stop_deadline_clock = mare.task.clock() + eff_stop_grace_ms
			end
			return stop_deadline_clock
		end

		local cancel_watch_stop = mare.task.token()
		---@type mare.Task?
		local cancel_watcher = mare.task.spawn(function()
			mare.task.select(function()
				cancel:wait()
				ensure_stop_deadline()
			end, function()
				cancel_watch_stop:wait()
			end)
		end)
		local function stop_cancel_watcher()
			cancel_watch_stop:cancel()
			if cancel_watcher then
				pcall(cancel_watcher.abort, cancel_watcher)
				cancel_watcher = nil
			end
		end

		local writer = records.new_writer(function()
			return svc.session
		end, origin_session)

		local phase_meta = {}
		for _, p in ipairs(meta.phases or {}) do
			phase_meta[p.title] = p
		end

		local run = {
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			meta = meta,
			cwd = exec_opts.cwd or mare.cwd,
			started_at_ms = now_ms(),
			started_clock = mare.task.clock(),
			ended_at_ms = nil,
			status = "running",
			current_phase = meta.phases and meta.phases[1] and meta.phases[1].title or nil,
			phases = {},
			phase_order = {},
			agents = {},
			by_seq = {},
			logs = {},
			total = 0,
			completed = 0,
			failed = 0,
			cancelled = 0,
			reused = 0,
			resume_of = resume_of,
			job_id = exec_opts.job_id,
			stop_unconfirmed = false,
			background = exec_opts.background == true,
			model = exec_opts.model,
			effort = exec_opts.effort,
		}

		local members = members_mod.new({
			ctx = ctx,
			svc = svc,
			cfg = cfg,
			exec_opts = exec_opts,
			run = run,
			run_id = run_id,
			sem = sem,
			writer = writer,
			inflight_tasks = inflight_tasks,
			active_handles = active_handles,
			pending_writes = pending_writes,
			task_disposers = task_disposers,
		})
		local await_pending_writes = members.await_pending_writes
		local tasks_call = members.tasks_call
		local release_task_disposer = members.release_task_disposer
		local finish_root_task = members.finish_root_task
		local ensure_phase = members.ensure_phase
		local job_log = members.job_log
		local settle_member = members.settle_member

		local _run_guard <close> = setmetatable({}, {
			__close = function()
				active_runs[run_id] = nil
				pause.stop()
				stop_cancel_watcher()
				if not finished_normally then
					cancel:cancel()
					for _, h in pairs(active_handles) do
						if h and type(h.cancel) == "function" then
							pcall(h.cancel, h)
						end
					end
					for k, wt in pairs(pending_writes) do
						if type(wt.abort) == "function" then
							pcall(wt.abort, wt)
						end
						pending_writes[k] = nil
					end
					for seq_key, disp in pairs(task_disposers.members) do
						release_task_disposer(disp)
						task_disposers.members[seq_key] = nil
					end
					release_task_disposer(task_disposers.root)
					task_disposers.root = nil
				end
			end,
		})

		if summary then
			summary.track_run(run)
		end
		run.resumable = writer.run_input({
			v = 1,
			run_id = run_id,
			script = params.script,
			args = params.args,
			cwd = run.cwd,
		})
		run.recorded_in_session = writer.run_start({
			v = 2,
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			meta = meta,
			background = run.background,
			started_at_ms = run.started_at_ms,
			source = { kind = "inline" },
			resumable = run.resumable,
			resume_of = resume_of,
			job_id = run.job_id,
		})

		local start_payload = {
			run_id = run_id,
			name = meta.name,
			description = meta.description,
			total = 0,
			parent_session_id = sess_info.session_id,
			parent_session_epoch = sess_info.session_epoch,
			status = "running",
			started_at_ms = run.started_at_ms,
			resume_of = resume_of,
		}
		events.emit(ctx, "workflow/started", start_payload)
		local ok_root_reg, root_disp = tasks_call("register", {
			task_id = run_id,
			kind = "workflow",
			type = "workflow",
			label = meta.name,
			description = meta.description,
			run_id = run_id,
			phase = run.current_phase,
			started_at_ms = run.started_at_ms,
			cancellable = true,
			cancel = function()
				cancel:cancel()
			end,
		})
		if ok_root_reg and root_disp ~= nil then
			task_disposers.root = root_disp
		end
		job_log(("%s started: %s"):format(run_label, meta.description))

		local callbacks = {
			phase = function(title)
				if type(title) ~= "string" or not title:find("%S") then
					return { fatal = true, error = "phase() title must be a non-empty string" }
				end
				run.current_phase = title
				ensure_phase(title)
				tasks_call("update", { task_id = run_id, phase = title })
				events.emit(ctx, "workflow/phase", { run_id = run_id, phase = title, title = title })
				job_log("[phase] " .. title)
				return true
			end,
			log = function(msg)
				local raw
				if msg == nil then
					raw = "nil"
				elseif type(msg) == "string" then
					raw = msg
				else
					local ok_enc, encoded = pcall(mare.json.encode_strict, msg)
					raw = ok_enc and encoded or tostring(msg)
				end
				local text, omitted = truncate_chars(raw, MAX_LOG_CHARS)
				if omitted > 0 then
					text = text .. (" [+%d chars]"):format(omitted)
				end
				if #run.logs >= (deps.max_run_logs or MAX_RUN_LOGS) then
					table.remove(run.logs, 1)
				end
				run.logs[#run.logs + 1] = { timestamp = now_ms(), message = text, phase = run.current_phase }
				events.emit(ctx, "workflow/log", {
					run_id = run_id,
					message = text,
					phase = run.current_phase,
				})
				job_log("[log] " .. text)
				return true
			end,
			check_items = function(count)
				local max_items = cfg.max_items_per_call or 4096
				if count > max_items then
					return {
						fatal = true,
						error = ("max_items_per_call limit exceeded (%d > %d)"):format(count, max_items),
					}
				end
				return { ok = true }
			end,
			agent = agent_spawn.new({
				ctx = ctx,
				svc = svc,
				cfg = cfg,
				custom_runner = custom_runner,
				exec_opts = exec_opts,
				run = run,
				run_id = run_id,
				cancel = cancel,
				pause_stop = pause_stop,
				is_paused = pause.is_paused,
				origin_session = origin_session,
				phase_meta = phase_meta,
				tool_ceiling = tool_ceiling,
				eff_stop_grace_ms = eff_stop_grace_ms,
				session_switched = session_switched,
				ensure_stop_deadline = ensure_stop_deadline,
				resolve_child_tool_policy = child_tools.resolve_child_tool_policy,
				sem = sem,
				writer = writer,
				inflight_tasks = inflight_tasks,
				active_handles = active_handles,
				task_disposers = task_disposers,
				members = members,
			}),
		}

		local vm_cfg = cfg
		if not run.background and eff_stop_grace_ms ~= cfg.stop_grace_ms then
			vm_cfg = copy_value(cfg)
			vm_cfg.stop_grace_ms = eff_stop_grace_ms
		end

		local vm_res = vm.run({
			script = params.script,
			args = params.args or {},
			cfg = vm_cfg,
			concurrency = concurrency,
			cancel = pause_stop,
			sandbox_new = deps.sandbox_new,
			callbacks = callbacks,
		})

		-- Cooperative cancellation & grace wait if any child handles/tasks remain open.
		local pause_drained = pause.is_paused() and not cancel:is_cancelled() and not session_switched()
		if
			(vm_res.cancelled and not pause_drained)
			or session_switched()
			or next(inflight_tasks) ~= nil
			or next(active_handles) ~= nil
		then
			local deadline = ensure_stop_deadline()
			cancel:cancel()
			local wait_helpers = {}
			local cleanup_aborted = false
			local function abort_wait_helpers()
				cleanup_aborted = true
				for k, wt in pairs(wait_helpers) do
					pcall(wt.abort, wt)
					wait_helpers[k] = nil
				end
			end
			local _wait_helpers_guard <close> = setmetatable({}, {
				__close = abort_wait_helpers,
			})
			local function has_unsettled_live_tasks()
				for seq, entry in pairs(inflight_tasks) do
					if not entry.settled and (active_handles[seq] ~= nil or not entry.orphaned) then
						return true
					end
				end
				return false
			end
			for seq, h in pairs(active_handles) do
				if h and type(h.cancel) == "function" then
					pcall(h.cancel, h)
				end
				local entry = inflight_tasks[seq]
				if entry and not entry.settled and h and type(h.wait) == "function" then
					wait_helpers[seq] = mare.task.spawn(function()
						local ok, wait_res = pcall(h.wait, h)
						wait_helpers[seq] = nil
						if not cleanup_aborted and not entry.settled and inflight_tasks[seq] == entry then
							settle_member(seq, classify_wait_outcome(ok, wait_res))
						end
					end)
				end
			end
			while has_unsettled_live_tasks() and mare.task.clock() < deadline do
				mare.task.sleep(20)
			end
			abort_wait_helpers()
			local remaining_seqs = {}
			for seq, entry in pairs(inflight_tasks) do
				if not entry.settled then
					remaining_seqs[#remaining_seqs + 1] = seq
				end
			end
			table.sort(remaining_seqs)
			for _, seq in ipairs(remaining_seqs) do
				local unconfirmed = active_handles[seq] ~= nil
				settle_member(seq, unconfirmed and {
					ok = false,
					status = "stop_unconfirmed",
					stop_unconfirmed = true,
					error = "stop_unconfirmed",
				} or {
					ok = false,
					status = "cancelled",
					error = "cancelled",
				})
			end
		end

		await_pending_writes()
		pause.stop()
		stop_cancel_watcher()
		active_runs[run_id] = nil
		run.ended_at_ms = now_ms()
		run.duration_ms = math.max(0, run.ended_at_ms - run.started_at_ms)
		if cancel:is_cancelled() or run_state.session_switched then
			run.status = "cancelled"
		elseif pause.is_paused() then
			run.status = "paused"
		elseif vm_res.cancelled then
			run.status = "cancelled"
		elseif not vm_res.ok then
			run.status = "failed"
			run.error = vm_res.error
		else
			run.status = "completed"
		end
		if vm_res.stop_unconfirmed then
			run.stop_unconfirmed = true
		end

		local result_text = nil
		if run.status == "completed" then
			local encoded = mare.json.encode(vm_res.result, { pretty = true })
			local capped, omitted = truncate_chars(encoded, cfg.max_result_chars or 50000)
			if omitted > 0 then
				capped = capped .. ("\n[truncated: omitted %d characters]"):format(omitted)
			end
			result_text = capped
			writer.run_result({ v = 1, run_id = run_id, result_text = result_text })
		end
		-- nil for a run that resumes nothing: it has no reuse to report
		local reused = resume_of and run.reused or nil
		local reran = resume_of and run.total - run.reused or nil
		run.has_result = result_text ~= nil
		run.reused = reused

		writer.run_end({
			run_id = run_id,
			name = meta.name,
			background = run.background,
			status = run.status,
			total = run.total,
			completed = run.completed,
			failed = run.failed,
			cancelled = run.cancelled,
			reused = reused,
			reran = reran,
			has_result = result_text ~= nil,
			stop_unconfirmed = run.stop_unconfirmed or nil,
			error = run.error,
			duration_ms = run.duration_ms,
			ended_at_ms = run.ended_at_ms,
		})
		finish_root_task()

		local end_payload = {
			run_id = run_id,
			name = meta.name,
			status = run.status,
			total = run.total,
			completed = run.completed,
			failed = run.failed,
			cancelled = run.cancelled,
			reused = reused,
			stop_unconfirmed = run.stop_unconfirmed or nil,
			duration_ms = run.duration_ms,
		}
		events.emit(ctx, "workflow/completed", end_payload)

		finished_normally = true
		if summary and not session_switched() then
			summary.track_run(run)
		end

		local progress = ("%d of %d agents finished"):format(run.completed, run.total)
			.. (resume_of and (", %d reused"):format(reused) or "")
		if run.status == "paused" then
			job_log("workflow paused")
			return {
				content = ("%s was paused by the user: %s. Do not resume it unless the user asks; it can be continued later with resume = %q or /workflow resume."):format(
					run_label,
					progress,
					run_id
				),
				paused = true,
				stop_unconfirmed = run.stop_unconfirmed == true,
				details = { run = run },
			}
		end
		if vm_res.cancelled or run_state.session_switched then
			job_log("workflow cancelled")
			return {
				content = ("Error: %s was cancelled (%s)"):format(run_label, progress),
				is_error = true,
				cancelled = true,
				stop_unconfirmed = run.stop_unconfirmed == true,
				details = { run = run },
			}
		end
		if not vm_res.ok then
			job_log("workflow failed: " .. tostring(vm_res.raw_error or vm_res.error))
			return {
				content = ("Error: %s failed (%s): %s"):format(run_label, progress, tostring(vm_res.error)),
				is_error = true,
				stop_unconfirmed = run.stop_unconfirmed == true,
				details = { run = run },
			}
		end

		local tally = ("%d agents"):format(run.total)
			.. (resume_of and (", %d reused, %d ran again"):format(reused, reran) or "")
		job_log(("%s completed (%s)"):format(run_label, tally))
		return {
			content = ("%s completed (%s).\n\nReturn value:\n%s"):format(run_label, tally, result_text),
			stop_unconfirmed = run.stop_unconfirmed == true,
			details = {
				run = run,
				result = vm_res.result,
			},
		}
	end

	function E.run(params, tctx)
		tctx = tctx or {}
		local invalid = validate_run_params(params)
		if invalid then
			return refusal(invalid)
		end
		local run_in_background = params.run_in_background == true
		local cwd = tctx.cwd
		local attempt = { run_id = "wf-" .. mare.crypto.random_hex(6) }

		local release = nil
		local _resume_guard <close> = setmetatable({}, {
			__close = function()
				if release then
					release()
				end
			end,
		})
		if params.resume then
			local denied
			release, denied = resume.admit(params.resume)
			if not release then
				return refusal(denied)
			end
			local plan, load_err = resume.load(params.resume)
			if not plan then
				return refusal(load_err)
			end
			if plan.result_text then
				return {
					content = ('workflow "%s" (%s) had already completed; nothing ran again.\n\nReturn value:\n%s'):format(
						plan.run.name,
						run_ref(plan.run.run_id),
						plan.result_text
					),
					details = { run = plan.run },
				}
			end
			params = plan.params
			cwd = plan.cwd
			attempt.resume_of = plan.run.run_id
			attempt.replay = plan.replay
		end

		local tool_ceiling = resolve_tool_ceiling(tctx)
		if run_in_background then
			attempt.on_finished = release
			local origin = { cwd = cwd, permissions = tctx.permissions }
			local started = bg.start(params, origin, get_cfg(), tool_ceiling, execute_run, attempt)
			if not started.is_error then
				release = nil -- the job frees it when it ends
			end
			return started
		end

		return execute_run(params, {
			run_id = attempt.run_id,
			resume_of = attempt.resume_of,
			replay = attempt.replay,
			cancel = tctx.cancel,
			cwd = cwd,
			background = false,
			tool_ceiling = tool_ceiling,
		})
	end

	return E
end

M.make_job_buffer = make_job_buffer

return M
