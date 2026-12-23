-- Resolve the otel plugin options and the standard OTEL_* environment into per-signal exporters.
-- The environment supplies endpoints, headers, protocol and timeout; it never enables export
-- on its own (`enabled = true` is required), but OTEL_SDK_DISABLED / OTEL_<SIGNAL>_EXPORTER=none
-- still switch a signal off as the OpenTelemetry specification defines.
local M = {}

M.DEFAULT_TIMEOUT_MS = 10000
M.MAX_TIMEOUT_MS = 30000

local function env(name)
	local value = mare.env.get(name)
	if type(value) ~= "string" then
		return nil
	end
	value = value:match("^%s*(.-)%s*$")
	return value ~= "" and value or nil
end

local function url_decode(s)
	return (s:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

-- W3C baggage-style `k=v,k2=v2` lists (OTEL_EXPORTER_OTLP_HEADERS, OTEL_RESOURCE_ATTRIBUTES).
-- A malformed entry is skipped on its own instead of discarding the whole variable.
function M.parse_pairs(raw, into)
	into = into or {}
	for entry in (raw or ""):gmatch("[^,]+") do
		local key, value = entry:match("^%s*([^=]-)%s*=%s*(.-)%s*$")
		if key and key ~= "" and value ~= "" then
			into[url_decode(key)] = url_decode(value)
		end
	end
	return into
end

-- Hide `user:pass@` before a URL reaches a log line.
function M.redact_url(url)
	return (url:gsub("^(%a[%w+.-]*://)[^/@]*@", "%1***@"))
end

-- Returns the signal's exporter target, or nil plus `true` when OTEL_<SIGNAL>_EXPORTER=none.
local function signal(cfg, name, warnings)
	local upper = name:upper()
	local exporter = (env("OTEL_" .. upper .. "_EXPORTER") or "otlp"):lower()
	if exporter == "none" then
		return nil, true
	end
	if exporter ~= "otlp" then
		warnings[#warnings + 1] = ("otel: OTEL_%s_EXPORTER=%s is not supported (only otlp); %s export is off"):format(
			upper,
			exporter,
			name
		)
		return nil
	end
	local protocol = (env("OTEL_EXPORTER_OTLP_" .. upper .. "_PROTOCOL") or env("OTEL_EXPORTER_OTLP_PROTOCOL") or ""):lower()
	if protocol == "grpc" then
		warnings[#warnings + 1] = ("otel: OTLP gRPC is not supported (use http/json); %s export is off"):format(name)
		return nil
	end
	local url
	if type(cfg.endpoint) == "string" and cfg.endpoint ~= "" then
		url = cfg.endpoint:gsub("/+$", "") .. "/v1/" .. name
	else
		url = env("OTEL_EXPORTER_OTLP_" .. upper .. "_ENDPOINT")
		if not url then
			local base = env("OTEL_EXPORTER_OTLP_ENDPOINT")
			url = base and (base:gsub("/+$", "") .. "/v1/" .. name)
		end
	end
	if not url then
		return nil
	end
	if not url:match("^[Hh][Tt][Tt][Pp][Ss]?://[^/]") then
		warnings[#warnings + 1] = ("otel: endpoint %s is not an http(s) URL; %s export is off"):format(
			M.redact_url(url),
			name
		)
		return nil
	end
	local headers = M.parse_pairs(env("OTEL_EXPORTER_OTLP_HEADERS"))
	M.parse_pairs(env("OTEL_EXPORTER_OTLP_" .. upper .. "_HEADERS"), headers)
	for key, value in pairs(type(cfg.headers) == "table" and cfg.headers or {}) do
		headers[tostring(key)] = tostring(value)
	end
	headers["Content-Type"] = "application/json"
	return { url = url, headers = headers }
end

-- Returns `{ traces?, metrics?, timeout_ms, resource }` or nil when nothing exports, plus the
-- configuration warnings to surface.
function M.resolve(cfg)
	local warnings = {}
	if cfg.enabled ~= true or (env("OTEL_SDK_DISABLED") or ""):lower() == "true" then
		return nil, warnings
	end
	local traces, traces_off = signal(cfg, "traces", warnings)
	local metrics, metrics_off = signal(cfg, "metrics", warnings)
	if not traces and not metrics then
		if #warnings == 0 and not (traces_off and metrics_off) then
			warnings[1] = "otel: enabled but no endpoint is set (endpoint option or OTEL_EXPORTER_OTLP_ENDPOINT)"
		end
		return nil, warnings
	end
	local timeout_ms = tonumber(env("OTEL_EXPORTER_OTLP_TIMEOUT") or "") or M.DEFAULT_TIMEOUT_MS
	timeout_ms = math.max(1, math.min(M.MAX_TIMEOUT_MS, math.floor(timeout_ms)))
	local resource = M.parse_pairs(env("OTEL_RESOURCE_ATTRIBUTES"))
	resource["service.name"] = env("OTEL_SERVICE_NAME") or resource["service.name"] or "mare"
	resource["service.version"] = mare.version
	resource["service.instance.id"] = mare.crypto.random_hex(16)
	resource["host.name"] = resource["host.name"] or mare.env.hostname()
	return { traces = traces, metrics = metrics, timeout_ms = timeout_ms, resource = resource }, warnings
end

return M
