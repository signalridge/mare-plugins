-- Shapes the aggregate into the command's result (a JSON-shaped table for `commands.run`)
-- and draws it as an overlay in the layout of the preset `/usage`.
local M = {}

local MAX_DAYS_SHOWN = 30

local function k(n)
	return n >= 1000 and ("%.1fk"):format(n / 1000) or tostring(n)
end

--- The preset `/usage` cost wording for one bucket.
local function cost_text(b)
	local billed = b.requests - b.subscription_requests
	if b.subscription_requests > 0 and billed == 0 then
		return "subscription, not billed"
	end
	local s = (b.cost_unknown and b.cost == 0) and "unknown" or ("$%.4f"):format(b.cost)
	if b.cost_unknown and b.cost > 0 then
		s = s .. " (incomplete)"
	end
	if b.subscription_requests > 0 then
		s = s
			.. (" (+%d subscription request%s, not billed)"):format(
				b.subscription_requests,
				b.subscription_requests == 1 and "" or "s"
			)
	end
	return s
end

local function tokens_of(b)
	return {
		input = b.input,
		output = b.output,
		reasoning = b.reasoning,
		cache_read = b.cache_read,
		cache_write = b.cache_write,
		cache_write_1h = b.cache_write_1h,
	}
end

local function total_tokens(t)
	return t.input + t.output + t.cache_read + t.cache_write
end

--- `map` of buckets -> JSON array of `{ [key] = name, requests, tokens, cost, sessions? }`
local function list(map, key, less)
	local out = mare.json.array()
	for name, b in pairs(map) do
		out[#out + 1] = {
			[key] = name,
			sessions = b.sessions,
			requests = b.requests,
			tokens = tokens_of(b),
			cost = { usd = b.cost, incomplete = b.cost_unknown, text = cost_text(b) },
		}
	end
	table.sort(out, less)
	return out
end

local function by_cost(key)
	return function(a, b)
		if a.cost.usd ~= b.cost.usd then
			return a.cost.usd > b.cost.usd
		end
		local ta, tb = total_tokens(a.tokens), total_tokens(b.tokens)
		if ta ~= tb then
			return ta > tb
		end
		return a[key] < b[key]
	end
end

---@param agg table from `collect.run`
---@param label string the range, e.g. "last 7 days"
---@param scope "all"|"project"
function M.result(agg, label, scope)
	local t = agg.total
	return {
		range = { from_ms = agg.from_ms, to_ms = agg.to_ms, label = label },
		scope = scope,
		sessions = agg.sessions,
		requests = t.requests,
		subscription_requests = t.subscription_requests,
		tokens = tokens_of(t),
		cost = { usd = t.cost, incomplete = t.cost_unknown, text = cost_text(t) },
		days = list(agg.days, "date", function(a, b)
			return a.date > b.date
		end),
		projects = list(agg.projects, "root", by_cost("root")),
		models = list(agg.models, "ref", by_cost("ref")),
		skipped_sessions = mare.json.array(agg.skipped_sessions),
		skipped_entries = agg.skipped_entries,
	}
end

local function short_path(p)
	local home = mare.fs.home
	if home and home ~= "" and (p == home or p:sub(1, #home + 1) == home .. "/") then
		return "~" .. p:sub(#home + 1)
	end
	return p
end

local function heading(text)
	return ui.Line({ ui.Span(text):hl("MareHeading") })
end

local function row(name, v)
	return ui.Line({ ui.Span(("%-13s"):format(name)):hl("MareMuted"), ui.Span(tostring(v)) })
end

--- one line per item: label, requests, tokens, cost
local function table_lines(lines, items, label_of)
	local width = 0
	for _, it in ipairs(items) do
		width = math.max(width, #label_of(it))
	end
	for _, it in ipairs(items) do
		lines[#lines + 1] = ui.Line({
			ui.Span(("%-" .. width .. "s  "):format(label_of(it))):hl("MareMuted"),
			ui.Span(("%5d req  %8s tok  %s"):format(it.requests, k(total_tokens(it.tokens)), it.cost.text)),
		})
	end
end

---@param res table from `M.result`
---@param scope_label string "all projects" or the current project
function M.overlay(res, scope_label)
	---@type mare.Node[]
	local lines = {
		heading(("%s · %s"):format(res.range.label, scope_label)),
		row("sessions", res.sessions),
		row("requests", res.requests),
		row("input", k(res.tokens.input)),
		row(
			"output",
			k(res.tokens.output)
				.. (res.tokens.reasoning ~= nil and (" (%s reasoning)"):format(k(res.tokens.reasoning)) or "")
		),
		row("cache read", k(res.tokens.cache_read)),
		row("cache write", k(res.tokens.cache_write)),
		row("cost", res.cost.text),
	}
	if res.requests == 0 then
		lines[#lines + 1] = ui.Gap()
		lines[#lines + 1] = ui.Line({ ui.Span("no usage recorded in this range"):hl("MareDim") })
	else
		local days = {}
		-- only an all-history range is cut; a --days range lists every day it asked for
		local shown = res.range.from_ms and #res.days or math.min(#res.days, MAX_DAYS_SHOWN)
		for i = 1, shown do
			days[i] = res.days[i]
		end
		lines[#lines + 1] = ui.Gap()
		lines[#lines + 1] = heading("By day")
		table_lines(lines, days, function(it)
			return it.date
		end)
		if #res.days > #days then
			lines[#lines + 1] = ui.Line({ ui.Span(("+%d earlier days"):format(#res.days - #days)):hl("MareDim") })
		end
		lines[#lines + 1] = ui.Gap()
		lines[#lines + 1] = heading("By project")
		table_lines(lines, res.projects, function(it)
			return short_path(it.root)
		end)
		lines[#lines + 1] = ui.Gap()
		lines[#lines + 1] = heading("By model")
		table_lines(lines, res.models, function(it)
			return it.ref
		end)
	end
	if #res.skipped_sessions > 0 then
		lines[#lines + 1] = ui.Gap()
		lines[#lines + 1] = ui.Line({
			ui.Span(
				("%d session%s could not be read"):format(
					#res.skipped_sessions,
					#res.skipped_sessions == 1 and "" or "s"
				)
			):hl("MareDim"),
		})
	end
	ui.overlay("Usage stats", ui.Lines(lines))
end

return M
