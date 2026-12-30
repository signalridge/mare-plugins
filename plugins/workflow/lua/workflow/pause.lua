-- Cooperative pause controller for one active workflow run: new agent() calls park, in-flight
-- children finish and record, and the drain task stops the VM once nothing is in flight.
local M = {}

function M.new(opts)
	local run_id = opts.run_id
	local cancel = opts.cancel
	local pause_stop = opts.pause_stop
	local run_done = opts.run_done
	local inflight_tasks = opts.inflight_tasks
	local active_handles = opts.active_handles
	local deadline_ms = opts.deadline_ms

	local paused = false
	local drain_task = nil

	local function has_inflight()
		return next(inflight_tasks) ~= nil or next(active_handles) ~= nil
	end

	local function inflight_count()
		local n = 0
		for _, entry in pairs(inflight_tasks) do
			if not entry.settled and entry.running then
				n = n + 1
			end
		end
		return n
	end

	local function cancel_queued_waiters()
		for _, entry in pairs(inflight_tasks) do
			if not entry.settled and not entry.running and entry.wait_cancel then
				entry.wait_cancel:cancel()
			end
		end
	end

	local P = {}

	function P.is_paused()
		return paused
	end

	function P.request()
		if paused then
			return true, ("Workflow %s is already pausing."):format(run_id)
		end
		paused = true
		local inflight = inflight_count()
		cancel_queued_waiters()
		if not drain_task then
			local drain_deadline = mare.task.clock() + deadline_ms
			drain_task = mare.task.spawn(function()
				while
					not run_done:is_cancelled()
					and not cancel:is_cancelled()
					and has_inflight()
					and mare.task.clock() < drain_deadline
				do
					mare.task.sleep(20, run_done)
				end
				if run_done:is_cancelled() or cancel:is_cancelled() then
					return
				end
				if has_inflight() then
					-- Upper bound reached while a child stayed unsettled; fall back to cancel.
					cancel:cancel()
				else
					pause_stop:cancel()
				end
			end)
		end
		if inflight > 0 then
			return true,
				("Pausing workflow %s (waiting for %d in-flight agent%s to finish)."):format(
					run_id,
					inflight,
					inflight == 1 and "" or "s"
				)
		end
		return true, ("Pausing workflow %s."):format(run_id)
	end

	function P.stop()
		run_done:cancel()
		if drain_task then
			pcall(drain_task.abort, drain_task)
			drain_task = nil
		end
	end

	return P
end

return M
