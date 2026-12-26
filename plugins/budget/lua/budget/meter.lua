-- budget.meter: what the current run and the session spent, and the first configured cap that
-- spending reached. The session's own spend is the usage service's totals (it persists and
-- recounts them on resume); finished subagents add theirs, reported on `subagent/completed`.

-- input + output + cache reads and writes: the goal package's token count
-- (plugins/goal/lua/goal/runtime.lua:370)
local function tokens(u)
	return (u.input or 0) + (u.output or 0) + (u.cache_read or 0) + (u.cache_write or 0)
end

local CAPS = {
	{ key = "max_run_cost_usd", scope = "run", what = "cost" },
	{ key = "max_run_tokens", scope = "run", what = "tokens" },
	{ key = "max_session_cost_usd", scope = "session", what = "cost" },
	{ key = "max_session_tokens", scope = "session", what = "tokens" },
}

local M = {}

--- The spend a subagent's usage reports; an unknown cost counts as 0 (the token caps still hold).
---@param usage any
---@return { cost: number, tokens: integer }
function M.spend(usage)
	local u = type(usage) == "table" and usage or {}
	return { cost = type(u.cost) == "number" and u.cost or 0, tokens = math.tointeger(tokens(u)) or 0 }
end

--- A meter over the live plugin config `cfg` (caps are read on every check).
---@param cfg table
function M.new(cfg)
	local self = { children = { cost = 0, tokens = 0 } }
	local run -- { turn_id, base = own spend at the run's first step, children = spend since }

	local function own(totals)
		return { cost = totals.cost or 0, tokens = tokens(totals) }
	end

	--- A model step of `turn_id`: the first one of a turn starts a new run.
	function self.step(turn_id, totals)
		if not run or run.turn_id ~= turn_id then
			run = { turn_id = turn_id, base = own(totals), children = { cost = 0, tokens = 0 } }
		end
	end

	--- A finished subagent's spend counts for the session and the current run.
	function self.add_child(spend)
		self.children.cost = self.children.cost + spend.cost
		self.children.tokens = self.children.tokens + spend.tokens
		if run then
			run.children.cost = run.children.cost + spend.cost
			run.children.tokens = run.children.tokens + spend.tokens
		end
	end

	--- Replace the session's subagent spend (recounted from the session's records).
	function self.set_children(spend)
		self.children = { cost = spend.cost, tokens = spend.tokens }
	end

	--- The reason the next step is refused, or nil: `spent >= cap` for the first set cap.
	function self.reached(totals)
		local o = own(totals)
		local spent = {
			session = { cost = o.cost + self.children.cost, tokens = o.tokens + self.children.tokens },
			run = run and {
				cost = o.cost - run.base.cost + run.children.cost,
				tokens = o.tokens - run.base.tokens + run.children.tokens,
			} or { cost = 0, tokens = 0 },
		}
		for _, cap in ipairs(CAPS) do
			local limit = cfg[cap.key]
			local used = spent[cap.scope][cap.what]
			if limit ~= nil and used >= limit then
				local fmt = cap.what == "cost" and "$%.4f" or "%d"
				return ("budget cap reached: %s %s %s of %s (plugins.budget.%s)"):format(
					cap.scope,
					cap.what,
					fmt:format(used),
					fmt:format(limit),
					cap.key
				)
			end
		end
		return nil
	end

	return self
end

return M
