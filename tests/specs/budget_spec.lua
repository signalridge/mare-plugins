local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local expect = mare.test.expect

local plugin = support.load_plugin("budget", { "budget.meter" })

describe("budget", function()
	local totals, records, cancelled, children

	before_each(function()
		totals = { input = 0, output = 0, cache_read = 0, cache_write = 0, cost = 0 }
		records, cancelled, children = {}, {}, {}
	end)

	-- One plugin instance over a mock host.
	local function boot(cfg)
		local handlers, voters = {}, {}
		local ctx = {
			usage = {
				totals = function()
					return totals
				end,
			},
			session = {
				info = function()
					return { session_id = "s1", session_epoch = "e1" }
				end,
				add_record = function(_, kind, data)
					records[kind] = records[kind] or {}
					table.insert(records[kind], support.copy_table(data))
					return { durable = true, record_id = tostring(#records[kind]) }
				end,
				list_records = function(_, kind)
					return { data = support.copy_table(records[kind] or {}) }
				end,
			},
			subagent = {
				list = function()
					return { data = children }
				end,
				cancel = function(_, id)
					table.insert(cancelled, id)
					return {}
				end,
			},
			policy = {
				voter = function(_, point, fn)
					voters[point] = fn
					return function() end
				end,
			},
			on = function(_, event, fn)
				handlers[event] = fn
				return function() end
			end,
		}
		plugin.apply(ctx, cfg)
		return {
			step = function(turn_id)
				return voters["agent/step-ready"]({ id = "x", step = 1, turn_id = turn_id })
			end,
			tool = function(name)
				return voters["tool/before"]({ name = name, arguments = {} })
			end,
			emit = function(event, data)
				return handlers[event](data)
			end,
		}
	end

	local function spend(tokens, cost)
		totals.input = totals.input + tokens
		totals.cost = totals.cost + (cost or 0)
	end

	-- Ported from oh-my-pi packages/coding-agent/test/cost-gate.test.ts:361 ("refuses the next
	-- request of a turn once a response reaches the cap") and :433 ("applies a cap set while the
	-- session is open"): the step after the one that reached the cap is refused with the spend and
	-- the cap; a run is one turn, so the next turn starts again from zero.
	it("refuses the next step once the run reaches its cap and gives the next turn a fresh run", function()
		local cfg = { max_run_tokens = 100 }
		local b = boot(cfg)
		expect.eq(b.step("t1"), nil)
		spend(150)
		local vote = b.step("t1")
		expect.eq(vote.decision, "deny")
		expect.eq(vote.reason, "budget cap reached: run tokens 150 of 100 (plugins.budget.max_run_tokens)")
		expect.eq(b.step("t2"), nil)
		spend(60)
		cfg.max_run_tokens = 1000
		expect.eq(b.step("t2"), nil)
		cfg.max_run_tokens = 50
		expect.eq(b.step("t2").reason, "budget cap reached: run tokens 60 of 50 (plugins.budget.max_run_tokens)")
	end)

	-- Ported from oh-my-pi cost-gate.test.ts:386 ("counts a subagent's spend against the shared
	-- cap"), :489 ("starts a resumed session from its recorded spend") and :477 ("gives a new
	-- session a fresh budget"): a finished child's spend counts and is saved in the parent session,
	-- so a resumed session is refused at its first step; a new session starts from zero.
	it("counts finished subagents against the session cap across a resume", function()
		local SESSION_COST = "budget cap reached: session cost $1.0500 of $1.0000 (plugins.budget.max_session_cost_usd)"
		local cfg = { max_session_cost_usd = 1 }
		local b = boot(cfg)
		spend(10, 0.25)
		expect.eq(b.step("t1"), nil)
		b.emit("subagent/completed", {
			subagent_id = "c1",
			status = "completed",
			parent_session_id = "s1",
			usage = { input = 500, output = 20, cost = 0.8 },
		})
		expect.eq(#records["budget/child-v1"], 1)
		expect.eq(b.step("t1").reason, SESSION_COST)

		local resumed = boot(cfg)
		expect.eq(resumed.step("t2").reason, SESSION_COST)
		resumed.emit("session/new", {})
		totals = { input = 0, output = 0, cache_read = 0, cache_write = 0, cost = 0 }
		expect.eq(resumed.step("t3"), nil)
	end)

	-- Claude Code behaviour (CHANGELOG.md:9021: once the cap is reached new spawns are denied and
	-- running background agents are halted); Codex refuses new work with a short reason once the
	-- budget is exhausted (core/src/session/turn_start_mcp_tests.rs:453 mcp_budget_stop_at_handoff).
	it("refuses spawns and cancels running subagents once a cap is reached", function()
		local b = boot({ max_session_tokens = 100 })
		children = {
			{ subagent_id = "run1", status = "running", parent_session_id = "s1" },
			{ subagent_id = "done1", status = "completed", parent_session_id = "s1" },
		}
		expect.eq(b.tool("subagent"), nil)
		b.emit("subagent/started", { subagent_id = "early" })
		expect.eq(#cancelled, 0)

		spend(100)
		expect.eq(
			b.tool("subagent").reason,
			"budget cap reached: session tokens 100 of 100 (plugins.budget.max_session_tokens)"
		)
		expect.eq(b.tool("subagent_resume").decision, "deny")
		expect.eq(b.tool("read"), nil)
		-- started some other way (a workflow's mare.subagent.start): cancelled at once
		b.emit("subagent/started", { subagent_id = "late" })
		expect.eq(cancelled, { "late" })
		-- a long tool call has no step of its own: a child finishing past the cap stops the others
		b.emit("subagent/completed", { subagent_id = "c2", parent_session_id = "s1", usage = {} })
		expect.eq(cancelled, { "late", "run1" })
		expect.eq(b.step("t1").decision, "deny")
		expect.eq(cancelled, { "late", "run1", "run1" })
	end)

	-- The deny carries `kind = "limit"`, so a headless run exits 4 like `--max-turns` (the core's
	-- crates/mare-cli/tests/suite/frontends/headless.rs
	-- headless_step_deny_with_kind_limit_exits_like_the_turn_limit; dsh
	-- packages/subagent/subagent-claude-code/src/run.ts:114-118 classifies a spend cap with the turn
	-- limit).
	it("marks the step deny as a limit", function()
		local b = boot({ max_run_tokens = 1 })
		expect.eq(b.step("t1"), nil)
		spend(10)
		local vote = b.step("t1")
		expect.eq(vote.decision, "deny")
		expect.eq(vote.kind, "limit")
		expect.eq(vote.reason, "budget cap reached: run tokens 10 of 1 (plugins.budget.max_run_tokens)")
	end)
end)
