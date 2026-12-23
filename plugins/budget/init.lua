-- Run and session spend caps for unattended runs: once a cap is reached the next model step is
-- refused (the run fails with the reason), new subagents are refused and running ones cancelled.
-- The plugin runs again in every child VM with the inherited config, so each subagent is held to
-- the same caps on its own spend.
local RECORD = "budget/child-v1"

local function cap(type_, min, unit, desc)
	return { type = type_, default = nil, nullable = true, min = min, unit = unit, apply = "live", desc = desc }
end

return {
	name = "budget",
	tags = {},
	inject = { "usage", "policy" },
	config_schema = {
		max_run_cost_usd = cap("number", 0, "USD", "Refuse the next model step once this run has cost this much."),
		max_run_tokens = cap("integer", 1, "tokens", "Refuse the next model step once this run used this many tokens."),
		max_session_cost_usd = cap(
			"number",
			0,
			"USD",
			"Refuse the next model step once this session has cost this much."
		),
		max_session_tokens = cap(
			"integer",
			1,
			"tokens",
			"Refuse the next model step once this session used this many tokens."
		),
	},
	apply = function(ctx, cfg)
		local lib = require("mare_lib")
		local meter_lib = require("budget.meter")
		local session, subagent = lib.follow(ctx, "session"), lib.follow(ctx, "subagent")
		local meter = meter_lib.new(cfg)

		local function reached()
			return meter.reached(ctx.usage:totals())
		end

		local function session_info()
			local s = session()
			return s and s.info and s:info() or nil
		end

		-- the session's subagent spend from its records: it survives a resume
		local function recount()
			local total = { cost = 0, tokens = 0 }
			for _, r in ipairs(lib.all_records(session(), RECORD) or {}) do
				if type(r) == "table" and type(r.cost) == "number" and type(r.tokens) == "number" then
					total.cost, total.tokens = total.cost + r.cost, total.tokens + r.tokens
				end
			end
			meter.set_children(total)
		end

		local function cancel_running()
			local svc = subagent()
			if not svc then
				return
			end
			local sid = (session_info() or {}).session_id
			local cursor
			repeat
				local page = svc:list({ cursor = cursor })
				for _, child in ipairs(page.data or {}) do
					if child.status == "running" and (not sid or (child.parent_session_id or sid) == sid) then
						-- it may have finished since the list
						pcall(svc.cancel, svc, child.subagent_id)
					end
				end
				cursor = page.next_cursor
			until not cursor
		end

		ctx.policy:voter("agent/step-ready", function(ev)
			meter.step(ev.turn_id, ctx.usage:totals())
			local reason = reached()
			if not reason then
				return nil
			end
			cancel_running()
			if mare.ui.connected() then
				pcall(mare.ui.notify, reason, "error")
			end
			-- kind "limit" makes a headless run exit 4 like `--max-turns` (core >= 1.3.0).
			return { decision = "deny", reason = reason, kind = "limit" }
		end)

		ctx.policy:voter("tool/before", function(call)
			if call.name == "subagent" or call.name == "subagent_resume" then
				local reason = reached()
				if reason then
					return { decision = "deny", reason = reason }
				end
			end
		end)

		-- a subagent started some other way (a workflow calls mare.subagent.start) after the cap
		ctx:on("subagent/started", function(ev)
			local svc = subagent()
			if svc and reached() then
				pcall(svc.cancel, svc, ev.subagent_id)
			end
		end)

		ctx:on("subagent/completed", function(ev)
			local info = session_info()
			if info and ev.parent_session_id and ev.parent_session_id ~= info.session_id then
				return -- a child of a session this host no longer has open
			end
			local spend = meter_lib.spend(ev.usage)
			meter.add_child(spend)
			local s = session()
			if s and info and not info.ephemeral and not info.readonly then
				local data = { subagent_id = ev.subagent_id, cost = spend.cost, tokens = spend.tokens }
				local ok, err = pcall(s.add_record, s, RECORD, data, { persist = true })
				if not ok then
					mare.log("warn", "budget: subagent spend was not saved: " .. lib.clean_error(err))
				end
			end
			-- no step of this agent may follow soon (a long workflow call, a finished turn)
			if reached() then
				cancel_running()
			end
		end)

		ctx:on("session/loaded", function(ev)
			if not (ev and ev.navigated) then
				recount()
			end
		end)
		ctx:on("session/new", function()
			meter.set_children({ cost = 0, tokens = 0 })
		end)
		recount()
	end,
}
