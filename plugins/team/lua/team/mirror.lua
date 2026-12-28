-- Location of the shared per-session board mirror (<state>/team/<session_id>.json and its .lock),
-- and its removal once that session is deleted.
local M = {}

function M.safe_name(s)
	return tostring(s):gsub("[^%w._-]", "_")
end

function M.path(state_dir, sid)
	return state_dir .. "/team/" .. M.safe_name(sid) .. ".json"
end

-- Remove the mirror of a deleted session; never touches another session's file. Under the board
-- lock, so a live writer is not cut off; a lock timeout leaves both files.
function M.remove_session(sid)
	local state_dir = mare.paths.state
	if type(sid) ~= "string" or sid == "" or type(state_dir) ~= "string" or state_dir == "" then
		return
	end
	local path = M.path(state_dir, sid)
	local lock = path .. ".lock"
	if not mare.fs.exists(path) and not mare.fs.exists(lock) then
		return
	end
	local ok, guard = pcall(mare.lock.file, lock, { timeout_ms = 5000 })
	if not ok or not guard then
		pcall(mare.log, "warn", ("team: could not lock %s to remove it: %s"):format(path, tostring(guard)))
		return
	end
	pcall(mare.fs.remove, path)
	pcall(guard.release, guard)
	pcall(mare.fs.remove, lock)
end

function M.attach(ctx)
	if mare.mode == "child" then
		return
	end
	ctx:on("session/deleted", function(ev)
		M.remove_session(type(ev) == "table" and ev.session_id or nil)
	end)
end

return M
