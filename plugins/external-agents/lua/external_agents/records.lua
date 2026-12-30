-- Session persistence and lookup for external-agent continuation (`external-agents/run` records).
-- Records hold metadata only (never prompts or answers), and only the owning mare session may
-- continue a run (forks receive a new session id, so inherited parent records are refused).
local RECORD_KIND = "external-agents/run"
local PAGE_LIMIT = 200
local MAX_PAGES = 1000
local RECENT_LIMIT = 3
local MAX_ID_BYTES = 256

local M = {}

--- Whether `value` is a safe plain session identifier: never starts with `-` (so it cannot be read
--- as a CLI option), contains no whitespace, control characters or path separators, and never `..`.
---@param value any
---@return boolean
function M.is_valid_session_id(value)
	if type(value) ~= "string" or #value == 0 or #value > MAX_ID_BYTES then
		return false
	end
	if value:find("..", 1, true) then
		return false
	end
	return value:match("^[A-Za-z0-9_][A-Za-z0-9._:@-]*$") ~= nil
end

--- Whether the live session is still `owner_session`.
---@param session_svc mare.SessionService?
---@param owner_session string
---@return boolean
function M.is_current_session(session_svc, owner_session)
	if not (session_svc and type(session_svc.info) == "function") then
		return false
	end
	local ok, info = pcall(session_svc.info, session_svc)
	return ok and type(info) == "table" and info.session_id == owner_session
end

local function write(session_svc, owner_session, data)
	if not (session_svc and type(session_svc.add_record) == "function") then
		return
	end
	if not M.is_current_session(session_svc, owner_session) then
		return
	end
	local ok, res, err = pcall(session_svc.add_record, session_svc, RECORD_KIND, data)
	if not ok then
		mare.log("warn", ("external-agents: failed to save run record: %s"):format(tostring(res)))
	elseif res == nil and err ~= nil then
		mare.log("warn", ("external-agents: failed to save run record: %s"):format(tostring(err)))
	end
end

---@param session_svc mare.SessionService?
---@param run external_agents.Run
function M.record_start(session_svc, run)
	if not run.vendor_session then
		return
	end
	write(session_svc, run.owner_session, {
		run_id = run.run_id,
		agent = run.agent,
		owner_session = run.owner_session,
		vendor_session = run.vendor_session,
		cwd = run.cwd,
		description = run.description,
		status = "running",
		started_at_ms = run.started_at_ms,
	})
end

---@param session_svc mare.SessionService?
---@param run external_agents.Run
function M.record_end(session_svc, run)
	if not run.vendor_session then
		return
	end
	write(session_svc, run.owner_session, {
		run_id = run.run_id,
		agent = run.agent,
		owner_session = run.owner_session,
		vendor_session = run.vendor_session,
		cwd = run.cwd,
		description = run.description,
		status = run.status,
		started_at_ms = run.started_at_ms,
		ended_at_ms = run.ended_at_ms,
	})
end

--- Read all `external-agents/run` records on the current branch, oldest first.
---@param session_svc mare.SessionService?
---@return table[]
function M.all(session_svc)
	if not (session_svc and type(session_svc.list_records) == "function") then
		return {}
	end
	local out = {}
	local cursor
	for _ = 1, MAX_PAGES do
		local opts = { limit = PAGE_LIMIT }
		if cursor then
			opts.cursor = cursor
		end
		local ok, page = pcall(session_svc.list_records, session_svc, RECORD_KIND, opts)
		if not ok or type(page) ~= "table" or type(page.data) ~= "table" then
			return out
		end
		for _, rec in ipairs(page.data) do
			if type(rec) == "table" then
				out[#out + 1] = rec
			end
		end
		cursor = page.next_cursor
		if not cursor then
			break
		end
	end
	return out
end

local function latest_runs(records)
	local by_id = {}
	local order = {}
	for _, rec in ipairs(records) do
		local id = type(rec.run_id) == "string" and rec.run_id or nil
		if id then
			if not by_id[id] then
				order[#order + 1] = id
			end
			by_id[id] = rec
		end
	end
	local folded = {}
	for _, id in ipairs(order) do
		folded[#folded + 1] = by_id[id]
	end
	return folded
end

local function format_age(ended_at_ms)
	if type(ended_at_ms) ~= "number" then
		return nil
	end
	local secs = math.max(0, math.floor((mare.task.now() - ended_at_ms) / 1000))
	if secs < 60 then
		return ("%ds ago"):format(secs)
	elseif secs < 3600 then
		return ("%dm ago"):format(secs // 60)
	elseif secs < 86400 then
		return ("%dh ago"):format(secs // 3600)
	end
	return ("%dd ago"):format(secs // 86400)
end

local function recent_summary(folded, agent_id, owner_session)
	local seen, lines = {}, {}
	for i = #folded, 1, -1 do
		local rec = folded[i]
		if
			rec.agent == agent_id
			and rec.owner_session == owner_session
			and M.is_valid_session_id(rec.vendor_session)
			and not seen[rec.vendor_session]
		then
			seen[rec.vendor_session] = true
			local parts = { rec.run_id }
			if type(rec.description) == "string" and rec.description ~= "" then
				parts[1] = parts[1] .. " — " .. rec.description
			end
			local status = tostring(rec.status or "unknown")
			local age = format_age(rec.ended_at_ms)
			parts[#parts + 1] = age and ("(%s, ended %s)"):format(status, age) or ("(%s)"):format(status)
			lines[#lines + 1] = "- " .. table.concat(parts, " ")
			if #lines == RECENT_LIMIT then
				break
			end
		end
	end
	return lines
end

--- Resolve a `session` parameter (either a `run_id` or a `vendor_session`) against this session's
--- records. Refuses invalid ids, other mare sessions (including a fork's parent), and other agents.
---@param session_svc mare.SessionService?
---@param agent external_agents.Agent
---@param owner_session string
---@param target any
---@return {vendor_session: string, run_id: string, cwd?: string}? resolved
---@return string? reason "invalid_session"|"foreign"|"other_agent"|"not_found"
---@return string? message
function M.resolve(session_svc, agent, owner_session, target)
	if not M.is_valid_session_id(target) then
		return nil,
			"invalid_session",
			"Invalid session id: expected a plain identifier (not starting with '-', no spaces or path separators)."
	end
	local folded = latest_runs(M.all(session_svc))
	local foreign_match, other_agent_match
	for i = #folded, 1, -1 do
		local rec = folded[i]
		if rec.run_id == target or rec.vendor_session == target then
			if rec.owner_session ~= owner_session then
				foreign_match = foreign_match or rec
			elseif rec.agent ~= agent.id then
				other_agent_match = other_agent_match or rec
			elseif rec.vendor_session then
				if not M.is_valid_session_id(rec.vendor_session) then
					return nil, "invalid_session", "Stored vendor session id is invalid."
				end
				local cwd = type(rec.cwd) == "string" and rec.cwd ~= "" and rec.cwd or nil
				return { vendor_session = rec.vendor_session, run_id = rec.run_id, cwd = cwd }, nil, nil
			end
		end
	end
	if foreign_match then
		return nil,
			"foreign",
			(
				"Session %q belongs to another mare session (or a fork's parent) and cannot be continued here. "
				.. "Start a new delegation instead."
			):format(target)
	end
	if other_agent_match then
		return nil,
			"other_agent",
			("Session %q belongs to %s, not %s."):format(target, tostring(other_agent_match.agent), agent.id)
	end
	local recent = recent_summary(folded, agent.id, owner_session)
	if #recent == 0 then
		return nil, "not_found", ("No resumable %s run found for %q in this session."):format(agent.label, target)
	end
	return nil,
		"not_found",
		("No resumable %s run found for %q in this session. Recent runs:\n%s"):format(
			agent.label,
			target,
			table.concat(recent, "\n")
		)
end

M.RECORD_KIND = RECORD_KIND

return M
