local H = assert(load(mare.fs.read("tests/specs/hooks_support.lua"), "@tests/specs/hooks_support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local S, ctx, plugin, call, setup, vote = H.S, H.ctx, H.plugin, H.call, H.setup, H.vote

local function before_envelope()
	return setmetatable(
		{ type = "tool/before", session_id = "session", session_epoch = "epoch-1" },
		{ __metatable = "mare.EventEnvelope" }
	)
end

describe("hooks", function()
	local real_log = mare.log
	mare.test.after_each(function()
		mare.log = real_log
	end)
	before_each(function()
		H.reset()
	end)

	after_each(function()
		H.teardown()
	end)

	it("enforces PreToolUse policy voting, cancellation, and codex metadata", function()
		setup()
		expect.falsy(plugin.provide)
		expect.truthy(plugin.required)
		-- native: tool/before is a policy voter with no voter timeout (0 = none): each hook command
		-- is bounded by its own timeout, not by the core's default policy timeout.
		expect.truthy(S.events["tool/before"])
		expect.eq(S.registered["tool/before"].timeout_ms, 0)
		expect.falsy(S.events["tool/after"])
		expect.falsy(S.events["agent/turn-stopping"])
		expect.falsy(S.events["status/changed"])

		expect.eq(vote().decision, "allow")
		expect.truthy(S.captured.tool_input.other)

		local cancel = mare.task.token()
		expect.eq(S.events["tool/before"](call, {}, cancel, before_envelope()).decision, "allow")
		expect.eq(S.proc_opts.cancel, cancel)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 3)

		call.name = "different"
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 3)

		call.name = "probe"
		for _, r in ipairs({
			{ code = 2, stdout = "", stderr = "", dropped = 0 },
			{ code = 1, stdout = "", stderr = "", dropped = 0 },
			{ code = 0, stdout = "", stderr = "", dropped = 1 },
			{ code = 0, stdout = "", stderr = "", dropped = 0, timed_out = true },
			{ code = 0, stdout = "", stderr = "", dropped = 0, cancelled = true },
			{ code = 0, stdout = "", stderr = "", dropped = 0, sandbox_failed = "failed" },
		}) do
			S.result = r
			expect.eq(vote().decision, "deny")
		end

		for _, json_out in ipairs({
			'{"decision":"deny"}',
			'{"unknown":true}',
			'{"hookSpecificOutput":{"hookEventName":"Stop"}}',
			'{"hookSpecificOutput":{"hookEventName":"PreToolUse","updatedInput":{}}}',
			'{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"maybe"}}',
			'{"reason":2}',
		}) do
			S.result = { code = 0, stdout = json_out, stderr = "", dropped = 0 }
			expect.eq(vote().decision, "deny")
		end

		for _, d in ipairs({ "allow", "deny", "ask" }) do
			H.set_json({ hookSpecificOutput = { hookEventName = "PreToolUse", permissionDecision = d } })
			expect.eq(vote().decision, d)
		end

		H.set_json({ ["continue"] = false, stopReason = "stop" })
		expect.truthy(vote().abort)

		setup("codex")
		S.events["turn/started"]({ turn_id = "turn" })
		expect.eq(vote().decision, "allow")
		expect.eq(S.captured.model, "faux/echo")
		expect.eq(S.captured.turn_id, "turn")
	end)

	it("fails startup on invalid configuration", function()
		for _, mutate in ipairs({
			function(c)
				c.sandbox = false
			end,
			function(c)
				c.sources[1].hooks.UnsupportedEvent = {}
			end,
			function(c)
				c.sources[1].hooks.PreToolUse = { bad = true }
			end,
			function(c)
				c.sources[1].hooks.PreToolUse[1].hooks[1].async = "yes"
			end,
			function(c)
				c.sources[1].hooks.PreToolUse[1].matcher = "["
			end,
			function(c)
				c.sources[1].hooks.PreToolUse[1].hooks[1].timeout = 0
			end,
		}) do
			setup()
			mutate(S.config)
			expect.falsy(pcall(plugin.apply, ctx, S.config))
		end
	end)

	it("applies timeout aliases, defaultTimeoutMs, and UTF-8 stderr truncation", function()
		setup("codex")
		local hook = S.config.sources[1].hooks.PreToolUse[1].hooks[1]
		hook.type, hook.timeout = nil, nil
		hook.timeoutSec, hook.description = 0.25, "alias"
		S.config.defaultTimeoutMs, S.config.stderrSummaryMaxChars = 1200, 3
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.proc_opts.timeout_ms, 250)

		hook.timeout = 0.5
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.proc_opts.timeout_ms, 500)

		hook.timeout, hook.timeoutSec = nil, nil
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.proc_opts.timeout_ms, 1200)

		-- defaultTimeoutMs applies to the next hook command (no listener budget to re-register)
		S.config.defaultTimeoutMs = 2500
		expect.eq(vote().decision, "allow")
		expect.eq(S.proc_opts.timeout_ms, 2500)

		S.result = { code = 2, stdout = "", stderr = "αβγδ", dropped = 0 }
		expect.match(vote().reason, "αβγ$")
	end)

	it("handles PostToolUse result pipeline, once-only execution, and abort", function()
		setup()
		S.config.sources[1].hooks =
			{ PostToolUse = { { matcher = "probe", hooks = { { command = "check", timeout = 1 } } } } }
		plugin.apply(ctx, S.config)

		local operation = { execution_id = "execution", cancel = mare.task.token() }
		H.set_json({ hookSpecificOutput = { hookEventName = "PostToolUse", additionalContext = "POST CONTEXT" } })
		local canonical = { content = "actual tool response", value = { answer = 42 } }
		local settled = S.events["tool/program-result"](canonical, call, operation)
		expect.eq(settled.value.answer, 42)
		expect.eq(S.captured.tool_response.content, "actual tool response")
		expect.eq(S.captured.hook_event_name, "PostToolUse")
		expect.eq(S.proc_opts.cancel, operation.cancel)

		local count = S.runs
		local display = S.events["tool/after"]({ content = "later generic replacement" }, call, operation)
		expect.truthy(display.content:find("later generic replacement", 1, true))
		expect.truthy(display.content:find("POST CONTEXT", 1, true))
		expect.eq(S.runs, count)
		expect.eq(canonical.content, "actual tool response")
		expect.eq(S.events["tool/after"]({ content = "next" }, call, operation).content, "next")

		S.result = { code = 2, stdout = "", stderr = "POST DENIED", dropped = 0 }
		settled = S.events["tool/program-result"]({ content = "executed" }, call, operation)
		expect.truthy(settled.is_error)
		display = S.events["tool/after"]({ content = "executed" }, call, operation)
		expect.truthy(display.is_error)
		expect.truthy(display.content:find("POST DENIED", 1, true))
		expect.truthy(S.events["tool/program-result"]({ content = "executed" }, call, nil).is_error)

		local aborted = false
		operation.run_cancel = {
			cancel = function()
				aborted = true
			end,
		}
		H.set_json({ ["continue"] = false, stopReason = "STOP NOW" })
		expect.truthy(
			S.events["tool/program-result"]({ content = "executed", value = { answer = 42 } }, call, operation).is_error
		)
		expect.truthy(aborted)
		expect.truthy(
			S.events["tool/after"]({ content = "executed" }, call, operation).content:find("STOP NOW", 1, true)
		)

		S.result = { code = 0, stdout = "{}", stderr = "", dropped = 0, cancelled = true }
		expect.truthy(S.events["tool/program-result"]({ content = "executed" }, call, operation).is_error)
	end)

	it("decodes plain stdout context only for SessionStart and UserPromptSubmit", function()
		local decode = require("hooks.output")
		expect.eq(decode("ordinary stdout", "PreToolUse").context, nil)
		expect.eq(decode("ordinary stdout", "PostToolUse").context, nil)
		expect.eq(decode("ordinary stdout", "SessionStart").context, "ordinary stdout")
		expect.eq(decode("ordinary stdout", "UserPromptSubmit").context, "ordinary stdout")
		expect.eq(decode("  [status] context \n", "SessionStart").context, "[status] context")
		local ok_arr, err_arr = pcall(decode, "[]", "SessionStart")
		expect.falsy(ok_arr)
		expect.truthy(tostring(err_arr):find("hook output must be an object", 1, true), tostring(err_arr))
	end)

	it("stages SessionStart disclosures idempotently and reruns on session/changed", function()
		setup("codex")
		S.config.sources[1].hooks =
			{ SessionStart = { { matcher = "*", hooks = { { command = "check", timeout = 1 } } } } }
		plugin.apply(ctx, S.config)
		S.result.stdout = "PLAIN START CONTEXT"
		S.events["session/started"]({ resumed = false })
		expect.eq(S.runs, 1)
		expect.eq(S.captured.hook_event_name, "SessionStart")
		expect.eq(S.captured.source, "startup")
		expect.eq(S.captured.turn_id, nil)

		local prepare = S.participants["hooks.lifecycle"]
		local staged = prepare(nil)
		expect.eq(staged.disclosures[1].text, "PLAIN START CONTEXT")
		expect.eq(prepare(nil).state.last_id, staged.state.last_id)
		expect.eq(S.runs, 1)

		S.committed["hooks.lifecycle"] = staged.state
		S.events["agent/step-committed"]({})
		expect.eq(prepare(staged.state), nil)
		S.events["session/started"]({ resumed = false })
		expect.eq(S.runs, 1)

		S.session_info.session_epoch = "next-generation"
		S.events["session/changed"]({ reason = "fork" })
		expect.eq(S.captured.source, "startup")
		expect.eq(S.runs, 2)
	end)

	it("tracks Stop continuation, stop_hook_active, and abort", function()
		setup()
		S.config.sources[1].hooks = { Stop = { { matcher = "[", hooks = { { command = "check", timeout = 1 } } } } }
		plugin.apply(ctx, S.config)
		H.set_json({ decision = "block", reason = "CONTINUE" })
		local stop = {
			turn_id = "run-one",
			cancel = mare.task.token(),
			message = {
				content = { { type = "text", text = "LAST ASSISTANT" } },
			},
		}
		local continuation = S.events["agent/turn-stopping"](stop)
		expect.eq(continuation.source, "hooks")
		expect.truthy(continuation.message:find("CONTINUE", 1, true))
		expect.eq(S.captured.stop_hook_active, false)
		expect.eq(S.captured.last_assistant_message, "LAST ASSISTANT")

		S.result.stdout = "{}"
		expect.eq(S.events["agent/turn-stopping"](stop), nil)
		expect.eq(S.captured.stop_hook_active, true)

		stop.turn_id = "run-two"
		S.events["agent/turn-stopping"](stop)
		expect.eq(S.captured.stop_hook_active, false)

		H.set_json({ ["continue"] = false, stopReason = "HALT" })
		S.events["agent/turn-stopping"](stop)
		expect.eq(S.agent_aborted.reason, "hook")

		-- a core event without turn identity / cancellation must not keep the loop going
		-- (it used to return a message every turn -> max turns); one warning, no hook run
		S.captured.last_assistant_message = "UNCHANGED"
		local before = #S.diagnostics
		expect.eq(S.events["agent/turn-stopping"]({ message = stop.message, turn = 3 }), nil)
		expect.eq(S.events["agent/turn-stopping"]({ message = stop.message, turn = 4 }), nil)
		expect.eq(#S.diagnostics, before + 1)
		expect.truthy(S.diagnostics[#S.diagnostics]:find("turn_id/cancel", 1, true))
		expect.eq(S.captured.last_assistant_message, "UNCHANGED")
	end)

	it("degrades PostToolUse cleanly when tools result_pipeline capability is unavailable", function()
		setup()
		S.config.sources[1].hooks = {
			PreToolUse = { { matcher = "probe", hooks = { { command = "check", timeout = 1 } } } },
			PostToolUse = { { hooks = { { command = "check" } } } },
		}
		ctx.tools.capabilities = nil
		expect.truthy(pcall(plugin.apply, ctx, S.config))
		expect.truthy(#S.diagnostics >= 1)
		expect.truthy(S.diagnostics[#S.diagnostics]:find("PostToolUse", 1, true))
		expect.truthy(#S.notifications >= 1)
		H.set_json({
			hookSpecificOutput = {
				hookEventName = "PreToolUse",
				permissionDecision = "deny",
				permissionDecisionReason = "STILL-ACTIVE",
			},
		})
		expect.eq(vote().decision, "deny")

		setup()
		S.config.sources[1].hooks = { PostToolUse = { { hooks = { { command = "check" } } } } }
		ctx.tools.capabilities = function()
			return { result_pipeline = 0 }
		end
		expect.truthy(pcall(plugin.apply, ctx, S.config))
		expect.truthy(#S.diagnostics >= 1)
	end)

	it("treats Stop and SessionStart faults as non-fatal diagnostics", function()
		for _, event in ipairs({ "Stop", "SessionStart" }) do
			for _, fault in ipairs({ "failure", "timeout", "invalid", "exit2-empty" }) do
				setup()
				S.config.sources[1].hooks = { [event] = { { hooks = { { command = "check", timeout = 1 } } } } }
				plugin.apply(ctx, S.config)
				S.result = {
					code = fault == "failure" and 1 or fault == "exit2-empty" and 2 or 0,
					stdout = fault == "invalid" and '{"unknown":true}' or "UNSAFE OUTPUT",
					stderr = "",
					dropped = 0,
					timed_out = fault == "timeout",
				}
				if event == "Stop" then
					expect.eq(
						S.events["agent/turn-stopping"]({
							turn_id = "fault",
							cancel = mare.task.token(),
							message = { content = {} },
						}),
						nil
					)
				else
					S.events["session/started"]({ resumed = false })
					expect.eq(S.events["agent/step-ready"]({}), nil)
					expect.eq(S.participants["hooks.lifecycle"](nil), nil)
				end
				expect.eq(#S.diagnostics, 1)
				expect.eq(S.agent_aborted, nil)
			end
		end
	end)

	it("admits UserPromptSubmit inputs, stages disclosures, and requires input_admission", function()
		setup("codex")
		S.config.sources[1].hooks =
			{ UserPromptSubmit = { { matcher = "[", hooks = { { command = "check", timeout = 1 } } } } }
		plugin.apply(ctx, S.config)
		S.result.stdout = "USER CONTEXT"
		local input_token = mare.task.token()
		local input = {
			input_id = "input-one",
			attempt_id = "attempt-one",
			revision = 0,
			turn_id = "owned-run",
			source = "peer",
			content = { { type = "text", text = "FINAL PROMPT" } },
			session = { session_id = "session", session_epoch = "epoch-1" },
			cancel = input_token,
		}
		expect.eq(S.events["agent/input-ready"](input).decision, "allow")
		expect.eq(S.captured.prompt, "FINAL PROMPT")
		expect.eq(S.captured.turn_id, "owned-run")
		expect.eq(S.proc_opts.cancel, input_token)

		local prepare_input = S.participants["hooks.prompts"]
		expect.eq(prepare_input(nil, { turn_id = "owned-run", messages = {} }), nil)

		local admitted = { input_id = "input-one", input_attempt_id = "attempt-one" }
		local step = { turn_id = "owned-run", messages = { admitted } }
		local proposal = prepare_input(nil, step)
		expect.eq(proposal.disclosures[1].text, "USER CONTEXT")
		expect.eq(proposal.disclosures[1].metadata.inputs[1].attempt_id, "attempt-one")

		local invocations = S.runs
		expect.eq(prepare_input(nil, step).state.attempts[1], "attempt-one")
		expect.eq(S.runs, invocations)
		expect.eq(prepare_input(proposal.state, step), nil)

		S.committed["hooks.prompts"] = proposal.state
		S.events["agent/step-committed"]({})
		expect.eq(prepare_input(nil, step), nil)

		H.set_json({ decision = "block", reason = "INPUT DENIED" })
		input.attempt_id = "attempt-two"
		expect.eq(S.events["agent/input-ready"](input).decision, "deny")
		expect.eq(
			prepare_input(
				nil,
				{ turn_id = "owned-run", messages = { { input_id = "input-one", input_attempt_id = "attempt-two" } } }
			),
			nil
		)

		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = { { matcher = "probe", hooks = { { command = "check", timeout = 1 } } } },
			UserPromptSubmit = { { hooks = { { command = "check", timeout = 1 } } } },
		}
		ctx.agent.capabilities = nil
		expect.truthy(pcall(plugin.apply, ctx, S.config))
		expect.truthy(#S.diagnostics >= 1)
		expect.truthy(S.diagnostics[#S.diagnostics]:find("UserPromptSubmit", 1, true))
		H.set_json({
			hookSpecificOutput = {
				hookEventName = "PreToolUse",
				permissionDecision = "deny",
				permissionDecisionReason = "PRE-STILL-ACTIVE",
			},
		})
		expect.eq(vote().decision, "deny")

		setup("claude-code")
		S.config.sources[1].hooks = {
			UserPromptSubmit = { { hooks = { { command = "check", timeout = 1 } } } },
		}
		ctx.agent.capabilities = function()
			return { input_admission = 0 }
		end
		expect.truthy(pcall(plugin.apply, ctx, S.config))
		expect.truthy(#S.diagnostics >= 1)

		-- SessionEnd degrades cleanly when session/closed cannot be subscribed
		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = { { matcher = "probe", hooks = { { command = "check", timeout = 1 } } } },
			SessionEnd = { { hooks = { { command = "check", timeout = 1 } } } },
		}
		local orig_on = ctx.on
		ctx.on = function(self, name, fn)
			if name == "session/closed" then
				error("unknown event session/closed")
			end
			return orig_on(self, name, fn)
		end
		expect.truthy(pcall(plugin.apply, ctx, S.config))
		expect.truthy(#S.diagnostics >= 1)
		expect.truthy(S.diagnostics[#S.diagnostics]:find("SessionEnd", 1, true))
		H.set_json({
			hookSpecificOutput = {
				hookEventName = "PreToolUse",
				permissionDecision = "deny",
				permissionDecisionReason = "SESSION-END-STILL-ACTIVE",
			},
		})
		expect.eq(vote().decision, "deny")
	end)

	it("fails closed on unsupported hook types on decision events and notifies UI", function()
		for _, hook_spec in ipairs({
			{ type = "prompt", prompt = "ok?" },
			{ type = "agent", prompt = "check" },
			{ type = "http", url = "https://example.invalid", async = true },
		}) do
			setup()
			S.config.sources[1].path = "/tmp/policy.claude.json"
			S.config.sources[1].hooks = nil
			local orig_fs = mare.fs
			mare.fs = setmetatable({
				read = function(p)
					if p == "/tmp/policy.claude.json" then
						return mare.json.encode_strict({
							hooks = { PreToolUse = { { matcher = "probe", hooks = { hook_spec } } } },
						})
					end
					return orig_fs.read(p)
				end,
				realpath = function(p)
					return p
				end,
			}, { __index = orig_fs })
			plugin.apply(ctx, S.config)
			mare.fs = orig_fs
			expect.eq(#S.diagnostics, 1)
			expect.eq(#S.notifications, 1)
			expect.eq(S.notifications[1].level, "warning")
			expect.truthy(S.notifications[1].text:find(hook_spec.type, 1, true))
			expect.truthy(S.notifications[1].text:find("/tmp/policy.claude.json", 1, true))

			local v = vote()
			expect.eq(v.decision, "deny")
			expect.truthy(v.reason:find("PreToolUse", 1, true))
			expect.truthy(v.reason:find(hook_spec.type, 1, true))
			expect.truthy(v.reason:find("/tmp/policy.claude.json", 1, true))
			expect.eq(S.runs, 0)

			local non_matching = S.events["tool/before"]({ id = "c2", name = "other", arguments = {} })
			expect.eq(non_matching.decision, "allow")

			local status_res = S.commands_reg.hooks.run("status")
			expect.eq(status_res.status, "completed")
			expect.truthy(status_res.summary:find("[INACTIVE]", 1, true))
			S.select_fn = function(opts)
				expect.truthy(opts.items[1].label:find("[INACTIVE]", 1, true))
				return 1
			end
			expect.eq(S.commands_reg.hooks.run("").status, "rejected")
			S.select_fn = nil
			expect.eq(S.commands_reg.hooks.run("enable 1").status, "rejected")
			expect.eq(S.commands_reg.hooks.run("toggle 1").status, "rejected")
			expect.eq(S.commands_reg.hooks.run("trust 1").status, "rejected")
		end

		-- PermissionRequest and UserPromptSubmit also fail closed on unsupported types.
		setup("claude-code")
		S.config.sources[1].hooks = {
			PermissionRequest = {
				{ matcher = "probe", hooks = { { type = "http", url = "https://policy.example.invalid/check" } } },
			},
			UserPromptSubmit = {
				{ hooks = { { type = "prompt", prompt = "allow prompt?" } } },
			},
		}
		plugin.apply(ctx, S.config)
		expect.eq(#S.notifications, 2)
		local pr_vote = S.events["tool/approval"](call, {}, {}, mare.task.token())
		expect.eq(pr_vote.decision, "deny")
		expect.truthy(pr_vote.reason:find("PermissionRequest", 1, true))
		expect.truthy(pr_vote.reason:find("http", 1, true))
		expect.truthy(pr_vote.reason:find("inline source #1", 1, true))

		local input_vote = S.events["agent/input-ready"]({
			input_id = "in-1",
			attempt_id = "att-1",
			revision = 0,
			turn_id = "t-unsupported",
			content = { { type = "text", text = "hello" } },
			session = { session_id = "session", session_epoch = "epoch-1" },
			cancel = mare.task.token(),
		})
		expect.eq(input_vote.decision, "deny")
		expect.truthy(input_vote.reason:find("UserPromptSubmit", 1, true))
		expect.truthy(input_vote.reason:find("prompt", 1, true))
		expect.truthy(input_vote.reason:find("inline source #1", 1, true))
	end)

	it("fails closed when mixing supported command and unsupported hooks in the same matcher group", function()
		for _, reversed in ipairs({ false, true }) do
			setup("claude-code")
			local cmd_hook = { type = "command", command = "check", timeout = 1 }
			local http_hook = { type = "http", url = "https://policy.example.invalid/check" }
			S.config.sources[1].hooks = {
				PreToolUse = {
					{
						matcher = "probe",
						hooks = reversed and { http_hook, cmd_hook } or { cmd_hook, http_hook },
					},
				},
			}
			plugin.apply(ctx, S.config)
			H.set_json({ hookSpecificOutput = { hookEventName = "PreToolUse", permissionDecision = "allow" } })
			local v = vote()
			expect.eq(v.decision, "deny")
			expect.truthy(v.reason:find("http", 1, true))
			expect.truthy(v.reason:find("inline source #1", 1, true))
			expect.eq(S.runs, 1)

			local status_res = S.commands_reg.hooks.run("status")
			expect.truthy(status_res.summary:find("[ON]", 1, true))
			expect.truthy(status_res.summary:find("[INACTIVE]", 1, true))
		end
	end)

	it("skips unsupported hook types on non-gating events, notifies UI once, and lists inactive in /hooks", function()
		setup("claude-code")
		S.config.sources[1].hooks = {
			SessionStart = { { hooks = { { type = "prompt", prompt = "warmup?" } } } },
			PostToolUse = {
				{
					matcher = "probe",
					hooks = {
						{ type = "command", command = "check", timeout = 1 },
						{ type = "agent", prompt = "audit?" },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.eq(#S.diagnostics, 2)
		expect.eq(#S.notifications, 2)
		local joined_notifications = S.notifications[1].text .. "\n" .. S.notifications[2].text
		expect.truthy(joined_notifications:find("prompt", 1, true))
		expect.truthy(joined_notifications:find("agent", 1, true))

		-- Reloading on trust/changed without new warnings does not duplicate UI notifications.
		S.events["trust/changed"]({ trusted = mare.trusted == true })
		expect.eq(#S.notifications, 2)

		-- Non-gating unsupported hooks are skipped at runtime without failing PostToolUse.
		expect.eq(S.events["session/started"], nil)
		H.set_json({ hookSpecificOutput = { hookEventName = "PostToolUse", additionalContext = "POST OK" } })
		local settled = S.events["tool/program-result"]({ content = "actual" }, call, { execution_id = "ex-1" })
		expect.falsy(settled.is_error)
		expect.eq(S.runs, 1)

		local status_res = S.commands_reg.hooks.run("status")
		expect.truthy(status_res.summary:find("[INACTIVE]", 1, true))
		expect.truthy(status_res.summary:find("[ON]", 1, true))

		-- Explicitly disabled unsupported hook on PreToolUse skips enforcement, omits "fail closed", and shows skipped.
		H.reset()
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = {
							{
								matcher = "probe",
								hooks = {
									{ type = "http", url = "https://policy.example.invalid/check", enabled = false },
								},
							},
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.eq(#S.notifications, 1)
		expect.falsy(S.notifications[1].text:find("fail closed", 1, true))
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.participants["hooks.pre_tool"])
		expect.eq(S.runs, 0)
		local disabled_status = S.commands_reg.hooks.run("status")
		expect.truthy(disabled_status.summary:find("[INACTIVE]", 1, true))
		expect.truthy(disabled_status.summary:find("skipped", 1, true))

		-- Child subagent hosts skip mare.ui.notify so parent TUI does not receive duplicate stderr warnings.
		setup("claude-code")
		local orig_mode = mare.mode
		mare.mode = "child"
		S.config.sources[1].hooks = {
			PreToolUse = {
				{ matcher = "probe", hooks = { { type = "http", url = "https://policy.example.invalid/check" } } },
			},
		}
		local ok_child, err_child = pcall(plugin.apply, ctx, S.config)
		mare.mode = orig_mode
		assert(ok_child, err_child)
		expect.eq(#S.diagnostics, 1)
		expect.eq(#S.notifications, 0)
		expect.eq(vote().decision, "deny")
	end)

	it("selects commandWindows/command_windows via mare.os and supports >600s timeouts", function()
		setup("codex")
		S.config.defaultTimeoutMs = 700000
		S.config.sources[1].hooks = {
			PreToolUse = {
				{
					matcher = "*",
					hooks = {
						{ command = "check", commandWindows = "check-win", timeout = 650 },
					},
				},
			},
		}
		mare.os = "windows"
		S.expected_cmd = "check-win"
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.proc_opts.timeout_ms, 650000)
		expect.eq(S.runs, 1)

		mare.os = "linux"
		S.expected_cmd = "check"
		S.config.sources[1].hooks.PreToolUse[1].hooks[1].commandWindows = nil
		S.config.sources[1].hooks.PreToolUse[1].hooks[1].command_windows = "check-win2"
		mare.os = "windows"
		S.expected_cmd = "check-win2"
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 2)
	end)

	it("expands CLAUDE_PLUGIN_ROOT and CLAUDE_PROJECT_DIR for claude-code only", function()
		setup("claude-code")
		S.config.sources[1].plugin_root = "/plugin/root"
		S.config.sources[1].hooks = {
			PreToolUse = { { hooks = { { command = "'${CLAUDE_PLUGIN_ROOT}/bin' '${CLAUDE_PROJECT_DIR}'" } } } },
		}
		S.expected_cmd = "'/plugin/root/bin' '" .. mare.cwd .. "'"
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 1)

		setup("codex")
		S.config.sources[1].plugin_root = "/plugin/root"
		S.config.sources[1].hooks = {
			PreToolUse = { { hooks = { { command = "'${CLAUDE_PLUGIN_ROOT}/bin'" } } } },
		}
		S.expected_cmd = "'${CLAUDE_PLUGIN_ROOT}/bin'"
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 1)
	end)

	it("emits systemMessage via ui.notify unless suppressOutput is true", function()
		setup()
		plugin.apply(ctx, S.config)
		H.set_json({ systemMessage = "Heads up from hook" })
		expect.eq(vote().decision, "allow")
		expect.eq(#S.notifications, 1)
		expect.eq(S.notifications[1].text, "Heads up from hook")

		H.set_json({ systemMessage = "Suppressed notice", suppressOutput = true })
		expect.eq(vote().decision, "allow")
		expect.eq(#S.notifications, 1)
	end)

	it("runs SessionEnd synchronously with 3s clamp and session/closed snapshot", function()
		setup("codex")
		S.config.sources[1].hooks = {
			SessionEnd = {
				{
					matcher = "*",
					hooks = { { command = "check" }, { command = "check", timeout = 10, async = true } },
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.eq(#S.diagnostics, 2)
		expect.eq(type(S.events["session/changed"]), "function")
		expect.falsy(S.events["app/shutdown"])

		S.session_info = { session_id = "new-session", session_epoch = "new-epoch", path = "/new.jsonl" }
		S.events["session/closed"]({
			session_id = "old-session",
			session_epoch = "old-epoch",
			path = "/old.jsonl",
			cwd = mare.cwd,
			reason = "new",
		})
		expect.eq(S.runs, 2)
		expect.eq(S.captured.hook_event_name, "SessionEnd")
		expect.eq(S.captured.session_id, "old-session")
		expect.eq(S.captured.transcript_path, "/old.jsonl")
		expect.eq(S.captured.cwd, mare.cwd)
		expect.eq(S.captured.reason, "clear")
		expect.eq(S.captured.turn_id, nil)
		expect.eq(S.proc_opts.timeout_ms, 3000)

		S.result = { code = 1, stdout = "", stderr = "end failed", dropped = 0 }
		S.events["session/closed"]({
			session_id = "old-2",
			session_epoch = "old-epoch-2",
			cwd = mare.cwd,
			reason = "exit",
		})
		expect.eq(S.runs, 4)
		expect.eq(#S.diagnostics, 4)
		expect.eq(S.captured.reason, "other")
		expect.eq(S.captured.transcript_path, mare.json.null)
	end)

	it("enforces PreCompact and PostCompact contracts", function()
		setup("codex")
		S.config.sources[1].hooks = {
			PreCompact = { { matcher = "*", hooks = { { command = "check", timeout = 1 } } } },
			PostCompact = { { matcher = "*", hooks = { { command = "check", timeout = 1 } } } },
		}
		plugin.apply(ctx, S.config)
		S.result = { code = 0, stdout = "", stderr = "", dropped = 0 }
		expect.eq(S.events["compact/before"]({ reason = "manual", tokens = 100, threshold = 80 }), nil)
		expect.eq(S.runs, 1)
		expect.eq(S.captured.hook_event_name, "PreCompact")
		expect.eq(S.captured.trigger, "manual")

		S.result = { code = 2, stdout = "", stderr = "COMPACT VETO", dropped = 0 }
		expect.eq(S.events["compact/before"]({ reason = "manual", tokens = 100, threshold = 80 }), nil)
		expect.eq(S.runs, 2)
		expect.eq(#S.diagnostics, 1)
		expect.truthy(S.diagnostics[1]:find("COMPACT VETO", 1, true))

		H.set_json({ decision = "block", reason = "PRE BLOCK" })
		expect.eq(S.events["compact/before"]({ reason = "auto", tokens = 100, threshold = 80 }), nil)
		expect.eq(S.runs, 3)
		expect.eq(#S.diagnostics, 2)
		expect.truthy(S.diagnostics[2]:find("PRE BLOCK", 1, true))

		S.result = { code = 1, stdout = "", stderr = "pre fail", dropped = 0 }
		expect.eq(S.events["compact/before"]({ reason = "auto", tokens = 100, threshold = 80 }), nil)
		expect.eq(S.runs, 4)
		expect.eq(#S.diagnostics, 3)

		H.set_json({ ["continue"] = false, stopReason = "PRE STOP" })
		expect.eq(S.events["compact/before"]({ reason = "manual", tokens = 100, threshold = 80 }), false)
		expect.eq(S.runs, 5)
		expect.eq(#S.diagnostics, 4)
		expect.truthy(S.diagnostics[4]:find("PRE STOP", 1, true))

		S.events["compact/completed"]({
			reason = "manual",
			status = "failed",
			error = "boom",
			tokens_before = 100,
			tokens_after = 100,
		})
		S.events["compact/completed"]({
			reason = "manual",
			status = "cancelled",
			cancelled = true,
			tokens_before = 100,
			tokens_after = 100,
		})
		expect.eq(S.runs, 5)

		S.result = { code = 1, stdout = "", stderr = "post compact fail", dropped = 0 }
		local post_ev = { reason = "manual", status = "completed", tokens_before = 100, tokens_after = 50 }
		S.events["compact/completed"](post_ev)
		expect.eq(S.runs, 6)
		expect.eq(S.captured.hook_event_name, "PostCompact")
		expect.eq(#S.diagnostics, 5)
		expect.falsy(post_ev.stop)

		H.set_json({ ["continue"] = false, stopReason = "POST STOP" })
		local post_stop_ev = { reason = "auto", status = "completed", tokens_before = 100, tokens_after = 50 }
		S.events["compact/completed"](post_stop_ev)
		expect.eq(S.runs, 7)
		expect.falsy(post_stop_ev.stop)
		expect.truthy(S.diagnostics[#S.diagnostics]:find("POST STOP", 1, true))
	end)

	it("enforces PermissionRequest (tool/approval) contract", function()
		setup("claude-code")
		S.config.sources[1].hooks = {
			PermissionRequest = {
				{
					matcher = "probe",
					hooks = {
						{ command = "check", timeout = 1 },
						{ command = "check", timeout = 1 },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		H.set_json({ hookSpecificOutput = { hookEventName = "PermissionRequest", decision = { behavior = "allow" } } })
		local allow_vote = S.events["tool/approval"](call, {}, {}, mare.task.token())
		expect.eq(allow_vote.decision, "allow")
		expect.eq(allow_vote.source, "hook")
		expect.eq(S.runs, 2)

		local orig_run = mare.proc.run
		local seq = 0
		mare.proc.run = function(opts)
			seq = seq + 1
			if seq == 1 then
				H.set_json({
					hookSpecificOutput = { hookEventName = "PermissionRequest", decision = { behavior = "allow" } },
				})
			else
				H.set_json({
					hookSpecificOutput = {
						hookEventName = "PermissionRequest",
						decision = { behavior = "deny", message = "DENIED BY SECOND" },
					},
				})
			end
			return orig_run(opts)
		end
		local pr_vote = S.events["tool/approval"](call, {}, {}, mare.task.token())
		mare.proc.run = orig_run
		expect.eq(pr_vote.decision, "deny")
		expect.truthy(pr_vote.reason:find("DENIED BY SECOND", 1, true))

		S.result = { code = 0, stdout = "{}", stderr = "", dropped = 0 }
		expect.eq(S.events["tool/approval"](call, {}, {}, mare.task.token()), nil)
		expect.eq(
			S.events["tool/approval"]({ id = "c2", name = "other", arguments = {} }, {}, {}, mare.task.token()),
			nil
		)

		for _, bad_json in ipairs({
			'{"continue":false}',
			'{"stopReason":"no"}',
			'{"suppressOutput":true}',
			'{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{}}}}',
			'{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":{}}}}',
			'{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","interrupt":true}}}',
		}) do
			S.result = { code = 0, stdout = bad_json, stderr = "", dropped = 0 }
			expect.eq(S.events["tool/approval"](call, {}, {}, mare.task.token()).decision, "deny")
		end
	end)

	it("manages handler trust confirmation, enable/disable, and /hooks command", function()
		setup("codex")
		S.config.requireTrust = true
		S.config.sources[1].hooks = {
			PreToolUse = {
				{ matcher = "*", hooks = { { command = "check", timeout = 1 } } },
			},
		}
		plugin.apply(ctx, S.config)
		expect.truthy(S.commands_reg.hooks)
		expect.eq(type(S.commands_reg.hooks.run), "function")
		expect.eq(vote().decision, "deny")
		expect.eq(S.runs, 0)

		local trust_prompts = 0
		S.select_fn = function(opts)
			trust_prompts = trust_prompts + 1
			expect.eq(opts.title, "Trust hook handler?")
			return 2
		end
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 1)
		expect.eq(trust_prompts, 1)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 2)
		expect.eq(trust_prompts, 1)

		S.select_fn = nil
		S.config.sources[1].hooks.PreToolUse[1].hooks[1].command = "check-v2"
		S.expected_cmd = "check-v2"
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "deny")
		expect.eq(S.runs, 2)

		S.select_fn = function()
			trust_prompts = trust_prompts + 1
			return 1
		end
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 3)
		expect.eq(trust_prompts, 2)

		S.select_fn = nil
		plugin.apply(ctx, S.config)
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 4)

		local status_res = S.commands_reg.hooks.run("status")
		expect.eq(status_res.status, "completed")
		expect.truthy(status_res.summary:find("%[ON%]"))

		S.select_fn = function(opts)
			expect.truthy(opts.title:find("Hooks", 1, true))
			expect.eq(#opts.items, 1)
			return 1
		end
		expect.eq(S.commands_reg.hooks.run("").status, "completed")
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 4)
		expect.eq(S.commands_reg.hooks.run("enable 1").status, "completed")
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 5)
		expect.eq(S.commands_reg.hooks.run("disable 1").status, "completed")
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 5)
	end)

	it("supports legacy notify argv adapter with JSON as last arg and nil stdin", function()
		setup("codex")
		S.skip_proc_assert = true
		S.config.sources[1] = {
			dialect = "codex",
			notify = { "python3", "notify.py" },
		}
		plugin.apply(ctx, S.config)
		S.result = { code = 0, stdout = "", stderr = "", dropped = 0 }
		S.events["agent/turn-stopping"]({
			turn_id = "t1",
			cancel = mare.task.token(),
			message = { content = { { type = "text", text = "done" } } },
		})
		expect.eq(S.runs, 1)
		expect.eq(S.proc_opts.cmd, "python3")
		expect.eq(S.proc_opts.input, nil)
		expect.eq(S.proc_opts.args[1], "notify.py")
		local payload = mare.json.decode(S.proc_opts.args[2])
		expect.eq(payload.hook_event_name, "Stop")
		expect.eq(payload.turn_id, "t1")
	end)

	it("deduplicates identical handlers across compatible tool aliases", function()
		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = {
				{ matcher = "Bash", hooks = { { command = "check", timeout = 1 } } },
				{ matcher = "bash", hooks = { { command = "check", timeout = 1 } } },
				{ matcher = "shell", hooks = { { command = "check", timeout = 1 } } },
			},
		}
		plugin.apply(ctx, S.config)
		local bash_call = { id = "c-bash", name = "bash", arguments = {}, cwd = "/actual" }
		expect.eq(S.events["tool/before"](bash_call, {}, mare.task.token(), before_envelope()).decision, "allow")
		expect.eq(S.runs, 1)
	end)

	it("Bash matchers cover powershell and Glob matchers cover toolbelt find (#188)", function()
		local matcher = require("hooks.matcher")
		for _, pattern in ipairs({ "Bash", "bash", "PowerShell" }) do
			local cmd = matcher.compile(pattern, "PreToolUse")
			expect.truthy(matcher.matches(cmd, "PreToolUse", "powershell"))
			expect.truthy(matcher.matches(cmd, "PreToolUse", "bash"))
		end
		for _, event in ipairs({ "PermissionRequest", "PostToolUse" }) do
			expect.truthy(matcher.matches(matcher.compile("Bash", event), event, "powershell"))
			expect.truthy(matcher.matches(matcher.compile("Glob", event), event, "find"))
		end
		local glob = matcher.compile("Glob", "PreToolUse")
		expect.truthy(matcher.matches(glob, "PreToolUse", "find"))
		expect.falsy(matcher.matches(glob, "PreToolUse", "powershell"))
		expect.eq(matcher.CLAUDE_TOOL_NAMES.find, "Glob")
		expect.eq(matcher.CLAUDE_TOOL_NAMES.powershell, "PowerShell")

		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
		}
		plugin.apply(ctx, S.config)
		local ps_call = { id = "c-ps", name = "powershell", arguments = { command = "dir" }, cwd = "/actual" }
		S.events["tool/before"](ps_call, {}, mare.task.token(), before_envelope())
		expect.eq(S.runs, 1)
	end)

	it("executes matched handlers concurrently via mare.task.spawn and merges in order", function()
		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = {
				{
					matcher = "probe",
					hooks = {
						{ command = "check", timeout = 1 },
						{ command = "check", timeout = 1 },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		local spawned, waited = 0, 0
		mare.task.spawn = function(fn)
			spawned = spawned + 1
			local idx = spawned
			return {
				wait = function()
					waited = waited + 1
					expect.eq(spawned, 2)
					H.set_json(
						idx == 1 and { decision = "block", reason = "FIRST-DENY" }
							or { decision = "block", reason = "SECOND-DENY" }
					)
					return fn()
				end,
			}
		end
		local concurrent_vote = vote()
		expect.eq(spawned, 2)
		expect.eq(waited, 2)
		expect.eq(concurrent_vote.decision, "deny")
		expect.truthy(concurrent_vote.reason:find("FIRST-DENY", 1, true))
	end)

	it("fails startup on an unsupported matcher and on missing required public APIs", function()
		-- matchers are Rust regex (mare.text.regex): lookaround is not supported, and such
		-- a matcher fails configuration with a message naming it
		setup("codex")
		S.config.sources[1].hooks =
			{ PreToolUse = { { matcher = "(?=probe)probe", hooks = { { command = "check", timeout = 1 } } } } }
		local ok_matcher, err_matcher = pcall(plugin.apply, ctx, S.config)
		expect.falsy(ok_matcher)
		expect.truthy(tostring(err_matcher):find("is not a supported regex", 1, true), tostring(err_matcher))
		expect.truthy(tostring(err_matcher):find("(?=probe)probe", 1, true), tostring(err_matcher))

		setup("claude-code")
		S.config.sources[1].hooks =
			{ SessionStart = { { matcher = "startup", hooks = { { command = "check", timeout = 1 } } } } }
		ctx.agent.step_participant = nil
		local ok_step, err_step = pcall(plugin.apply, ctx, S.config)
		expect.falsy(ok_step)
		expect.truthy(tostring(err_step):find("agent:step_participant", 1, true))
	end)

	it("skips only a discovered group whose matcher mare cannot compile, with a warning", function()
		-- Ported from Codex hooks/src/engine/discovery.rs:1776
		-- pre_tool_use_keeps_valid_matcher_during_discovery: Claude Code settings may hold JS-regex
		-- matchers (lookaround); discovery drops that group and keeps the valid one.
		local settings = "/proj/.claude/settings.json"
		local files = {
			[settings] = mare.json.encode_strict({
				hooks = {
					PreToolUse = {
						{ matcher = "^(?!Read$).*", hooks = { { command = "check", timeout = 1 } } },
						{ matcher = "Bash", hooks = { { command = "check", timeout = 1 } } },
					},
				},
			}),
		}
		local orig_fs = mare.fs
		mare.workspace = setmetatable({
			dirs = function()
				return { "/proj" }
			end,
		}, { __index = mare.workspace })
		mare.fs = setmetatable({
			exists = function(p)
				return files[p] ~= nil
			end,
			realpath = function(p)
				return p
			end,
			read = function(p)
				return assert(files[p])
			end,
		}, { __index = orig_fs })
		mare.trusted = true
		S.skip_proc_assert = true
		S.config = { discover = { claude = true, user = false, project = true } }
		plugin.apply(ctx, S.config)

		local function decide(name)
			return S.events["tool/before"]({ id = "m-" .. name, name = name, cwd = "/actual", arguments = {} }).decision
		end
		expect.eq(decide("bash"), "allow")
		expect.eq(S.runs, 1)
		expect.eq(decide("write"), "allow")
		expect.eq(S.runs, 1)
		local warned = false
		for _, n in ipairs(S.notifications) do
			if n.text:find(settings, 1, true) and n.text:find("^(?!Read$).*", 1, true) then
				warned = true
			end
		end
		expect.truthy(warned)
	end)

	it("truncates multi-byte UTF-8 boundaries safely in hooks.spill.preview", function()
		local spill = require("hooks.spill")
		local multibyte = string.rep("界", 120) .. "é" .. string.rep("🚀", 80)
		local preview = spill.preview(multibyte, "/state/spill/utf8.log", 256)
		expect.truthy(#preview <= 256)
		expect.ne(utf8.len(preview), nil)
		expect.truthy(preview:find("... [truncated] ...", 1, true))
	end)

	it("sweeps expired and over-budget hooks spill logs while keeping active paths", function()
		local spill = require("hooks.spill")
		local orig_list = mare.fs.list
		local orig_stat = mare.fs.stat
		local removed = {}
		local now = 1000000000000
		local files = {
			["/state/spill/hooks-expired.log"] = { kind = "file", mtime = now - 40 * 86400 * 1000, size = 100 },
			["/state/spill/hooks-old.log"] = { kind = "file", mtime = now - 5 * 86400 * 1000, size = 600 },
			["/state/spill/hooks-mid.log"] = { kind = "file", mtime = now - 2 * 86400 * 1000, size = 600 },
			["/state/spill/hooks-new.log"] = { kind = "file", mtime = now - 1000, size = 400 },
			["/state/spill/hooks-active.log"] = { kind = "file", mtime = now - 45 * 86400 * 1000, size = 5000 },
			["/state/spill/bash-other.log"] = { kind = "file", mtime = now - 45 * 86400 * 1000, size = 5000 },
		}
		mare.fs.list = function(dir)
			expect.eq(dir, "/state/spill")
			return {
				{ name = "hooks-expired.log", kind = "file" },
				{ name = "hooks-old.log", kind = "file" },
				{ name = "hooks-mid.log", kind = "file" },
				{ name = "hooks-new.log", kind = "file" },
				{ name = "hooks-active.log", kind = "file" },
				{ name = "bash-other.log", kind = "file" },
			}
		end
		mare.fs.stat = function(path)
			return files[path]
		end
		local ok, err = pcall(function()
			local n = spill.sweep({
				state_dir = "/state",
				now_ms = now,
				max_age_ms = 30 * 86400 * 1000,
				max_total_bytes = 1000,
				active_paths = { ["/state/spill/hooks-active.log"] = true },
				remove_fn = function(p)
					removed[p] = true
				end,
			})
			expect.eq(n, 2)
		end)
		mare.fs.list = orig_list
		mare.fs.stat = orig_stat
		assert(ok, err)
		expect.truthy(removed["/state/spill/hooks-expired.log"])
		expect.truthy(removed["/state/spill/hooks-old.log"])
		expect.falsy(removed["/state/spill/hooks-mid.log"])
		expect.falsy(removed["/state/spill/hooks-new.log"])
		expect.falsy(removed["/state/spill/hooks-active.log"])
		expect.falsy(removed["/state/spill/bash-other.log"])
	end)

	it(
		"reacts to trust/changed, normalizes Claude tool_name (with Anthropic validator), aggregates votes, and fences sessions",
		function()
			-- trust/changed revokes and loads project hooks dynamically.
			H.reset()
			local files = {
				["/proj/.mare/hooks.json"] = mare.json.encode_strict({
					dialect = "claude-code",
					hooks = {
						PreToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
						PostToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
					},
				}),
			}
			local orig_fs = mare.fs
			mare.workspace = setmetatable({
				dirs = function()
					return { "/proj" }
				end,
			}, { __index = mare.workspace })
			mare.fs = setmetatable({
				exists = function(p)
					return files[p] ~= nil
				end,
				realpath = function(p)
					return p
				end,
				read = function(p)
					return assert(files[p])
				end,
			}, { __index = orig_fs })
			mare.trusted = false
			S.skip_proc_assert = true
			S.config = { discover = { mare = true, user = false, project = true } }
			plugin.apply(ctx, S.config)
			expect.falsy(S.events["tool/program-result"])
			expect.falsy(S.events["tool/before"])
			expect.falsy(S.participants["hooks.pre_tool"])
			expect.eq(S.runs, 0)

			-- "Trust and load" immediately discovers project hooks and mounts newly needed adapters.
			mare.trusted = true
			S.events["trust/changed"]({ trusted = true })
			expect.truthy(S.events["tool/program-result"])
			expect.truthy(S.events["tool/before"])
			expect.truthy(S.participants["hooks.pre_tool"])
			expect.eq(
				S.events["tool/before"]({ id = "b2", name = "bash", cwd = "/actual", arguments = { command = "ls" } }).decision,
				"allow"
			)
			expect.eq(S.runs, 1)
			-- Claude-dialect payload.tool_name is normalized to "Bash".
			expect.eq(S.captured.tool_name, "Bash")

			-- Revoking session-only trust immediately drops project hooks.
			mare.trusted = false
			S.events["trust/changed"]({ trusted = false })
			expect.eq(
				S.events["tool/before"]({ id = "b3", name = "bash", cwd = "/actual", arguments = { command = "ls" } }).decision,
				"allow"
			)
			expect.eq(S.runs, 1)

			-- Compatibility fixture: shell command validator hook script.
			local validator = mare.cwd .. "/tests/fixtures/hooks-validator/bash_command_validator.py"
			expect.truthy(H.orig.fs.exists(validator))
			H.reset()
			mare.proc.run = H.orig.proc_run
			mare.proc.shell = H.orig.proc_shell
			S.config = {
				sources = {
					{
						dialect = "claude-code",
						hooks = {
							PreToolUse = {
								{
									matcher = "Bash",
									hooks = {
										{
											command = "python3",
											args = { validator },
											timeout = 5,
										},
									},
								},
							},
						},
					},
				},
			}
			plugin.apply(ctx, S.config)
			local blocked = S.events["tool/before"]({
				id = "v-bad",
				name = "bash",
				cwd = mare.cwd,
				arguments = { command = "grep -rn foo ." },
			})
			expect.eq(blocked.decision, "deny")
			expect.truthy(blocked.reason:find("rg", 1, true))
			local allowed = S.events["tool/before"]({
				id = "v-ok",
				name = "bash",
				cwd = mare.cwd,
				arguments = { command = "rg foo ." },
			})
			expect.eq(allowed.decision, "allow")

			-- First deny does not break before aggregating continue:false, systemMessage, and additionalContext.
			setup("claude-code")
			S.config.sources[1].hooks = {
				PreToolUse = {
					{
						matcher = "probe",
						hooks = {
							{ command = "check", timeout = 1 },
							{ command = "check", timeout = 1 },
						},
					},
				},
			}
			plugin.apply(ctx, S.config)
			local run_idx = 0
			mare.task.spawn = function(fn)
				run_idx = run_idx + 1
				local my_idx = run_idx
				return {
					wait = function()
						H.set_json(my_idx == 1 and { decision = "block", reason = "FIRST-DENY" } or {
							["continue"] = false,
							stopReason = "SECOND-ABORT",
							systemMessage = "SYS-MSG-2",
						})
						return fn()
					end,
				}
			end
			local agg = vote()
			expect.eq(agg.decision, "deny")
			expect.truthy(agg.abort)
			expect.truthy(agg.reason:find("FIRST-DENY", 1, true))
			expect.eq(S.notifications[#S.notifications].text, "SYS-MSG-2")

			-- pre_tool fences items per session and does not queue context on denied calls.
			setup("claude-code")
			S.session_info = { session_id = "sess-a", session_epoch = "gen-a" }
			H.set_json({
				hookSpecificOutput = {
					hookEventName = "PreToolUse",
					permissionDecision = "deny",
					permissionDecisionReason = "nope",
					additionalContext = "SHOULD_NOT_QUEUE",
				},
			})
			expect.eq(vote().decision, "deny")
			expect.eq(S.participants["hooks.pre_tool"](nil, { turn_id = "" }), nil)

			H.set_json({
				hookSpecificOutput = {
					hookEventName = "PreToolUse",
					permissionDecision = "allow",
					additionalContext = "SESS-A-CTX",
				},
			})
			expect.eq(vote().decision, "allow")
			S.session_info = { session_id = "sess-b", session_epoch = "gen-b" }
			expect.eq(S.participants["hooks.pre_tool"](nil, { turn_id = "" }), nil)

			-- Lifecycle SessionStart ignores cancelled failure from previous session.
			setup("claude-code")
			S.config.sources[1].hooks = {
				SessionStart = { { matcher = "*", hooks = { { command = "check", timeout = 1 } } } },
			}
			plugin.apply(ctx, S.config)
			local saved_run = mare.proc.run
			local switched = false
			mare.proc.run = function(opts)
				if not switched then
					switched = true
					S.session_info = { session_id = "sess-2", session_epoch = "gen-2" }
					S.events["session/changed"]({ reason = "new" })
					return { code = 1, stdout = "", stderr = "aborted", dropped = 0 }
				end
				return { code = 0, stdout = "", stderr = "", dropped = 0 }
			end
			S.session_info = { session_id = "sess-1", session_epoch = "gen-1" }
			S.events["session/started"]({ resumed = false })
			mare.proc.run = saved_run
			expect.eq(S.events["agent/step-ready"](), nil)
		end
	)

	it("handles PowerShell backtick escapes during variable substitution and skips call_tool dispatcher", function()
		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = {
				{
					matcher = "*",
					hooks = {
						{ command = 'pwsh -Command "echo `"${CLAUDE_PROJECT_DIR}`""', timeout = 5 },
					},
				},
			},
		}
		local orig_cwd = mare.cwd
		mare.cwd = "/tmp/dir$(evil)"
		local cfg = require("hooks.config")(S.config)
		mare.cwd = orig_cwd
		expect.eq(#cfg, 1)
		expect.truthy(cfg[1].powershell_command:find('dir`$(evil)`"', 1, true))
		expect.falsy(cfg[1].powershell_command:find("'/tmp/dir$(evil)'", 1, true))

		-- PowerShell curly single-quote delimiters and curly quotes inside substituted vars are escaped.
		setup("claude-code")
		S.config.sources[1].plugin_root = "/tmp/plug's\u{2018}dir\u{2019}"
		S.config.sources[1].hooks = {
			PreToolUse = {
				{
					matcher = "*",
					hooks = {
						{
							command = 'pwsh -File \u{2018}${CLAUDE_PLUGIN_ROOT}/hook.ps1\u{2019} \u{201A}${CLAUDE_PROJECT_DIR}\u{201B} ${CLAUDE_PROJECT_DIR} "${CLAUDE_PROJECT_DIR}"',
							timeout = 5,
						},
					},
				},
			},
		}
		orig_cwd = mare.cwd
		mare.cwd = "/tmp/ws\u{2018}a\u{2019}b\u{201A}c\u{201B}d; $x"
		local ps_cfg = require("hooks.config")(S.config)
		mare.cwd = orig_cwd
		expect.eq(#ps_cfg, 1)
		local ps_cmd = ps_cfg[1].powershell_command
		expect.truthy(
			ps_cmd:find("\u{2018}/tmp/plug''s\u{2018}\u{2018}dir\u{2019}\u{2019}/hook.ps1\u{2019}", 1, true),
			ps_cmd
		)
		local expected_ws_ps = "/tmp/ws\u{2018}\u{2018}a\u{2019}\u{2019}b\u{201A}\u{201A}c\u{201B}\u{201B}d; $x"
		expect.truthy(ps_cmd:find("\u{201A}" .. expected_ws_ps .. "\u{201B}", 1, true), ps_cmd)
		expect.truthy(ps_cmd:find(" '" .. expected_ws_ps .. "' ", 1, true), ps_cmd)
		expect.truthy(ps_cmd:find('"/tmp/ws\u{2018}a\u{2019}b\u{201A}c\u{201B}d; `$x"', 1, true), ps_cmd)

		setup("claude-code")
		S.config.sources[1].hooks = {
			PreToolUse = { { matcher = "*", hooks = { { command = "check", timeout = 5 } } } },
			PostToolUse = { { matcher = "*", hooks = { { command = "check", timeout = 5 } } } },
			PermissionRequest = { { matcher = "*", hooks = { { command = "check", timeout = 5 } } } },
		}
		plugin.apply(ctx, S.config)
		S.runs = 0
		local dispatcher_call = { id = "c-wrap", name = "call_tool", arguments = { name = "probe", arguments = {} } }
		expect.eq(S.events["tool/before"](dispatcher_call, {}, nil, before_envelope()), nil)
		expect.eq(S.events["tool/approval"](dispatcher_call, {}, {}), nil)
		local post_res = { content = "ok" }
		expect.eq(
			S.events["tool/program-result"]({
				result = post_res,
				call = dispatcher_call,
				operation = { execution_id = "ex-1" },
			}).result,
			post_res
		)
		expect.eq(S.runs, 0)

		-- Real inner tool still runs hooks once.
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 1)
	end)

	it("includes source and delivery provenance in UserPromptSubmit hook payloads", function()
		for _, dialect in ipairs({ "claude-code", "codex" }) do
			setup(dialect)
			S.config.sources[1].hooks = {
				UserPromptSubmit = { { matcher = "[", hooks = { { command = "check", timeout = 1 } } } },
			}
			plugin.apply(ctx, S.config)

			local function submit(opts)
				return S.events["agent/input-ready"]({
					input_id = opts.id,
					attempt_id = opts.id .. "-attempt",
					revision = 1,
					turn_id = "turn-prov",
					source = opts.source,
					delivery = opts.delivery,
					content = { { type = "text", text = opts.prompt } },
					session = { session_id = "session", session_epoch = "epoch-1" },
					cancel = mare.task.token(),
				})
			end

			expect.eq(
				submit({ id = "in-tui", source = "tui", delivery = "prompt", prompt = "typed prompt" }).decision,
				"allow"
			)
			expect.eq(S.captured.prompt, "typed prompt")
			expect.eq(S.captured.source, "tui")
			expect.eq(S.captured.delivery, "prompt")
			if dialect == "codex" then
				expect.eq(S.captured.turn_id, "turn-prov")
			else
				expect.eq(S.captured.turn_id, nil)
			end

			expect.eq(
				submit({ id = "in-peer", source = "peer", delivery = "follow_up", prompt = "peer msg" }).decision,
				"allow"
			)
			expect.eq(S.captured.source, "peer")
			expect.eq(S.captured.delivery, "follow_up")

			expect.eq(
				submit({ id = "in-rpc", source = "rpc", delivery = "steer", prompt = "rpc steer" }).decision,
				"allow"
			)
			expect.eq(S.captured.source, "rpc")
			expect.eq(S.captured.delivery, "steer")

			expect.eq(submit({ id = "in-legacy", prompt = "legacy prompt" }).decision, "allow")
			expect.eq(S.captured.prompt, "legacy prompt")
			expect.eq(S.captured.source, nil)
			expect.eq(S.captured.delivery, nil)

			expect.eq(submit({ id = "in-empty", source = "", delivery = "", prompt = "empty prov" }).decision, "allow")
			expect.eq(S.captured.prompt, "empty prov")
			expect.eq(S.captured.source, nil)
			expect.eq(S.captured.delivery, nil)

			expect.eq(
				submit({ id = "in-nonstring", source = 123, delivery = { bad = true }, prompt = "nonstring prov" }).decision,
				"allow"
			)
			expect.eq(S.captured.prompt, "nonstring prov")
			expect.eq(S.captured.source, nil)
			expect.eq(S.captured.delivery, nil)

			local orig_proc_run = mare.proc.run
			mare.proc.run = function(opts)
				local res = orig_proc_run(opts)
				if S.captured and S.captured.source == "peer" and S.captured.delivery == "follow_up" then
					return { code = 2, stdout = "", stderr = "peer follow-up filtered", dropped = 0 }
				end
				return res
			end
			expect.eq(
				submit({ id = "in-filter-allow", source = "tui", delivery = "prompt", prompt = "typed" }).decision,
				"allow"
			)
			local filtered =
				submit({ id = "in-filter-deny", source = "peer", delivery = "follow_up", prompt = "automated" })
			expect.eq(filtered.decision, "deny")
			expect.truthy(filtered.reason:find("peer follow-up filtered", 1, true))
			mare.proc.run = orig_proc_run
		end
	end)

	it("accounts for separator bytes in combined UserPromptSubmit disclosure budgets", function()
		setup("codex")
		S.config.sources[1].hooks = {
			UserPromptSubmit = { { matcher = "[", hooks = { { command = "check", timeout = 1 } } } },
		}
		plugin.apply(ctx, S.config)

		local function make_input(id, prompt_text)
			return {
				input_id = id,
				attempt_id = id .. "-attempt",
				revision = 1,
				turn_id = "turn-sep",
				source = "tui",
				content = { { type = "text", text = prompt_text } },
				session = { session_id = "session", session_epoch = "epoch-1" },
				cancel = mare.task.token(),
			}
		end

		-- First input uses 65000 bytes; second input of 536 bytes leaves 534 bytes after "\n\n" (2 bytes),
		-- so it must be spilled/capped to <= 534 bytes so the combined disclosure stays <= 65536.
		S.result.stdout = string.rep("A", 65000)
		expect.eq(S.events["agent/input-ready"](make_input("in-1", "first")).decision, "allow")

		S.result.stdout = string.rep("B", 536)
		expect.eq(S.events["agent/input-ready"](make_input("in-2", "second")).decision, "allow")

		local proposal = S.participants["hooks.prompts"](nil, {
			turn_id = "turn-sep",
			messages = {
				{ input_id = "in-1", input_attempt_id = "in-1-attempt" },
				{ input_id = "in-2", input_attempt_id = "in-2-attempt" },
			},
		})
		expect.truthy(proposal)
		expect.truthy(#proposal.disclosures[1].text <= 65536)

		-- Commit and test exact-remaining < 512 after separator denial: 65023 + 2 = 65025 -> 511 < 512 remaining.
		S.committed["hooks.prompts"] = proposal.state
		S.events["agent/step-committed"]({})

		S.result.stdout = string.rep("C", 65023)
		expect.eq(S.events["agent/input-ready"](make_input("in-3", "third")).decision, "allow")

		S.result.stdout = string.rep("D", 600)
		local denied = S.events["agent/input-ready"](make_input("in-4", "fourth"))
		expect.eq(denied.decision, "deny")

		-- Post-cap budget recheck: commit pending in-3 first, then verify spill mutating remaining
		-- budget during cap_context rejects the stale capped result.
		local prop3 = S.participants["hooks.prompts"](nil, {
			turn_id = "turn-sep",
			messages = {
				{ input_id = "in-3", input_attempt_id = "in-3-attempt" },
			},
		})
		expect.truthy(prop3)
		S.committed["hooks.prompts"] = prop3.state
		S.events["agent/step-committed"]({})

		S.result.stdout = string.rep("E", 64000)
		expect.eq(S.events["agent/input-ready"](make_input("in-5", "fifth")).decision, "allow")

		local orig_spill_write = mare.proc.spill_write
		local orig_spill_save = mare.spill and mare.spill.save
		local nested_triggered = false
		local function run_nested_once()
			if not nested_triggered then
				nested_triggered = true
				local prev_stdout = S.result.stdout
				S.result.stdout = string.rep("F", 1000)
				expect.eq(S.events["agent/input-ready"](make_input("in-nested", "nested")).decision, "allow")
				S.result.stdout = prev_stdout
			end
		end
		mare.proc.spill_write = function(prefix, path, payload)
			run_nested_once()
			return orig_spill_write(prefix, path, payload)
		end
		if mare.spill and type(orig_spill_save) == "function" then
			mare.spill.save = function(sid, payload, opts)
				run_nested_once()
				return orig_spill_save(sid, payload, opts)
			end
		end

		S.result.stdout = string.rep("G", 2000)
		local stale_denied = S.events["agent/input-ready"](make_input("in-6", "sixth"))
		mare.proc.spill_write = orig_spill_write
		if mare.spill and orig_spill_save ~= nil then
			mare.spill.save = orig_spill_save
		end
		expect.truthy(nested_triggered)
		expect.eq(stale_denied.decision, "deny")
	end)

	it("skips unused tool/participant adapters when empty or disabled and precompiles matchers", function()
		-- 1. Empty config registers no policy voters or step participants.
		H.reset()
		S.config = { sources = {}, discover = false }
		plugin.apply(ctx, S.config)
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.events["tool/program-result"])
		expect.falsy(S.events["tool/approval"])
		expect.falsy(S.participants["hooks.pre_tool"])
		expect.falsy(S.participants["hooks.prompts"])
		expect.falsy(S.participants["hooks.lifecycle"])

		-- 2. Plugin-level enabled = false skips hook activation even when sources are configured.
		H.reset()
		S.config = {
			enabled = false,
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
						UserPromptSubmit = { { hooks = { { command = "check", timeout = 1 } } } },
						SessionStart = { { hooks = { { command = "check", timeout = 1 } } } },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.events["agent/input-ready"])
		expect.falsy(S.events["session/started"])
		expect.falsy(S.participants["hooks.pre_tool"])
		expect.falsy(S.participants["hooks.prompts"])
		expect.falsy(S.participants["hooks.lifecycle"])

		-- 3. Selective PostToolUse config does NOT mount hooks.pre_tool participant or tool/before voter.
		H.reset()
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PostToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.truthy(S.events["tool/program-result"])
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.participants["hooks.pre_tool"])

		-- 4. Handler-level enabled = false stays unmounted until enabled via /hooks enable.
		H.reset()
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = {
							{ matcher = "Bash", hooks = { { command = "check", enabled = false, timeout = 1 } } },
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.participants["hooks.pre_tool"])
		expect.eq(S.commands_reg.hooks.run("enable 1").status, "completed")
		expect.truthy(S.events["tool/before"])
		expect.truthy(S.participants["hooks.pre_tool"])

		-- 5. Literal matchers are precompiled on config load and dispatch avoids per-call string.gmatch.
		H.reset()
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = {
							{ matcher = "Read|Edit|Bash", hooks = { { command = "check", timeout = 1 } } },
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		local orig_gmatch = string.gmatch
		local gmatch_calls = 0
		string.gmatch = function(...)
			gmatch_calls = gmatch_calls + 1
			return orig_gmatch(...)
		end
		local ok_match, vote_res = pcall(function()
			return S.events["tool/before"]({
				id = "m1",
				name = "run_command",
				cwd = "/actual",
				arguments = { command = "ls" },
			})
		end)
		string.gmatch = orig_gmatch
		expect.truthy(ok_match)
		expect.eq(vote_res.decision, "allow")
		expect.eq(S.runs, 1)
		expect.eq(gmatch_calls, 0)

		-- 6. Trust revocation drops project hooks while preserving pending PreToolUse disclosure delivery.
		H.reset()
		local files = {
			["/proj/.mare/hooks.json"] = mare.json.encode({
				dialect = "claude-code",
				hooks = {
					PreToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
				},
			}),
		}
		mare.workspace = {
			dirs = function()
				return { "/proj" }
			end,
		}
		mare.fs = H.make_fs_tree(files)
		mare.fs.realpath = function(p)
			return p
		end
		mare.trusted = true
		S.skip_proc_assert = true
		S.config = { discover = { mare = true, user = false, project = true } }
		plugin.apply(ctx, S.config)
		H.set_json({
			hookSpecificOutput = {
				hookEventName = "PreToolUse",
				permissionDecision = "allow",
				additionalContext = "PENDING-BEFORE-REVOKE",
			},
		})
		expect.eq(
			S.events["tool/before"]({ id = "r1", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 1)

		mare.trusted = false
		S.events["trust/changed"]({ trusted = false })
		local pending_tx = S.participants["hooks.pre_tool"](nil, { turn_id = "" })
		expect.truthy(pending_tx and pending_tx.disclosures and pending_tx.disclosures[1])
		expect.eq(pending_tx.disclosures[1].text, "PENDING-BEFORE-REVOKE")
		expect.eq(
			S.events["tool/before"]({ id = "r2", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 1)

		-- 7. /hooks disable suppresses subsequent runs while preserving pending PreToolUse disclosure delivery,
		-- and interactive /hooks select toggles disabled handler back on and mounts adapters.
		H.reset()
		S.skip_proc_assert = true
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = { { matcher = "Bash", hooks = { { command = "check", timeout = 1 } } } },
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		H.set_json({
			hookSpecificOutput = {
				hookEventName = "PreToolUse",
				permissionDecision = "allow",
				additionalContext = "PENDING-BEFORE-DISABLE",
			},
		})
		expect.eq(
			S.events["tool/before"]({ id = "d1", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 1)
		expect.eq(S.commands_reg.hooks.run("disable 1").status, "completed")
		local after_disable_tx = S.participants["hooks.pre_tool"](nil, { turn_id = "" })
		expect.truthy(after_disable_tx and after_disable_tx.disclosures and after_disable_tx.disclosures[1])
		expect.eq(after_disable_tx.disclosures[1].text, "PENDING-BEFORE-DISABLE")
		expect.eq(
			S.events["tool/before"]({ id = "d2", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 1)

		-- Re-enable via interactive /hooks select menu and verify execution resumes cleanly.
		S.select_fn = function()
			return 1
		end
		expect.eq(S.commands_reg.hooks.run("").status, "completed")
		S.select_fn = nil
		expect.eq(
			S.events["tool/before"]({ id = "d3", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 2)

		-- 8. PreCompact-only startup leaves compact/completed unmounted until PostCompact is enabled (no double compact/before).
		H.reset()
		local on_counts = {}
		local orig_on = ctx.on
		ctx.on = function(self, name, fn)
			on_counts[name] = (on_counts[name] or 0) + 1
			return orig_on(self, name, fn)
		end
		S.config = {
			sources = {
				{
					dialect = "codex",
					hooks = {
						PreCompact = { { matcher = "manual", hooks = { { command = "pre_c", timeout = 1 } } } },
						PostCompact = {
							{ matcher = "manual", hooks = { { command = "post_c", enabled = false, timeout = 1 } } },
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.eq(on_counts["compact/before"], 1)
		expect.falsy(on_counts["compact/completed"])
		expect.eq(S.commands_reg.hooks.run("enable 2").status, "completed")
		expect.eq(on_counts["compact/before"], 1)
		expect.eq(on_counts["compact/completed"], 1)
		ctx.on = orig_on

		-- 9. Initial handler-level enabled = false mounts tool/before and hooks.pre_tool via interactive /hooks menu.
		H.reset()
		S.skip_proc_assert = true
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = {
							{ matcher = "Bash", hooks = { { command = "check", enabled = false, timeout = 1 } } },
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		expect.falsy(S.events["tool/before"])
		expect.falsy(S.participants["hooks.pre_tool"])
		S.select_fn = function()
			return 1
		end
		expect.eq(S.commands_reg.hooks.run("").status, "completed")
		S.select_fn = nil
		expect.truthy(S.events["tool/before"])
		expect.truthy(S.participants["hooks.pre_tool"])
		expect.eq(
			S.events["tool/before"]({ id = "i1", name = "bash", cwd = "/actual", arguments = {} }).decision,
			"allow"
		)
		expect.eq(S.runs, 1)
	end)

	it("fails closed when persisted hook state is corrupt or unreadable", function()
		setup()
		local orig_state = mare.state
		local logs = {}
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.state = orig_state
			end,
		})
		mare.log = function(level, msg)
			logs[#logs + 1] = { level = level, msg = msg }
		end

		-- Missing state.json returns {} and keeps default-enabled hook active.
		mare.state = {
			read = function()
				return {}
			end,
			update = function(fn)
				return fn({})
			end,
		}
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, 1)

		-- Corrupt state.json returns (nil, err): hook must fail closed (disabled) and /hooks toggle must reject.
		mare.state = {
			read = function()
				return nil, "corrupt state.json"
			end,
			update = function()
				error("corrupt state.json: not overwritten", 0)
			end,
		}
		local st_mod = dofile("plugins/hooks/lua/hooks/state.lua")
		local st = st_mod.new()
		local cmd = { id = "hook-1", enabled = true }
		local en, en_err = st.is_enabled(cmd)
		expect.eq(en, false)
		expect.truthy(en_err)

		local tog_ok, tog_err = st.toggle(cmd)
		expect.eq(tog_ok, nil)
		expect.truthy(tog_err)

		local set_ok, set_err = st.set_enabled(cmd, true)
		expect.eq(set_ok, nil)
		expect.truthy(set_err)

		-- Dispatching PreToolUse while state is unreadable must NOT execute the hook handler.
		local runs_before = S.runs
		expect.eq(vote().decision, "allow")
		expect.eq(S.runs, runs_before)
		expect.eq(S.commands_reg.hooks.run("toggle 1").status, "rejected")
		expect.truthy(#logs >= 1)

		-- Thrown read error (unreadable file) also fails closed.
		mare.state = {
			read = function()
				error("permission denied", 0)
			end,
			update = function()
				error("permission denied", 0)
			end,
		}
		local en2, en2_err = st.is_enabled(cmd)
		expect.eq(en2, false)
		expect.truthy(en2_err)

		-- /hooks status surfaces state-unreadable indicator alongside [OFF].
		local status_res = S.commands_reg.hooks.run("status")
		expect.eq(status_res.status, "completed")
		expect.truthy(status_res.summary:find("[OFF]", 1, true))
		expect.truthy(status_res.summary:find("state unreadable", 1, true))

		-- Malformed non-table st.hooks in valid JSON fails closed on update too.
		mare.state = {
			read = function()
				return { hooks = "corrupt-not-table" }
			end,
			update = function(fn)
				return fn({ hooks = "corrupt-not-table" })
			end,
		}
		local en_bad, en_bad_err = st.is_enabled(cmd)
		expect.eq(en_bad, false)
		expect.truthy(en_bad_err)
		local set_bad, set_bad_err = st.set_enabled(cmd, true)
		expect.eq(set_bad, nil)
		expect.truthy(set_bad_err)

		-- st.trust(cmd, true), st.is_trusted(cmd), ensure_trusted("remember"), and /hooks trust fail closed on state error.
		mare.state = {
			read = function()
				return nil, "corrupt state.json"
			end,
			update = function()
				error("corrupt state.json: not overwritten", 0)
			end,
		}
		local trust_cmd = {
			id = "hook-trust-fail",
			label = "hook-trust-fail",
			event = "PreToolUse",
			command = "echo hi",
			require_trust = true,
			hash = "abcdef0123456789abcdef0123456789",
			declaration_hash = "abcdef0123456789abcdef0123456789",
		}
		local st_trust = st_mod.new()
		local trust_ok, trust_err = st_trust.trust(trust_cmd, true)
		expect.eq(trust_ok, false)
		expect.truthy(trust_err)
		expect.eq(st_trust.is_trusted(trust_cmd), false)
		expect.eq(S.commands_reg.hooks.run("trust 1").status, "rejected")
		S.select_fn = function()
			return 1
		end
		local ens_ok, ens_err = st_trust.ensure_trusted(trust_cmd)
		expect.eq(ens_ok, false)
		expect.truthy(ens_err)
		expect.eq(st_trust.is_trusted(trust_cmd), false)

		-- P3-2: confirmed live-session override stays cached if state.json later corrupts,
		-- while uncached hooks and fresh sessions fail closed and mutations reject.
		local backed = { hooks = { disabled = {} } }
		mare.state = {
			read = function()
				return backed
			end,
			update = function(fn)
				return fn(backed)
			end,
		}
		local st_live = st_mod.new()
		local cached_cmd = { id = "hook-cached", label = "hook-cached", event = "PreToolUse", enabled = false }
		local uncached_cmd = { id = "hook-uncached", label = "hook-uncached", event = "PreToolUse" }
		expect.truthy(st_live.set_enabled(cached_cmd, true))
		expect.eq(st_live.is_enabled(cached_cmd), true)

		mare.state = {
			read = function()
				return nil, "corrupt state.json"
			end,
			update = function()
				error("corrupt state.json: not overwritten", 0)
			end,
		}
		expect.eq(st_live.is_enabled(cached_cmd), true)
		local unc_ok, unc_err = st_live.is_enabled(uncached_cmd)
		expect.eq(unc_ok, false)
		expect.truthy(unc_err)
		local mut_ok, mut_err = st_live.set_enabled(cached_cmd, false)
		expect.eq(mut_ok, nil)
		expect.truthy(mut_err)
		local fresh_ok, fresh_err = st_mod.new().is_enabled(cached_cmd)
		expect.eq(fresh_ok, false)
		expect.truthy(fresh_err)

		-- Malformed nested hooks.disabled or non-table / throwing state.read/update must fail closed.
		mare.state = {
			read = function()
				return { hooks = { disabled = "bad-disabled" } }
			end,
			update = function(fn)
				return fn({ hooks = { disabled = "bad-disabled" } })
			end,
		}
		local st_bad_disabled = st_mod.new()
		local no_up_ok, no_up_err = st_bad_disabled.set_enabled(cached_cmd, true)
		expect.eq(no_up_ok, nil)
		expect.truthy(no_up_err:find("invalid persisted hooks.disabled state", 1, true), no_up_err)
		local no_up_trust, no_up_trust_err = st_bad_disabled.trust(trust_cmd, true)
		expect.eq(no_up_trust, false)
		expect.truthy(no_up_trust_err:find("invalid persisted hooks.disabled state", 1, true), no_up_trust_err)
		local bad_rd_ok, bad_rd_err = st_bad_disabled.is_enabled(cmd)
		expect.eq(bad_rd_ok, false)
		expect.truthy(bad_rd_err:find("invalid persisted hooks.disabled state", 1, true), bad_rd_err)
		expect.eq(st_bad_disabled.is_trusted(trust_cmd), false)

		mare.state = {
			read = function()
				return "not-a-table"
			end,
			update = function()
				error("disk full", 0)
			end,
		}
		local st_bad_type = st_mod.new()
		local no_rd_ok, no_rd_err = st_bad_type.is_enabled(cmd)
		expect.eq(no_rd_ok, false)
		expect.truthy(no_rd_err:find("hook state unavailable", 1, true), no_rd_err)
		local disk_ok, disk_err = st_bad_type.set_enabled(cached_cmd, true)
		expect.eq(disk_ok, nil)
		expect.truthy(disk_err:find("disk full", 1, true), disk_err)
		expect.eq(st_bad_type.is_trusted(trust_cmd), false)
	end)

	it("omits internal Lua file:line prefix on non-zero exit and notes sandbox on exit 127 (#88)", function()
		local run_mod = require("hooks.run")
		local orig_run = mare.proc.run
		local orig_exists = mare.fs.exists
		local orig_stat = mare.fs.stat
		local orig_shell = mare.proc.shell
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.proc.run = orig_run
				mare.proc.shell = orig_shell
				mare.fs.exists = orig_exists
				mare.fs.stat = orig_stat
			end,
		})
		mare.fs.exists = function()
			return true
		end
		mare.fs.stat = function()
			return { kind = "dir" }
		end
		mare.proc.shell = function()
			return { path = "/bin/sh", args = { "-c" }, transport = "argv", kind = "sh" }
		end
		mare.proc.run = function()
			return { code = 127, stdout = "", stderr = "command not found", dropped = 0 }
		end
		local ok, err = pcall(run_mod, {
			id = "h-127",
			event = "PreToolUse",
			command = "/outside/sandbox/hook.sh",
			source = { dialect = "claude-code" },
			timeout = 1000,
			stderr_limit = 500,
		}, { cwd = "/repo" }, {})
		expect.falsy(ok)
		local msg = tostring(err)
		expect.falsy(msg:find("run%.lua:%d+:", 1, false), "unexpected Lua file:line prefix: " .. msg)
		expect.truthy(msg:find("hook failed with exit code 127", 1, true))
		expect.truthy(msg:lower():find("sandbox", 1, true), "exit 127 should mention sandbox visibility: " .. msg)

		-- Raw invalid UTF-8 bytes in stderr must not crash utf8.offset truncation and must honor stderr_limit.
		mare.proc.run = function()
			return { code = 1, stdout = "", stderr = "\xff\xfe raw-non-utf8 \x80 stderr", dropped = 0 }
		end
		local ok_raw, err_raw = pcall(run_mod, {
			id = "h-raw-stderr",
			event = "PreToolUse",
			command = "/bin/false",
			source = { dialect = "claude-code" },
			timeout = 1000,
			stderr_limit = 12,
		}, { cwd = "/repo" }, {})
		expect.falsy(ok_raw)
		local msg_raw = tostring(err_raw)
		expect.truthy(msg_raw:find("hook failed with exit code 1:", 1, true), msg_raw)
		local summary_raw = msg_raw:match("^hook failed with exit code 1: (.+)$")
		expect.truthy(summary_raw, msg_raw)
		expect.falsy(summary_raw:find("stderr", 1, true), "expected stderr tail to be truncated: " .. msg_raw)
		local char_count = utf8.len(summary_raw) or #summary_raw
		expect.truthy(char_count <= 12, "expected truncated stderr <= 12 chars, got " .. tostring(char_count))
	end)

	it("declares task in inject so background spill sweep on setup works under strict injection", function()
		setup()
		local declared = {}
		for _, dep in ipairs(H.plugin.inject or {}) do
			declared[dep] = true
		end
		expect.eq(declared.task, true)

		local spawned = 0
		local strict_ctx = setmetatable({
			effect = H.ctx.effect,
			on = H.ctx.on,
		}, {
			__index = function(_, key)
				if key == "spawn" then
					if not declared.task then
						error('cannot get property "task" without inject', 0)
					end
					return function(_, fn)
						spawned = spawned + 1
						fn()
					end
				end
				if declared[key] then
					return H.ctx[key]
				end
				error('cannot get property "' .. tostring(key) .. '" without inject', 0)
			end,
		})
		H.plugin.apply(strict_ctx, {})
		expect.eq(spawned, 1)
	end)

	it("clears session-only trust on session/changed and session/new with sync-only hooks", function()
		setup("codex")
		S.config.requireTrust = true
		S.config.sources[1].hooks = {
			PreToolUse = {
				{ matcher = "*", hooks = { { command = "check", timeout = 1 } } },
			},
		}
		plugin.apply(ctx, S.config)

		local prompts = 0
		S.select_fn = function()
			prompts = prompts + 1
			return 2 -- Trust for this session only
		end
		expect.eq(vote().decision, "allow")
		expect.eq(prompts, 1)
		expect.eq(vote().decision, "allow")
		expect.eq(prompts, 1)

		S.select_fn = nil
		S.session_info = { session_id = "sess-2", session_epoch = "ep-2", path = "/sess2.jsonl" }
		S.events["session/changed"]({ session_id = "sess-2", reason = "switch" })
		expect.eq(vote().decision, "deny")

		S.select_fn = function()
			prompts = prompts + 1
			return 2
		end
		expect.eq(vote().decision, "allow")
		expect.eq(prompts, 2)

		S.select_fn = nil
		S.session_info = { session_id = "sess-3", session_epoch = "ep-3", path = "/sess3.jsonl" }
		S.events["session/new"]({})
		expect.eq(vote().decision, "deny")
	end)

	it(
		"preserves session-only trust across same-session session/loaded (/tree navigation) and duplicate session/changed snapshots",
		function()
			setup("codex")
			S.config.requireTrust = true
			S.config.sources[1].hooks = {
				PreToolUse = {
					{ matcher = "*", hooks = { { command = "check", timeout = 1 } } },
				},
			}
			plugin.apply(ctx, S.config)

			local prompts = 0
			S.select_fn = function()
				prompts = prompts + 1
				return 2 -- Trust for this session only
			end
			expect.eq(vote().decision, "allow")
			expect.eq(prompts, 1)

			-- Same-session /tree navigation (`session/loaded`) and duplicate `session/changed` must keep trust
			S.select_fn = nil
			S.events["session/loaded"]({ navigated = true })
			expect.eq(vote().decision, "allow")
			expect.eq(prompts, 1)

			S.events["session/changed"]({ session_id = S.session_info.session_id, reason = "snapshot" })
			expect.eq(vote().decision, "allow")
			expect.eq(prompts, 1)

			-- Switching to another session still clears session-only trust
			S.session_info = { session_id = "sess-next", session_epoch = "ep-next", path = "/next.jsonl" }
			S.events["session/loaded"]({})
			expect.eq(vote().decision, "deny")
		end
	)

	it(
		"opens scrollable overlay for /hooks list in connected TUI and notifies warnings on rejected commands (#123, #109)",
		function()
			setup("codex")
			S.config.sources[1].hooks = {
				PreToolUse = {
					{ matcher = "*", hooks = { { command = "check", timeout = 1 } } },
				},
			}
			plugin.apply(ctx, S.config)

			local orig_connected, orig_overlay, orig_mode = mare.ui.connected, mare.ui.overlay, mare.mode
			local overlays = {}
			mare.ui.connected = function()
				return true
			end
			mare.ui.overlay = function(title, node)
				overlays[#overlays + 1] = { title = title, text = mare.json.encode(node) }
			end
			local ok, err = pcall(function()
				mare.mode = "main"
				expect.eq(S.commands_reg.hooks.run("list").status, "completed")
				expect.eq(#overlays, 1)
				expect.truthy(overlays[1].title:find("Hooks", 1, true))
				expect.truthy(overlays[1].text:find("check", 1, true))

				-- Over RPC, falls back to mare.ui.notify
				mare.mode = "rpc"
				S.notifications = {}
				expect.eq(S.commands_reg.hooks.run("list").status, "completed")
				expect.eq(#overlays, 1)
				expect.truthy(#S.notifications >= 1)

				-- Rejections surface visible warning notifications (#109)
				S.notifications = {}
				local rej = S.commands_reg.hooks.run("toggle 99")
				expect.eq(rej.status, "rejected")
				expect.eq(S.notifications[#S.notifications].level, "warning")
				expect.truthy(S.notifications[#S.notifications].text:find("unknown hook handler", 1, true))
			end)
			mare.ui.connected, mare.ui.overlay, mare.mode = orig_connected, orig_overlay, orig_mode
			assert(ok, err)
		end
	)

	it(
		"includes plugin_root in dedup_key so distinct plugins with identical commands both run while user/project duplicates still dedup (#150)",
		function()
			-- 1. Two distinct plugins with identical unbraced $CLAUDE_PLUGIN_ROOT command both execute with distinct env.
			H.reset()
			S.skip_proc_assert = true
			local seen_roots = {}
			local orig_run = mare.proc.run
			mare.proc.run = function(opts)
				seen_roots[#seen_roots + 1] = opts.env and opts.env.CLAUDE_PLUGIN_ROOT or nil
				return orig_run(opts)
			end
			S.config = {
				sources = {
					{
						dialect = "claude-code",
						plugin_root = "/plugins/alpha",
						hooks = {
							PreToolUse = {
								{
									matcher = "probe",
									hooks = { { command = "$CLAUDE_PLUGIN_ROOT/check.sh", timeout = 1 } },
								},
							},
						},
					},
					{
						dialect = "claude-code",
						plugin_root = "/plugins/beta",
						hooks = {
							PreToolUse = {
								{
									matcher = "probe",
									hooks = { { command = "$CLAUDE_PLUGIN_ROOT/check.sh", timeout = 1 } },
								},
							},
						},
					},
				},
			}
			plugin.apply(ctx, S.config)
			expect.eq(vote().decision, "allow")
			expect.eq(S.runs, 2)
			expect.eq(#seen_roots, 2)
			expect.eq(seen_roots[1], "/plugins/alpha")
			expect.eq(seen_roots[2], "/plugins/beta")

			-- 2. Two distinct plugins relying on CLAUDE_PLUGIN_ROOT via env var in identical argv both execute.
			H.reset()
			S.skip_proc_assert = true
			seen_roots = {}
			orig_run = mare.proc.run
			mare.proc.run = function(opts)
				seen_roots[#seen_roots + 1] = opts.env and opts.env.CLAUDE_PLUGIN_ROOT or nil
				return orig_run(opts)
			end
			S.config = {
				sources = {
					{
						dialect = "claude-code",
						plugin_root = "/plugins/one",
						hooks = {
							PreToolUse = {
								{
									matcher = "probe",
									hooks = { { command = "python3", args = { "-c", "import os" }, timeout = 1 } },
								},
							},
						},
					},
					{
						dialect = "claude-code",
						plugin_root = "/plugins/two",
						hooks = {
							PreToolUse = {
								{
									matcher = "probe",
									hooks = { { command = "python3", args = { "-c", "import os" }, timeout = 1 } },
								},
							},
						},
					},
				},
			}
			plugin.apply(ctx, S.config)
			expect.eq(vote().decision, "allow")
			expect.eq(S.runs, 2)
			expect.eq(#seen_roots, 2)
			expect.eq(seen_roots[1], "/plugins/one")
			expect.eq(seen_roots[2], "/plugins/two")

			-- 3. Identical hooks across user and project sources without plugin_root still deduplicate.
			H.reset()
			S.skip_proc_assert = true
			local files = {
				["/home/.claude/settings.json"] = mare.json.encode_strict({
					hooks = {
						PreToolUse = {
							{ matcher = "probe", hooks = { { command = "shared-check", timeout = 1 } } },
						},
					},
				}),
				["/work/.claude/settings.json"] = mare.json.encode_strict({
					hooks = {
						PreToolUse = {
							{ matcher = "probe", hooks = { { command = "shared-check", timeout = 1 } } },
						},
					},
				}),
			}
			mare.fs = H.make_fs_tree(files)
			S.config = {
				sources = {
					{ dialect = "claude-code", path = "/home/.claude/settings.json" },
					{ dialect = "claude-code", path = "/work/.claude/settings.json" },
				},
			}
			plugin.apply(ctx, S.config)
			expect.eq(vote().decision, "allow")
			expect.eq(S.runs, 1)

			-- 4. Identical hooks within the same plugin across overlapping matcher groups still deduplicate.
			H.reset()
			S.skip_proc_assert = true
			S.config = {
				sources = {
					{
						dialect = "claude-code",
						plugin_root = "/plugins/same",
						hooks = {
							PreToolUse = {
								{
									matcher = "Bash",
									hooks = { { command = "$CLAUDE_PLUGIN_ROOT/check.sh", timeout = 1 } },
								},
								{
									matcher = "bash",
									hooks = { { command = "$CLAUDE_PLUGIN_ROOT/check.sh", timeout = 1 } },
								},
							},
						},
					},
				},
			}
			plugin.apply(ctx, S.config)
			local bash_call = { id = "c-same", name = "bash", arguments = {}, cwd = "/actual" }
			expect.eq(S.events["tool/before"](bash_call, {}, mare.task.token(), before_envelope()).decision, "allow")
			expect.eq(S.runs, 1)
		end
	)

	it("denies sync gate hooks emitting JSON array stdout as invalid structured output (#154)", function()
		setup("claude-code")
		for _, bad_out in ipairs({ "{broken", "[]", "[1, 2]", '  [{"decision":"approve"}]  ' }) do
			S.result = { code = 0, stdout = bad_out, stderr = "", dropped = 0 }
			local v = vote()
			expect.eq(v.decision, "deny")
			expect.truthy(v.reason and v.reason:find("hook output must be an object", 1, true), tostring(v.reason))
		end

		-- Non-JSON plain text starting with a bracketed tag still parses as plain text allow.
		S.result = { code = 0, stdout = "  [status] all clear \n", stderr = "", dropped = 0 }
		expect.eq(vote().decision, "allow")

		-- UserPromptSubmit sync gate hook also denies JSON array stdout.
		setup("codex")
		S.config.sources[1].hooks = {
			UserPromptSubmit = { { hooks = { { command = "check", timeout = 1 } } } },
		}
		plugin.apply(ctx, S.config)
		S.result = { code = 0, stdout = "[1, 2]", stderr = "", dropped = 0 }
		local prompt_vote = S.events["agent/input-ready"]({
			input_id = "in-arr",
			attempt_id = "att-arr",
			revision = 0,
			turn_id = "t-arr",
			content = { { type = "text", text = "hello" } },
			session = { session_id = "session", session_epoch = "epoch-1" },
			cancel = mare.task.token(),
		})
		expect.eq(prompt_vote.decision, "deny")
		expect.truthy(
			prompt_vote.reason and prompt_vote.reason:find("hook output must be an object", 1, true),
			tostring(prompt_vote.reason)
		)
	end)

	it("wires Core tool/before arg-3 cancel token into PreToolUse and ignores EventEnvelope (#152)", function()
		setup("claude-code")

		-- 1. New Core 4-arg shape: (call, info, cancel_token, event_envelope).
		local cancel = mare.task.token()
		local env4 = before_envelope()
		expect.eq(S.events["tool/before"](call, {}, cancel, env4).decision, "allow")
		expect.eq(S.proc_opts.cancel, cancel)
		expect.eq(env4.spill_path, nil)

		-- 2. Old Mare 1.1.0 3-arg shape: (call, info, event_envelope) must not treat EventEnvelope as a cancel token.
		local env3 = before_envelope()
		expect.eq(S.events["tool/before"](call, {}, env3).decision, "allow")
		expect.eq(S.proc_opts.cancel, nil)
		expect.eq(env3.spill_path, nil)

		-- 3. New Core non-turn 4-arg shape: (call, info, nil, event_envelope).
		local env_nil = before_envelope()
		expect.eq(S.events["tool/before"](call, {}, nil, env_nil).decision, "allow")
		expect.eq(S.proc_opts.cancel, nil)
		expect.eq(env_nil.spill_path, nil)

		-- 4. Test double implementing :is_cancelled() works cleanly.
		local double_tok = {
			is_cancelled = function()
				return false
			end,
		}
		expect.eq(S.events["tool/before"](call, {}, double_tok, before_envelope()).decision, "allow")
		expect.eq(S.proc_opts.cancel, double_tok)

		-- 5. End-to-end cooperative cancellation against real mare.proc.run with a cancelled mare.Token.
		H.reset()
		mare.proc.run = H.orig.proc_run
		mare.proc.shell = H.orig.proc_shell
		S.config = {
			sources = {
				{
					dialect = "claude-code",
					hooks = {
						PreToolUse = {
							{
								matcher = "probe",
								hooks = { { type = "command", command = "echo ok", timeout = 5 } },
							},
						},
					},
				},
			},
		}
		plugin.apply(ctx, S.config)
		local cancelled = mare.task.token()
		cancelled:cancel()
		local cancelled_vote = S.events["tool/before"]({
			id = "cancel-1",
			name = "probe",
			cwd = mare.cwd,
			arguments = {},
		}, {}, cancelled, before_envelope())
		expect.eq(cancelled_vote.decision, "deny")
		expect.truthy(
			cancelled_vote.reason and cancelled_vote.reason:find("cancelled", 1, true),
			tostring(cancelled_vote.reason)
		)
	end)

	it("notifies exactly once on /hooks trust, /hooks bogus, and UI menu rejections (#856)", function()
		setup("codex")
		S.config.sources[1].hooks = {
			PreToolUse = {
				{ matcher = "*", hooks = { { command = "check", timeout = 1 } } },
			},
		}
		plugin.apply(ctx, S.config)

		local cases = {
			{ arg = "trust", expected = "usage: /hooks" },
			{ arg = "trust nonexistent", expected = "unknown hook handler: nonexistent" },
			{ arg = "bogus", expected = "usage: /hooks" },
		}
		for _, c in ipairs(cases) do
			S.notifications = {}
			local rej = S.commands_reg.hooks.run(c.arg)
			expect.eq(rej.status, "rejected")
			expect.truthy(rej.reason and rej.reason:find(c.expected, 1, true), tostring(rej.reason))
			expect.eq(#S.notifications, 1)
			expect.eq(S.notifications[1].level, "warning")
			expect.eq(S.notifications[1].text, rej.reason)
		end

		-- Non-interactive or unavailable select must also surface its rejection reason once.
		local orig_select = mare.ui.select
		local ok, err = pcall(function()
			mare.ui.select = nil
			S.notifications = {}
			local no_ui = S.commands_reg.hooks.run("")
			expect.eq(no_ui.status, "rejected")
			expect.eq(#S.notifications, 1)
			expect.eq(S.notifications[1].level, "warning")
			expect.eq(S.notifications[1].text, no_ui.reason)

			mare.ui.select = function()
				return nil, "unavailable"
			end
			S.notifications = {}
			local unavail = S.commands_reg.hooks.run("")
			expect.eq(unavail.status, "rejected")
			expect.eq(#S.notifications, 1)
			expect.eq(S.notifications[1].level, "warning")
			expect.eq(S.notifications[1].text, unavail.reason)

			mare.ui.select = function()
				return 999
			end
			S.notifications = {}
			local bad_idx = S.commands_reg.hooks.run("")
			expect.eq(bad_idx.status, "rejected")
			expect.eq(#S.notifications, 1)
			expect.eq(S.notifications[1].level, "warning")
			expect.eq(S.notifications[1].text, bad_idx.reason)
		end)
		mare.ui.select = orig_select
		assert(ok, err)
	end)
end)
