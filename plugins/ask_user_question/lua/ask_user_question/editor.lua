local M = {}

local function text_width(s)
	if mare and mare.text and type(mare.text.width) == "function" then
		return mare.text.width(s)
	end
	return #s
end

local function question_lines(question)
	if
		type(question) ~= "string"
		or question == ""
		or type(mare) ~= "table"
		or type(mare.ui) ~= "table"
		or type(mare.ui.Line) ~= "function"
		or type(mare.ui.Span) ~= "function"
	then
		return nil
	end
	local max_w = 64
	local lines = {}
	for para in (question .. "\n"):gmatch("(.-)\n") do
		if para == "" then
			lines[#lines + 1] = mare.ui.Line("")
		else
			local cur = ""
			for word in para:gmatch("%S+") do
				local cand = cur == "" and word or (cur .. " " .. word)
				if cur ~= "" and text_width(cand) > max_w then
					lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(cur):hl("MareTitle") })
					cur = word
				else
					cur = cand
				end
			end
			if cur ~= "" then
				lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(cur):hl("MareTitle") })
			end
		end
	end
	return #lines > 0 and lines or nil
end

local function tab_label(q, draft)
	local prefix = draft.status == "answered" and "✓ " or (draft.status == "skipped" and "– " or "")
	return prefix .. q.header
end

--- Build a `mare.ui.select` tab entry and action lookup table for one question.
function M.build_tab(q, draft, saved_cursor)
	---@type mare.SelectItem[]
	local rows = {}
	local actions = {}
	local function row(item, action)
		rows[#rows + 1] = item
		actions[#rows] = action
	end
	local default_cursor
	if type(q.question) == "string" and q.question ~= "" then
		row({ label = q.question, header = true, lines = question_lines(q.question) }, nil)
	end
	for i, o in ipairs(q.options) do
		local idx = #rows + 1
		if not default_cursor or o.recommended then
			default_cursor = idx
		end
		row({
			label = (draft.selected[i] and "[x] " or "[ ] ") .. o.label .. (o.recommended and " ★ Recommended" or ""),
			detail = o.description,
			preview = o.preview and mare.ui.Code(o.preview) or nil,
		}, { kind = "option", index = i })
	end
	row({ label = "Other — write an answer", detail = draft.custom }, { kind = "other" })
	row({
		label = draft.custom and "Edit notes" or "Add notes",
		detail = "Include details alongside a selected option.",
	}, { kind = "notes" })
	row({ label = "Done", disabled = not next(draft.selected) and not draft.custom }, { kind = "done" })
	row({ label = "Skip this question" }, { kind = "skip" })
	row({ label = "Dismiss questions" }, { kind = "dismissed" })
	local cursor = (saved_cursor and actions[saved_cursor] and saved_cursor) or default_cursor or 1
	return {
		name = tab_label(q, draft),
		items = rows,
		selected = cursor,
		actions = actions,
	}
end

--- Apply a chosen row action on one question draft; returns `"next"`, `"stay"`, or terminal reason.
function M.apply_action(q, draft, action, cancel, changed)
	if action.kind == "option" then
		if q.multi_select then
			draft.selected[action.index] = not draft.selected[action.index] or nil
		else
			draft.selected = { [action.index] = true }
		end
		draft.status = (next(draft.selected) or draft.custom) and "answered" or nil
		changed()
		return q.multi_select and "stay" or "next"
	elseif action.kind == "other" or action.kind == "notes" then
		local value, err = require("ask_user_question.text").edit(
			q.header .. " — " .. (action.kind == "other" and "Other" or "Notes"),
			draft.custom,
			cancel
		)
		if cancel:is_cancelled() then
			return "cancelled"
		end
		if err then
			return err
		end
		if value and action.kind == "other" and not q.multi_select then
			draft.selected = {}
		end
		draft.custom = value
		draft.status = (next(draft.selected) or value) and "answered" or nil
		changed()
		if action.kind == "other" and value and not q.multi_select then
			return "next"
		end
		return "stay"
	elseif action.kind == "done" then
		if next(draft.selected) or draft.custom then
			draft.status = "answered"
			changed()
			return "next"
		end
		return "stay"
	elseif action.kind == "skip" then
		draft.selected = {}
		draft.custom = nil
		draft.status = "skipped"
		changed()
		return "next"
	end
	return action.kind
end

return M
