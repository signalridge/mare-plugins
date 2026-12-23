-- `/memories`: the user's view of saved notes. A picker grouped by scope, where Enter asks to
-- forget the highlighted note; `/memories forget <id>` deletes without a dialog. Without an
-- interactive UI (print, RPC/ACP without a responder) it returns the list as text.
local store = require("memory.store")

local USAGE = "Usage: /memories, or /memories forget <id>"

local function groups()
	local out, errors = {}, {}
	for _, scope in ipairs(store.SCOPES) do
		local entries, err = store.read(scope)
		if entries then
			local title = scope == "project" and ("project (%s)"):format(mare.ui.display_path(store.project_root()))
				or "user"
			local rows = {}
			for i = #entries, 1, -1 do
				rows[#rows + 1] =
					{ id = entries[i].id, scope = scope, text = entries[i].text, at = entries[i].created_at }
			end
			out[#out + 1] = { title = title, rows = rows }
		else
			errors[#errors + 1] = err.message
		end
	end
	return out, errors
end

local function as_text(list, errors)
	local lines = {}
	for _, group in ipairs(list) do
		lines[#lines + 1] = ("Memories, %s:"):format(group.title)
		if #group.rows == 0 then
			lines[#lines + 1] = "  (none)"
		end
		for _, row in ipairs(group.rows) do
			lines[#lines + 1] = ("- [%s] %s (%s)"):format(row.id, row.text, row.at)
		end
	end
	for _, msg in ipairs(errors) do
		lines[#lines + 1] = "! " .. msg
	end
	lines[#lines + 1] = "Use /memories forget <id> to delete one."
	return table.concat(lines, "\n")
end

local function forget(ctx, id)
	local removed, err = store.forget(id)
	if not removed then
		---@cast err -nil
		ctx.ui:notify("Not forgotten: " .. err.message, "error")
		return false, err.message
	end
	local msg = ("Forgot %s note [%s]: %s"):format(removed.scope, removed.id, removed.text)
	ctx.ui:notify(msg, "success")
	return msg
end

return function(ctx)
	ctx.commands:register("memories", {
		description = "Review saved memory notes and forget one",
		args = "[forget <id>]",
		run = function(raw)
			local word, rest = (raw or ""):match("^%s*(%S*)%s*(.-)%s*$")
			if word == "forget" and rest ~= "" then
				return forget(ctx, rest)
			elseif word ~= "" then
				ctx.ui:notify(USAGE, "warning")
				return false, USAGE
			end
			local list, errors = groups()
			if not mare.ui.can_respond() then
				return as_text(list, errors)
			end
			for _, msg in ipairs(errors) do
				ctx.ui:notify(msg, "error")
			end
			local items, rows = {}, {}
			for _, group in ipairs(list) do
				if #group.rows > 0 then
					items[#items + 1] = { label = group.title, header = true }
					for _, row in ipairs(group.rows) do
						items[#items + 1] = { label = ("[%s] %s"):format(row.id, row.text), detail = row.at }
						rows[#items] = row
					end
				end
			end
			if #items == 0 then
				ctx.ui:notify("No saved memory notes.", "info")
				return "No saved memory notes."
			end
			local index = ctx.ui:select({ title = "Memories · Enter forgets a note", items = items })
			local row = index and rows[index]
			if not row then
				return
			end
			if ctx.ui:confirm(("Forget this %s note?\n\n%s"):format(row.scope, row.text), false) then
				return forget(ctx, row.id)
			end
		end,
	})
end
