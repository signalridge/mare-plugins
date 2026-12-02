-- Durable snapshots, exact refs, revisioned tombstones, and strict replay.
return function(ctx)
	local journal = require("goal.journal")
	---@class goal.StateStore
	---@field revision integer
	---@field value mare.GoalSnapshot?
	---@field fault string?
	---@field [any] any
	local M = { revision = 0, value = nil, fault = nil }
	---@type { revision: integer, value: mare.GoalSnapshot?, seen: table, rounds: table }
	local folded = { revision = 0, value = nil, seen = {}, rounds = {} }
	local owner_ref = nil
	local owner_tokens = setmetatable({}, { __mode = "k" })
	local function read_identity()
		if require("mare_lib").callable(ctx.session.identity) then
			local ok, tok = pcall(ctx.session.identity, ctx.session)
			if ok and type(tok) == "string" and tok ~= "" then
				return tok
			end
		end
		return nil
	end
	local function copy(v)
		return v and mare.json.decode(mare.json.encode(v)) or nil
	end
	function M.owner()
		local i = ctx.session:info()
		local ref = { id = i.session_id, generation = i.session_epoch }
		owner_tokens[ref] = read_identity()
		return ref
	end
	function M.same(a, b)
		local ta, tb = owner_tokens[a], owner_tokens[b]
		if ta and tb then
			return ta == tb
		end
		return a.id == b.id and a.generation == b.generation
	end
	function M.writable()
		local i = ctx.session:info()
		-- available() also rejects an ordinary in-flight persistence callback. A
		-- nested goal accounting write must use the record(sync) acknowledgement,
		-- which distinguishes a real write failure from that transient barrier.
		if i.ephemeral or mare.mode == "child" or i.readonly or i.unstable or i.resume_error then
			return nil, "goal requires a stable writable saved session"
		end
		if M.fault then
			return nil, M.fault
		end
		return true
	end
	function M.restore()
		local cur_owner = M.owner()
		local cur_token = owner_tokens[cur_owner]
		local same_session = owner_ref ~= nil and M.same(owner_ref, cur_owner)
		local ok_r, recs, r_err = pcall(
			require("mare_lib").all_records,
			ctx.session,
			"goal/state",
			cur_token and { owner = cur_token } or nil
		)
		if not ok_r or type(recs) ~= "table" then
			local raw_err = not ok_r and recs or r_err
			local detail = (raw_err ~= nil and require("mare_lib").error_message(raw_err))
				or raw_err
				or "session records unavailable"
			local failure = "Goal history unavailable: " .. tostring(detail)
			if mare and type(mare.log) == "function" then
				pcall(mare.log, "warn", failure)
			end
			if not same_session then
				M.value, M.revision = nil, 0
				folded = { revision = 0, value = nil, seen = {}, rounds = {} }
			end
			M.fault = failure
			owner_ref = cur_owner
			ctx.context:invalidate()
			return
		end
		local candidate, err = journal.fold_all(recs)
		if not candidate then
			local failure = "Invalid latest goal journal: " .. tostring(err)
			if mare and type(mare.log) == "function" then
				pcall(mare.log, "warn", failure)
			end
			if not same_session then
				M.value, M.revision = nil, 0
				folded = { revision = 0, value = nil, seen = {}, rounds = {} }
			end
			M.fault = failure
			owner_ref = cur_owner
			ctx.context:invalidate()
			return
		end
		M.fault = nil
		M.revision = candidate.revision
		if candidate.value then
			local detached = copy(candidate.value)
			candidate.value = detached
			folded = candidate
			M.value = copy(detached)
		else
			folded = candidate
			M.value = nil
		end
		owner_ref = cur_owner
		ctx.context:invalidate()
	end
	function M.get()
		return copy(M.value)
	end
	function M.preview_replace(value)
		if not M.value then
			return nil, "no goal to replace"
		end
		local clear = {
			version = 2,
			revision = M.revision + 1,
			cleared = true,
			goal_id = M.value.id,
			goal_revision = M.value.revision + 1,
		}
		local next, err = journal.fold(folded, clear)
		if not next then
			return nil, err
		end
		return journal.fold(next, { version = 2, revision = M.revision + 2, cleared = false, goal = copy(value) })
	end
	function M.commit(value, expected, owner)
		local ok, err = M.writable()
		if not ok then
			return nil, err
		end
		if expected ~= M.revision or not M.same(owner, M.owner()) then
			return nil, "stale goal revision or session"
		end
		if value then
			value.updated_at = math.max(value.updated_at or value.created_at, math.floor(mare.task.now()))
		end
		local goal_copy = copy(value)
		local r = { version = 2, revision = expected + 1, cleared = value == nil, goal = goal_copy }
		if not value then
			r.goal_id = M.value and M.value.id
			r.goal_revision = M.value and M.value.revision + 1
		end
		if value and M.value and value.rounds_started == M.value.rounds_started + 1 then
			r.round = {
				source = "goal",
				turn_id = value.last_round_id,
				index = value.rounds_started,
				audit_epoch = value.audit_epoch,
			}
		end
		local valid, failure = journal.validate(folded, r)
		if not valid then
			return nil, failure
		end
		local saved
		local owner_token = owner_tokens[owner] or read_identity()
		local rec_opts = { sync = true }
		if owner_token then
			rec_opts.owner = owner_token
		end
		ok, saved, err = pcall(ctx.session.add_record, ctx.session, "goal/state", r, rec_opts)
		if not ok or not saved then
			local detail = not ok and (require("mare_lib").error_message(saved) or saved)
				or (require("mare_lib").error_message(err) or err)
			failure = "Goal persistence acknowledgement failed: " .. tostring(detail)
			if M.same(owner, M.owner()) then
				M.fault = failure
			end
			return nil, failure
		end
		if not M.same(owner, M.owner()) or M.revision ~= expected then
			return nil, "session or goal changed while saving"
		end
		local committed = copy(goal_copy)
		journal.apply_validated(folded, r, committed)
		M.value = copy(committed)
		M.revision = r.revision
		owner_ref = owner
		ctx.context:invalidate()
		return true,
			nil,
			{
				goal = M.get(),
				revision = M.revision,
				owner = owner,
				cleared = value == nil,
				goal_id = r.goal_id,
				goal_revision = r.goal_revision,
			}
	end
	function M.publish(event)
		if not M.same(event.owner, M.owner()) then
			return
		end
		ctx.bus:emit("goal/changed", event)
	end
	return M
end
