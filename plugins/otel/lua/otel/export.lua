-- Bounded span queue and the OTLP/HTTP JSON sender. Exporting never fails or blocks a turn:
-- listeners only enqueue, every request has a timeout, every error is caught, and each kind of
-- failure is logged once until the next success.
local config = require("otel.config")
local otlp = require("otel.otlp")

local M = {}

local MAX_SPANS = 2048
local MAX_BYTES = 16 * 1024 * 1024
local BATCH_SPANS = 512
local BATCH_BYTES = 4 * 1024 * 1024

local function redact(text)
	return (tostring(text):gsub("(%a[%w+.-]*://)[^/@%s]*@", "%1***@"):sub(1, 300))
end

-- opts: { traces?, metrics?, timeout_ms, resource, counters }
function M.new(opts)
	local self = {}
	local resource_json = mare.json.encode(otlp.resource(opts.resource))
	local counters = opts.counters
	local queue, queued_bytes, dropped = {}, 0, 0
	local failing = {}

	local function trim()
		while #queue > MAX_SPANS or queued_bytes > MAX_BYTES do
			queued_bytes = queued_bytes - #queue[#queue]
			queue[#queue] = nil
			dropped = dropped + 1
		end
	end

	-- A finished span (encoded JSON). A full buffer drops the new span and counts it.
	function self.push(json)
		if #queue >= MAX_SPANS or queued_bytes + #json > MAX_BYTES then
			dropped = dropped + 1
			return
		end
		queue[#queue + 1] = json
		queued_bytes = queued_bytes + #json
	end

	local function take()
		local n, bytes = 0, 0
		while n < #queue and n < BATCH_SPANS do
			local size = #queue[n + 1]
			if n > 0 and bytes + size > BATCH_BYTES then
				break
			end
			n, bytes = n + 1, bytes + size
		end
		local batch = table.move(queue, 1, n, 1, {})
		queue = table.move(queue, n + 1, #queue, 1, {})
		queued_bytes = queued_bytes - bytes
		return batch, bytes
	end

	local function put_back(batch, bytes)
		queue = table.move(queue, 1, #queue, #batch + 1, batch)
		queued_bytes = queued_bytes + bytes
		trim()
	end

	-- "ok", "retry" (transport error, 429, 5xx) or "drop" (any other status, including 3xx:
	-- redirects are never followed so credential headers stay with the configured collector).
	local function send(signal, target, body)
		local ok, status = pcall(function()
			local response = mare.http.request({
				url = target.url,
				method = "POST",
				headers = target.headers,
				body = body,
				timeout_ms = opts.timeout_ms,
				connect_timeout_ms = opts.timeout_ms,
				redirect = "manual",
			})
			local code = response.status
			response:close()
			return code
		end)
		local outcome, detail
		if not ok then
			outcome, detail = "retry", redact(status)
		elseif status >= 200 and status < 300 then
			outcome = "ok"
		elseif status == 429 or status >= 500 then
			outcome, detail = "retry", "HTTP " .. status
		else
			outcome, detail = "drop", "HTTP " .. status
		end
		if outcome == "ok" then
			if failing[signal] then
				failing[signal] = nil
				mare.log("info", ("%s export recovered"):format(signal))
			end
		else
			local kind = outcome .. ":" .. (ok and tostring(status) or "transport")
			if failing[signal] ~= kind then
				failing[signal] = kind
				mare.log(
					"warn",
					("%s export to %s failed (%s); %s"):format(
						signal,
						config.redact_url(target.url),
						detail,
						outcome == "retry" and "will retry" or "not retried"
					)
				)
			end
		end
		return outcome
	end

	local function flush_traces()
		if #queue == 0 then
			return false
		end
		local batch, bytes = take()
		local outcome = send("traces", opts.traces, otlp.traces_body(resource_json, batch))
		if outcome == "retry" then
			put_back(batch, bytes)
			return false
		end
		if outcome == "ok" and dropped > 0 then
			mare.log("warn", ("dropped %d spans while the export buffer was full"):format(dropped))
			dropped = 0
		end
		return #queue > 0
	end

	-- `force` resends unchanged cumulative values (shutdown: a tick's send may have been cut off).
	local function flush_metrics(force)
		if not opts.metrics or not (counters.dirty or force) then
			return
		end
		counters.dirty = false
		local metrics = counters.snapshot()
		if #metrics > 0 and send("metrics", opts.metrics, otlp.metrics_body(resource_json, metrics)) == "retry" then
			counters.dirty = true
		end
	end

	-- Periodic tick (`ctx:every` runs ticks one after another): at most one trace batch plus
	-- changed metrics.
	function self.flush()
		local ok, err = pcall(function()
			flush_traces()
			flush_metrics(false)
		end)
		if not ok then
			mare.log("warn", "export failed: " .. redact(err))
		end
	end

	-- Shutdown: send everything queued until a batch fails, then the final metrics. It does not
	-- wait for an in-flight tick (OTLP needs no ordering); the caller bounds it with a deadline.
	function self.drain()
		local ok, err = pcall(function()
			while flush_traces() do
			end
			flush_metrics(true)
		end)
		if not ok then
			mare.log("warn", "export failed: " .. redact(err))
		end
	end

	return self
end

return M
