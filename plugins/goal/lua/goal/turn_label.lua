-- Goal-driven prompts are shown as a short "Goal turn N: objective" notification line.
return function(ctx, store)
	local function truncate_summary(text, max_width)
		if utf8.len(text) then
			return mare.text.trunc_width(text, max_width)
		end
		if #text <= max_width then
			return text
		end
		return mare.text.cut(text, math.max(0, max_width - 3)) .. "..."
	end
	local function turn_display_summary(g)
		local round = (g and tonumber(g.audit_rounds) or 0) + 1
		local obj = g and type(g.objective) == "string" and (g.objective:gsub("%s+", " "):match("^%s*(.-)%s*$") or "")
			or ""
		obj = truncate_summary(obj, 80)
		return obj ~= "" and ("Goal turn %d: %s"):format(round, obj) or ("Goal turn %d"):format(round)
	end
	ctx:on("input/transform", function(msg, ev)
		if type(msg) == "table" and msg.source == "goal" and msg.notification ~= true then
			local out = {}
			for k, v in pairs(msg) do
				out[k] = v
			end
			out.notification = true
			out.display_text = turn_display_summary(store.get())
			if type(ev) == "table" and type(ev.next) == "function" then
				return ev.next(out)
			end
			return out
		end
		if type(ev) == "table" and type(ev.next) == "function" then
			return ev.next(msg)
		end
		return msg
	end)
end
