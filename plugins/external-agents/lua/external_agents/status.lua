-- `/external-agents`: every configured agent and whether its CLI can take a delegation now.
local STATES = {
	["external_agent.not_installed"] = "Not installed",
	["external_agent.auth_required"] = "Sign-in needed",
	["external_agent.misconfigured"] = "Misconfigured",
	["external_agent.unsupported"] = "Unsupported version",
}

local M = {}

---@param agent external_agents.Agent
---@param supervisor external_agents.Supervisor
---@return external_agents.Status
local function check(agent, supervisor)
	if agent.missing then
		return {
			agent = agent,
			state = "Not installed",
			problem = ("`%s` was not found. Install it, then run /reload."):format(agent.command),
		}
	end
	local version, failure = supervisor:probe(agent)
	if failure then
		return { agent = agent, state = STATES[failure.code] or "Not responding", problem = failure.message }
	end
	return { agent = agent, state = "Ready", version = version }
end

---@param agents external_agents.Agent[]
---@param supervisor external_agents.Supervisor
---@return external_agents.Status[]
local function check_all(agents, supervisor)
	local tasks, rows = {}, {}
	for i, agent in ipairs(agents) do
		tasks[i] = mare.task.spawn(check, agent, supervisor)
	end
	for i, task in ipairs(tasks) do
		rows[i] = task:wait()
	end
	return rows
end

local function headline(row)
	return type(row.version) == "string" and row.version ~= "" and ("%s · %s"):format(row.state, row.version)
		or row.state
end

---@param row external_agents.Status
---@return {name: string, value: string}[]
local function facts(row)
	local agent = row.agent
	local list = {}
	if not agent.missing then
		list[#list + 1] = { name = "Tool", value = "delegate_" .. agent.id }
	end
	if agent.model then
		list[#list + 1] = { name = "Model", value = agent.model }
	end
	list[#list + 1] = { name = "Command", value = agent.command }
	return list
end

local function as_text(rows)
	local lines = {}
	for _, row in ipairs(rows) do
		lines[#lines + 1] = ("%s: %s"):format(row.agent.label, headline(row))
		if row.problem then
			lines[#lines + 1] = "  " .. row.problem
		end
		for _, fact in ipairs(facts(row)) do
			lines[#lines + 1] = ("  %s: %s"):format(fact.name, fact.value)
		end
	end
	return table.concat(lines, "\n")
end

local function preview(row)
	local ui = mare.ui
	---@type mare.Node[]
	local nodes = { ui.Line({ ui.Span(headline(row)):hl(row.problem and "MareError" or "MareToolOk") }) }
	if row.problem then
		nodes[#nodes + 1] = ui.Paragraph(row.problem)
	end
	for _, fact in ipairs(facts(row)) do
		nodes[#nodes + 1] = ui.Paragraph(ui.Line({ ui.Span(fact.name .. "  "):hl("MareDim"), ui.Span(fact.value) }))
	end
	return ui.Lines(nodes)
end

---@param agents external_agents.Agent[]
---@param supervisor external_agents.Supervisor
function M.register(ctx, agents, supervisor)
	ctx.commands:register("external-agents", {
		description = "Show the configured external agents and whether they are ready",
		availability = "always",
		run = function()
			if #agents == 0 then
				local text = "No external agents are enabled."
				mare.ui.notify(text, "info")
				return text
			end
			local rows = check_all(agents, supervisor)
			if not mare.ui.can_respond() then
				return as_text(rows)
			end
			local items = {}
			for i, row in ipairs(rows) do
				items[i] = { label = row.agent.label, detail = headline(row), preview = preview(row) }
			end
			mare.ui.select({ title = "External agents", items = items, accept_label = "close" })
		end,
	})
end

return M
