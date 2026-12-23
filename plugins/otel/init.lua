-- Opt-in OpenTelemetry export (OTLP/HTTP JSON) of turns, model steps, tool calls and usage.
return {
	name = "otel",
	tags = {},
	inject = { "task", "session" },
	config_schema = {
		enabled = {
			type = "boolean",
			default = false,
			apply = "reload",
			desc = "Export telemetry. OTEL_* variables configure the exporter but never enable it.",
		},
		endpoint = {
			type = "string",
			default = nil,
			nullable = true,
			apply = "reload",
			desc = "OTLP/HTTP base URL (/v1/traces and /v1/metrics are appended); overrides OTEL_EXPORTER_OTLP_*ENDPOINT.",
		},
		headers = {
			type = "map",
			default = {},
			sensitive = true,
			apply = "reload",
			desc = "Extra request headers, merged over OTEL_EXPORTER_OTLP_HEADERS.",
		},
		log_user_prompts = {
			type = "boolean",
			default = false,
			apply = "reload",
			desc = "Add the prompt text to turn spans (mare.prompt).",
		},
		log_assistant_responses = {
			type = "boolean",
			default = false,
			apply = "reload",
			desc = "Add the final response text to turn spans (mare.response).",
		},
		log_tool_content = {
			type = "boolean",
			default = false,
			apply = "reload",
			desc = "Add tool arguments and results to tool spans.",
		},
	},
	apply = function(ctx, cfg)
		local config = require("otel.config")
		local resolved, warnings = config.resolve(cfg)
		for _, warning in ipairs(warnings) do
			mare.log("warn", warning)
		end
		mare.config_set_warnings("otel", #warnings > 0 and warnings or nil)
		if not resolved then
			return
		end
		local counters = require("otel.metrics").new()
		local exporter = require("otel.export").new({
			traces = resolved.traces,
			metrics = resolved.metrics,
			timeout_ms = resolved.timeout_ms,
			resource = resolved.resource,
			counters = counters,
		})
		local spans = require("otel.spans").new({
			content = {
				prompts = cfg.log_user_prompts == true,
				responses = cfg.log_assistant_responses == true,
				tools = cfg.log_tool_content == true,
			},
			session_id = function()
				return ctx.session:info().session_id
			end,
			emit = exporter.push,
		})
		if resolved.traces then
			ctx:on("turn/started", spans.turn_started)
			ctx:on("turn/completed", spans.turn_completed)
			ctx:on("step/started", spans.step_started)
			ctx:on("step/completed", spans.step_completed)
			ctx:on("item/started", spans.item_started)
			ctx:on("item/completed", spans.item_completed)
		end
		if resolved.metrics then
			ctx:on("llm/usage", counters.record)
		end
		ctx:every(5000, function()
			exporter.flush()
		end)
		ctx:on("app/shutdown", function()
			spans.close_all()
			mare.task.timeout(math.min(2000, resolved.timeout_ms), exporter.drain)
		end)
	end,
}
