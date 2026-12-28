-- The plan-mode policy reaches the model as a step disclosure on each transition instead of a
-- system prompt section that comes and goes: a changing section would rewrite the cached prompt
-- prefix of the whole history. Entry discloses the configured policy, exit one fixed notice.
local ENDED = "Plan mode ended. Its instructions and write restriction no longer apply."

return function(ctx, cfg, state)
	-- Whether the newest plan-mode notice in view says plan mode is on: nil when none is in view
	-- (a fresh session, or compaction removed it). The user-switch narration counts for an exit.
	local function shown(messages)
		local off = state.narration(false)
		for i = #(messages or {}), 1, -1 do
			local msg = messages[i]
			local disclosure = msg.context_disclosure
			if disclosure and disclosure.namespace == "plan-mode" then
				return type(disclosure.state) == "table" and disclosure.state.active == true
			end
			if msg.role == "user" and msg.notification and require("mare_lib").tool_result_text(msg) == off then
				return false
			end
		end
	end
	ctx.agent:step_participant("plan-mode", function(_, step)
		local active = state.request_active() == true
		local visible = shown(step.messages)
		if active == (visible == true) then
			return nil
		end
		return {
			state = { active = active },
			disclosures = { { source = "plugin.plan-mode", text = active and cfg.section or ENDED } },
		}
	end, { failure_policy = "defer", output = "transaction" })
end
