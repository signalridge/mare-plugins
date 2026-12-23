# otel

Opt-in OpenTelemetry export. Each turn becomes one OTLP trace, and token and cost usage become cumulative metrics. Data is sent as OTLP/HTTP JSON to a collector you run (Jaeger, Grafana Tempo, Honeycomb, Langfuse, an OpenTelemetry Collector, ...).

## Enabling

Export is off until you set `enabled = true`. The standard `OTEL_EXPORTER_OTLP_*` variables only configure the exporter: they never turn it on, so a collector endpoint exported for another program does not make mare send data.

```lua
mare.plugin("otel", {
  enabled = true,
  endpoint = "http://localhost:4318", -- or set OTEL_EXPORTER_OTLP_ENDPOINT
})
```

For one headless run: `mare --set plugins.otel.enabled=true -p "..."` with `OTEL_EXPORTER_OTLP_ENDPOINT` in the environment.

## Configuration

```lua
mare.plugin("otel", {
  enabled = false,                 -- required to export
  endpoint = nil,                  -- base URL; /v1/traces and /v1/metrics are appended
  headers = {},                    -- extra request headers (hidden in /config)
  log_user_prompts = false,        -- turn span attribute mare.prompt
  log_assistant_responses = false, -- turn span attribute mare.response
  log_tool_content = false,        -- tool span attributes gen_ai.tool.call.arguments / .result
})
```

The three content switches are independent of each other. Each exported content value is capped at 64 KiB; a cut value also carries `<attribute>.truncated = true`.

## Environment

| Variable | Effect |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Base URL when `endpoint` is not set (`/v1/<signal>` appended) |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT`, `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` | Full URL for one signal, used as is |
| `OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_EXPORTER_OTLP_<SIGNAL>_HEADERS` | `key=value,...` (URL-decoded); the `headers` option wins on the same name |
| `OTEL_EXPORTER_OTLP_TIMEOUT` | Per-request timeout in ms (default 10000, at most 30000) |
| `OTEL_EXPORTER_OTLP_PROTOCOL`, `OTEL_EXPORTER_OTLP_<SIGNAL>_PROTOCOL` | `http/json` and `http/protobuf` both send JSON; `grpc` is not supported and switches the signal off with a warning |
| `OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES` | Resource attributes (default `service.name = mare`); a malformed entry is skipped on its own |
| `OTEL_SDK_DISABLED=true` | Switches all export off |
| `OTEL_TRACES_EXPORTER=none`, `OTEL_METRICS_EXPORTER=none` | Switches one signal off |

`enabled = true` without any endpoint leaves the plugin idle and reports a config warning.

## What is exported

Spans follow the OpenTelemetry GenAI semantic conventions:

```
invoke_agent mare          one per turn: session.id, mare.turn.*, gen_ai.usage.*, error.type
├─ chat <model>            one per model step attempt: gen_ai.request.model, gen_ai.usage.*
└─ execute_tool <name>     one per tool call: gen_ai.tool.name, gen_ai.tool.call.id, mare.tool.result_status
```

Tool spans sit under the turn (tools run after the step's stream ends); `mare.step.id` links a tool call to its step. Failed turns, failed or retried steps and tool errors get status `ERROR`. Spans still open at shutdown are ended with `mare.span.unfinished = true`.

Metrics, from every provider request (including titles and compaction): `mare.token.usage` (`{token}`, by `gen_ai.token.type`, model, provider and `mare.purpose`) and `mare.cost.usage` (`USD`). Both are cumulative monotonic sums per plugin instance (`service.instance.id`).

By default only identifiers, names (including MCP tool names), statuses, counts, durations, models and providers leave the machine. Prompts, responses, tool arguments and tool results are exported only behind their switches. Nothing is written to disk.

## Failure behaviour

Exporting never blocks or fails a turn. Event listeners only queue finished spans; a 5-second timer sends at most one batch at a time (up to 512 spans or 4 MiB), and shutdown drains the rest within 2 seconds. The queue holds at most 2048 spans and 16 MiB; beyond that new spans are dropped and counted. A transport error, 429 or 5xx keeps the batch for the next period; any other status drops it. Collector redirects are not followed, so credential headers stay with the configured collector. Each kind of failure is logged once until export recovers.

## Requirements

Injects `task` and `session`. See [docs/plugins.md](../../docs/plugins.md#otel) for full details.
