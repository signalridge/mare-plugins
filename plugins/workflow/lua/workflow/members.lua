-- Per-run member bookkeeping: session records, task registry updates, and settling a child's outcome.
local events = require("workflow.events")
local policy = require("workflow.policy")
local runner = require("workflow.runner")

local now_ms = policy.now_ms
local project_text_safe = policy.project_text_safe
local truncate_chars = policy.truncate_chars
local first_nonempty_line = policy.first_nonempty_line
local task_terminal_status = policy.task_terminal_status

local parse_structured_output = runner.parse_structured_output

local M = {}

function M.new(rs)
	local ctx = rs.ctx
	local svc = rs.svc
	local cfg = rs.cfg
	local exec_opts = rs.exec_opts
	local run = rs.run
	local run_id = rs.run_id
	local sem = rs.sem
	local writer = rs.writer
	local inflight_tasks = rs.inflight_tasks
	local active_handles = rs.active_handles
	local pending_writes = rs.pending_writes
	local task_disposers = rs.task_disposers

	local function track_spawned_write(fn)
		local wt
		wt = mare.task.spawn(function()
			local _done <close> = setmetatable({}, {
				__close = function()
					if wt then
						pending_writes[wt] = nil
					end
				end,
			})
			local ok, err = pcall(fn)
			if not ok then
				pcall(mare.log, "warn", "workflow write task failed: " .. tostring(err))
			end
		end)
		if wt ~= nil then
			pending_writes[wt] = wt
		end
		return wt
	end

	local function await_pending_writes()
		while next(pending_writes) ~= nil do
			local list = {}
			for _, wt in pairs(pending_writes) do
				list[#list + 1] = wt
			end
			for _, wt in ipairs(list) do
				pcall(wt.wait, wt)
			end
		end
	end

	local function tasks_call(method, ...)
		local t = svc and svc.tasks
		if type(t) ~= "table" or type(t[method]) ~= "function" then
			return false, nil
		end
		return pcall(t[method], t, ...)
	end

	local function release_task_disposer(disp)
		if type(disp) == "function" then
			pcall(disp)
		elseif type(disp) == "table" and type(disp.dispose) == "function" then
			pcall(disp.dispose, disp)
		end
	end

	local function finish_member_task(seq, m)
		local member_id = ("%s#%d"):format(run_id, seq)
		if m then
			local safe_err = project_text_safe(m.error)
			local safe_summary = project_text_safe(m.summary)
			local safe_action = project_text_safe(m.preview) or m.status
			tasks_call("finish", member_id, task_terminal_status(m.status), {
				ended_at_ms = m.ended_at_ms,
				error = safe_err,
				last_action = safe_action,
				summary = safe_summary,
				tool_count = m.tool_calls,
			})
		end
		release_task_disposer(task_disposers.members[seq])
		task_disposers.members[seq] = nil
		local done_count = (run.completed or 0) + (run.failed or 0) + (run.cancelled or 0)
		if run.total > 0 then
			tasks_call("update", {
				task_id = run_id,
				last_action = ("%d/%d agents finished"):format(done_count, run.total),
			})
		end
	end

	local function finish_root_task()
		local done_count = (run.completed or 0) + (run.failed or 0) + (run.cancelled or 0)
		tasks_call("finish", run_id, task_terminal_status(run.status), {
			ended_at_ms = run.ended_at_ms,
			error = project_text_safe(run.error),
			summary = ("%d/%d agents"):format(done_count, run.total),
			last_action = run.status,
		})
		release_task_disposer(task_disposers.root)
		task_disposers.root = nil
	end

	local function ensure_phase(title)
		if not title or title == "" then
			return
		end
		if not run.phases[title] then
			run.phases[title] = { title = title, agents = {} }
			run.phase_order[#run.phase_order + 1] = title
		end
	end

	local function job_log(line)
		if exec_opts.on_log then
			exec_opts.on_log(line)
		end
	end

	local function settle_member(seq, outcome)
		local entry = inflight_tasks[seq]
		if not entry or entry.settled then
			return nil, false, nil, nil
		end
		entry.settled = true
		entry.write_pending = true
		if outcome.stop_unconfirmed then
			entry.sem_acquired = false
			sem.mark_unconfirmed()
		else
			active_handles[seq] = nil
			if entry.sem_acquired then
				entry.sem_acquired = false
				sem.release()
			end
		end

		local member = run.by_seq[seq]
		if not member then
			entry.write_pending = false
			if inflight_tasks[seq] == entry then
				inflight_tasks[seq] = nil
			end
			return nil, outcome.ok == true, outcome.error, outcome.status
		end

		local final_value = nil
		local final_ok = outcome.ok == true
		local final_status = outcome.status or (final_ok and "completed" or "failed")
		---@type any
		local final_err = outcome.error

		if outcome.stop_unconfirmed then
			final_ok = false
			final_status = "stop_unconfirmed"
			member.stop_unconfirmed = true
			run.stop_unconfirmed = true
		end

		if final_ok then
			if entry.schema ~= nil then
				local parsed, p_err = parse_structured_output(outcome, entry.schema, cfg.child_result_chars or 12000)
				if parsed ~= nil then
					final_value = parsed
				else
					final_ok = false
					final_status = "failed"
					final_err = p_err
				end
			else
				local text = tostring(outcome.text or "")
				local capped = truncate_chars(text, cfg.child_result_chars or 12000)
				final_value = capped
			end
		end

		member.ended_at_ms = now_ms()
		member.duration_ms = math.max(0, member.ended_at_ms - member.started_at_ms)
		member.ok = final_ok
		member.status = final_status
		member.error = final_err
		member.usage = outcome.usage
		member.summary = final_ok
				and (type(final_value) == "string" and first_nonempty_line(final_value) or "structured result")
			or final_err
		member.preview = member.summary or final_status

		if final_ok then
			run.completed = run.completed + 1
		elseif final_status == "cancelled" then
			run.cancelled = run.cancelled + 1
		else
			run.failed = run.failed + 1
		end

		local member_id = ("%s#%d"):format(run_id, seq)
		local wt = track_spawned_write(function()
			local _entry_guard <close> = setmetatable({}, {
				__close = function()
					entry.write_pending = false
					if inflight_tasks[seq] == entry then
						inflight_tasks[seq] = nil
					end
				end,
			})
			if entry.start_write then
				pcall(entry.start_write.wait, entry.start_write)
			end
			writer.agent_end(seq, {
				run_id = run_id,
				seq = seq,
				label = member.label,
				phase = member.phase,
				status = final_status,
				ok = final_ok,
				error = final_err,
				duration_ms = member.duration_ms,
				ended_at_ms = member.ended_at_ms,
				usage = outcome.usage,
				summary = member.summary,
			})
			finish_member_task(seq, member)
			events.emit(ctx, "workflow/agent-completed", {
				run_id = run_id,
				member_id = member_id,
				seq = seq,
				label = member.label,
				phase = member.phase,
				total = run.total,
				ok = final_ok,
				status = final_status,
				error = final_err,
				duration_ms = member.duration_ms,
			})
			job_log(
				("[#%d %s] %s%s"):format(
					seq,
					member.label,
					final_status,
					final_err and (" — " .. tostring(final_err)) or ""
				)
			)
		end)
		entry.end_write = wt
		if wt and type(wt.wait) == "function" then
			wt:wait()
		end
		return final_value, final_ok, final_err, final_status
	end

	return {
		track_spawned_write = track_spawned_write,
		await_pending_writes = await_pending_writes,
		tasks_call = tasks_call,
		release_task_disposer = release_task_disposer,
		finish_member_task = finish_member_task,
		finish_root_task = finish_root_task,
		ensure_phase = ensure_phase,
		job_log = job_log,
		settle_member = settle_member,
	}
end

return M
