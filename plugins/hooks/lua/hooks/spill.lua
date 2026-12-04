-- Shared spill-to-file helper for oversized hook outputs and disclosure contexts.
local M = {
	PREFIX = "hooks",
	DEFAULT_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000,
	DEFAULT_MAX_TOTAL_BYTES = 64 * 1024 * 1024,
}

function M.new_path()
	local state_dir = mare.paths and mare.paths.state
	if type(state_dir) ~= "string" or state_dir == "" then
		return nil
	end
	local pid = type(mare.pid) == "number" and mare.pid or 0
	local stamp = type(mare.date) == "function" and mare.date("%Y%m%d-%H%M%S") or "0"
	local rand = mare.crypto and type(mare.crypto.random_hex) == "function" and mare.crypto.random_hex(3)
		or string.format("%06x", math.random(0, 0xffffff))
	return string.format("%s/spill/%s-%d-%s-%s.log", state_dir, M.PREFIX, pid, stamp, rand)
end

function M.write(text)
	if type(text) ~= "string" then
		return nil, "spill payload must be a string"
	end
	local path = M.new_path()
	if not path then
		return nil, "spill path unavailable (missing mare.paths.state)"
	end
	if not (mare.proc and type(mare.proc.spill_write) == "function") then
		return nil, "mare.proc.spill_write is unavailable"
	end
	local ok, err = pcall(mare.proc.spill_write, M.PREFIX, path, text)
	if not ok then
		return nil, tostring(err)
	end
	return path
end

function M.remove(path)
	if path and mare.proc and type(mare.proc.spill_remove) == "function" then
		pcall(mare.proc.spill_remove, M.PREFIX, path)
	end
end

function M.preview(text, path, max_bytes)
	max_bytes = max_bytes or 8192
	local trailer = string.format("\n\n[Full hook output (%d bytes) saved to %s]", #text, path)
	local sep = "\n\n... [truncated] ...\n\n"
	local budget = max_bytes - #trailer - #sep
	if budget < 64 then
		return mare.text.cut(trailer, max_bytes)
	end
	if #text <= budget then
		return text .. trailer
	end
	local half = math.floor(budget / 2)
	return mare.text.cut(text, half) .. sep .. mare.text.cut(text, budget - half, { keep = "tail" }) .. trailer
end

function M.cap_context(text, max_bytes, opts)
	max_bytes = max_bytes or 65536
	if #text <= max_bytes then
		return text, nil
	end
	local path, err
	local sid = type(opts) == "table" and opts.session_id or nil
	if type(sid) == "string" and sid ~= "" and mare.spill and type(mare.spill.save) == "function" then
		local ok, saved = pcall(mare.spill.save, sid, text, { suggested_name = M.PREFIX })
		if ok and type(saved) == "table" and type(saved.path) == "string" and saved.path ~= "" then
			path = saved.path
		end
	end
	if not path then
		path, err = M.write(text)
	end
	if not path then
		return nil, err or "hook context exceeds disclosure limit"
	end
	return M.preview(text, path, math.min(max_bytes, 8192)), nil
end

--- Sweep aged or over-budget `state/spill/hooks-*.log` recovery files without using PID liveness
--- (since recovery paths remain referenced by saved session history).
function M.sweep(opts)
	opts = opts or {}
	local state_dir = opts.state_dir or (mare.paths and mare.paths.state)
	if type(state_dir) ~= "string" or state_dir == "" then
		return 0
	end
	if not (mare.fs and type(mare.fs.list) == "function" and type(mare.fs.stat) == "function") then
		return 0
	end
	local remove_fn = opts.remove_fn
		or (mare.proc and type(mare.proc.spill_remove) == "function" and function(p)
			pcall(mare.proc.spill_remove, M.PREFIX, p)
		end)
		or (type(mare.fs.remove) == "function" and function(p)
			pcall(mare.fs.remove, p)
		end)
	if type(remove_fn) ~= "function" then
		return 0
	end
	local dir = state_dir .. "/spill"
	local ok, entries = pcall(mare.fs.list, dir)
	if not ok or type(entries) ~= "table" then
		return 0
	end
	local now_ms = opts.now_ms or (mare.task and type(mare.task.now) == "function" and mare.task.now()) or 0
	local max_age_ms = opts.max_age_ms ~= nil and opts.max_age_ms or M.DEFAULT_MAX_AGE_MS
	local max_total_bytes = opts.max_total_bytes ~= nil and opts.max_total_bytes or M.DEFAULT_MAX_TOTAL_BYTES
	local active = type(opts.active_paths) == "table" and opts.active_paths or {}
	local retained = {}
	local removed = 0
	for _, entry in ipairs(entries) do
		local name = type(entry) == "table" and entry.name or entry
		local kind = type(entry) == "table" and entry.kind or nil
		if type(name) == "string" and (kind == nil or kind == "file") and name:match("^hooks%-.*%.log$") then
			local path = dir .. "/" .. name
			if not active[path] then
				local ok_stat, st = pcall(mare.fs.stat, path)
				if ok_stat and type(st) == "table" and st.kind == "file" then
					local mtime_ms = tonumber(st.mtime) or 0
					local size = tonumber(st.size) or 0
					if max_age_ms >= 0 and now_ms > mtime_ms and (now_ms - mtime_ms) > max_age_ms then
						remove_fn(path)
						removed = removed + 1
					else
						retained[#retained + 1] = { path = path, mtime = mtime_ms, size = size }
					end
				end
			end
		end
	end
	if max_total_bytes >= 0 then
		local total = 0
		for _, item in ipairs(retained) do
			total = total + item.size
		end
		if total > max_total_bytes then
			table.sort(retained, function(a, b)
				if a.mtime ~= b.mtime then
					return a.mtime < b.mtime
				end
				return a.path < b.path
			end)
			for _, item in ipairs(retained) do
				if total <= max_total_bytes then
					break
				end
				remove_fn(item.path)
				total = total - item.size
				removed = removed + 1
			end
		end
	end
	return removed
end

return M
