local M = {}

local function text_width(s)
	return mare.text.width(s)
end

local function ui_dims()
	local w = mare.ui.width()
	local h = mare.ui.height()
	return (type(w) == "number" and w > 0) and w or nil, (type(h) == "number" and h > 0) and h or nil
end

function M.is_compact()
	local w, h = ui_dims()
	return (h ~= nil and h <= 18) or (w ~= nil and w <= 68)
end

-- Split one word wider than `max_w` (unspaced CJK, long tokens) into chunks that fit.
local function split_wide(word, max_w)
	if text_width(word) <= max_w then
		return { word }
	end
	local chunks, cur, cur_w = {}, {}, 0
	for _, cp in utf8.codes(word) do
		local ch = utf8.char(cp)
		local ch_w = text_width(ch)
		if cur_w > 0 and cur_w + ch_w > max_w then
			chunks[#chunks + 1] = table.concat(cur)
			cur, cur_w = {}, 0
		end
		cur[#cur + 1] = ch
		cur_w = cur_w + ch_w
	end
	if #cur > 0 then
		chunks[#chunks + 1] = table.concat(cur)
	end
	return chunks
end

local function question_lines(question)
	if type(question) ~= "string" or question == "" then
		return nil
	end
	local w = ui_dims()
	local max_w = w and math.min(64, math.max(24, w - 8)) or 64
	local lines = {}
	for para in (question .. "\n"):gmatch("(.-)\n") do
		if para == "" then
			lines[#lines + 1] = mare.ui.Line("")
		else
			local cur = ""
			for long_word in para:gmatch("%S+") do
				for _, word in ipairs(utf8.len(long_word) and split_wide(long_word, max_w) or { long_word }) do
					local cand = cur == "" and word or (cur .. " " .. word)
					if cur ~= "" and text_width(cand) > max_w then
						lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(cur):hl("MareTitle") })
						cur = word
					else
						cur = cand
					end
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
function M.build_tab(q, draft, saved_cursor, omit_header)
	---@type mare.SelectItem[]
	local rows = {}
	local actions = {}
	local function row(item, action)
		rows[#rows + 1] = item
		actions[#rows] = action
	end
	local w, h = ui_dims()
	local compact_h = h ~= nil and h <= 18
	local narrow_w = w ~= nil and w <= 68
	local default_cursor
	if not omit_header and type(q.question) == "string" and q.question ~= "" then
		row({ label = q.question, header = true, lines = question_lines(q.question) }, nil)
	end
	for i, o in ipairs(q.options) do
		local idx = #rows + 1
		if not default_cursor or o.recommended then
			default_cursor = idx
		end
		local prefix
		if q.multi_select then
			prefix = draft.selected[i] and "[x] " or "[ ] "
		else
			prefix = draft.selected[i] and "● " or ""
		end
		row({
			label = prefix .. o.label .. (o.recommended and " ★ Recommended" or ""),
			detail = o.description,
			preview = o.preview and mare.ui.Code(o.preview) or nil,
		}, { kind = "option", index = i })
	end
	local has_answer = next(draft.selected) ~= nil or draft.custom ~= nil
	if compact_h and q.multi_select and has_answer then
		row({ label = draft.custom and "Edit notes" or "Other / notes", detail = draft.custom }, { kind = "notes" })
		row({ label = "Done" }, { kind = "done" })
	else
		row({ label = narrow_w and "Other" or "Other — write an answer", detail = draft.custom }, { kind = "other" })
		row({
			label = draft.custom and "Edit notes" or "Add notes",
			detail = narrow_w and nil or "Include details alongside a selected option.",
		}, { kind = "notes" })
		if not compact_h then
			row({ label = "Done", disabled = not has_answer }, { kind = "done" })
		end
	end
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
function M.apply_action(q, draft, action, cancel, changed, key)
	if key == " " then
		if q.multi_select and action.kind == "option" then
			draft.selected[action.index] = not draft.selected[action.index] or nil
			draft.status = (next(draft.selected) or draft.custom) and "answered" or nil
			changed()
		end
		return "stay"
	end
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
		local value, err, edited = require("ask_user_question.text").edit(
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
		if not edited then
			-- Esc / "Keep text": keep the selection and stay on this question
			return "stay"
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
