local lib = require("mare_lib")

local M = {}

local PANEL_MAX_PAYLOAD_BYTES = 512 * 1024
local PANEL_MAX_TASKS = 200
local PANEL_MAX_MEMBERS = 200
local PANEL_MAX_NOTES = 10
local PANEL_MAX_TEXT_BYTES = 4096
local PANEL_MAX_NOTE_BYTES = 2048
local PANEL_MAX_MEMBER_TASK_IDS = 100

local function encoded_size(val)
	local ok_enc, encoded = pcall(mare.json.encode_strict, val)
	if ok_enc and type(encoded) == "string" then
		return #encoded
	end
	return PANEL_MAX_PAYLOAD_BYTES + 1
end

local function clip_str(s, max_bytes)
	if type(s) ~= "string" then
		return s, false
	end
	return lib.truncate_utf8(s, { max_bytes = max_bytes, keep = "head" })
end

local function member_key_for(raw_owner)
	if #raw_owner <= 128 then
		return "o:" .. raw_owner
	end
	return "h:" .. mare.crypto.sha256(raw_owner):sub(1, 64)
end

function M.build(store)
	local snap = store.list({ include_completed = true })
	local now_ms = math.floor(mare.task.now())
	local by_owner = {}
	local owner_names = {}
	local truncated = false
	for _, t in ipairs(snap.tasks or {}) do
		if type(t.owner) == "string" and t.owner ~= "" then
			local m = by_owner[t.owner]
			if not m then
				m = {
					key = member_key_for(t.owner),
					owner = t.owner,
					active_count = 0,
					stale_count = 0,
					completed_count = 0,
					task_ids = mare.json.array({}),
					next_lease_expires_at_ms = nil,
				}
				by_owner[t.owner] = m
				owner_names[#owner_names + 1] = t.owner
			end
			if #m.task_ids < PANEL_MAX_MEMBER_TASK_IDS then
				m.task_ids[#m.task_ids + 1] = t.id
			else
				truncated = true
			end
			if t.status == "in_progress" then
				if t.lease_stale then
					m.stale_count = m.stale_count + 1
				else
					m.active_count = m.active_count + 1
				end
				if
					type(t.lease_expires_at_ms) == "number"
					and (m.next_lease_expires_at_ms == nil or t.lease_expires_at_ms < m.next_lease_expires_at_ms)
				then
					m.next_lease_expires_at_ms = t.lease_expires_at_ms
				end
			elseif t.status == "completed" then
				m.completed_count = m.completed_count + 1
			end
		end
	end
	table.sort(owner_names)
	local members = mare.json.array({})
	for _, name in ipairs(owner_names) do
		if #members >= PANEL_MAX_MEMBERS then
			truncated = true
			break
		end
		members[#members + 1] = by_owner[name]
	end

	local all_tasks = snap.tasks or {}
	local env_bytes = encoded_size({
		tasks = mare.json.array({}),
		counts = snap.counts,
		members = members,
		now_ms = now_ms,
		truncated = true,
	})
	if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 and #members > 0 then
		truncated = true
		for _, m in ipairs(members) do
			m.task_ids = mare.json.array({})
		end
		env_bytes = encoded_size({
			tasks = mare.json.array({}),
			counts = snap.counts,
			members = members,
			now_ms = now_ms,
			truncated = true,
		})
		if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 then
			for _, m in ipairs(members) do
				if type(m.owner) == "string" and #m.owner > 128 then
					local clipped_owner = clip_str(m.owner, 128)
					m.owner = clipped_owner
				end
			end
			env_bytes = encoded_size({
				tasks = mare.json.array({}),
				counts = snap.counts,
				members = members,
				now_ms = now_ms,
				truncated = true,
			})
		end
		if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 then
			local base_members_bytes = encoded_size({
				tasks = mare.json.array({}),
				counts = snap.counts,
				members = mare.json.array({}),
				now_ms = now_ms,
				truncated = true,
			})
			local member_limit = math.max(0, (PANEL_MAX_PAYLOAD_BYTES - 16384) - base_members_bytes)
			local kept_members = mare.json.array({})
			local member_used = 0
			for _, m in ipairs(members) do
				local c = encoded_size(m) + 1
				if member_used + c <= member_limit then
					kept_members[#kept_members + 1] = m
					member_used = member_used + c
				else
					break
				end
			end
			members = kept_members
			env_bytes = encoded_size({
				tasks = mare.json.array({}),
				counts = snap.counts,
				members = members,
				now_ms = now_ms,
				truncated = true,
			})
		end
	end

	local function project_task(t)
		local desc, desc_clipped = clip_str(t.description, PANEL_MAX_TEXT_BYTES)
		local res, res_clipped = clip_str(t.result, PANEL_MAX_TEXT_BYTES)
		local raw_notes = type(t.notes) == "table" and t.notes or {}
		local note_start = math.max(1, #raw_notes - PANEL_MAX_NOTES + 1)
		local notes_out = mare.json.array({})
		local notes_clipped = note_start > 1
		for i = note_start, #raw_notes do
			local n = raw_notes[i]
			local nt, n_clipped = clip_str(n.text, PANEL_MAX_NOTE_BYTES)
			if n_clipped then
				notes_clipped = true
			end
			notes_out[#notes_out + 1] = {
				timestamp = n.timestamp,
				author = n.author,
				text = nt,
			}
		end
		if desc_clipped or res_clipped or notes_clipped then
			truncated = true
		end
		return {
			id = t.id,
			seq = t.seq,
			title = t.title,
			description = desc,
			status = t.status,
			priority = t.priority,
			blocked_by = t.blocked_by,
			blocks = t.blocks,
			unresolved_blockers = t.unresolved_blockers,
			ready = t.ready,
			blocked = t.blocked,
			owner = t.owner,
			lease_token = t.lease_token,
			lease_expires_at_ms = t.lease_expires_at_ms,
			lease_active = t.lease_active,
			lease_stale = t.lease_stale,
			revision = t.revision,
			notes = notes_out,
			result = res,
			created_at_ms = t.created_at_ms,
			updated_at_ms = t.updated_at_ms,
			completed_at_ms = t.completed_at_ms,
		}
	end

	local selected = {}
	local selected_count = 0
	local used_bytes = env_bytes

	local function try_select(idx, t)
		if selected_count >= PANEL_MAX_TASKS then
			truncated = true
			return false
		end
		local pt = project_task(t)
		local cost = encoded_size(pt) + 1
		if used_bytes + cost <= PANEL_MAX_PAYLOAD_BYTES then
			selected[idx] = pt
			selected_count = selected_count + 1
			used_bytes = used_bytes + cost
			return true
		end
		truncated = true
		return false
	end

	for idx, t in ipairs(all_tasks) do
		if t.status == "in_progress" or t.status == "pending" then
			try_select(idx, t)
		end
	end
	for idx = #all_tasks, 1, -1 do
		local t = all_tasks[idx]
		if t.status ~= "in_progress" and t.status ~= "pending" then
			if not try_select(idx, t) and used_bytes + 512 > PANEL_MAX_PAYLOAD_BYTES then
				break
			end
		end
	end

	local tasks_out = mare.json.array({})
	for idx = 1, #all_tasks do
		if selected[idx] ~= nil then
			tasks_out[#tasks_out + 1] = selected[idx]
		end
	end
	if #tasks_out < #all_tasks then
		truncated = true
	end

	local out = {
		tasks = tasks_out,
		counts = snap.counts,
		members = members,
		now_ms = now_ms,
	}
	if truncated then
		out.truncated = true
	end
	while encoded_size(out) > PANEL_MAX_PAYLOAD_BYTES do
		out.truncated = true
		if #tasks_out > 0 then
			local next_len = math.floor(#tasks_out / 2)
			local trimmed_tasks = mare.json.array({})
			for i = 1, next_len do
				trimmed_tasks[i] = tasks_out[i]
			end
			tasks_out = trimmed_tasks
			out.tasks = tasks_out
		elseif #members > 0 then
			local next_len = math.floor(#members / 2)
			local trimmed_members = mare.json.array({})
			for i = 1, next_len do
				trimmed_members[i] = members[i]
			end
			members = trimmed_members
			out.members = members
		else
			break
		end
	end
	return out
end

return M
