-- OTLP/JSON encoding helpers: attribute values, UnixNano timestamps and request envelopes.
local M = {}

M.SCOPE = { name = "mare.otel" }

-- `string(floor(ms)) .. "000000"`: Lua numbers lose precision past 2^53, so never multiply.
function M.nanos(ms)
	return string.format("%d", math.floor(ms)) .. "000000"
end

local function value(v)
	local kind = type(v)
	if kind == "boolean" then
		return { boolValue = v }
	elseif kind == "number" then
		if math.type(v) == "integer" or (v == math.floor(v) and math.abs(v) < 2 ^ 53) then
			return { intValue = string.format("%d", v) }
		end
		return { doubleValue = v }
	elseif kind == "table" then
		local values = {}
		for i, item in ipairs(v) do
			values[i] = value(item)
		end
		return { arrayValue = { values = mare.json.array(values) } }
	end
	return { stringValue = tostring(v) }
end

-- `map` is `{ key = value }`; nil values are skipped. Keys are sorted for stable output.
function M.attributes(map)
	local keys = {}
	for key in pairs(map) do
		keys[#keys + 1] = key
	end
	table.sort(keys)
	local out = {}
	for _, key in ipairs(keys) do
		out[#out + 1] = { key = key, value = value(map[key]) }
	end
	return mare.json.array(out)
end

function M.resource(attrs)
	return { attributes = M.attributes(attrs) }
end

-- Join already-encoded span JSON strings into one ExportTraceServiceRequest body.
function M.traces_body(resource_json, spans)
	return '{"resourceSpans":[{"resource":'
		.. resource_json
		.. ',"scopeSpans":[{"scope":'
		.. mare.json.encode(M.SCOPE)
		.. ',"spans":['
		.. table.concat(spans, ",")
		.. "]}]}]}"
end

function M.metrics_body(resource_json, metrics)
	return '{"resourceMetrics":[{"resource":'
		.. resource_json
		.. ',"scopeMetrics":[{"scope":'
		.. mare.json.encode(M.SCOPE)
		.. ',"metrics":'
		.. mare.json.encode(mare.json.array(metrics))
		.. "}]}]}"
end

return M
