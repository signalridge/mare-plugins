-- Cumulative token and cost counters from `llm/usage` (every provider request, any purpose).
-- Cumulative sums need no buffering: a failed export is simply superseded by the next one.
local otlp = require("otel.otlp")

local M = {}

local TOKEN_TYPES = { "input", "output", "cache_read", "cache_write", "reasoning" }
local CUMULATIVE = 2

function M.new()
	local self = { dirty = false }
	local start = otlp.nanos(mare.task.now())
	local tokens, costs = {}, {}

	local function add(series, key, attrs, amount)
		local point = series[key]
		if not point then
			point = { attrs = attrs, value = 0 }
			series[key] = point
		end
		point.value = point.value + amount
		self.dirty = true
	end

	function self.record(ev)
		local usage = ev.usage
		if type(usage) ~= "table" then
			return
		end
		local model, provider, purpose = tostring(ev.model_ref), tostring(ev.provider_id), tostring(ev.purpose)
		local base = model .. "\0" .. provider .. "\0" .. purpose
		for _, kind in ipairs(TOKEN_TYPES) do
			local amount = usage[kind]
			if type(amount) == "number" and amount > 0 then
				add(tokens, kind .. "\0" .. base, {
					["gen_ai.token.type"] = kind,
					["gen_ai.request.model"] = model,
					["gen_ai.provider.name"] = provider,
					["mare.purpose"] = purpose,
				}, amount)
			end
		end
		if type(usage.cost) == "number" and usage.cost > 0 then
			add(costs, base, {
				["gen_ai.request.model"] = model,
				["gen_ai.provider.name"] = provider,
				["mare.purpose"] = purpose,
			}, usage.cost)
		end
	end

	local function sum(name, unit, series, field, now)
		local points = {}
		for _, point in pairs(series) do
			points[#points + 1] = {
				attributes = otlp.attributes(point.attrs),
				startTimeUnixNano = start,
				timeUnixNano = now,
				[field] = field == "asInt" and string.format("%d", point.value) or point.value,
			}
		end
		if #points == 0 then
			return nil
		end
		return {
			name = name,
			unit = unit,
			sum = {
				aggregationTemporality = CUMULATIVE,
				isMonotonic = true,
				dataPoints = mare.json.array(points),
			},
		}
	end

	-- The current totals as OTLP metrics (empty when nothing was recorded yet).
	function self.snapshot()
		local now = otlp.nanos(mare.task.now())
		local out = {}
		out[#out + 1] = sum("mare.token.usage", "{token}", tokens, "asInt", now)
		out[#out + 1] = sum("mare.cost.usage", "USD", costs, "asDouble", now)
		return out
	end

	return self
end

return M
