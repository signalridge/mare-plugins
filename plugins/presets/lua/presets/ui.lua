local D = require("presets.definition")

local LIVE_NOTE =
	"Prompt/tools: live session only. Model selection uses ordinary /model saved/recent behavior; clear does not restore it. Tool declarations are constrained; permissions apply independently."

local function reject_notice(msg)
	mare.ui.notify(msg, "error")
	return { status = "rejected", reason = msg }
end

local function reject_status(reason, status)
	return nil, { status = status or "rejected", reason = reason }
end

return function(ctx, rt)
	local dialog_token = nil
	rt.set_on_dispose(function()
		if dialog_token then
			dialog_token:cancel()
		end
	end)

	local function show_long_view(title, lines, plain_fallback, level)
		if
			mare
			and mare.mode ~= "rpc"
			and mare.mode ~= "acp"
			and mare.ui
			and type(mare.ui.connected) == "function"
			and mare.ui.connected()
			and type(mare.ui.overlay) == "function"
			and type(mare.ui.Lines) == "function"
			and type(mare.ui.Paragraph) == "function"
		then
			local nodes = {}
			for _, line in ipairs(lines) do
				if line == "" and type(mare.ui.Gap) == "function" then
					nodes[#nodes + 1] = mare.ui.Gap(1)
				else
					nodes[#nodes + 1] = mare.ui.Paragraph(line)
				end
			end
			if pcall(mare.ui.overlay, title, mare.ui.Lines(nodes)) then
				return
			end
		end
		mare.ui.notify(plain_fallback, level or "info")
	end

	local function inspect_preset(inspected)
		local def = rt.read(inspected)
		if def then
			local detail_lines = D.format_definition_lines(def, rt.is_default(inspected), rt.staged_id() == inspected)
			local header = def.name .. " [" .. inspected .. "]"
			local all_lines = { header }
			if def.description and def.description ~= "" then
				all_lines[#all_lines + 1] = def.description
			end
			all_lines[#all_lines + 1] = ""
			for _, line in ipairs(detail_lines) do
				all_lines[#all_lines + 1] = line
			end
			local body = table.concat(detail_lines, "\n")
			show_long_view(header, all_lines, header .. "\n" .. (def.description or "") .. "\n" .. body, "info")
			return
		end
		if rt.broken_lines[inspected] then
			local header = inspected .. " [broken]"
			local all_lines = { header, "" }
			for _, line in ipairs(rt.broken_lines[inspected]) do
				all_lines[#all_lines + 1] = line
			end
			show_long_view(
				header,
				all_lines,
				header .. "\n" .. table.concat(rt.broken_lines[inspected], "\n"),
				"warning"
			)
			return
		end
		return reject_notice("Unknown preset: " .. inspected)
	end

	local function run_target_cmd(arg, getter, setter, label, set_label)
		if not arg then
			mare.ui.notify(label .. (getter() or "none"), "info")
			return
		end
		local ok, err = setter(arg ~= "clear" and arg or nil)
		if not ok then
			return reject_notice(err)
		end
		mare.ui.notify((set_label or label) .. (getter() or "none"), "info")
	end

	local function pick_preset()
		if not (mare.ui.connected and mare.ui.connected()) then
			return reject_status("Preset picker requires a UI; use /preset list or /preset <id>")
		end
		local rows, items, selected, expected, versions = rt.list(), {}, 1, rt.generation(), {}
		for index, row in ipairs(rows) do
			local definition = row.definition
			versions[row.id] = definition and mare.json.encode(definition)
			if row.current then
				selected = index
			end
			items[index] = {
				id = row.id,
				label = row.name .. D.format_badges(row),
				detail = row.broken and ("Broken: " .. row.broken) or row.description,
				disabled = row.broken ~= nil,
				preview = definition and mare.ui.Lines(D.format_definition_lines(definition, row.default, row.staged))
					or (rt.broken_lines[row.id] and mare.ui.Lines(rt.broken_lines[row.id]) or nil),
			}
		end
		local token = mare.task.token()
		if dialog_token then
			dialog_token:cancel()
		end
		dialog_token = token
		local picked, tab_or_reason = mare.ui.select({
			title = "Presets",
			items = items,
			selected = selected,
			cancel = token,
			body = "Choose a preset. Esc leaves the current selection unchanged.",
		})
		if dialog_token ~= token then
			return reject_status("Preset dialog was replaced", "cancelled")
		end
		dialog_token = nil
		rt.sync()
		if not picked then
			local reason = tab_or_reason
			return reject_status(
				reason or "Preset selection cancelled",
				(reason == "unavailable" or reason == "disconnected") and "rejected" or "cancelled"
			)
		end
		local row = rows[picked]
		local latest = row and rt.read(row.id)
		if rt.generation() ~= expected or not row or not latest or mare.json.encode(latest) ~= versions[row.id] then
			return reject_status("Session or preset changed while choosing")
		end
		return row.id
	end

	ctx.commands:register("preset", {
		description = "Apply model selection, prompt and tool declaration preferences",
		args = "[id|clear|list|inspect id|default [id|clear]|stage [id|clear]|help [id]]",
		availability = "idle",
		run = function(args)
			rt.sync()
			local id = args:match("^%s*(.-)%s*$")
			if id == "help" then
				mare.ui.notify(
					"Usage: /preset [id|clear|list|inspect <id>|default [id|clear]|stage [id|clear]|help [id]]\n"
						.. LIVE_NOTE,
					"info"
				)
				return
			end
			local target_id = id:match("^help%s+(.+)$") or id:match("^inspect%s+(.+)$")
			if target_id then
				return inspect_preset(target_id)
			end
			if id == "default" or id:match("^default%s+") then
				return run_target_cmd(
					id:match("^default%s+(.+)$"),
					rt.effective_default,
					rt.set_default,
					"Default preset: "
				)
			end
			if id == "stage" or id:match("^stage%s+") then
				return run_target_cmd(
					id:match("^stage%s+(.+)$"),
					rt.staged_id,
					rt.stage_preset,
					"Staged preset: ",
					"Staged preset for next session: "
				)
			end
			local list_mode = false
			if id == "" then
				local picked, err_res = pick_preset()
				if not picked then
					return err_res
				end
				id = picked
			elseif id == "list" then
				list_mode = true
				id = ""
			end
			if id ~= "" then
				local ok, err = rt.apply(id)
				if not ok then
					return reject_notice(err)
				end
			end
			if not list_mode then
				mare.ui.notify(
					("Preset: %s. Prompt/tools are live session only; /preset list for all presets."):format(
						rt.active() or "none"
					),
					"info"
				)
				return
			end
			local ids = {}
			for _, row in ipairs(rt.list()) do
				local tail = row.broken and (" — broken: " .. row.broken)
					or (row.description and " — " .. row.description or "")
				ids[#ids + 1] = ("%s [%s]%s%s"):format(row.name, row.id, D.format_badges(row), tail)
			end
			local overlay_lines = { "Active: " .. (rt.active() or "none"), LIVE_NOTE, "" }
			for _, entry in ipairs(ids) do
				overlay_lines[#overlay_lines + 1] = entry
			end
			show_long_view(
				"Presets",
				overlay_lines,
				("Preset: %s. %s\n%s"):format(rt.active() or "none", LIVE_NOTE, table.concat(ids, "\n")),
				"info"
			)
		end,
	})
end
