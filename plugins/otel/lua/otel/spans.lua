-- Turn / step / tool-call events -> OTLP spans, one trace per turn (GenAI semantic conventions).
--   invoke_agent mare            turn/started -> turn/completed
--   +- chat <model>              step/started -> step/completed (one span per attempt)
--   +- execute_tool <name>       item/started[tool_call] -> item/completed
-- Tool spans hang off the turn (tools run after the step stream ends); `mare.step.id` links them.
-- Turns are keyed by `turn_id`: a `turn/completed` listener may run a whole nested turn
-- before the outer turn's end reaches this plugin.
-- Listeners only update memory and hand finished spans to `emit`; they never yield.
local otlp = require("otel.otlp")

local M = {}

local MAX_CONTENT_BYTES = 64 * 1024
local KIND_INTERNAL, KIND_CLIENT = 1, 3
local STATUS_ERROR = 2

-- Content is exported only behind its own switch, capped at 64 KiB on a UTF-8 boundary.
local function put_content(attrs, key, text)
	if type(text) ~= "string" then
		return
	end
	if #text > MAX_CONTENT_BYTES then
		local cut = MAX_CONTENT_BYTES
		while cut > 0 and ((text:byte(cut + 1) or 0) & 0xC0) == 0x80 do
			cut = cut - 1
		end
		text = text:sub(1, cut)
		attrs[key .. ".truncated"] = true
	end
	attrs[key] = text
end

local function put_usage(attrs, usage)
	if type(usage) ~= "table" then
		return
	end
	attrs["gen_ai.usage.input_tokens"] = usage.input
	attrs["gen_ai.usage.output_tokens"] = usage.output
	attrs["gen_ai.usage.cache_read.input_tokens"] = usage.cache_read
	attrs["gen_ai.usage.cache_creation.input_tokens"] = usage.cache_write
end

local function error_type(ev)
	local err = ev.error
	return type(err) == "table" and err.code or ev.error_kind or "error"
end

local function model_of(model)
	if type(model) == "string" then
		return model, nil
	elseif type(model) == "table" then
		return model.ref or model.id, model.provider
	end
	return nil, nil
end

local function result_text(message)
	if type(message) ~= "table" or type(message.content) ~= "table" then
		return nil
	end
	local parts = {}
	for _, block in ipairs(message.content) do
		if type(block) == "table" and type(block.text) == "string" then
			parts[#parts + 1] = block.text
		end
	end
	return table.concat(parts, "\n")
end

-- opts: { content = { prompts, responses, tools }, session_id = fun(): string?, emit = fun(json: string) }
function M.new(opts)
	local self = { turns = {}, latest = nil, steps = {}, tools = {} }
	local content = opts.content

	local function open(name, kind, parent, attrs)
		return {
			name = name,
			kind = kind,
			trace_id = parent and parent.trace_id or mare.crypto.random_hex(16),
			span_id = mare.crypto.random_hex(8),
			parent_id = parent and parent.span_id or nil,
			start_ms = mare.task.now(),
			attrs = attrs,
			turn_id = parent and parent.turn_id,
		}
	end

	local function finish(span, end_ms, failed, unfinished)
		if unfinished then
			span.attrs["mare.span.unfinished"] = true
		end
		local out = {
			traceId = span.trace_id,
			spanId = span.span_id,
			parentSpanId = span.parent_id,
			name = span.name,
			kind = span.kind,
			startTimeUnixNano = otlp.nanos(span.start_ms),
			endTimeUnixNano = otlp.nanos(end_ms),
			attributes = otlp.attributes(span.attrs),
			status = failed and { code = STATUS_ERROR } or nil,
		}
		opts.emit(mare.json.encode(out))
	end

	local function close_children(turn_id, end_ms)
		for _, open_spans in ipairs({ self.steps, self.tools }) do
			for id, span in pairs(open_spans) do
				if span.turn_id == turn_id then
					finish(span, end_ms, false, true)
					open_spans[id] = nil
				end
			end
		end
	end

	-- The turn an event belongs to; items without a `turn_id` go to the latest turn.
	local function turn_of(ev)
		return self.turns[ev.turn_id or self.latest]
	end

	function self.turn_started(ev)
		local now = mare.task.now()
		local previous = self.turns[ev.turn_id]
		if previous then
			close_children(ev.turn_id, now)
			finish(previous, now, false, true)
		end
		local attrs = {
			["gen_ai.operation.name"] = "invoke_agent",
			["session.id"] = opts.session_id(),
			["mare.turn.id"] = ev.turn_id,
			["mare.turn.trigger"] = ev.trigger,
		}
		if content.prompts then
			put_content(attrs, "mare.prompt", ev.text)
		end
		local turn = open("invoke_agent mare", KIND_INTERNAL, nil, attrs)
		turn.turn_id = ev.turn_id
		self.turns[ev.turn_id] = turn
		self.latest = ev.turn_id
	end

	function self.turn_completed(ev)
		local turn = self.turns[ev.turn_id]
		if not turn then
			return
		end
		self.turns[ev.turn_id] = nil
		local now = mare.task.now()
		close_children(ev.turn_id, now)
		local attrs = turn.attrs
		attrs["mare.turn.status"] = ev.status
		attrs["mare.termination_reason"] = ev.termination_reason
		put_usage(attrs, ev.usage)
		local failed = ev.status == "failed"
		if failed then
			attrs["error.type"] = error_type(ev)
		end
		if content.responses then
			put_content(attrs, "mare.response", ev.text)
		end
		finish(turn, now, failed, false)
	end

	function self.step_started(ev)
		local turn = turn_of(ev)
		if not turn then
			return
		end
		local now = mare.task.now()
		local previous = self.steps[ev.step_id]
		if previous then
			finish(previous, now, false, true)
		end
		local model, provider = model_of(ev.model)
		self.steps[ev.step_id] = open(model and ("chat " .. model) or "chat", KIND_CLIENT, turn, {
			["gen_ai.operation.name"] = "chat",
			["gen_ai.request.model"] = model,
			["gen_ai.provider.name"] = provider,
			["mare.step.id"] = ev.step_id,
			["mare.step.attempt"] = ev.attempt,
		})
	end

	function self.step_completed(ev)
		local span = self.steps[ev.step_id]
		if not span then
			return
		end
		self.steps[ev.step_id] = nil
		local attrs = span.attrs
		put_usage(attrs, ev.usage)
		if type(ev.stop_reason) == "string" then
			attrs["gen_ai.response.finish_reasons"] = { ev.stop_reason }
		end
		local retry = ev.will_retry == true
		attrs["mare.step.will_retry"] = retry or nil
		local failed = retry or ev.status == "failed"
		if failed then
			attrs["error.type"] = error_type(ev)
		end
		finish(span, mare.task.now(), failed, false)
	end

	function self.item_started(ev)
		local item = ev.item
		local turn = turn_of(ev)
		if not turn or type(item) ~= "table" or item.type ~= "tool_call" then
			return
		end
		local attrs = {
			["gen_ai.operation.name"] = "execute_tool",
			["gen_ai.tool.name"] = item.name,
			["gen_ai.tool.call.id"] = item.tool_call_id,
			["mare.step.id"] = ev.step_id,
		}
		if content.tools and item.arguments ~= nil then
			local args = item.arguments
			put_content(attrs, "gen_ai.tool.call.arguments", type(args) == "string" and args or mare.json.encode(args))
		end
		self.tools[ev.item_id] = open("execute_tool " .. tostring(item.name), KIND_INTERNAL, turn, attrs)
	end

	function self.item_completed(ev)
		local span = self.tools[ev.item_id]
		if not span then
			return
		end
		self.tools[ev.item_id] = nil
		local item = not ev.item_omitted and type(ev.item) == "table" and ev.item or {}
		local status = item.result_status or ev.status
		span.attrs["mare.tool.result_status"] = status
		if content.tools then
			put_content(span.attrs, "gen_ai.tool.call.result", result_text(item.message))
		end
		finish(span, mare.task.now(), status == "error" or status == "failed", false)
	end

	-- Shutdown: end whatever is still open, marked `mare.span.unfinished`.
	function self.close_all()
		local now = mare.task.now()
		for turn_id, turn in pairs(self.turns) do
			self.turns[turn_id] = nil
			close_children(turn_id, now)
			finish(turn, now, false, true)
		end
	end

	return self
end

return M
