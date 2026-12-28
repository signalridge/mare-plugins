-- The checklist reaches the model as a step disclosure, not a system prompt section: a section
-- that changes on every todo_write would rewrite the cached prompt prefix of the whole history.
-- A disclosure is sent only when the newest checklist the model can see differs from the
-- current one, so the todo_write result itself carries an update.
local MAX_TEXT = 65536

local function items_of(todos)
	local out = {}
	if type(todos) == "table" then
		for i, item in ipairs(todos) do
			out[i] = type(item) == "table" and { content = item.content, status = item.status } or {}
		end
	end
	return out
end

local function same(a, b)
	if #a.todos ~= #b.todos or a.explanation ~= b.explanation then
		return false
	end
	for i, item in ipairs(a.todos) do
		local other = b.todos[i]
		if item.content ~= other.content or item.status ~= other.status then
			return false
		end
	end
	return true
end

local function checklist(todos, explanation)
	return { todos = items_of(todos), explanation = type(explanation) == "string" and explanation or nil }
end

local function decode(text)
	local ok, value = pcall(mare.json.decode, text)
	if ok and type(value) == "table" then
		return checklist(value.todos, value.explanation)
	end
end

-- The newest checklist in the messages: a todo disclosure or a successful todo_write result.
-- Returns nil when neither is present (a new session or after compaction), false when the
-- newest carrier cannot be read.
local function visible(messages)
	for i = #(messages or {}), 1, -1 do
		local msg = messages[i]
		local disclosure = msg.context_disclosure
		if disclosure and disclosure.namespace == "todo" then
			local state = disclosure.state
			return type(state) == "table" and type(state.json) == "string" and decode(state.json) or false
		end
		if msg.role == "tool_result" and msg.tool_name == "todo_write" and not msg.is_error then
			return decode(require("mare_lib").tool_result_text(msg)) or false
		end
	end
end

return function(ctx, state)
	local oversized_logged = false
	ctx.agent:step_participant("todo", function(_, step)
		if mare.mode == "child" then
			return nil
		end
		local current = checklist(state.todos, state.explanation)
		local seen = visible(step.messages)
		-- nothing to show and nothing stale in view, or the model already sees this checklist
		if #current.todos == 0 and (seen == nil or (seen and #seen.todos == 0)) then
			return nil
		end
		if seen and same(seen, current) then
			return nil
		end
		local json = mare.json.encode({
			todos = state.todos == nil and mare.json.null or state.todos,
			explanation = state.explanation,
		})
		local text = #current.todos == 0 and "Task checklist cleared." or ("Current task checklist (data):\n" .. json)
		if #text > MAX_TEXT then
			if not oversized_logged then
				oversized_logged = true
				mare.log("warn", "todo checklist is too large for a context disclosure; the tool result carries it")
			end
			return nil
		end
		return { state = { json = json }, disclosures = { { source = "plugin.todo", text = text } } }
	end, { failure_policy = "defer", output = "transaction" })
end
