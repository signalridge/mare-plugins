-- Event contract table (Mare v1.0.0 PluginDef.contracts types only ServiceContract).
---@type any
local plan_mode_events_contract = {
	owner = "plan-mode",
	doc = "Plan mode state change events.",
	events = {
		changed = {
			doc = "Plan mode active state or revision changed.",
			mode = "emit",
			expose = "lua",
			retain = "last",
			data = {
				type = "object",
				properties = {
					active = { type = "boolean" },
					revision = { type = "integer" },
				},
				required = { "active", "revision" },
				additionalProperties = true,
			},
		},
	},
}

return {
	name = "plan-mode",
	tags = {},
	provide = { "plan_mode" },
	contracts = {
		plan_mode = {
			doc = "Session-scoped plan mode state and scoped reasoning effort.",
			methods = {
				active = {
					doc = "Return whether plan mode is currently active in the session.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = { type = "boolean" },
				},
				state = {
					doc = "Return a detached view of the current plan mode state.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = { type = "object" },
				},
				effort = {
					doc = "Return the scoped reasoning effort override state for plan mode.",
					expose = "lua",
					scope = "session",
					optional = true,
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = { type = "object" },
				},
			},
		},
		["plan-mode"] = plan_mode_events_contract,
	},
	-- usage is optional (a user can turn it off; then the context-usage label is omitted): a
	-- follower below, so its absence does not prevent the plugin from starting.
	inject = { "session", "context", "commands", "ui", "agent", "tools", "bus", "policy", "task", "llm" },
	config_schema = {
		section = {
			type = "string",
			default = "Plan mode (soft guidance) is active. Investigate existing facts, requirements and constraints, then propose a concrete implementation plan and validation. Do not implement while this mode is active; an execution request does not itself leave it. Present the complete plan with exit_plan_mode for explicit user review. A task checklist is separate from plan mode. Tool permissions and sandbox policy apply independently.",
			desc = "System prompt policy section injected while plan mode is active.",
			apply = "next_op",
		},
		plan_effort = {
			type = "union",
			default = nil,
			nullable = true,
			variants = {
				{
					type = "enum",
					choices = { "off", "none", "minimal", "low", "medium", "high", "xhigh", "max" },
				},
				{ type = "boolean" },
			},
			desc = "Optional reasoning effort level applied while plan mode is active.",
			apply = "live",
		},
		effort_scope = {
			type = "enum",
			choices = { "plan", "global" },
			default = "plan",
			desc = "Whether reasoning effort changes are scoped to plan mode or applied globally.",
			apply = "live",
		},
		enforce = {
			type = "boolean",
			default = true,
			desc = "Enforce plan mode tool restrictions.",
			apply = "live",
		},
		allow_tools = {
			type = "list",
			items = { type = "string", desc = "Tool name allowed in plan mode." },
			default = {},
			desc = "Additional tools allowed while plan mode is active.",
			apply = "live",
		},
	},
	apply = function(ctx, cfg)
		if not cfg.section:find("%S") then
			error("plan-mode section must be non-empty text")
		end
		if cfg.plan_effort ~= nil and cfg.plan_effort ~= false then
			local valid_efforts = {
				off = true,
				none = true,
				minimal = true,
				low = true,
				medium = true,
				high = true,
				xhigh = true,
				max = true,
			}
			local normalized = type(cfg.plan_effort) == "string" and cfg.plan_effort:match("^%s*(.-)%s*$"):lower() or ""
			if not valid_efforts[normalized] then
				error(
					"plan-mode plan_effort must be one of: off, none, minimal, low, medium, high, xhigh, max, or nil",
					0
				)
			end
		end
		if cfg.enforce ~= nil and type(cfg.enforce) ~= "boolean" then
			error("plan-mode enforce must be a boolean")
		end
		if cfg.allow_tools ~= nil then
			if type(cfg.allow_tools) ~= "table" then
				error("plan-mode allow_tools must be a list of tool names")
			end
			for i, name in pairs(cfg.allow_tools) do
				if
					math.type(i) ~= "integer"
					or i < 1
					or i > #cfg.allow_tools
					or type(name) ~= "string"
					or name == ""
				then
					error("plan-mode allow_tools must be a list of non-empty strings")
				end
			end
		end
		local state
		local effort = require("plan_mode.effort")(ctx, cfg, function()
			return state and state.current().active or false
		end, function()
			return state and state.view() or nil
		end)
		local notified_fault_key = nil
		local function view_writes_blocked(view)
			return cfg.enforce ~= false and (view.active or view.writes_blocked == true)
		end
		local function sync_fault_notice(view)
			if not view or view.fault == nil then
				notified_fault_key = nil
				return
			end
			local key = tostring(view.id or "")
				.. "\0"
				.. tostring(view.generation or "")
				.. "\0"
				.. tostring(view.fault_kind or "")
				.. "\0"
				.. tostring(view.fault)
			if notified_fault_key == key then
				return
			end
			notified_fault_key = key
			if mare and mare.ui and type(mare.ui.notify) == "function" then
				local gate_desc = view_writes_blocked(view) and "writes blocked; /plan off to recover"
					or "writes unblocked"
				pcall(
					mare.ui.notify,
					("Plan mode history fault (%s): %s"):format(gate_desc, tostring(view.fault)),
					"warning"
				)
			end
		end
		local function changed(reason)
			if reason == "waiting" then
				return -- a caller started waiting; no state changed
			end
			ctx.ui:invalidate("plan-mode")
			local view = state.view()
			view.reason = reason
			sync_fault_notice(view)
			effort.sync(view.active)
			ctx.bus:emit("plan-mode/changed", view)
		end
		ctx:effect(function()
			return effort.dispose
		end)
		state = require("plan_mode.state")(ctx, changed)
		local options_of = require("mare_lib").follow(ctx, "options")
		local workflow_of = require("mare_lib").follow(ctx, "workflows")
		local gate = require("plan_mode.gate")(cfg, state, options_of, ctx, workflow_of)
		ctx.policy:voter("tool/before", gate.vote) -- tool/before requires a policy decision.
		-- usage is optional: follow it while it is up; without it the
		-- review dialog omits the context-usage label and plan-mode still restores and gates
		local usage_of = require("mare_lib").follow(ctx, "usage")
		local review = require("plan_mode.review")(ctx, state, usage_of)
		local function mode_tag()
			return cfg.enforce == false and "soft guidance" or "local writes blocked"
		end
		ctx.context:section({
			name = "plan-mode:policy",
			order = 1500,
			interpolate = false,
			text = function()
				return state.request_active() and cfg.section or nil
			end,
		})
		ctx.ui:widget("plan-mode", {
			slot = "above-editor",
			render = function(_, height)
				local view = state.view()
				if height <= 0 or (not view.active and view.pending == nil and view.fault == nil) then
					return mare.ui.Lines({})
				end
				if view.active or view.pending ~= nil then
					return mare.ui.Lines({
						mare.ui.Line(
							"PLAN — "
								.. mode_tag()
								.. (view.unconfirmed and "; save pending" or view.pending ~= nil and "; change queued" or "")
								.. (view.fault and ("; restore fault: " .. tostring(view.fault)) or "")
								.. "; /plan off to leave"
						),
					})
				end
				local gate_desc = view_writes_blocked(view)
						and ("writes blocked (" .. mode_tag() .. "); /plan off to recover")
					or "writes unblocked"
				return mare.ui.Lines({
					mare.ui.Line("PLAN WARNING — " .. gate_desc .. "; " .. tostring(view.fault)),
				})
			end,
		})
		ctx.tools:register("exit_plan_mode", {
			description = "Present a complete Markdown plan starting with a top-level `# Title` heading for review. Approval leaves plan mode from the next step; otherwise revise using the user's feedback.",
			side_effect = "write",
			idempotent = false,
			timeout_ms = false,
			admit = function()
				return state.request_active() or state.current().entered
			end,
			parameters = {
				type = "object",
				additionalProperties = false,
				required = { "plan" },
				properties = {
					plan = {
						type = "string",
						description = "Complete Markdown plan beginning with a top-level `# Title` heading.",
					},
				},
			},
			summary = function(args)
				local plan = type(args) == "table" and type(args.plan) == "string" and args.plan or ""
				local heading = plan:match("^%s*#%s+([^\r\n]+)")
				if heading and heading ~= "" then
					return "ExitPlanMode(" .. heading .. ")"
				end
				return "ExitPlanMode"
			end,
			render = function(args, res, expanded)
				local function res_text(fallback)
					if type(res) ~= "table" then
						return fallback
					end
					if type(res.content) == "string" or type(res.content) == "table" then
						local txt = require("mare_lib").tool_result_text(res)
						return txt ~= "" and txt or fallback
					end
					return res.content ~= nil and tostring(res.content) or fallback
				end
				if res and res.is_error then
					return mare.ui.Line({
						mare.ui.Span(res_text("Plan review failed")):hl("MareError"),
					})
				end
				local plan = type(args) == "table" and type(args.plan) == "string" and args.plan or ""
				local heading = plan:match("^%s*#%s+([^\r\n]+)")
				local d = type(res) == "table" and type(res.details) == "table" and res.details or nil
				if not d then
					local raw = res_text("")
					if raw:sub(1, 1) == "{" then
						local ok_dec, dec = pcall(mare.json.decode, raw)
						if ok_dec and type(dec) == "table" then
							d = dec
						end
					end
				end
				local label
				if d and d.approved == true then
					local action = d.action == "clean" and "approved (fresh session)" or "approved"
					label = heading and ("Plan " .. action .. ": " .. heading) or ("Plan " .. action)
				elseif d and d.approved == false then
					local fb = type(d.feedback) == "string" and d.feedback ~= "" and (": " .. d.feedback) or ""
					label = heading and ("Plan kept in review (" .. heading .. ")" .. fb)
						or ("Plan kept in review" .. fb)
				else
					label = res_text("Plan reviewed")
				end
				if expanded and plan ~= "" then
					return mare.ui.Lines({
						mare.ui.Line({ mare.ui.Span(label):hl("MareTitle") }),
						mare.ui.Markdown(plan),
					})
				end
				return mare.ui.Line({ mare.ui.Span(label) })
			end,
			execute = function(args, tctx)
				return review(args.plan, tctx.cancel, tctx.tool_call_id)
			end,
		})
		local function has_attachments(content)
			if type(content) ~= "table" then
				return false
			end
			for _, block in ipairs(content) do
				if type(block) == "table" and block.type ~= "text" then
					return true
				end
			end
			return #content > 1
		end
		local function format_mode_notice(entering, outcome)
			local ephemeral = ctx.session:info().ephemeral and " This run only (not saved)." or ""
			if outcome == "superseded" then
				return "A later /plan choice replaced this one."
			end
			if not entering then
				if outcome == "queued" then
					return "Leaving plan mode (applies from the next step)."
				end
				if outcome == "cancelled" then
					return "Plan mode entry cancelled."
				end
				if outcome == "noop" then
					return "Plan mode is already inactive."
				end
				return "Plan mode off. Tool permissions apply independently." .. ephemeral
			end
			if outcome == "queued" then
				return "Entering plan mode (applies from the next step). Use /plan off to leave."
			end
			if outcome == "cancelled" then
				return "Plan mode exit cancelled."
			end
			if outcome == "noop" then
				return ("Plan mode is already active (%s). Use /plan off to leave."):format(mode_tag())
			end
			return ("Plan mode on (%s). Tool permissions apply independently."):format(mode_tag()) .. ephemeral
		end
		ctx.commands:register("plan", {
			description = "Enter plan mode, manage plan effort, plan a message, or leave with off",
			args = "[off|status|effort|message]",
			complete = function(prefix)
				local items = {}
				for _, sub in ipairs({ "off", "on", "status", "effort" }) do
					if sub:sub(1, #prefix) == prefix then
						items[#items + 1] = { label = sub, insert = sub }
					end
				end
				return items
			end,
			run = function(args, input)
				local content = input and input.content or mare.json.array({ { type = "text", text = args } })
				local attached = has_attachments(content)
				if args == "status" then
					if attached then
						return { status = "rejected", reason = "Attachments cannot accompany /plan status" }
					end
					local view = state.view()
					local summary = effort.summary()
					local fault_suffix = view.fault
							and ("; fault (" .. (view_writes_blocked(view) and "writes blocked" or "writes unblocked") .. "): " .. tostring(
								view.fault
							))
						or ""
					mare.ui.notify(
						"Plan mode "
							.. (view.active and ("on (%s)"):format(mode_tag()) or "off")
							.. (view.unconfirmed and "; save pending" or view.pending ~= nil and "; change queued" or "")
							.. fault_suffix
							.. (summary and ("; " .. summary) or "")
					)
					return
				end
				if args == "effort" or args:match("^effort%s+") then
					if attached then
						return { status = "rejected", reason = "Attachments cannot accompany /plan effort" }
					end
					return effort.command(args:match("^effort%s*(.*)$") or "")
				end
				if args == "off" and attached then
					return { status = "rejected", reason = "Attachments cannot accompany /plan off" }
				end
				local entering = args ~= "off"
				local ok, outcome_or_err = state.select(entering, true)
				if not ok then
					return { status = "rejected", reason = outcome_or_err }
				end
				if entering and outcome_or_err ~= "superseded" and ((args ~= "" and args ~= "on") or attached) then
					if args == "on" and content[1] and content[1].type == "text" then
						content[1].text = ""
					end
					local busy = (ctx.agent:get() or {}).busy == true
					local delivery = type(input) == "table" and (input --[[@as { delivery?: string }]]).delivery
						or (busy and "steer" or "auto")
					if delivery == "auto" and busy then
						delivery = "steer"
					end
					local text = (content[1] and content[1].type == "text" and content[1].text) or ""
					if delivery == "steer" then
						ctx.agent:steer(text, { content = content })
					elseif delivery == "follow_up" then
						ctx.agent:prompt(text, { content = content, source = "user", when_busy = "queue" })
					else
						local result = ctx.agent:prompt(text, { content = content, source = "user" })
						local err_obj
						if
							result
							and result.status == "started"
							and result.turn_id
							and type(ctx.agent.wait) == "function"
						then
							local waited = ctx.agent:wait(result.turn_id)
							err_obj = waited and waited.error
						end
						if err_obj then
							local msg = require("mare_lib").error_message(err_obj)
							return {
								status = "rejected",
								reason = (type(msg) == "string" and msg ~= "") and msg or "prompt failed",
							}
						end
					end
				end
				mare.ui.notify(format_mode_notice(entering, outcome_or_err))
			end,
		})
		require("mare_lib").service(ctx, "plan_mode", {
			active = function()
				return state.current().active
			end,
			state = function()
				return state.view()
			end,
			effort = function()
				return effort.state()
			end,
		})
		ctx.agent:register_activity("plan_mode", function()
			return state.view()
		end)
		state.restore()
	end,
}
