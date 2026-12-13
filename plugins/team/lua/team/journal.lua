local M = {}

M.VALID_STATUS = {
	pending = true,
	in_progress = true,
	completed = true,
	cancelled = true,
}

M.VALID_PRIORITY = {
	low = true,
	medium = true,
	high = true,
}

function M.copy_list(src)
	local out = mare.json.array({})
	for i, v in ipairs(src or {}) do
		out[i] = v
	end
	return out
end

function M.copy_notes(src)
	local out = mare.json.array({})
	for i, n in ipairs(src or {}) do
		out[i] = {
			timestamp = n.timestamp,
			author = n.author,
			text = n.text,
		}
	end
	return out
end

function M.is_finite_number(v)
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function M.is_nonempty_string(v)
	return type(v) == "string" and v ~= ""
end

function M.is_dense_array(list)
	if type(list) ~= "table" then
		return false
	end
	local count = 0
	for k in pairs(list) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false
		end
		count = count + 1
	end
	return count == #list
end

local VALID_STATUS = M.VALID_STATUS
local VALID_PRIORITY = M.VALID_PRIORITY
local copy_list = M.copy_list
local copy_notes = M.copy_notes
local is_finite_number = M.is_finite_number
local is_nonempty_string = M.is_nonempty_string
local is_dense_array = M.is_dense_array

local function is_string_array(list)
	if list == nil then
		return true
	end
	if not is_dense_array(list) then
		return false
	end
	for _, v in ipairs(list) do
		if not is_nonempty_string(v) then
			return false
		end
	end
	return true
end

local function is_notes_array(notes)
	if notes == nil then
		return true
	end
	if not is_dense_array(notes) then
		return false
	end
	for _, n in ipairs(notes) do
		if type(n) ~= "table" then
			return false
		end
		if n.timestamp ~= nil and not is_finite_number(n.timestamp) then
			return false
		end
		if n.author ~= nil and type(n.author) ~= "string" then
			return false
		end
		if n.text ~= nil and type(n.text) ~= "string" then
			return false
		end
	end
	return true
end

local function validate_task_fields(t, mode, expected_id)
	if type(t) ~= "table" then
		return false, "task payload must be a table"
	end
	if mode == "snapshot" then
		if t.id ~= expected_id then
			return false, "snapshot task id mismatch"
		end
		if not is_nonempty_string(t.title) then
			return false, "snapshot task missing title"
		end
		if not VALID_STATUS[t.status] then
			return false, "snapshot task invalid status"
		end
		if not is_finite_number(t.seq) or not is_finite_number(t.revision) then
			return false, "snapshot task invalid seq or revision"
		end
	elseif mode == "create" then
		if not is_nonempty_string(t.id) then
			return false, "missing task id in create record"
		end
		if not is_nonempty_string(t.title) then
			return false, "missing task title in create record"
		end
		if t.status ~= nil and not VALID_STATUS[t.status] then
			return false, "invalid task status in create record"
		end
		if t.seq ~= nil and not is_finite_number(t.seq) then
			return false, "invalid task seq in create record"
		end
		if t.revision ~= nil and not is_finite_number(t.revision) then
			return false, "invalid task revision in create record"
		end
	elseif mode == "update" then
		if t.title ~= nil and not is_nonempty_string(t.title) then
			return false, "invalid task title in update record"
		end
		if t.status ~= nil and not VALID_STATUS[t.status] then
			return false, "invalid task status in update record"
		end
		if t.seq ~= nil and not is_finite_number(t.seq) then
			return false, "invalid task seq in update record"
		end
		if t.revision ~= nil and not is_finite_number(t.revision) then
			return false, "invalid task revision in update record"
		end
	end
	if t.description ~= nil and type(t.description) ~= "string" then
		return false, "invalid task description"
	end
	if t.priority ~= nil and not VALID_PRIORITY[t.priority] then
		return false, "invalid task priority"
	end
	if not is_string_array(t.blocked_by) then
		return false, "invalid task blocked_by"
	end
	if t.owner ~= nil and type(t.owner) ~= "string" then
		return false, "invalid task owner"
	end
	if t.lease_token ~= nil and type(t.lease_token) ~= "string" then
		return false, "invalid task lease_token"
	end
	if t.lease_expires_at_ms ~= nil and not is_finite_number(t.lease_expires_at_ms) then
		return false, "invalid task lease_expires_at_ms"
	end
	if not is_notes_array(t.notes) then
		return false, "invalid task notes"
	end
	if t.result ~= nil and type(t.result) ~= "string" then
		return false, "invalid task result"
	end
	if t.created_at_ms ~= nil and not is_finite_number(t.created_at_ms) then
		return false, "invalid task created_at_ms"
	end
	if t.updated_at_ms ~= nil and not is_finite_number(t.updated_at_ms) then
		return false, "invalid task updated_at_ms"
	end
	if t.completed_at_ms ~= nil and not is_finite_number(t.completed_at_ms) then
		return false, "invalid task completed_at_ms"
	end
	return true
end

function M.validate_snapshot(snap)
	if type(snap) ~= "table" or not is_dense_array(snap.order) or type(snap.tasks) ~= "table" then
		return false, "invalid board snapshot structure"
	end
	if not is_finite_number(snap.journal_seq) or snap.journal_seq < 0 then
		return false, "invalid board snapshot journal_seq"
	end
	if not is_finite_number(snap.next_seq) or snap.next_seq < 1 then
		return false, "invalid board snapshot next_seq"
	end
	if snap.board_gen ~= nil and (not is_finite_number(snap.board_gen) or snap.board_gen < 1) then
		return false, "invalid board snapshot board_gen"
	end
	local seen_order = {}
	for _, id in ipairs(snap.order) do
		if not is_nonempty_string(id) or seen_order[id] or type(snap.tasks[id]) ~= "table" then
			return false, "invalid board snapshot order"
		end
		seen_order[id] = true
	end
	for k, t in pairs(snap.tasks) do
		if not is_nonempty_string(k) or not seen_order[k] then
			return false, "board snapshot tasks/order mismatch"
		end
		local ok_t, t_err = validate_task_fields(t, "snapshot", k)
		if not ok_t then
			return false, t_err
		end
	end
	return true
end

function M.validate_record(rec)
	if type(rec) ~= "table" or rec.version ~= 1 then
		return false, "unsupported team record version"
	end
	if not is_finite_number(rec.seq) then
		return false, "invalid team record seq"
	end
	if rec.timestamp ~= nil and not is_finite_number(rec.timestamp) then
		return false, "invalid team record timestamp"
	end
	if rec.op == "create" then
		if type(rec.task) ~= "table" then
			return false, "missing task in create record"
		end
		return validate_task_fields(rec.task, "create")
	elseif rec.op == "claim" then
		if not is_nonempty_string(rec.id) or not is_nonempty_string(rec.owner) then
			return false, "invalid claim record id or owner"
		end
		if rec.lease_token ~= nil and type(rec.lease_token) ~= "string" then
			return false, "invalid claim lease_token"
		end
		if rec.lease_expires_at_ms ~= nil and not is_finite_number(rec.lease_expires_at_ms) then
			return false, "invalid claim lease_expires_at_ms"
		end
		if rec.revision ~= nil and not is_finite_number(rec.revision) then
			return false, "invalid claim revision"
		end
		if rec.updated_at_ms ~= nil and not is_finite_number(rec.updated_at_ms) then
			return false, "invalid claim updated_at_ms"
		end
		return true
	elseif rec.op == "update" then
		if not is_nonempty_string(rec.id) or type(rec.snapshot) ~= "table" then
			return false, "invalid update record id or snapshot"
		end
		local ok_s, s_err = validate_task_fields(rec.snapshot, "update")
		if not ok_s then
			return false, s_err
		end
		if not is_string_array(rec.unblocked) then
			return false, "invalid update unblocked list"
		end
		return true
	elseif rec.op == "complete" then
		if not is_nonempty_string(rec.id) then
			return false, "invalid complete record id"
		end
		if rec.result ~= nil and type(rec.result) ~= "string" then
			return false, "invalid complete result"
		end
		if not is_notes_array(rec.notes) then
			return false, "invalid complete notes"
		end
		if rec.revision ~= nil and not is_finite_number(rec.revision) then
			return false, "invalid complete revision"
		end
		if rec.completed_at_ms ~= nil and not is_finite_number(rec.completed_at_ms) then
			return false, "invalid complete completed_at_ms"
		end
		if rec.updated_at_ms ~= nil and not is_finite_number(rec.updated_at_ms) then
			return false, "invalid complete updated_at_ms"
		end
		if not is_string_array(rec.unblocked) then
			return false, "invalid complete unblocked list"
		end
		return true
	elseif rec.op == "release" then
		if not is_nonempty_string(rec.id) then
			return false, "invalid release record id"
		end
		if not is_notes_array(rec.notes) then
			return false, "invalid release notes"
		end
		if rec.revision ~= nil and not is_finite_number(rec.revision) then
			return false, "invalid release revision"
		end
		if rec.updated_at_ms ~= nil and not is_finite_number(rec.updated_at_ms) then
			return false, "invalid release updated_at_ms"
		end
		return true
	elseif rec.op == "release_batch" then
		if not is_dense_array(rec.releases) then
			return false, "invalid release_batch releases list"
		end
		if rec.previous_owner ~= nil and type(rec.previous_owner) ~= "string" then
			return false, "invalid release_batch previous_owner"
		end
		if rec.updated_at_ms ~= nil and not is_finite_number(rec.updated_at_ms) then
			return false, "invalid release_batch updated_at_ms"
		end
		for _, item in ipairs(rec.releases) do
			if type(item) ~= "table" or not is_nonempty_string(item.id) then
				return false, "invalid release_batch item"
			end
			if item.revision ~= nil and not is_finite_number(item.revision) then
				return false, "invalid release_batch item revision"
			end
			if not is_notes_array(item.notes) then
				return false, "invalid release_batch item notes"
			end
		end
		return true
	elseif rec.op == "clear" then
		if rec.next_seq ~= nil and not is_finite_number(rec.next_seq) then
			return false, "invalid clear next_seq"
		end
		if rec.board_gen ~= nil and not is_finite_number(rec.board_gen) then
			return false, "invalid clear board_gen"
		end
		if rec.cleared ~= nil and not is_finite_number(rec.cleared) then
			return false, "invalid clear cleared count"
		end
		return true
	end
	return false, "unknown team record op: " .. tostring(rec.op)
end

function M.apply_record(board, rec)
	local ok_rec, rec_err = M.validate_record(rec)
	if not ok_rec then
		return false, rec_err
	end
	if type(rec.seq) == "number" and rec.seq > board.journal_seq then
		board.journal_seq = rec.seq
	end
	if rec.op == "create" and type(rec.task) == "table" then
		local t = rec.task
		if type(t.id) ~= "string" then
			return false, "missing task id in create record"
		end
		if not board.tasks[t.id] then
			board.order[#board.order + 1] = t.id
		end
		board.tasks[t.id] = {
			id = t.id,
			seq = t.seq or board.next_seq,
			title = t.title,
			description = t.description,
			status = t.status or "pending",
			priority = t.priority or "medium",
			blocked_by = copy_list(t.blocked_by),
			owner = t.owner,
			lease_token = t.lease_token,
			lease_expires_at_ms = t.lease_expires_at_ms,
			revision = t.revision or 1,
			notes = copy_notes(t.notes),
			result = t.result,
			created_at_ms = t.created_at_ms or 0,
			updated_at_ms = t.updated_at_ms or 0,
			completed_at_ms = t.completed_at_ms,
		}
		if (t.seq or 0) >= board.next_seq then
			board.next_seq = (t.seq or 0) + 1
		end
		return true
	elseif rec.op == "claim" then
		local t = board.tasks[rec.id]
		if t then
			t.status = "in_progress"
			t.owner = rec.owner
			t.lease_token = rec.lease_token
			t.lease_expires_at_ms = rec.lease_expires_at_ms
			t.revision = rec.revision or (t.revision + 1)
			t.updated_at_ms = rec.updated_at_ms or t.updated_at_ms
		end
		return true
	elseif rec.op == "update" and type(rec.snapshot) == "table" then
		local t = board.tasks[rec.id]
		if t then
			local s = rec.snapshot
			t.title = s.title or t.title
			t.description = s.description
			t.status = s.status or t.status
			t.priority = s.priority or t.priority
			t.blocked_by = copy_list(s.blocked_by)
			t.owner = s.owner
			t.lease_token = s.lease_token
			t.lease_expires_at_ms = s.lease_expires_at_ms
			t.completed_at_ms = s.completed_at_ms
			if s.result ~= nil or t.status ~= "completed" then
				t.result = s.result
			end
			t.revision = s.revision or (t.revision + 1)
			t.notes = copy_notes(s.notes)
			t.updated_at_ms = s.updated_at_ms or t.updated_at_ms
		end
		return true
	elseif rec.op == "complete" then
		local t = board.tasks[rec.id]
		if t then
			t.status = "completed"
			t.lease_token = nil
			t.lease_expires_at_ms = nil
			t.result = rec.result
			t.notes = copy_notes(rec.notes)
			t.revision = rec.revision or (t.revision + 1)
			t.completed_at_ms = rec.completed_at_ms
			t.updated_at_ms = rec.updated_at_ms or t.updated_at_ms
		end
		return true
	elseif rec.op == "release" then
		local t = board.tasks[rec.id]
		if t then
			t.status = "pending"
			t.owner = nil
			t.lease_token = nil
			t.lease_expires_at_ms = nil
			t.notes = copy_notes(rec.notes)
			t.revision = rec.revision or (t.revision + 1)
			t.updated_at_ms = rec.updated_at_ms or t.updated_at_ms
		end
		return true
	elseif rec.op == "release_batch" and type(rec.releases) == "table" then
		for _, item in ipairs(rec.releases) do
			local t = board.tasks[item.id]
			if t then
				t.status = "pending"
				t.owner = nil
				t.lease_token = nil
				t.lease_expires_at_ms = nil
				t.notes = copy_notes(item.notes)
				t.revision = item.revision or (t.revision + 1)
				t.updated_at_ms = rec.updated_at_ms or t.updated_at_ms
			end
		end
		return true
	elseif rec.op == "clear" then
		board.tasks = {}
		board.order = {}
		if type(rec.next_seq) == "number" and rec.next_seq > board.next_seq then
			board.next_seq = rec.next_seq
		end
		board.board_gen = type(rec.board_gen) == "number" and rec.board_gen or ((board.board_gen or 1) + 1)
		return true
	end
	return false, "unknown team record op: " .. tostring(rec.op)
end

function M.replay(records, new_board)
	if records ~= nil and type(records) ~= "table" then
		return nil, "team journal must be a table"
	end
	local board = new_board()
	for _, r in ipairs(records or {}) do
		local ok, err = M.apply_record(board, r)
		if not ok then
			return nil, err
		end
	end
	return board
end

return M
