-- Automatic goal rounds wait while delegated background work (subagents, workflow runs) is still
-- running: a round started meanwhile could only poll for or redo that work. Background shell jobs
-- do not defer, because a long-lived server would stall the goal forever.
local DELEGATED = { subagent = true, workflow = true }

return function(ctx, M)
	-- tasks is optional: follow it while its provider is available. Its store is per session.
	local tasks_of = require("mare_lib").follow(ctx, "tasks")
	function M.delegated_busy()
		local tasks = tasks_of()
		if not tasks then
			return false
		end
		local ok, res = pcall(tasks.list, tasks, { include_finished = false })
		local list = ok and type(res) == "table" and (type(res.data) == "table" and res.data or res) or {}
		for _, task in ipairs(list) do
			if type(task) == "table" and DELEGATED[task.kind] then
				return true
			end
		end
		return false
	end
	ctx:on("tasks/changed", function(ev)
		local action = type(ev) == "table" and ev.action or nil
		if action == "finished" or action == "reset" then
			M.kick()
		end
	end)
end
