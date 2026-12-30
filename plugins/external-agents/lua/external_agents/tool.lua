-- The model-facing `delegate_<id>` tool and its card.
local activity = require("external_agents.activity")
local level = require("external_agents.level")
local runs = require("external_agents.run")

local PREVIEW_LINES = 8

local M = {}

local function parameters(label)
	return {
		type = "object",
		properties = {
			prompt = {
				type = "string",
				description = (
					"The complete, self-contained task for %s. It does not see this conversation, so include "
					.. "everything it needs: goal, relevant files, constraints, and how to verify."
				):format(label),
			},
			description = {
				type = "string",
				description = "Short 3-5 word summary of the task (for display).",
			},
			cwd = {
				type = "string",
				description = "Optional working directory inside the workspace (default: the current one).",
			},
			model = {
				type = "string",
				description = ("Optional %s model id. Omit unless the user asked for a specific model."):format(label),
			},
		},
		required = { "prompt" },
	}
end

local function description(agent)
	local text = (
		"Delegate a self-contained task to %s, a separate coding agent installed on this machine. It works in "
		.. "its own context in this workspace with its own tools, under the current permission mode, and its "
		.. "file and command effects are real. Returns its final answer, not its intermediate steps. Use it "
		.. "when the user asks for %s or agrees that an independent agent should take the task; handle small, "
		.. "direct work yourself."
	):format(agent.label, agent.label)
	return agent.description and (text .. " " .. agent.description) or text
end

local function tokens(usage)
	local total = usage.input + usage.output
	return total < 1000 and ("%d tokens"):format(total) or ("%.1fk tokens"):format(total / 1000)
end

local function render(_, result, expanded)
	local run = result and result.details
	if type(run) ~= "table" or not run.run_id then
		return nil
	end
	local status = { completed = "Completed", cancelled = "Cancelled" }
	local outcome = mare.ui
		.Span(status[run.status] or ("Failed – " .. run.error.code))
		:hl(run.status == "failed" and "MareError" or "MareDim")
	local facts = { run.level }
	if run.model then
		table.insert(facts, 1, run.model)
	end
	if run.usage then
		facts[#facts + 1] = tokens(run.usage)
	end
	---@type mare.Node[]
	local nodes = {
		mare.ui.Line({ outcome, mare.ui.Span(" · " .. table.concat(facts, " · ")):hl("MareDim") }),
	}
	if run.status == "failed" then
		nodes[#nodes + 1] = mare.ui.Paragraph(run.error.message)
	end
	if run.final then
		local answer = mare.ui.Markdown(run.final)
		nodes[#nodes + 1] = expanded and answer or mare.ui.Clip(answer, PREVIEW_LINES)
	end
	return mare.ui.Lines(nodes)
end

---@param agent external_agents.Agent
---@param supervisor external_agents.Supervisor
function M.register(ctx, agent, supervisor)
	local name = "delegate_" .. agent.id
	ctx.tools:register(name, {
		description = description(agent),
		snippet = ("Delegate a task to %s (external agent)"):format(agent.label),
		parameters = parameters(agent.label),
		unconfined = true,
		side_effect = "external",
		idempotent = false,
		timeout_ms = false,
		summary = function(args)
			local task = type(args) == "table" and args.description
			return task and ("%s(%s)"):format(agent.label, task) or agent.label
		end,
		render = render,
		execute = function(args, tctx)
			local confinement = level.current()
			local cwd, err = level.cwd(args.cwd or tctx.cwd, confinement)
			if not cwd then
				return { content = err, is_error = true, error_code = "invalid_arguments" }
			end
			local run = runs.new(agent, {
				cwd = cwd,
				description = args.description,
				model = args.model,
				owner_session = ctx.session:info().session_id,
				confinement = confinement,
			})
			local feed = activity.new()
			mare.task.select(function()
				supervisor:delegate(run, agent, args.prompt, feed, tctx.cancel)
			end, function()
				feed:follow(tctx.update)
			end)
			return runs.result(run)
		end,
	})
end

return M
