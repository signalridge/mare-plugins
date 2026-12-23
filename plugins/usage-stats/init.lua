-- usage-stats: `/stats` sums the token usage and cost of every saved session by local day,
-- project and model. It scans only when the command runs (never at startup or resume) and
-- writes nothing; `/usage` stays the current session's view.
local USAGE = "usage: /stats [--days N | --all] [--project]"
local DEFAULT_DAYS = 7

--- "--days N" (N >= 1), "--all" (exclusive with --days), "--project"
local function parse(args)
	local words = {}
	for w in tostring(args or ""):gmatch("%S+") do
		words[#words + 1] = w
	end
	local days, all, project
	local i = 1
	while i <= #words do
		local w = words[i]
		if w == "--all" then
			all = true
		elseif w == "--project" then
			project = true
		elseif w == "--days" and not days then
			i = i + 1
			days = math.tointeger(tonumber(words[i] or ""))
			if not days or days < 1 then
				error(USAGE, 0)
			end
		else
			error(USAGE, 0)
		end
		i = i + 1
	end
	if all and days then
		error(USAGE, 0)
	end
	return { days = not all and (days or DEFAULT_DAYS) or nil, project = project == true }
end

return {
	name = "usage-stats",
	tags = {},
	inject = { "llm" },
	apply = function(ctx)
		local collect = require("usage_stats.collect")
		local render = require("usage_stats.render")
		ctx:inject({ "commands" }, function(sub)
			sub.commands:register("stats", {
				acp_args = false,
				args = "[--days N | --all] [--project]",
				description = "Token usage and cost across saved sessions by day, project and model",
				run = function(args)
					local opts = parse(args)
					local agg =
						collect.run(ctx.llm, { from_ms = collect.window_start(opts.days), project = opts.project })
					local label = not opts.days and "all time"
						or opts.days == 1 and "today"
						or ("last %d days"):format(opts.days)
					local res = render.result(agg, label, opts.project and "project" or "all")
					if ui.connected() then
						render.overlay(res, opts.project and mare.fs.project_root() or "all projects")
					end
					return res
				end,
			})
		end)
	end,
}
