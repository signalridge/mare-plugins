-- Sums the usage saved in session files, across every indexed session (main, fork,
-- sub-agent, archived). Counted: assistant messages carrying `usage` and the `usage/side-v1`
-- records of requests outside the conversation (compaction summaries, /btw, detached
-- attempts) — the two sources the preset `usage` plugin restores a session's totals from.
-- A fork copies its source's entries verbatim (entry_id included), so each entry_id counts
-- once; a fork whose source was deleted still counts what it inherited.
local M = {}

local TOKEN_FIELDS = { "input", "output", "cache_read", "cache_write", "cache_write_1h" }

local function new_bucket()
	return {
		requests = 0,
		subscription_requests = 0,
		cost = 0,
		cost_unknown = false,
		input = 0,
		output = 0,
		cache_read = 0,
		cache_write = 0,
		cache_write_1h = 0,
	}
end

local function add(b, u, cost, subscription)
	b.requests = b.requests + 1
	for _, key in ipairs(TOKEN_FIELDS) do
		if type(u[key]) == "number" then
			b[key] = b[key] + u[key]
		end
	end
	if type(u.reasoning) == "number" then
		b.reasoning = (b.reasoning or 0) + u.reasoning
	end
	if subscription then
		b.subscription_requests = b.subscription_requests + 1
	elseif cost == nil then
		b.cost_unknown = true
	else
		b.cost = b.cost + cost
	end
end

--- usage, model ref and subscription flag of a counted entry; nil for any other entry
local function usage_of(e)
	local src
	if e.type == "message" then
		local m = e.message
		if type(m) == "table" and m.role == "assistant" and type(m.usage) == "table" then
			src = m
		end
	elseif e.type == "custom" and e.kind == "usage/side-v1" then
		local d = e.data
		if type(d) == "table" and type(d.usage) == "table" then
			src = d
		end
	end
	if not src then
		return nil
	end
	local provider, model = src.provider_id or "", src.model_id or ""
	local ref = (provider == "" and model == "") and "unknown" or (provider .. "/" .. model)
	return src.usage, ref, src.subscription == true
end

--- Epoch ms of local midnight `days - 1` days ago (`days = 1`: today); nil = all history.
---@param days integer|nil
---@return integer|nil
function M.window_start(days)
	if not days then
		return nil
	end
	local t = os.date("*t") --[[@as osdate]]
	return os.time({ year = t.year, month = t.month, day = t.day - (days - 1), hour = 0 }) * 1000
end

local function bucket(map, key)
	local b = map[key]
	if not b then
		b = new_bucket()
		map[key] = b
	end
	return b
end

--- Aggregate the saved usage in `[from_ms, now)`.
---@param llm table the llm service (resolves a model ref to its prices)
---@param opts {from_ms?: integer, project?: boolean}
function M.run(llm, opts)
	local lib = require("mare_lib")
	local from_ms = opts.from_ms
	local to_ms = lib.to_epoch_ms(mare.task.now()) or (os.time() * 1000)
	local agg = {
		from_ms = from_ms,
		to_ms = to_ms,
		total = new_bucket(),
		sessions = 0,
		days = {},
		projects = {},
		models = {},
		skipped_sessions = {},
		skipped_entries = 0,
	}
	local seen, priced = {}, {}

	-- the model's prices at the time of the call; an unknown model prices as nil, so
	-- `usage_cost` still takes a provider-reported `usage.cost` and otherwise reports unknown
	local function model_of(ref)
		if priced[ref] == nil then
			priced[ref] = llm:resolve(ref) or false
		end
		return priced[ref] or nil
	end

	local function scan(row)
		-- sessions only append and compression keeps the mtime: an older file holds nothing
		-- in the window. An unstat-able file is read anyway (a failure is reported below).
		if from_ms then
			local file = mare.store.resolve_path(row.path)
			local st = file and mare.fs.stat(file)
			if st and st.mtime < from_ms then
				return
			end
		end
		local ok, entries, skipped = pcall(mare.store.read, row.path, { lenient = true })
		if not ok then
			agg.skipped_sessions[#agg.skipped_sessions + 1] = { path = row.path, error = lib.clean_error(entries) }
			return
		end
		agg.skipped_entries = agg.skipped_entries + (skipped or 0)
		local root = row.project_root or row.cwd
		local project
		for i, e in ipairs(entries) do
			lib.maybe_yield(i)
			local u, ref, subscription = usage_of(e)
			if u then
				local id = e.entry_id
				local copy = id ~= nil and seen[id] == true
				if id then
					seen[id] = true
				end
				local at = e.created_at_ms
				if type(at) ~= "number" then
					agg.skipped_entries = agg.skipped_entries + (copy and 0 or 1)
				elseif at < to_ms and (not from_ms or at >= from_ms) then
					-- a session with usage in the range counts even when another session read
					-- first already counted that usage (a fork and its source)
					if not project then
						project = bucket(agg.projects, root)
						project.sessions = (project.sessions or 0) + 1
						agg.sessions = agg.sessions + 1
					end
					if not copy then
						local cost = lib.usage_cost(model_of(ref), u, subscription)
						local day = os.date("%Y-%m-%d", math.floor(at / 1000)) --[[@as string]]
						for _, b in ipairs({ agg.total, project, bucket(agg.days, day), bucket(agg.models, ref) }) do
							add(b, u, cost, subscription)
						end
					end
				end
			end
		end
	end

	-- the index learns of sub-agent sessions and other processes' writes only when reconciled
	-- (stat-only for unchanged files), as the session plugin does before listing children; a
	-- failed reconcile leaves the index as it is, and index_read still answers
	local ok, err = pcall(mare.store.index_reconcile)
	if not ok then
		mare.log("warn", "session index not reconciled: " .. tostring(err))
	end
	-- one snapshot of every row: paging would skip a session that moves up while we read
	local rows = mare.store.index_read({ scope = opts.project and "project" or "all", archived = "any", kind = "any" })
	for _, row in ipairs(rows) do
		scan(row)
	end
	return agg
end

return M
