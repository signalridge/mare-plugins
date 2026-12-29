-- Tells the model, once, which resumable runs were still unfinished when the session was last closed.
local records = require("workflow.records")

local M = {}

local function describe(run)
	local job = run.job_id and (" (background job %s)"):format(mare.text.sanitize(tostring(run.job_id))) or ""
	return ('- %s "%s"%s, %d of %d started agents finished'):format(
		run.run_id,
		mare.text.sanitize(run.name),
		job,
		run.counts.completed,
		run.counts.total
	)
end

--- `deps`: `{session, agent, tool_name, is_active}`. Writing the missing run-end is what makes the
--- notice fire once. It names the core job id because the jobs plugin reports the same job as
--- stopped, and it leaves the decision to the user: the unfinished agents may have changed files.
function M.announce(deps, runs)
	local lines = {}
	for _, run in ipairs(runs) do
		if
			run.status == "interrupted"
			and run.resumable
			and not run.has_end
			and not deps.is_active(run.run_id)
			and records.close_interrupted(deps.session, run)
		then
			lines[#lines + 1] = describe(run)
		end
	end
	if #lines == 0 then
		return
	end
	deps.agent:notify(
		(
			"[Workflow runs that were still running when this session was last closed:\n%s\n"
			.. "Their agents may already have changed files. The results of finished agents are kept, so a run can be "
			.. "continued without repeating them. Do this only if the user asks, by calling %s with resume = "
			.. '"<run_id>".]'
		):format(table.concat(lines, "\n"), deps.tool_name),
		{ wake = false }
	)
end

return M
