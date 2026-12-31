local PROMPT_GUIDANCE =
	"Use workflow only when the user explicitly requests workflow or large-scale multi-agent orchestration; use ordinary subagents for one or two delegations."

local WORKFLOW_COUNTS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "total", "running", "completed", "failed", "cancelled", "interrupted" },
	properties = {
		total = { type = "integer" },
		running = { type = "integer" },
		completed = { type = "integer" },
		failed = { type = "integer" },
		cancelled = { type = "integer" },
		interrupted = { type = "integer" },
		paused = { type = "integer" },
	},
}

local WORKFLOW_RUN_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = {
		"run_id",
		"name",
		"description",
		"status",
		"background",
		"stop_unconfirmed",
		"counts",
		"phases",
		"agents",
		"logs",
	},
	properties = {
		run_id = { type = "string" },
		name = { type = "string" },
		description = { type = "string" },
		status = { type = "string" },
		background = { type = "boolean" },
		current_phase = { type = { "string", "null" } },
		started_at_ms = { type = { "integer", "null" } },
		ended_at_ms = { type = { "integer", "null" } },
		duration_ms = { type = { "integer", "null" } },
		error = { type = { "string", "null" } },
		stop_unconfirmed = { type = "boolean" },
		resumable = { type = "boolean" },
		resume_of = { type = { "string", "null" } },
		reused = { type = { "integer", "null" } },
		result_text = { type = { "string", "null" } },
		counts = {
			type = "object",
			additionalProperties = false,
			required = { "total", "running", "queued", "completed", "failed", "cancelled", "interrupted" },
			properties = {
				total = { type = "integer" },
				running = { type = "integer" },
				queued = { type = "integer" },
				completed = { type = "integer" },
				failed = { type = "integer" },
				cancelled = { type = "integer" },
				interrupted = { type = "integer" },
			},
		},
		phases = { type = "array", items = { type = "object" } },
		agents = { type = "array", items = { type = "object" } },
		logs = { type = "array", items = { type = "object" } },
		truncated = { type = "boolean" },
	},
}

return {
	name = "workflow",
	tags = {},
	provide = { "workflows" },
	contracts = {
		workflows = {
			doc = "Workflow orchestration tool registration and session run state.",
			errors = {
				unknown_run = { doc = "no workflow run exists with the given run_id" },
			},
			methods = {
				tool_name = {
					doc = "Return the currently registered workflow orchestration tool name.",
					expose = "both",
					access = "peer",
					scope = "host",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = { type = "string" },
				},
				snapshot = {
					doc = "Return a detached read-only snapshot of workflow runs, phases, and agents in the current session.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = {
						type = "object",
						additionalProperties = false,
						required = { "enabled", "tool_name", "counts", "runs" },
						properties = {
							enabled = { type = "boolean" },
							tool_name = { type = "string" },
							counts = WORKFLOW_COUNTS_SCHEMA,
							runs = { type = "array", items = WORKFLOW_RUN_SCHEMA },
							truncated = { type = "boolean" },
						},
					},
				},
				inspect = {
					doc = "Return a detached read-only inspection view for a single workflow run in the current session.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {
							run_id = { type = "string" },
						},
						required = { "run_id" },
						additionalProperties = false,
					},
					order = { "run_id" },
					result = WORKFLOW_RUN_SCHEMA,
					errors = { "unknown_run" },
				},
				list_saved = {
					doc = "List saved workflows discovered in user, trusted project, and package directories.",
					expose = "both",
					access = "peer",
					scope = "host",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = {
						type = "array",
						items = {
							type = "object",
							additionalProperties = false,
							required = { "name", "scope", "description" },
							properties = {
								name = { type = "string" },
								scope = { type = "string" },
								description = { type = "string" },
								when_to_use = { type = "string" },
								problem = { type = "string" },
								shadowed = { type = "boolean" },
							},
						},
					},
				},
			},
		},
	},
	inject = { "tools", "task", "bus" },
	config_schema = {
		tool_enabled = {
			type = "boolean",
			default = false,
			apply = "live",
			desc = "Initial activation state of the workflow tool when state.json has no workflow_enabled toggle (/workflow on|off).",
		},
		tool_name = {
			type = "string",
			default = "workflow",
			apply = "reload",
			desc = "Name of the registered workflow orchestration tool (must match ^[a-zA-Z_][a-zA-Z0-9_-]*$, max 64 chars).",
		},
		max_result_chars = {
			type = "integer",
			default = 50000,
			min = 1,
			apply = "next_op",
			desc = "Maximum characters of the formatted workflow return value.",
		},
		child_result_chars = {
			type = "integer",
			default = 12000,
			min = 1,
			apply = "next_op",
			desc = "Maximum characters retained from a single subagent output.",
		},
		child_timeout_ms = {
			type = "integer",
			default = 7200000,
			min = 1,
			unit = "ms",
			apply = "next_op",
			desc = "Timeout per child subagent invocation in milliseconds.",
		},
		stop_grace_ms = {
			type = "integer",
			default = 3000,
			min = 1,
			max = 600000,
			unit = "ms",
			apply = "next_op",
			desc = "Grace period to wait for child subagents and sandbox VM cleanup on cancellation.",
		},
		max_concurrent_agents = {
			type = "integer",
			default = 0,
			min = 0,
			apply = "next_op",
			desc = "Maximum concurrent subagents (0 = default 8).",
		},
		max_total_agents = {
			type = "integer",
			default = 1000,
			min = 1,
			apply = "next_op",
			desc = "Maximum total subagent invocations allowed in a single workflow run.",
		},
		max_items_per_call = {
			type = "integer",
			default = 4096,
			min = 1,
			apply = "next_op",
			desc = "Maximum items accepted by a single parallel() or pipeline() call.",
		},
		sync_timeout_ms = {
			type = "integer",
			default = 5000,
			min = 1,
			unit = "ms",
			apply = "next_op",
			desc = "Watchdog timeout for synchronous script slices without host progress.",
		},
	},
	apply = function(ctx, raw_cfg)
		local config = require("workflow.config")
		local events = require("workflow.events")
		local summary_mod = require("workflow.summary")
		local engine_mod = require("workflow.engine")
		local commands_mod = require("workflow.commands")
		local library_mod = require("workflow.library")
		local notice = require("workflow.notice")
		local call_label = require("workflow.policy").call_label
		local lib = require("mare_lib")
		local plan_mode_of = lib.follow(ctx, "plan_mode")
		local svc = lib.followers(
			ctx,
			{ "session", "context", "jobs", "commands", "ui", "subagent", "tasks", "permissions", "llm", "agent" }
		)
		local function warn_config(msg)
			mare.log("warn", msg)
			if mare.mode ~= "child" then
				pcall(mare.ui.notify, msg, "warning")
			end
		end
		local cfg = config.normalize(raw_cfg, warn_config)
		local enabled = config.load_enabled(cfg)

		local function get_cfg()
			return cfg
		end

		local function apply_live_leaf(root, path, val)
			local target = root
			local parts = {}
			for seg in path:gmatch("[^.]+") do
				parts[#parts + 1] = seg
			end
			for i = 1, #parts - 1 do
				local k = parts[i]
				if type(target[k]) ~= "table" then
					target[k] = {}
				end
				target = target[k]
			end
			if #parts >= 1 then
				target[parts[#parts]] = val
			end
		end

		local summary = summary_mod.create(ctx, svc)
		local library = library_mod.new()
		local engine = engine_mod.new({
			ctx = ctx,
			get_cfg = get_cfg,
			svc = svc,
			summary = summary,
			library = library,
		})

		local function publish_enabled(notify_msg)
			events.emit(ctx, "workflow/changed", { enabled = enabled })
			if svc.context and type(svc.context.invalidate) == "function" then
				pcall(svc.context.invalidate, svc.context)
			end
			if ctx.tools and type(ctx.tools.touch) == "function" then
				pcall(ctx.tools.touch, ctx.tools)
			end
			if notify_msg then
				pcall(mare.ui.notify, notify_msg, "info")
			end
		end

		local function set_enabled(next_val)
			local target = next_val == true
			local ok, err = config.save_enabled(target)
			if not ok then
				pcall(mare.ui.notify, "Failed to save workflow state: " .. tostring(err), "error")
				return false, err
			end
			enabled = target
			publish_enabled("Workflow " .. (enabled and "enabled" or "disabled") .. ".")
			return true
		end

		local registered_tool_name = cfg.tool_name
		local workflow_tool_def = {
			snippet = "Run a deterministic Lua multi-agent orchestration script",
			description = 'Execute a Lua orchestration script that fans out work to child subagents via agent(prompt, opts), pipeline(items, ...), parallel(fns), phase(title), log(msg), and args. Allowed agent() opts: label, type (default: "general"; e.g. "general", "explore", "plan"), phase, model, effort, tools, system, cwd, schema. End the script with `return <json-value>`. When the user asks to continue a run that was interrupted, cancelled, paused or failed, call with `resume = <run_id>` instead of `script`; its finished agents are not run again. A saved workflow runs with `name = <name>`.',
			allow_nested = false,
			side_effect = "external",
			idempotent = false,
			timeout_ms = false,
			enabled = function()
				return enabled
			end,
			summary = function(args)
				return ("Workflow(%s)"):format(tostring(call_label(args) or "run"))
			end,
			render = summary.render_tool,
			parameters = {
				type = "object",
				additionalProperties = false,
				-- `script` with `meta`, `name` alone, or `resume` alone; the engine checks the combination
				properties = {
					script = {
						type = "string",
						description = "Lua orchestration script ending with `return <value>`. Required unless `name` or `resume` is given.",
					},
					name = {
						type = "string",
						description = "Name of a saved workflow (optionally `user:`, `project:`, or `package:` qualified). Takes its script and meta from the file header. Do not combine with script, meta or resume.",
					},
					resume = {
						type = "string",
						description = "run_id of a recorded run of this session to continue with its recorded script, meta and args, reusing the results of its finished agents. A completed run returns its stored result. Do not combine with script, name, meta or args.",
					},
					meta = {
						type = "object",
						description = "Workflow metadata (name, description, optional when_to_use and phases). Required with `script`.",
						additionalProperties = false,
						required = { "name", "description" },
						properties = {
							name = { type = "string", description = "Short kebab-case workflow identifier." },
							description = { type = "string", description = "One-line description." },
							when_to_use = { type = "string" },
							phases = {
								type = "array",
								items = {
									type = "object",
									additionalProperties = false,
									required = { "title" },
									properties = {
										title = { type = "string" },
										detail = { type = "string" },
										model = { type = "string" },
									},
								},
							},
						},
					},
					args = {
						type = "object",
						description = "Optional JSON object exposed as `args` inside the script.",
					},
					run_in_background = {
						type = "boolean",
						description = "Run in background and return a job ID immediately.",
					},
				},
			},
			execute = function(args, tctx)
				return engine.run(args, tctx)
			end,
		}
		-- Set target = "local" only on mare versions with mare.target (older releases reject unknown tool fields).
		local target_ns = (mare --[[@as { target?: table }]]).target
		if type(target_ns) == "table" then
			(workflow_tool_def --[[@as { target?: string }]]).target = "local"
		end
		ctx.tools:register(registered_tool_name, workflow_tool_def)

		ctx:inject({ "context" }, function(sub)
			sub.context:section({
				name = "workflow:guidance",
				order = 860,
				interpolate = false,
				text = function()
					if not enabled then
						return nil
					end
					local saved = library.guidance_text()
					if saved then
						return PROMPT_GUIDANCE .. "\n\n" .. saved
					end
					return PROMPT_GUIDANCE
				end,
			})
		end)

		local commands = commands_mod.new({
			svc = svc,
			engine = engine,
			summary = summary,
			library = library,
			get_enabled = function()
				return enabled
			end,
			set_enabled = set_enabled,
			plan_mode_of = plan_mode_of,
			on_library_changed = function()
				if svc.context and type(svc.context.invalidate) == "function" then
					pcall(svc.context.invalidate, svc.context)
				end
			end,
		})

		ctx:inject({ "commands" }, function(sub)
			commands.register(sub)
		end)

		ctx:on("session/loaded", function(ev)
			engine.on_session_changed()
			local runs = summary.rebuild()
			-- while the tool is off the model could not act on the notice; the runs stay open for a later load
			if runs and enabled and svc.agent and not (type(ev) == "table" and ev.navigated) then
				notice.announce({
					session = svc.session,
					agent = svc.agent,
					tool_name = registered_tool_name,
					is_active = engine.is_active,
				}, runs)
			end
		end)
		ctx:on("session/changed", function()
			engine.on_session_changed()
			summary.rebuild()
		end)
		ctx:on("trust/changed", function()
			library.invalidate()
			library.list()
			if svc.context and type(svc.context.invalidate) == "function" then
				pcall(svc.context.invalidate, svc.context)
			end
		end)
		ctx:on("option/changed", function(ev)
			if type(ev) ~= "table" or type(ev.name) ~= "string" then
				return
			end
			local prefix = "plugins.workflow."
			if ev.name:sub(1, #prefix) ~= prefix then
				return
			end
			local rel = ev.name:sub(#prefix + 1)
			if type(raw_cfg) == "table" and rel ~= "" then
				apply_live_leaf(raw_cfg, rel, ev.value)
			end
			cfg = config.normalize(raw_cfg)
			if rel == "tool_enabled" or rel == "enabled" then
				local next_enabled = config.load_enabled(cfg)
				if next_enabled ~= enabled then
					enabled = next_enabled
					publish_enabled(nil)
				end
			end
		end)

		require("mare_lib").service(ctx, "workflows", {
			tool_name = function()
				return registered_tool_name
			end,
			snapshot = function()
				return summary.snapshot(enabled, registered_tool_name)
			end,
			inspect = function(_, _, run_id)
				local run = summary.inspect(run_id)
				if not run then
					lib.fail("workflows.unknown_run", "Unknown workflow run: " .. tostring(run_id))
				end
				return run
			end,
			list_saved = function()
				return library.list_saved()
			end,
		})

		library.list()
		summary.rebuild()
		publish_enabled(nil)
	end,
}
