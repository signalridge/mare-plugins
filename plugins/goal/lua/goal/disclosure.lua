-- Live goal data reaches the model as a step disclosure, not in the system prompt: the view
-- carries token and time usage that change on every request, and a changing section would
-- rewrite the cached prompt prefix of the whole history. The model already sees the view in
-- every goal tool reply and goal-turn prompt, so a disclosure is sent only when the newest of
-- those shows another goal, lifecycle revision or fault than the current one.
local MAX_TEXT = 65536
local HEADER = "Current goal data (use get_goal for authoritative state):\n"
local TOOLS = { get_goal = true, create_goal = true, update_goal = true }

-- What identifies the model's picture of the goal. Usage counters are left out on purpose:
-- they change on every request and get_goal reports them on demand.
---@return { goal_id?: string, revision?: integer, fault?: string }
local function key_of(view)
	local g = type(view.goal) == "table" and view.goal or nil
	local ref = g and type(g.ref) == "table" and g.ref or {}
	return {
		goal_id = type(ref.goal_id) == "string" and ref.goal_id or nil,
		revision = math.type(ref.revision) and ref.revision or nil,
		fault = type(view.fault) == "string" and view.fault or nil,
	}
end

local function decode_view(text)
	local ok, view = pcall(mare.json.decode, text)
	return ok and type(view) == "table" and key_of(view) or false
end

local function text_of(msg)
	return require("mare_lib").tool_result_text(msg)
end

-- The key of the newest goal view in the messages; nil when none is in view, false when the
-- newest one cannot be read.
local function visible(messages)
	for i = #(messages or {}), 1, -1 do
		local msg = messages[i]
		local disclosure = msg.context_disclosure
		if disclosure and disclosure.namespace == "goal" then
			return type(disclosure.state) == "table"
					and key_of({
						goal = { ref = disclosure.state },
						fault = disclosure.state.fault,
					})
				or false
		end
		if msg.role == "tool_result" and TOOLS[msg.tool_name] and not msg.is_error then
			return decode_view(text_of(msg))
		end
		if msg.role == "user" and msg.source == "goal" then
			-- a goal-turn prompt ends with the view after its objective (runtime.lua kick)
			local tail = text_of(msg):match(".*\n</objective>\n(.*)$")
			if tail then
				return decode_view(tail)
			end
		end
	end
end

return function(ctx, runtime)
	local oversized_logged = false
	ctx.agent:step_participant("goal", function(_, step)
		local view = runtime.model_view()
		local current = key_of(view)
		local seen = visible(step.messages)
		if
			current.goal_id == nil
			and current.fault == nil
			and (seen == nil or (seen and seen.goal_id == nil and seen.fault == nil))
		then
			return nil
		end
		if
			seen
			and seen.goal_id == current.goal_id
			and seen.revision == current.revision
			and seen.fault == current.fault
		then
			return nil
		end
		if view.goal == nil then
			view.goal = mare.json.null
		end
		local text = HEADER .. mare.json.encode(view)
		if #text > MAX_TEXT then
			if not oversized_logged then
				oversized_logged = true
				mare.log("warn", "goal view is too large for a context disclosure; get_goal reports it")
			end
			return nil
		end
		return {
			state = { goal_id = current.goal_id, revision = current.revision, fault = current.fault },
			disclosures = { { source = "plugin.goal", text = text } },
		}
	end, { failure_policy = "defer", output = "transaction" })
end
