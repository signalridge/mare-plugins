local M = {}

local function now_ms()
	return mare and mare.task and mare.task.now and math.floor(mare.task.now()) or 0
end

local function dur(ms)
	local s = math.max(0, math.floor((ms or 0) / 1000))
	if s < 60 then
		return s .. "s"
	elseif s < 3600 then
		return ("%dm%02ds"):format(s // 60, s % 60)
	end
	return ("%dh%02dm"):format(s // 3600, (s % 3600) // 60)
end

local function status_mark(task)
	if task.status == "completed" then
		return "✓", "MareSuccess", "completed"
	elseif task.status == "cancelled" then
		return "⊘", "MareDim", "cancelled"
	elseif task.status == "in_progress" then
		if task.lease_stale then
			return "!", "MareWarning", "stale lease"
		end
		return "●", "MareAccent", "in_progress"
	elseif task.blocked then
		return "⏸", "MareWarning", "blocked"
	end
	return "○", "MareMuted", "ready"
end

function M.preview_node(task, now)
	now = now or now_ms()
	local sym, hl, word = status_mark(task)
	local function row(k, v)
		return mare.ui.Line({
			mare.ui.Span(("%-11s"):format(k)):hl("MareDim"),
			mare.ui.Span(tostring(v)),
		})
	end
	---@type mare.Node[]
	local out = {
		mare.ui.Line({
			mare.ui.Span(sym .. " " .. task.id .. " · " .. task.title):hl("MareTitle"),
			mare.ui.Span("  " .. word):hl(hl),
		}),
		row("priority", task.priority),
		row("revision", task.revision),
	}
	if task.owner then
		local lease_text = ""
		if task.lease_expires_at_ms then
			local rem = task.lease_expires_at_ms - now
			lease_text = rem > 0 and (" (" .. dur(rem) .. " left)") or " (expired)"
		end
		out[#out + 1] = row("owner", task.owner .. lease_text)
	end
	if #(task.blocked_by or {}) > 0 then
		out[#out + 1] = row("blocked_by", table.concat(task.blocked_by, ", "))
	end
	if #(task.unresolved_blockers or {}) > 0 then
		out[#out + 1] = row("waiting_on", table.concat(task.unresolved_blockers, ", "))
	end
	if #(task.blocks or {}) > 0 then
		out[#out + 1] = row("blocks", table.concat(task.blocks, ", "))
	end
	if task.description and task.description ~= "" then
		out[#out + 1] = mare.ui.Gap(1)
		out[#out + 1] = mare.ui.Paragraph(task.description)
	end
	if task.result and task.result ~= "" then
		out[#out + 1] = mare.ui.Gap(1)
		out[#out + 1] = mare.ui.Line({ mare.ui.Span("Result:"):hl("MareSuccess") })
		out[#out + 1] = mare.ui.Paragraph(task.result)
	end
	if #(task.notes or {}) > 0 then
		out[#out + 1] = mare.ui.Gap(1)
		out[#out + 1] = mare.ui.Line({ mare.ui.Span("Notes:"):hl("MareDim") })
		for _, n in ipairs(task.notes) do
			out[#out + 1] = mare.ui.Line({
				mare.ui.Span(("  [%s] "):format(tostring(n.author or "?"))):hl("MareDim"),
				mare.ui.Span(tostring(n.text or "")),
			})
		end
	end
	return mare.ui.Lines(out)
end

local function make_items(tasks, filter_fn, now)
	local items = {}
	local mapped = {}
	for _, t in ipairs(tasks) do
		if filter_fn(t) then
			local sym, hl, word = status_mark(t)
			local owner_str = t.owner and (" · @" .. t.owner) or ""
			local blk_str = #(t.unresolved_blockers or {}) > 0
					and (" · waiting: " .. table.concat(t.unresolved_blockers, ","))
				or ""
			items[#items + 1] = {
				id = t.id,
				label = ("%s %s  %s"):format(sym, t.id, t.title),
				detail = ("%s · %s%s%s"):format(word, t.priority, owner_str, blk_str),
				lines = {
					mare.ui.Line({
						mare.ui.Span(sym .. " "):hl(hl),
						mare.ui.Span(t.id .. " "):hl("MareDim"),
						mare.ui.Span(mare.text.trunc_width(t.title, 48)),
						mare.ui.Span("  " .. word .. owner_str .. blk_str):hl(hl),
					}),
				},
			}
			mapped[#items] = t
		end
	end
	return items, mapped
end

local function index_tasks(snap)
	local by_id = {}
	for _, lt in ipairs(snap and snap.tasks or {}) do
		by_id[lt.id] = lt
	end
	return by_id
end

function M.build_inspector(store)
	local has_stamp = type(store.snapshot_stamp) == "function"
	local function load_from_list()
		local next_snap, next_mem, next_disk, sync_known = store.list()
		if not has_stamp then
			return next_snap, nil, nil
		end
		if sync_known then
			return next_snap, next_mem, next_disk
		end
		local fb_mem, fb_disk = store.snapshot_stamp()
		return next_snap, fb_mem, fb_disk
	end
	local snap, loaded_mem_stamp, loaded_disk_stamp = load_from_list()
	local now = now_ms()
	local by_id = index_tasks(snap)
	local tabs_def = {
		{
			name = "All",
			fn = function()
				return true
			end,
		},
		{
			name = "Ready",
			fn = function(t)
				return t.ready
			end,
		},
		{
			name = "Active",
			fn = function(t)
				return t.status == "in_progress"
			end,
		},
		{
			name = "Blocked",
			fn = function(t)
				return t.blocked
			end,
		},
		{
			name = "Done",
			fn = function(t)
				return t.status == "completed" or t.status == "cancelled"
			end,
		},
	}
	local tabs, maps = {}, {}
	for i, td in ipairs(tabs_def) do
		local items, mapped = make_items(snap.tasks, td.fn, now)
		tabs[i] = { name = td.name, items = items, selected = 1 }
		maps[i] = mapped
	end
	local c = snap.counts
	local right = ("%d active · %d ready · %d blocked · %d done"):format(
		c.in_progress,
		c.ready,
		c.blocked,
		c.completed
	)
	return {
		title = "Team Board",
		title_right = right,
		tabs = tabs,
		on_highlight = function(i, tab)
			local item = tabs[tab or 1] and tabs[tab or 1].items and tabs[tab or 1].items[i]
			if not item then
				return nil
			end
			local cur_now = now_ms()
			local lt
			if has_stamp then
				local cur_mem, cur_disk = store.snapshot_stamp()
				local cached_task = by_id[item.id]
				local lease_crossed = cached_task ~= nil
					and cached_task.status == "in_progress"
					and cached_task.owner ~= nil
					and cached_task.lease_expires_at_ms ~= nil
					and ((cur_now >= cached_task.lease_expires_at_ms) ~= (cached_task.lease_stale == true))
				if cur_disk ~= loaded_disk_stamp then
					snap, loaded_mem_stamp, loaded_disk_stamp = load_from_list()
					by_id = index_tasks(snap)
				elseif cur_mem ~= loaded_mem_stamp or lease_crossed then
					if store.cached_snapshot then
						local next_snap, next_mem = store.cached_snapshot()
						snap = next_snap
						loaded_mem_stamp = next_mem ~= nil and next_mem or cur_mem
					else
						snap, loaded_mem_stamp, loaded_disk_stamp = load_from_list()
					end
					by_id = index_tasks(snap)
				end
				lt = by_id[item.id]
			else
				local live_snap = store.list()
				for _, task in ipairs(live_snap.tasks) do
					if task.id == item.id then
						lt = task
						break
					end
				end
			end
			if lt then
				return M.preview_node(lt, cur_now)
			end
			return mare.ui.Line({
				mare.ui.Span(("Task %s is no longer on the board."):format(tostring(item.id))):hl("MareDim"),
			})
		end,
	},
		snap
end

function M.open_inspector(store)
	local spec = M.build_inspector(store)
	if not (mare and mare.ui and type(mare.ui.select) == "function") then
		return
	end
	-- Read-only inspector: displays tasks and previews, ignores selection.
	mare.ui.select(spec)
end

function M.widget_node(store, width, show_widget)
	if not show_widget then
		return nil
	end
	local snap = store.cached_snapshot and store.cached_snapshot() or store.list()
	local c = snap.counts
	if c.total == 0 then
		return nil
	end
	local summary = ("Team: %d active · %d ready · %d blocked · %d/%d done"):format(
		c.in_progress,
		c.ready,
		c.blocked,
		c.completed,
		c.total
	)
	return mare.ui.Line({
		mare.ui.Span("  " .. mare.text.trunc_width(summary, math.max(10, (width or 80) - 10))):hl("MareAccent"),
		mare.ui.Span("  /team"):hl("MareDim"),
	})
end

function M.context_text(store)
	local snap = store.cached_snapshot and store.cached_snapshot({ include_completed = false })
		or store.list({ include_completed = false })
	if #snap.tasks == 0 then
		return nil
	end
	local compact = {}
	for _, t in ipairs(snap.tasks) do
		compact[#compact + 1] = {
			id = t.id,
			title = t.title,
			status = t.status,
			ready = t.ready,
			owner = t.owner,
			unresolved_blockers = t.unresolved_blockers,
			revision = t.revision,
		}
	end
	return "Shared team task board (active/pending tasks):\n" .. mare.json.encode(compact)
end

local function extract_result_data(res)
	if type(res) ~= "table" then
		return nil
	end
	if type(res.details) == "table" then
		return res.details
	end
	local text
	if type(res.content) == "string" then
		text = res.content
	elseif type(res.content) == "table" then
		local parts = {}
		for _, block in ipairs(res.content) do
			if type(block) == "table" and type(block.text) == "string" then
				parts[#parts + 1] = block.text
			end
		end
		text = table.concat(parts, "\n")
	end
	if type(text) == "string" and text ~= "" and mare and mare.json and type(mare.json.decode) == "function" then
		local ok, decoded = pcall(mare.json.decode, text)
		if ok and type(decoded) == "table" then
			return decoded
		end
	end
	return nil
end

local function render_task_line(task)
	local sym, hl, word = status_mark(task)
	local parts = {
		mare.ui.Span(sym .. " "):hl(hl),
		mare.ui.Span(tostring(task.id or "?") .. " "):hl("MareDim"),
		mare.ui.Span(tostring(task.title or "")),
		mare.ui.Span(" · " .. word):hl(hl),
	}
	if type(task.priority) == "string" and task.priority ~= "" then
		parts[#parts + 1] = mare.ui.Span(" · " .. task.priority):hl("MareMuted")
	end
	if type(task.owner) == "string" and task.owner ~= "" then
		parts[#parts + 1] = mare.ui.Span(" · @" .. task.owner):hl("MareAccent")
	end
	if type(task.unresolved_blockers) == "table" and #task.unresolved_blockers > 0 then
		parts[#parts + 1] =
			mare.ui.Span(" · waiting: " .. table.concat(task.unresolved_blockers, ", ")):hl("MareWarning")
	end
	return mare.ui.Line(parts)
end

local ACTION_LABELS = {
	create = "TeamCreate",
	claim = "TeamClaim",
	update = "TeamUpdate",
	complete = "TeamComplete",
	list = "TeamList",
}

--- Format team_* tool results for transcript display instead of raw JSON.
function M.render_tool(action, args, res, expanded)
	if res and res.is_error then
		return nil
	end
	if type(mare) ~= "table" or type(mare.ui) ~= "table" or type(mare.ui.Span) ~= "function" then
		return nil
	end
	if not res then
		local label = ACTION_LABELS[action] or "Team"
		if type(args) == "table" and (args.title or args.id) then
			label = label .. "(" .. tostring(args.title or args.id) .. ")"
		end
		return mare.ui.Line({ mare.ui.Span(label .. "…"):hl("MareMuted") })
	end
	local data = extract_result_data(res)
	if not data then
		return nil
	end
	if action == "list" then
		local c = type(data.counts) == "table" and data.counts or {}
		local summary = ("Team: %d total · %d active · %d ready · %d blocked · %d done"):format(
			tonumber(c.total) or #(data.tasks or {}),
			tonumber(c.in_progress) or 0,
			tonumber(c.ready) or 0,
			tonumber(c.blocked) or 0,
			tonumber(c.completed) or 0
		)
		local nodes = { mare.ui.Line({ mare.ui.Span(summary):hl("MareToolResult") }) }
		local tasks = type(data.tasks) == "table" and data.tasks or {}
		local limit = expanded and #tasks or math.min(#tasks, 5)
		for i = 1, limit do
			nodes[#nodes + 1] = render_task_line(tasks[i])
		end
		if not expanded and #tasks > limit then
			nodes[#nodes + 1] = mare.ui.Line({
				mare.ui
					.Span(("… %d more task%s"):format(#tasks - limit, #tasks - limit == 1 and "" or "s"))
					:hl("MareDim"),
			})
		end
		return mare.ui.Lines(nodes)
	end
	local task = action == "complete" and (type(data.task) == "table" and data.task or data) or data
	---@type mare.Node[]
	local nodes = { render_task_line(task) }
	if action == "complete" and type(data.unblocked) == "table" and #data.unblocked > 0 then
		nodes[#nodes + 1] = mare.ui.Line({
			mare.ui.Span("Unblocked: " .. table.concat(data.unblocked, ", ")):hl("MareSuccess"),
		})
	end
	if expanded then
		if type(task.description) == "string" and task.description ~= "" then
			nodes[#nodes + 1] = mare.ui.Paragraph(task.description)
		end
		if type(task.result) == "string" and task.result ~= "" then
			nodes[#nodes + 1] = mare.ui.Line({ mare.ui.Span("Result: " .. task.result):hl("MareSuccess") })
		end
		if type(task.notes) == "table" and #task.notes > 0 then
			local last = task.notes[#task.notes]
			if type(last) == "table" and type(last.text) == "string" and last.text ~= "" then
				nodes[#nodes + 1] = mare.ui.Line({
					mare.ui.Span(("Note [%s]: %s"):format(tostring(last.author or "?"), last.text)):hl("MareDim"),
				})
			end
		end
	end
	return #nodes == 1 and nodes[1] or mare.ui.Lines(nodes)
end

return M
