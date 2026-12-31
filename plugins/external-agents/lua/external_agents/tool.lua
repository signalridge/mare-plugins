-- The model-facing `delegate_<id>` tool and its card.
local activity = require("external_agents.activity")
local jobs = require("external_agents.job")
local level = require("external_agents.level")
local records = require("external_agents.records")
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
			background = {
				type = "boolean",
				description = "Run in the background and get a completion notice; read progress with job_output.",
			},
			session = {
				type = "string",
				description = ("Continue an earlier %s run by session or run id (reuses its working directory unless cwd is given)."):format(
					label
				),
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
	local status = {
		started = "Started in background",
		starting = "Started in background",
		running = "Started in background",
		completed = "Completed",
		cancelled = "Cancelled",
	}
	local outcome_text = status[run.status] or (run.error and ("Failed – " .. run.error.code) or "Failed")
	local outcome = mare.ui.Span(outcome_text):hl(run.status == "failed" and "MareError" or "MareDim")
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

local function start_background(jobs_svc, agent, supervisor, run, prompt, feed, tctx)
	local busy = supervisor:check_resume(agent, run)
	if busy then
		return { content = busy.message, is_error = true, error_code = busy.code }
	end
	local buf = jobs.buffer()
	local can_steer = supervisor:can_steer(agent)
	local handle, slot = jobs.handle(run, buf, can_steer)
	local label = run.description and run.description ~= "" and ("%s: %s"):format(agent.label, run.description)
		or agent.label
	local ok_track, tracked = pcall(jobs_svc.track, jobs_svc, {
		kind = "external",
		label = label,
		description = label,
		handle = handle,
		owner = tctx.agent_id,
		background = true,
	})
	if not ok_track then
		slot:close()
		return {
			content = ("Failed to start background job: %s"):format(tostring(tracked)),
			is_error = true,
			error_code = "external_agent.process_failed",
		}
	end
	local job_id = tracked.job_id or tracked.id
	if tracked.over_limit then
		if job_id and type(jobs_svc.cancel) == "function" then
			pcall(jobs_svc.cancel, jobs_svc, job_id, "Background job limit reached", { silent = true })
		end
		slot:close()
		return {
			content = ("Too many background jobs running (%d); stop one with job_kill first."):format(
				tracked.over_limit
			),
			is_error = true,
			error_code = "external_agent.unavailable",
		}
	end
	local cancel = mare.task.token()
	local live, start_err = supervisor:start(run, agent, prompt, feed, cancel, {
		on_activity = function(chunk)
			buf:append(chunk)
		end,
		on_finish = function(finished_run)
			local content = runs.result(finished_run).content
			buf:finish(type(content) == "string" and content or "")
			slot:close()
		end,
	})
	if start_err then
		if job_id and type(jobs_svc.cancel) == "function" then
			pcall(jobs_svc.cancel, jobs_svc, job_id, start_err.message, { silent = true })
		end
		slot:close()
		return { content = start_err.message, is_error = true, error_code = start_err.code }
	end
	---@cast live -?
	slot:attach(live)
	return {
		content = jobs.start_text(agent.label, job_id, can_steer),
		details = {
			run_id = run.run_id,
			job_id = job_id,
			agent = run.agent,
			label = run.label,
			driver = run.driver,
			status = "started",
			level = run.level,
			model = run.model,
			started_at_ms = run.started_at_ms,
		},
	}
end

---@param agent external_agents.Agent
---@param supervisor external_agents.Supervisor
---@param jobs_of? fun(): mare.JobsService?
function M.register(ctx, agent, supervisor, jobs_of)
	local name = "delegate_" .. agent.id
	local def = {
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
			local owner_session = ctx.session:info().session_id
			local resume_session, record_cwd
			if args.session ~= nil then
				local resolved, _, rerr = records.resolve(ctx.session, agent, owner_session, args.session)
				if not resolved then
					return { content = rerr, is_error = true, error_code = "invalid_arguments" }
				end
				resume_session = resolved.vendor_session
				record_cwd = resolved.cwd
			end
			local used_record_cwd = args.cwd == nil and record_cwd ~= nil
			local target_cwd = args.cwd or record_cwd or tctx.cwd
			local cwd, err = level.cwd(target_cwd, confinement)
			if not cwd then
				local msg = used_record_cwd and ("Cannot continue in %s: %s"):format(target_cwd, err) or err
				return { content = msg, is_error = true, error_code = "invalid_arguments" }
			end
			local jobs_svc
			if args.background then
				jobs_svc = jobs_of and jobs_of()
				if not jobs_svc then
					return {
						content = "Background runs require the jobs service.",
						is_error = true,
						error_code = "external_agent.unsupported",
					}
				end
			end
			local run = runs.new(agent, {
				cwd = cwd,
				description = args.description,
				model = args.model,
				owner_session = owner_session,
				resume_session = resume_session,
				confinement = confinement,
			})
			local feed = activity.new()
			if args.background then
				return start_background(jobs_svc, agent, supervisor, run, args.prompt, feed, tctx)
			end
			mare.task.select(function()
				supervisor:delegate(run, agent, args.prompt, feed, tctx.cancel)
			end, function()
				feed:follow(tctx.update)
			end)
			return runs.result(run)
		end,
	}
	-- Set target = "local" only on mare versions with mare.target (older releases reject unknown tool fields).
	local target_ns = (mare --[[@as { target?: table }]]).target
	if type(target_ns) == "table" then
		(def --[[@as { target?: string }]]).target = "local"
	end
	ctx.tools:register(name, def)
end

return M
