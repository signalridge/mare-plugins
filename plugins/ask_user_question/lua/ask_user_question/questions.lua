local M = {}
M.validate = require("ask_user_question.validate").validate
local editor = require("ask_user_question.editor")

local function empty(status, message)
	return { status = status, answers = mare.json.array({}), message = message }
end

local function build_review_tab(qs, drafts)
	---@type mare.SelectItem[]
	local rows = {}
	local missing, skipped, first_unanswered = 0, 0, nil
	for i, q in ipairs(qs) do
		local d = drafts[i]
		if not d.status then
			missing = missing + 1
			if not first_unanswered then
				first_unanswered = i
			end
		elseif d.status == "skipped" then
			skipped = skipped + 1
		end
		local labels = {}
		for n, o in ipairs(q.options) do
			if d.selected[n] then
				labels[#labels + 1] = o.label
			end
		end
		if d.custom then
			labels[#labels + 1] = d.custom
		end
		rows[i] = {
			label = q.header .. " — " .. (d.status or "unanswered"),
			detail = table.concat(labels, "; "),
			preview = mare.ui.Code(q.question),
		}
	end
	rows[#qs + 1] = {
		label = "Submit answers",
		disabled = missing > 0,
		detail = missing > 0 and "Answer or explicitly skip every question." or nil,
	}
	rows[#qs + 2] = { label = "Dismiss questions" }
	return { name = "Review", items = rows, selected = first_unanswered or (#qs + 1) }, missing, skipped
end

function M.ask(qs, cancel, restored, save)
	cancel = cancel or mare.task.token()
	if mare.mode == "child" then
		return empty("unavailable", "Nobody can answer in this child agent. Report the question to the parent agent.")
	end
	if not mare.ui.can_respond() then
		return empty("unavailable", "Nobody can answer: no interactive responder is available.")
	end
	local drafts = restored and restored.drafts or {}
	local cursors = {}
	for i in ipairs(qs) do
		drafts[i] = drafts[i] or { selected = {} }
	end
	local position = restored and restored.position or 1
	local reviewing = false
	local has_multi = false
	for _, q in ipairs(qs) do
		if q.multi_select then
			has_multi = true
			break
		end
	end
	local select_keys = has_multi and { { key = " ", label = "toggle" } } or nil
	local function changed()
		if save then
			save({ drafts = drafts, position = position })
		end
	end
	while true do
		if cancel:is_cancelled() then
			return empty("cancelled", "The question call was cancelled; no answers were submitted.")
		end
		if not mare.ui.can_respond() then
			return empty("disconnected", "The interactive responder disconnected; no answers were submitted.")
		end
		local compact = editor.is_compact()
		local active_q = qs[position]
		local move_q_to_body = compact and active_q ~= nil and active_q.multi_select == true
		local built_tabs = {}
		---@type {name: string, items: mare.SelectItem[], selected?: integer}[]
		local select_tabs = {}
		for i, q in ipairs(qs) do
			local built =
				editor.build_tab(q, drafts[i], cursors[i], compact and q.multi_select == true and i == position)
			built_tabs[i] = built
			select_tabs[i] = { name = built.name, items = built.items, selected = built.selected }
		end
		local review_tab, missing, skipped = build_review_tab(qs, drafts)
		select_tabs[#qs + 1] = review_tab
		local body = nil
		if move_q_to_body then
			body = active_q.question
		elseif not compact then
			body = #qs > 1 and "Switch tabs with ←/→, Tab, or [ / ]; submit on Review."
				or "Switch to Review with Tab or → to review or submit."
		end
		local index, tab_or_reason, key = mare.ui.select({
			title = ("Questions (%d)"):format(#qs),
			body = body,
			tabs = select_tabs,
			tab = position,
			keys = select_keys,
			cancel = cancel,
		})
		if cancel:is_cancelled() then
			return empty("cancelled", "The question call was cancelled; no answers were submitted.")
		end
		if not index then
			local reason = tab_or_reason
			if reason == "cancelled" then
				reason = mare.ui.can_respond() and "dismissed" or "disconnected"
			end
			return empty(
				reason or (mare.ui.can_respond() and "dismissed" or "disconnected"),
				"No answers were submitted."
			)
		end
		local active_tab = type(tab_or_reason) == "number" and tab_or_reason or position
		if
			type(index) ~= "number"
			or index % 1 ~= 0
			or active_tab % 1 ~= 0
			or active_tab < 1
			or active_tab > #select_tabs
		then
			return empty("invalid_ui_answer", "The UI returned an invalid answer.")
		end
		if active_tab <= #qs then
			if active_tab ~= position then
				reviewing = false
			end
			local tab_spec = built_tabs[active_tab]
			local row = tab_spec.items[index]
			local action = tab_spec.actions[index]
			if not row or row.disabled or row.header or not action then
				return empty("invalid_ui_answer", "The UI returned an invalid answer.")
			end
			cursors[active_tab] = index
			local outcome = editor.apply_action(qs[active_tab], drafts[active_tab], action, cancel, changed, key)
			if outcome == "next" then
				position = reviewing and (#qs + 1) or math.min(#qs + 1, active_tab + 1)
				reviewing = false
				changed()
			elseif outcome == "stay" then
				position = active_tab
				changed()
			else
				return empty(
					outcome,
					outcome == "dismissed" and "The user dismissed the questions; no answers were submitted."
						or "No answers were submitted: " .. outcome
				)
			end
		elseif key == " " then
			position = active_tab
		else
			local rows = review_tab.items
			if index < 1 or index > #rows or rows[index].disabled then
				return empty("invalid_ui_answer", "The UI returned an invalid answer.")
			elseif index <= #qs then
				position = index
				reviewing = true
				changed()
			elseif index == #qs + 2 then
				return empty("dismissed", "The user dismissed the questions; no answers were submitted.")
			elseif index == #qs + 1 and missing == 0 then
				position = #qs + 1
				local confirmed = true
				if skipped > 0 then
					local choice, skip_tab_or_reason = mare.ui.select({
						title = "Submit with skipped questions?",
						body = ("%d question(s) were explicitly skipped."):format(skipped),
						items = { "Return to review", "Submit answers" },
						cancel = cancel,
					})
					if cancel:is_cancelled() then
						return empty("cancelled", "The question call was cancelled; no answers were submitted.")
					end
					local reason = (choice == nil) and skip_tab_or_reason or nil
					if reason and reason ~= "cancelled" then
						return empty(reason, "No answers were submitted.")
					end
					if choice == nil and not mare.ui.can_respond() then
						return empty(
							"disconnected",
							"The interactive responder disconnected; no answers were submitted."
						)
					end
					if choice ~= nil and choice ~= 1 and choice ~= 2 then
						return empty("invalid_ui_answer", "The UI returned an invalid confirmation.")
					end
					confirmed = choice == 2
				end
				if confirmed then
					local answers = mare.json.array({})
					for i, q in ipairs(qs) do
						local selected = mare.json.array({})
						for n, o in ipairs(q.options) do
							if drafts[i].selected[n] then
								selected[#selected + 1] = o.label
							end
						end
						answers[#answers + 1] = { id = q.id, selected = selected, custom = drafts[i].custom }
					end
					return { status = "answered", answers = answers }
				end
			else
				return empty("invalid_ui_answer", "The UI returned an invalid answer.")
			end
		end
	end
end
return M
