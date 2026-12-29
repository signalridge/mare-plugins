-- Replay index of a resumed run: the recorded values of its finished agents, by input hash.
local records = require("workflow.records")

local M = {}

local function agent_key(run_id, seq)
	return ("%s#%d"):format(run_id, seq)
end

--- Build the index for resuming `target` (a reconstructed run; `runs_by_id` holds the session's
--- runs). Returns nil and an error when the stored values cannot be read.
--- Calls with equal input are interchangeable, so each hash holds a queue in seq order; issue order
--- cannot be the key, because the worker pool hands out items as earlier children finish.
--- A target that was itself a resume may have stopped before it reached everything its
--- predecessors finished, so their remaining values follow its own.
function M.build(session, runs_by_id, target)
	local stored, err = records.list(session, "workflow/agent-value")
	if not stored then
		return nil, err
	end
	local values = {}
	for _, r in ipairs(stored) do
		values[agent_key(r.run_id, r.seq)] = r.value
	end

	local queues = {}
	local queued = {}
	local run = target
	while run do
		for _, agent in ipairs(run.agents) do
			local source = agent.reused_from or agent_key(run.run_id, agent.seq)
			local value = values[source]
			if agent.status == "completed" and agent.input_hash and value ~= nil and not queued[source] then
				queued[source] = true
				local queue = queues[agent.input_hash] or { next = 1 }
				queues[agent.input_hash] = queue
				queue[#queue + 1] = { value = value, source = source }
			end
		end
		run = run.resume_of and runs_by_id[run.resume_of]
	end

	local index = {}
	--- The next unused `{value, source}` for this input, or nil when the call must run live.
	function index.take(input_hash)
		local queue = queues[input_hash]
		local hit = queue and queue[queue.next]
		if hit then
			queue.next = queue.next + 1
		end
		return hit
	end
	return index
end

return M
