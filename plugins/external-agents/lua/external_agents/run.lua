-- The record of one delegation and what the model reads when it ends.
local COMMAND_CELLS = 160

local M = {}

---@param agent external_agents.Agent
---@param opts {cwd: string, description?: string, model?: string, owner_session: string, resume_session?: string, confinement: external_agents.Confinement}
---@return external_agents.Run
function M.new(agent, opts)
	local run = {
		run_id = "ext-" .. mare.crypto.random_hex(8),
		agent = agent.id,
		label = agent.label,
		driver = agent.driver,
		status = "starting",
		owner_session = opts.owner_session,
		resume_session = opts.resume_session,
		cwd = opts.cwd,
		description = opts.description,
		model = opts.model or agent.model,
		changed = mare.json.array(),
		started_at_ms = mare.task.now(),
	}
	for key, value in pairs(opts.confinement) do
		run[key] = value
	end
	return run
end

--- What a driver reports and asks while its turn runs.
---@param run external_agents.Run
---@param activity external_agents.Activity
---@param bridge external_agents.Bridge
---@param on_activity? fun(line: string)
---@param on_session? fun(session_id: string)
---@return external_agents.Sink
function M.sink(run, activity, bridge, on_activity, on_session)
	local seen = {}
	return {
		progress = function(kind, text, id, outcome)
			if kind == "command" then
				local line = "$ " .. mare.text.trunc_width(text:gsub("%s+", " "), COMMAND_CELLS)
				local shown = outcome and ("%s · %s"):format(line, outcome) or line
				activity:set(id, shown)
				if on_activity then
					on_activity(shown .. "\n")
				end
			else
				activity:stream(id, text)
			end
		end,
		approval = function(ask, cancel)
			return bridge:approve(run, ask, cancel)
		end,
		question = function(items, cancel)
			return bridge:questions(run, items, cancel)
		end,
		changed = function(path)
			local prefix = run.cwd .. "/"
			if path:sub(1, #prefix) == prefix then
				path = path:sub(#prefix + 1)
			end
			local shown = (mare.ui.icon_set() == "ascii" and "~ " or "✎ ") .. path
			activity:push(shown)
			if on_activity then
				on_activity(shown .. "\n")
			end
			if not seen[path] then
				seen[path] = true
				run.changed[#run.changed + 1] = path
			end
		end,
		usage = function(usage)
			run.usage = usage
		end,
		session = on_session,
	}
end

---@param run external_agents.Run
---@param failure external_agents.Failure? nil: the run completed
function M.finish(run, failure)
	run.error = failure
	if not failure then
		run.status = "completed"
	elseif failure.code == "external_agent.cancelled" then
		run.status = "cancelled"
	else
		run.status = "failed"
	end
	run.ended_at_ms = mare.task.now()
end

local function trailer(run)
	local facts = { ("%s finished: %s"):format(run.agent, run.status), "run " .. run.run_id }
	if run.vendor_session then
		facts[#facts + 1] = "session " .. run.vendor_session
	end
	if #run.changed > 0 then
		facts[#facts + 1] = "changed: " .. table.concat(run.changed, ", ")
	end
	return "[" .. table.concat(facts, " · ") .. "]"
end

---@param run external_agents.Run
---@return mare.ToolResult
function M.result(run)
	local parts = {}
	if run.error then
		parts[#parts + 1] = run.error.message
		if run.final then
			parts[#parts + 1] = "Partial answer:\n" .. run.final
		end
	else
		parts[#parts + 1] = run.final
	end
	parts[#parts + 1] = trailer(run)
	return {
		content = table.concat(parts, "\n\n"),
		is_error = run.error ~= nil,
		error_code = run.error and run.error.code,
		details = run,
	}
end

return M
