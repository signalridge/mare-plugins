-- Resuming a recorded run: which runs are admitted, and what the new attempt executes.
local records = require("workflow.records")
local replay = require("workflow.replay")

local M = {}

--- `deps`: `{svc, is_active}`.
function M.new(deps)
	local R = {}
	local resuming = {}

	--- Reserve `run_id` for one resume at a time. Returns the function that frees it, or nil and why
	--- the run is refused. The session lock keeps other processes out.
	function R.admit(run_id)
		if deps.is_active(run_id) then
			return nil, ("run %s is still running"):format(run_id)
		end
		if resuming[run_id] then
			return nil, ("run %s is already being resumed"):format(run_id)
		end
		resuming[run_id] = true
		return function()
			resuming[run_id] = nil
		end
	end

	local function find_payload(kind, run_id)
		local list, err = records.list(deps.svc.session, kind)
		if not list then
			return nil, err
		end
		for _, r in ipairs(list) do
			if r.run_id == run_id then
				return r
			end
		end
	end

	--- What to do for an admitted run: `{run, result_text}` when it completed and its result is
	--- stored, else `{run, params, cwd, replay}` to execute it again; nil and an error when refused.
	function R.load(run_id)
		local runs, err = records.reconstruct(deps.svc.session)
		if not runs then
			return nil, err
		end
		local runs_by_id = {}
		for _, run in ipairs(runs) do
			runs_by_id[run.run_id] = run
		end
		local run = runs_by_id[run_id]
		if not run then
			return nil, ("run %s is not recorded in this session"):format(run_id)
		end
		if run.status == "completed" and run.has_result then
			local stored, result_err = find_payload("workflow/run-result", run_id)
			if not stored then
				return nil, result_err or ("the stored result of run %s is missing"):format(run_id)
			end
			return { run = run, result_text = stored.result_text }
		end
		local input, input_err
		if run.resumable then
			input, input_err = find_payload("workflow/run-input", run_id)
		end
		if not input then
			return nil, input_err or ("run %s was recorded without its script; it cannot be resumed"):format(run_id)
		end
		local st = mare.fs.stat(input.cwd)
		if not st or st.kind ~= "dir" then
			return nil, ("the run's working directory %s no longer exists"):format(input.cwd)
		end
		local index, replay_err = replay.build(deps.svc.session, runs_by_id, run)
		if not index then
			return nil, replay_err
		end
		return {
			run = run,
			params = { script = input.script, args = input.args, meta = run.meta },
			cwd = input.cwd,
			replay = index,
		}
	end

	return R
end

return M
