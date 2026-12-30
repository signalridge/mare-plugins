-- run_in_background: the dispatcher that spawns queued runs outside the calling tool's
-- exec context, and the job handle the jobs service tracks for each background run.
local vm = require("workflow.vm")
local policy = require("workflow.policy")
local runner = require("workflow.runner")

local copy_value = policy.copy_value
local current_live_sandbox = policy.current_live_sandbox
local preserves_read_ceiling = policy.preserves_read_ceiling

local make_job_buffer = runner.make_job_buffer

local M = {}

function M.new(deps)
	local ctx = deps.ctx
	local svc = deps.svc
	local current_session_info = deps.current_session_info
	local current_session_owner = deps.current_session_owner
	local session_matches_origin = deps.session_matches_origin

	local B = {}
	local pending_bg = {}
	local next_bg_seq = 0
	local bg_tx, bg_rx = mare.task.channel()
	local bg_disposed = false
	local bg_spawn_err = nil
	B.pending_bg = pending_bg

	if ctx and type(ctx.spawn) == "function" then
		-- Spawn the background dispatcher at apply() time (outside any foreground tool exec_ctx)
		-- so queued workflow jobs do not inherit the originating tool call's exec_ctx lifetime.
		local ok_disp, disp_err = pcall(ctx.spawn, ctx, function()
			while not bg_disposed do
				local task_fn = bg_rx:recv()
				if not task_fn or bg_disposed then
					break
				end
				local ok_w, w_err = pcall(ctx.spawn, ctx, task_fn)
				if not ok_w then
					pcall(task_fn, w_err or "background spawn error")
				end
			end
		end)
		if not ok_disp then
			bg_spawn_err = tostring(disp_err)
		end
	else
		bg_spawn_err = "ctx.spawn is unavailable"
	end

	function B.dispose()
		bg_disposed = true
		pcall(bg_rx.close, bg_rx)
		for _, entry in pairs(pending_bg) do
			entry.session_switched = true
			entry.cancel:cancel()
		end
	end

	--- `attempt` identifies the run before it starts: `{run_id, resume_of?, replay?, on_finished?}`;
	--- `on_finished` runs once the tracked job has ended.
	function B.start(params, tctx, cfg, tool_ceiling, execute_run, attempt)
		local jobs_svc = svc.jobs
		if not jobs_svc or type(jobs_svc.track) ~= "function" then
			return {
				is_error = true,
				content = "Error: workflow run failed: run_in_background requires the jobs service",
			}
		end

		local origin_info = current_session_info()
		local origin_owner = current_session_owner()
		local origin_session = {
			id = origin_info.session_id,
			generation = origin_info.session_epoch,
			ephemeral = origin_info.ephemeral == true,
			owner = origin_owner,
		}
		local origin_exec = mare.exec.current()
		local origin_sandbox = type(origin_exec) == "table" and origin_exec.sandbox
		if origin_sandbox == nil and not (type(origin_exec) == "table" and origin_exec.unconfined == true) then
			local ok_sb, cur_sb = pcall(mare.proc.sandbox.current)
			if ok_sb then
				origin_sandbox = cur_sb
			end
		end
		local origin_policy = {
			sandbox = type(origin_sandbox) == "table" and copy_value(origin_sandbox)
				or (origin_sandbox == false and false or nil),
			permissions = type(tctx.permissions) == "table" and copy_value(tctx.permissions) or nil,
		}
		local live_sb = current_live_sandbox()
		if
			not preserves_read_ceiling(origin_policy.sandbox, origin_policy.permissions, live_sb, tctx.cwd or mare.cwd)
		then
			return {
				is_error = true,
				content = "Error: workflow run failed: run_in_background cannot preserve the originating call's restricted read ceiling",
			}
		end
		local buf = make_job_buffer()
		local bg_cancel = mare.task.token()
		local state = "running"
		local code = nil
		local final_stop_unconfirmed = false
		local started_clock = mare.task.clock()
		local waiters = {}
		local finalized = false

		local function finalize_job(final_code, err_note, unconfirmed)
			if finalized then
				return
			end
			finalized = true
			if err_note then
				buf.append(err_note)
			end
			if unconfirmed then
				final_stop_unconfirmed = true
			end
			state = "exited"
			code = final_code
			if attempt.on_finished then
				attempt.on_finished()
			end
			local pending = waiters
			waiters = {}
			for _, w in ipairs(pending) do
				if type(w.try_send) == "function" then
					w:try_send(true)
				else
					w:send(true)
				end
			end
		end

		local handle
		handle = {
			status = function()
				local total, unread = buf.stats()
				return {
					state = state,
					code = code,
					elapsed_ms = mare.task.clock() - started_clock,
					unread = unread,
					bytes = total,
					stop_unconfirmed = final_stop_unconfirmed,
				}
			end,
			read = function(_, ropts)
				local r = buf.read_consuming(ropts)
				local _, unread = buf.stats()
				r.done = (state == "exited") and (unread == 0)
				return r
			end,
			read_at = function(_, offset, ropts)
				return buf.read_at(offset, ropts)
			end,
			tail = function(_, n)
				return buf.tail(n)
			end,
			wait = function(_, wopts)
				if state == "exited" then
					return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
				end
				wopts = wopts or {}
				local wtok = wopts.cancel
				if wtok and wtok:is_cancelled() then
					return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
				end
				local wait_ch_tx, wait_ch_rx = mare.task.channel(1)
				waiters[#waiters + 1] = wait_ch_tx
				local _wait_guard <close> = setmetatable({}, {
					__close = function()
						for i = #waiters, 1, -1 do
							if waiters[i] == wait_ch_tx then
								table.remove(waiters, i)
								break
							end
						end
					end,
				})
				local function await_done()
					if state == "exited" then
						return
					end
					if wtok then
						mare.task.select(function()
							return wait_ch_rx:recv()
						end, function()
							wtok:wait()
							return nil
						end)
					else
						wait_ch_rx:recv()
					end
				end
				if wopts.timeout_ms then
					mare.task.timeout(wopts.timeout_ms, await_done)
				else
					await_done()
				end
				return { state = state, code = code, stop_unconfirmed = final_stop_unconfirmed }
			end,
			stop = function(_, sopts)
				bg_cancel:cancel()
				if state ~= "exited" then
					local opt_grace = type(sopts) == "table" and tonumber(sopts.grace_ms) or nil
					local grace_ms = opt_grace ~= nil and opt_grace or (cfg.stop_grace_ms or 3000)
					grace_ms = math.max(0, grace_ms)
					if grace_ms > 0 then
						handle:wait({ timeout_ms = grace_ms })
					end
				end
				local unconf = final_stop_unconfirmed or (state ~= "exited")
				return { stopped = not unconf, stop_unconfirmed = unconf }
			end,
			kill = function()
				bg_cancel:cancel()
			end,
		}

		local ok_track, job_or_err = pcall(jobs_svc.track, jobs_svc, {
			kind = "workflow",
			label = params.meta.name,
			description = params.meta.description,
			handle = handle,
			background = true,
		})
		if not ok_track or not job_or_err then
			finalize_job(1, "workflow background track failed: " .. tostring(job_or_err), false)
			return {
				is_error = true,
				content = "Error: workflow run failed: could not track background job: " .. tostring(job_or_err),
			}
		end
		local job = job_or_err
		local job_id = job.job_id or job.id
		if job.over_limit then
			bg_cancel:cancel()
			if type(jobs_svc.cancel) == "function" and job_id then
				pcall(jobs_svc.cancel, jobs_svc, job_id, "too many background jobs running", { silent = true })
			end
			finalize_job(1, "too many background jobs running", false)
			return {
				is_error = true,
				content = ("Error: workflow run failed: too many background jobs running (%s); stop one with job_kill first"):format(
					tostring(job.over_limit)
				),
			}
		end

		if bg_spawn_err or bg_disposed then
			local reason = bg_spawn_err or "workflow background dispatcher disposed"
			bg_cancel:cancel()
			finalize_job(1, "Error: workflow background spawn failed: " .. reason, false)
			return {
				is_error = true,
				content = "Error: workflow run failed: background spawn error: " .. reason,
			}
		end

		next_bg_seq = next_bg_seq + 1
		local bg_id = next_bg_seq
		local pending_entry =
			{ run_id = attempt.run_id, cancel = bg_cancel, origin = origin_session, session_switched = false }
		pending_bg[bg_id] = pending_entry
		local origin_cwd = tctx.cwd
		local task_fn = function(spawn_fail_reason)
			local _close_guard <close> = setmetatable({}, {
				__close = function()
					pending_bg[bg_id] = nil
					bg_cancel:cancel()
					finalize_job(1, "workflow background worker terminated", false)
				end,
			})
			if spawn_fail_reason ~= nil then
				finalize_job(1, "Error: workflow background spawn failed: " .. tostring(spawn_fail_reason), false)
				return
			end
			if
				bg_disposed
				or pending_entry.session_switched
				or bg_cancel:is_cancelled()
				or not session_matches_origin(origin_session, current_session_info(), current_session_owner())
			then
				pending_bg[bg_id] = nil
				finalize_job(1, "Error: workflow run failed: workflow run was cancelled", false)
				return
			end
			pending_bg[bg_id] = nil
			local ok_exec, res = pcall(execute_run, params, {
				run_id = attempt.run_id,
				resume_of = attempt.resume_of,
				replay = attempt.replay,
				source = attempt.source,
				job_id = job_id,
				cancel = bg_cancel,
				cwd = origin_cwd,
				background = true,
				origin_session = origin_session,
				tool_ceiling = tool_ceiling,
				origin_policy = origin_policy,
				on_log = function(line)
					buf.append(line)
				end,
			})
			if not ok_exec then
				finalize_job(1, "Error: workflow background error: " .. vm.clean_error(res), false)
				return
			end
			if res and res.content then
				buf.append(res.content)
			end
			local run_info = res and res.details and res.details.run or nil
			local paused = res and res.paused == true
			local all_agents_failed = not paused
				and type(run_info) == "table"
				and (run_info.total or 0) > 0
				and (run_info.completed or 0) == 0
				and (
					((run_info.failed or 0) > 0)
					or ((run_info.cancelled or 0) > 0)
					or run_info.stop_unconfirmed == true
				)
			local unconf = res and res.stop_unconfirmed == true
			local failed = not paused and (not res or res.is_error == true or unconf or all_agents_failed)
			local err_note = nil
			if all_agents_failed and not (res and res.is_error) and not unconf then
				err_note = "workflow background job failed: all child agents failed"
			end
			finalize_job(failed and 1 or 0, err_note, unconf)
		end
		local ok_send, sent = pcall(bg_tx.send, bg_tx, task_fn)
		if not ok_send or sent == false then
			pending_bg[bg_id] = nil
			bg_cancel:cancel()
			finalize_job(1, "Error: workflow background spawn failed: dispatcher channel closed", false)
			return {
				is_error = true,
				content = "Error: workflow run failed: background spawn error: dispatcher channel closed",
			}
		end

		return {
			content = ('workflow "%s" (%s) started in the background as job %s. Use job_output(%q) to read progress or job_kill(%q) to cancel.'):format(
				params.meta.name,
				policy.run_ref(attempt.run_id, attempt.resume_of),
				tostring(job_id),
				tostring(job_id),
				tostring(job_id)
			),
			details = { job_id = job_id, run_id = attempt.run_id, name = params.meta.name, background = true },
		}
	end

	return B
end

return M
