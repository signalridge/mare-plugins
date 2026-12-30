-- Owns every vendor process. The plugin's own fiber runs outside a tool call, so what it spawns is
-- not confined by mare's sandbox; code in a tool's `execute` is, and a CLI started from there could
-- not write its own state. `execute` therefore only sends requests here.
local bridge = require("external_agents.bridge")
local failure = require("external_agents.failure")
local level = require("external_agents.level")
local records = require("external_agents.records")
local runs = require("external_agents.run")

local PROBE_TIMEOUT_MS = 10000
local GRACE_MS = 3000
local STDERR_TAIL_BYTES = 4096

---@class external_agents.Supervisor
---@field drivers table<string, external_agents.Driver>
---@field bridge external_agents.Bridge
---@field session mare.SessionService?
---@field requests mare.Sender
---@field live table<external_agents.Job, true> every job that has not ended
---@field active_sessions table<string, external_agents.Job> live runs keyed by `agent\0vendor_session`
---@field versions table<string, string?> CLI version by id of the agents whose last check passed
---@field probed table<string, true> ids whose last check passed (even without a reported version)
---@field closing? boolean
local Supervisor = {}
Supervisor.__index = Supervisor

local M = {}

local function session_key(agent_id, vendor_session)
	return agent_id .. "\0" .. vendor_session
end

local function stop_failure(label, code)
	if code == "permissions_changed" then
		return {
			code = "external_agent.permissions_changed",
			message = (
				"Permissions were narrowed while %s was running, so the run was stopped. "
				.. "Start a new delegation to continue under the new mode."
			):format(label),
		}
	end
	return { code = "external_agent.cancelled", message = label .. " was cancelled before it finished." }
end

local function exits_within(proc, ms)
	return (mare.task.timeout(ms, function()
		proc:wait()
	end))
end

---@param drivers table<string, external_agents.Driver>
---@return external_agents.Supervisor
function M.new(ctx, drivers)
	local tx, rx = mare.task.channel()
	local self = setmetatable({
		drivers = drivers,
		bridge = bridge.new(ctx.approvals),
		session = ctx.session,
		requests = tx,
		live = {},
		active_sessions = {},
		versions = {},
		probed = {},
	}, Supervisor)
	-- Not owned by the plugin: on unload the workers still have to stop their processes. The effect
	-- below waits for them and then ends this loop.
	mare.task.spawn(function()
		while true do
			local live = rx:recv()
			if not live then
				return
			end
			mare.task.spawn(function()
				self:work(live)
			end)
		end
	end)
	ctx:on("sandbox/changed", function(data)
		local now = level.from_policy(data.policy)
		for live in pairs(self.live) do
			if live.run and level.narrowed(live.run, now) then
				live:stop("permissions_changed")
			end
		end
	end)
	ctx:on("session/changed", function(data)
		for live in pairs(self.live) do
			if live.run and live.run.owner_session ~= data.session_id then
				live:stop("cancelled")
			end
		end
	end)
	ctx:on("app/shutdown", function()
		self:shutdown()
	end)
	ctx:effect(function()
		return function()
			self:shutdown()
			rx:close()
		end
	end)
	return self
end

--- Whether `agent`'s driver supports steering an active run.
---@param agent external_agents.Agent
---@return boolean
function Supervisor:can_steer(agent)
	local driver = self.drivers[agent.driver]
	return driver ~= nil and driver.can_steer == true
end

--- Check without reserving whether resuming `run` would conflict with an active run.
---@param agent external_agents.Agent
---@param run external_agents.Run
---@return external_agents.Failure?
function Supervisor:check_resume(agent, run)
	if not run.resume_session then
		return nil
	end
	local key = session_key(agent.id, run.resume_session)
	if self.active_sessions[key] then
		return {
			code = "external_agent.already_running",
			message = ("Session %s is already running for %s. Wait for it to finish or stop it first."):format(
				run.resume_session,
				agent.label
			),
		}
	end
	return nil
end

--- Claim `sid` as the active vendor session of `live` and persist its start record once.
---@param live external_agents.Job
---@param sid string
function Supervisor:claim_session(live, sid)
	local run, agent = live.run, live.agent
	if not run then
		return
	end
	if not records.is_valid_session_id(sid) then
		failure.raise("protocol_error", agent.label .. " returned an invalid session identifier.")
	end
	local key = session_key(agent.id, sid)
	if live.reserved_session_key == key then
		return
	end
	local holder = self.active_sessions[key]
	if holder and holder ~= live then
		failure.raise(
			"already_running",
			("Session %s is already running for %s. Wait for it to finish or stop it first."):format(sid, agent.label)
		)
	end
	self.active_sessions[key] = live
	live.reserved_session_key = key
	run.vendor_session = sid
	records.record_start(self.session, run)
end

--- Start one delegation without waiting for it to finish.
---@param run external_agents.Run
---@param agent external_agents.Agent
---@param prompt string
---@param activity external_agents.Activity
---@param cancel mare.Token
---@param opts? {on_activity?: fun(line: string), on_finish?: fun(run: external_agents.Run)}
---@return external_agents.Job? live
---@return external_agents.Failure? err
function Supervisor:start(run, agent, prompt, activity, cancel, opts)
	if run.resume_session then
		local key = session_key(agent.id, run.resume_session)
		if self.active_sessions[key] then
			return nil,
				{
					code = "external_agent.already_running",
					message = ("Session %s is already running for %s. Wait for it to finish or stop it first."):format(
						run.resume_session,
						agent.label
					),
				}
		end
	end
	---@type external_agents.Job
	local live = {
		run = run,
		agent = agent,
		cwd = run.cwd,
		prompt = prompt,
		activity = activity,
		cancel = cancel,
		on_activity = opts and opts.on_activity or nil,
		on_finish = opts and opts.on_finish or nil,
		procs = {},
		stopping = mare.task.token(),
		closed = mare.task.token(),
		stop = function() end,
	}
	if self.closing then
		live.turn_ended = true
		live.failure = stop_failure(agent.label, "cancelled")
		runs.finish(run, live.failure)
		if live.on_finish then
			pcall(live.on_finish, run)
		end
		live.closed:cancel()
		return live
	end
	if run.resume_session then
		local key = session_key(agent.id, run.resume_session)
		self.active_sessions[key] = live
		live.reserved_session_key = key
	end
	self:enqueue(live)
	return live
end

--- Run one delegation to its end; `run` then holds the outcome.
---@param run external_agents.Run
---@param agent external_agents.Agent
---@param prompt string
---@param activity external_agents.Activity
---@param cancel mare.Token
function Supervisor:delegate(run, agent, prompt, activity, cancel)
	local live, err = self:start(run, agent, prompt, activity, cancel)
	if err then
		runs.finish(run, err)
		return
	end
	---@cast live -?
	live.closed:wait()
end

--- Check one agent without a delegation. A check that has passed is only repeated after a failed run.
---@param agent external_agents.Agent
---@return string? version, external_agents.Failure? failure
function Supervisor:probe(agent)
	local job = { agent = agent, cwd = mare.cwd, cancel = mare.task.token() }
	if not self.probed[agent.id] then
		self:enqueue(job)
		job.closed:wait()
	end
	return self.versions[agent.id], job.failure
end

function Supervisor:enqueue(live)
	live.procs = {}
	live.stopping = mare.task.token()
	live.closed = mare.task.token()
	-- The first reason wins: a cancel that follows a narrowing does not relabel it.
	function live:stop(code, opts)
		if opts and opts.immediate then
			self.stop_immediate = true
		end
		if opts and opts.grace_ms ~= nil then
			self.stop_grace_ms = opts.grace_ms
		end
		if not self.stop_code then
			self.stop_code = code
			self.stopping:cancel()
		end
	end
	self.live[live] = true
	self.requests:send(live)
end

--- Stop everything and wait for it. The host gives a quitting plugin about 4 s, so the terminate
--- step between the interrupt and the kill is skipped.
function Supervisor:shutdown()
	self.closing = true
	local pending = {}
	for live in pairs(self.live) do
		live:stop("cancelled")
		pending[#pending + 1] = live
	end
	for _, live in ipairs(pending) do
		live.closed:wait()
	end
end

function Supervisor:work(live)
	local agent = live.agent
	local on_cancel = mare.task.spawn(function()
		live.cancel:wait()
		live:stop("cancelled")
	end)
	local finished = mare.task.token()
	local cause
	local body = mare.task.spawn(function()
		local ok, err = pcall(self.converse, self, live)
		cause = not ok and failure.from(err, agent.label) or nil
		finished:cancel()
	end)
	mare.task.select(function()
		finished:wait()
	end, function()
		live.stopping:wait()
	end)
	-- A stop that arrives after the turn ended has nothing left to stop.
	local stop_code = (not finished:is_cancelled()) and live.stop_code or nil
	live.turn_ended = true
	local grace = live.stop_grace_ms or GRACE_MS
	if stop_code and not live.stop_immediate and live.connection and live.connection:interrupt() then
		mare.task.sleep(grace, finished)
	end
	-- No new process may start while the ones it has are being ended.
	body:abort()
	on_cancel:abort()
	if live.connection then
		if live.run then
			live.run.final = live.connection:answer()
		end
		live.connection:close()
	end
	for _, proc in ipairs(live.procs) do
		self:retire(proc, stop_code ~= nil, live.stop_grace_ms, live.stop_immediate)
	end
	if cause and not stop_code then
		-- What the last check found may no longer hold, for example after a sign-out.
		self.versions[agent.id] = nil
		self.probed[agent.id] = nil
	end
	live.failure = stop_code and stop_failure(agent.label, stop_code) or cause
	if live.reserved_session_key and self.active_sessions[live.reserved_session_key] == live then
		self.active_sessions[live.reserved_session_key] = nil
		live.reserved_session_key = nil
	end
	if live.run then
		runs.finish(live.run, live.failure)
		if live.run.vendor_session and records.is_valid_session_id(live.run.vendor_session) then
			records.record_end(self.session, live.run)
		end
		if live.on_finish then
			local ok, err = pcall(live.on_finish, live.run)
			if not ok then
				mare.log("warn", ("external-agents: on_finish failed: %s"):format(tostring(err)))
			end
		end
	end
	self.live[live] = nil
	live.closed:cancel()
end

--- Check the agent unless that has passed before, then one session and one turn when there is a run.
function Supervisor:converse(live)
	local run, agent = live.run, live.agent
	if run and agent.driver == "acp" and run.level == "read-only" and not agent.is_gemini then
		local ro_mode = agent.modes and agent.modes.read_only
		if type(ro_mode) ~= "string" or not ro_mode:find("%S") then
			failure.raise(
				"unsupported",
				(
					"%s has no read-only mode configured. Set `agents.%s.modes.read_only` in your mare config "
					.. "to use it from a read-only session."
				):format(agent.label, agent.id)
			)
		end
	end
	local driver = self.drivers[agent.driver]
	local function spawn(args, extra_env)
		return self:spawn(live, args, extra_env)
	end
	if not self.probed[agent.id] then
		local in_time, ok, result = mare.task.timeout(PROBE_TIMEOUT_MS, pcall, driver.probe, agent, spawn)
		if not in_time then
			failure.raise(
				"process_failed",
				("%s did not answer within %d s."):format(agent.label, PROBE_TIMEOUT_MS // 1000)
			)
		elseif not ok then
			error(result, 0)
		end
		self.versions[agent.id] = result
		self.probed[agent.id] = true
		for _, proc in ipairs(live.procs) do
			self:retire(proc, false)
		end
	end
	if not run then
		return
	end
	live.connection = driver.open(agent, spawn)
	live.connection:start_thread(run)
	if run.vendor_session then
		self:claim_session(live, run.vendor_session)
	end
	run.status = "running"
	local sink = runs.sink(run, live.activity, self.bridge, live.on_activity, function(sid)
		self:claim_session(live, sid)
	end)
	live.connection:turn(run, live.prompt, sink)
end

---@return mare.Process
function Supervisor:spawn(live, args, extra_env)
	local agent = live.agent
	local env = agent.env
	if extra_env then
		env = {}
		for k, v in pairs(extra_env) do
			env[k] = v
		end
		for k, v in pairs(agent.env or {}) do
			env[k] = v
		end
	end
	local ok, proc = pcall(mare.proc.spawn, {
		cmd = agent.command,
		args = args,
		cwd = live.cwd,
		env = env,
		env_include = agent.env_include,
		stdin = true,
		stderr = "pipe",
	})
	if not ok then
		mare.log("debug", ("external-agents: %s: %s"):format(agent.label, tostring(proc)))
		failure.raise(
			"not_installed",
			("%s could not be started. Install it or check its `command`."):format(agent.label)
		)
	end
	live.procs[#live.procs + 1] = proc
	mare.task.spawn(function()
		local tail = ""
		for line in
			function()
				return proc:read_stderr_line()
			end
		do
			tail = (tail .. line .. "\n"):sub(-STDERR_TAIL_BYTES)
		end
		if tail ~= "" then
			mare.log("debug", ("external-agents: %s stderr: %s"):format(agent.label, tail))
		end
	end)
	return proc
end

--- End one process and everything it started. A process that is done gets to close by itself first.
---@param proc mare.Process
---@param stopped boolean
---@param grace_ms? integer
---@param immediate? boolean
function Supervisor:retire(proc, stopped, grace_ms, immediate)
	local grace = grace_ms or GRACE_MS
	if not self.closing and not immediate then
		if not stopped then
			pcall(proc.close_stdin, proc)
		end
		if stopped or not exits_within(proc, grace) then
			proc:kill("TERM")
			exits_within(proc, grace)
		end
	end
	proc:kill("KILL")
	proc:wait()
end

return M
