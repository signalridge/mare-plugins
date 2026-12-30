-- Session records of workflow runs: the per-run writer, and the readers that rebuild run
-- summaries from them. Display kinds (run-start, agent-start, agent-end, run-end) feed
-- reconstruct(); the large payload kinds (run-input, agent-value, run-result) are read only
-- when a run is resumed.
local M = {}

-- A larger script is not stored, so its run cannot be resumed.
local MAX_STORED_SCRIPT_BYTES = 256 * 1024

function M.count_agents(agents)
	agents = agents or {}
	local completed, failed, cancelled, interrupted = 0, 0, 0, 0
	for _, agent in ipairs(agents) do
		if agent.status == "completed" then
			completed = completed + 1
		elseif agent.status == "cancelled" then
			cancelled = cancelled + 1
		elseif agent.status == "interrupted" or agent.status == "stop_unconfirmed" then
			interrupted = interrupted + 1
		else
			failed = failed + 1
		end
	end
	return {
		total = #agents,
		completed = completed,
		failed = failed,
		cancelled = cancelled,
		interrupted = interrupted,
	}
end

local function session_writable(session)
	if
		not session
		or not require("mare_lib").callable(session.info)
		or not require("mare_lib").callable(session.add_record)
	then
		return false
	end
	if mare.mode == "child" then
		return false
	end
	local ok, info = pcall(session.info, session)
	if not ok or type(info) ~= "table" then
		return false
	end
	if info.ephemeral or info.readonly or info.unstable then
		return false
	end
	return true, info
end

local function session_owner(session)
	if not require("mare_lib").callable(session.identity) then
		return nil
	end
	local ok, token = pcall(session.identity, session)
	return ok and type(token) == "string" and token ~= "" and token or nil
end

--- Create a serialized monotonic prefix writer for one workflow run.
--- Rules:
---   - `workflow/run-input` comes before `workflow/run-start`, so run-start can say whether it exists
---   - At most one `workflow/run-start` per run
---   - Every member `seq` is unique and pairs `workflow/agent-start` -> `workflow/agent-end`
---   - `workflow/run-end` cannot be written while any member is still open
---   - All appends are serialized via a FIFO queue; `failed` is rechecked on dequeue;
---     monotonic state advances only after confirmed `session:record` acknowledgement.
function M.new_writer(get_session, owner)
	local session = get_session()
	local writable, info = session_writable(session)
	local owner_token = owner and owner.owner or nil
	if not owner_token and session and require("mare_lib").callable(session.identity) then
		local ok_id, tok = pcall(session.identity, session)
		if ok_id and type(tok) == "string" and tok ~= "" then
			owner_token = tok
		end
	end
	local state = {
		disabled = not writable,
		failed = false,
		started = false,
		ended = false,
		open_seqs = {},
		seen_seqs = {},
		owner = owner and { id = owner.id, generation = owner.generation, owner = owner_token }
			or (info and { id = info.session_id, generation = info.session_epoch, owner = owner_token })
			or nil,
		last_error = nil,
	}

	local writing = false
	local waiters = {}

	local function with_write_lock(fn)
		if writing then
			local tx, rx = mare.task.channel(1)
			local entry = { tx = tx, cancelled = false }
			waiters[#waiters + 1] = entry
			local handed_off_self = false
			local _w_guard <close> = setmetatable({}, {
				__close = function()
					if not handed_off_self then
						entry.cancelled = true
						for i = #waiters, 1, -1 do
							if waiters[i] == entry then
								table.remove(waiters, i)
								break
							end
						end
						-- If a previous writer already handed `writing = true` to us before abort, pass it on.
						if writing and (rx.try_recv and rx:try_recv() ~= nil) then
							local next_handed = false
							while #waiters > 0 do
								local next_entry = table.remove(waiters, 1)
								if not next_entry.cancelled and next_entry.tx:send(true) then
									next_handed = true
									break
								end
							end
							if not next_handed then
								writing = false
							end
						end
					end
				end,
			})
			local woken = rx:recv()
			if not woken then
				return false
			end
			handed_off_self = true
		else
			writing = true
		end
		local _guard <close> = setmetatable({}, {
			__close = function()
				local handed_off = false
				while #waiters > 0 do
					local next_entry = table.remove(waiters, 1)
					if not next_entry.cancelled and next_entry.tx:send(true) then
						handed_off = true
						break
					end
				end
				if not handed_off then
					writing = false
				end
			end,
		})
		return fn()
	end

	local function write_record(kind, data, sync)
		if state.disabled or state.failed then
			return false
		end
		local session = get_session()
		local ok_now, cur = session_writable(session)
		if not ok_now or type(cur) ~= "table" then
			state.failed = true
			return false
		end
		local cur_owner = nil
		if require("mare_lib").callable(session.identity) then
			local ok_id, tok = pcall(session.identity, session)
			if ok_id and type(tok) == "string" and tok ~= "" then
				cur_owner = tok
			end
		end
		if
			state.owner
			and (
				(state.owner.owner and cur_owner ~= state.owner.owner)
				or cur.session_id ~= state.owner.id
				or cur.session_epoch ~= state.owner.generation
			)
		then
			state.failed = true
			state.last_error = "session changed during workflow recording"
			return false
		end
		local opts = { persist = true, sync = sync == true }
		if state.owner and state.owner.owner then
			opts.owner = state.owner.owner
		end
		local ok, saved, err = pcall(session.add_record, session, kind, data, opts)
		if not ok or not saved then
			state.failed = true
			state.last_error = ok and tostring(require("mare_lib").error_message(err) or err or "write failed")
				or tostring(require("mare_lib").error_message(saved) or saved)
			pcall(mare.log, "warn", ("workflow record %s failed: %s"):format(kind, state.last_error))
			return false
		end
		return true
	end

	local writer = {}

	--- Store what a resume needs to execute the run again. False when it is not stored.
	function writer.run_input(data)
		return with_write_lock(function()
			if state.started or #data.script > MAX_STORED_SCRIPT_BYTES then
				return false
			end
			return write_record("workflow/run-input", data, false)
		end)
	end

	function writer.run_start(data)
		return with_write_lock(function()
			if state.disabled or state.failed or state.started or state.ended then
				return false
			end
			if not write_record("workflow/run-start", data, true) then
				return false
			end
			state.started = true
			return true
		end)
	end

	function writer.agent_start(seq, data)
		return with_write_lock(function()
			if not state.started or state.ended or state.failed or state.disabled then
				return false
			end
			if state.seen_seqs[seq] then
				return false
			end
			if not write_record("workflow/agent-start", data, false) then
				return false
			end
			state.seen_seqs[seq] = true
			state.open_seqs[seq] = true
			return true
		end)
	end

	--- Store the value a completed agent returned to the script; goes before its agent-end.
	function writer.agent_value(seq, data)
		return with_write_lock(function()
			if not state.open_seqs[seq] or state.ended then
				return false
			end
			return write_record("workflow/agent-value", data, false)
		end)
	end

	function writer.agent_end(seq, data)
		return with_write_lock(function()
			if not state.started or state.ended or state.failed or state.disabled then
				return false
			end
			if not state.open_seqs[seq] then
				return false
			end
			if not write_record("workflow/agent-end", data, false) then
				return false
			end
			state.open_seqs[seq] = nil
			return true
		end)
	end

	--- Store the result text of a completed run; goes before its run-end.
	function writer.run_result(data)
		return with_write_lock(function()
			if not state.started or state.ended then
				return false
			end
			return write_record("workflow/run-result", data, false)
		end)
	end

	function writer.run_end(data)
		return with_write_lock(function()
			if not state.started or state.ended or state.failed or state.disabled then
				return false
			end
			if next(state.open_seqs) ~= nil then
				local open = {}
				for seq in pairs(state.open_seqs) do
					open[#open + 1] = tostring(seq)
				end
				table.sort(open)
				pcall(
					mare.log,
					"warn",
					("workflow record workflow/run-end refused with open agent sequences: %s"):format(
						table.concat(open, ", ")
					)
				)
				return false
			end
			if not write_record("workflow/run-end", data, true) then
				return false
			end
			state.ended = true
			return true
		end)
	end

	function writer.status()
		return {
			disabled = state.disabled,
			failed = state.failed,
			started = state.started,
			ended = state.ended,
			last_error = state.last_error,
		}
	end

	return writer
end

--- Every record of one kind in the session, or nil and an error.
function M.list(session, kind)
	local owner = session_owner(session)
	local list_opts = owner and { owner = owner } or nil
	local ok, list, err = pcall(require("mare_lib").all_records, session, kind, list_opts)
	if not ok then
		local detail = require("mare_lib").error_message(list) or list
		return nil, ("failed to load %s records: %s"):format(kind, tostring(detail))
	end
	if type(list) ~= "table" then
		local detail = (err ~= nil and require("mare_lib").error_message(err)) or err or "session records unavailable"
		return nil, ("failed to load %s records: %s"):format(kind, tostring(detail))
	end
	return list
end

--- Close a run that a previous process left without a run-end. False when nothing was written.
function M.close_interrupted(session, run)
	if not session_writable(session) then
		return false
	end
	-- no ended_at_ms: nobody knows when the run stopped
	local ok, saved = pcall(session.add_record, session, "workflow/run-end", {
		run_id = run.run_id,
		name = run.name,
		background = run.background,
		status = "interrupted",
		total = run.counts.total,
		completed = run.counts.completed,
		failed = run.counts.failed,
		cancelled = run.counts.cancelled,
	}, { persist = true, owner = session_owner(session) })
	return ok and saved ~= nil
end

--- Reconstruct workflow run summaries from parent session records (for /resume & history).
function M.reconstruct(session)
	if not session or not require("mare_lib").callable(session.list_records) then
		return {}
	end
	local function fetch(kind)
		return M.list(session, kind)
	end

	local starts, err = fetch("workflow/run-start")
	if not starts then
		return nil, err
	end
	local agent_starts
	agent_starts, err = fetch("workflow/agent-start")
	if not agent_starts then
		return nil, err
	end
	local agent_ends
	agent_ends, err = fetch("workflow/agent-end")
	if not agent_ends then
		return nil, err
	end
	local run_ends
	run_ends, err = fetch("workflow/run-end")
	if not run_ends then
		return nil, err
	end

	local function is_finite_number(v)
		return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
	end

	local function is_nonempty_string(v)
		return type(v) == "string" and v ~= ""
	end

	local runs_by_id = {}
	local order = {}

	for _, r in ipairs(starts) do
		if type(r) ~= "table" or not is_nonempty_string(r.run_id) then
			return nil, "corrupt workflow/run-start record"
		end
		if runs_by_id[r.run_id] then
			return nil, "duplicate workflow/run-start for run_id: " .. r.run_id
		end
		local run = {
			run_id = r.run_id,
			name = r.name or r.run_id,
			description = r.description or "",
			meta = r.meta,
			started_at_ms = r.started_at_ms,
			ended_at_ms = nil,
			duration_ms = nil,
			status = "interrupted",
			recorded_in_session = true,
			background = r.background == true,
			source = r.source,
			resumable = r.resumable == true,
			resume_of = r.resume_of,
			job_id = r.job_id,
			agents = {},
			by_seq = {},
			phases = {},
		}
		runs_by_id[r.run_id] = run
		order[#order + 1] = run
	end

	for _, r in ipairs(agent_starts) do
		if type(r) ~= "table" or not is_nonempty_string(r.run_id) or not is_finite_number(r.seq) then
			return nil, "corrupt workflow/agent-start record"
		end
		local run = runs_by_id[r.run_id]
		if not run then
			return nil, "orphaned workflow/agent-start for unknown run_id: " .. r.run_id
		end
		if run.by_seq[r.seq] then
			return nil, "duplicate workflow/agent-start seq for run_id: " .. r.run_id
		end
		local agent = {
			seq = r.seq,
			label = r.label or ("agent-" .. tostring(r.seq)),
			phase = r.phase,
			model = r.model,
			started_at_ms = r.started_at_ms,
			input_hash = r.input_hash,
			reused_from = r.reused_from,
			status = "interrupted",
			ok = false,
		}
		run.by_seq[r.seq] = agent
		run.agents[#run.agents + 1] = agent
	end

	for _, r in ipairs(agent_ends) do
		if
			type(r) ~= "table"
			or not is_nonempty_string(r.run_id)
			or not is_finite_number(r.seq)
			or (r.status ~= nil and type(r.status) ~= "string")
		then
			return nil, "corrupt workflow/agent-end record"
		end
		local run = runs_by_id[r.run_id]
		local agent = run and run.by_seq[r.seq]
		if not agent then
			return nil, "orphaned workflow/agent-end for run_id: " .. r.run_id
		end
		agent.status = r.status or (r.ok and "completed" or "failed")
		agent.ok = r.ok == true
		agent.error = r.error
		agent.duration_ms = r.duration_ms
		agent.ended_at_ms = r.ended_at_ms
		agent.usage = r.usage
		agent.summary = r.summary
	end

	for _, r in ipairs(run_ends) do
		if
			type(r) ~= "table"
			or not is_nonempty_string(r.run_id)
			or (r.status ~= nil and type(r.status) ~= "string")
		then
			return nil, "corrupt workflow/run-end record"
		end
		local run = runs_by_id[r.run_id]
		if not run then
			return nil, "orphaned workflow/run-end for unknown run_id: " .. r.run_id
		end
		run.has_end = true
		run.status = r.status or "completed"
		run.ended_at_ms = r.ended_at_ms
		run.duration_ms = r.duration_ms
		run.error = r.error
		run.stop_unconfirmed = r.stop_unconfirmed == true
		run.reused = r.reused
		run.has_result = r.has_result == true
		if r.background ~= nil then
			run.background = r.background == true
		end
	end

	for _, run in ipairs(order) do
		table.sort(run.agents, function(a, b)
			return (tonumber(a.seq) or 0) < (tonumber(b.seq) or 0)
		end)
		run.counts = M.count_agents(run.agents)
	end

	return order
end

return M
