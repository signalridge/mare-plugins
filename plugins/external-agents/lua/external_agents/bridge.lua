-- Bridges vendor approval requests and user-input questions to mare's approvals service and UI.
-- Every approval is strictly single-use: only `allow`, `deny` and `abort` are offered, and any
-- dismissed, unavailable, cancelled or unexpected decision fails closed as `deny`.
local M = {}

---@class external_agents.Bridge
---@field approvals mare.ApprovalsService
local Bridge = {}
Bridge.__index = Bridge

---@param approvals mare.ApprovalsService
---@return external_agents.Bridge
function M.new(approvals)
	return setmetatable({ approvals = approvals }, Bridge)
end

local function ask_reason(label, cancel)
	local why = mare.ui.input({
		title = ("Tell %s why (optional — Enter to skip)"):format(label),
		placeholder = "e.g. use a safer alternative instead",
		cancel = cancel,
	})
	if cancel and cancel:is_cancelled() then
		return nil
	end
	why = type(why) == "string" and mare.text.sanitize(why):match("^%s*(.-)%s*$") or ""
	return why ~= "" and why or nil
end

---@param run external_agents.Run
---@param ask external_agents.Ask
---@param cancel mare.Token
---@return "allow"|"deny"|"abort", string? user_reason
function Bridge:approve(run, ask, cancel)
	if cancel and cancel:is_cancelled() then
		return "deny", nil
	end
	local origin = { label = run.label }
	if type(run.description) == "string" and run.description ~= "" then
		origin.task = run.description
	end
	local arguments = type(ask.arguments) == "table" and ask.arguments or {}
	local tool_name = run.label .. " · " .. ask.kind
	local action = {
		call = {
			name = tool_name,
			arguments = arguments,
			cwd = ask.cwd,
			origin = origin,
		},
		info = {
			unconfined = true,
			approval_detail = ask.command and { command = ask.command } or nil,
		},
		verdict = ask.reason and { reason = ask.reason } or nil,
	}
	local user_reason
	local result = self.approvals:request("external_agent", action, function()
		return { decision = "ask" }
	end, function(binding)
		if cancel and cancel:is_cancelled() then
			return { decision = "deny", reason = "approval cancelled", source = "cancelled" }
		end
		local choice, human_approval = mare.ui.approve({
			approval_binding = binding,
			approval_arguments = arguments,
			tool = tool_name,
			choices = { "allow", "deny", "abort" },
			origin = origin,
			reason = ask.reason,
			unconfined = true,
			cancel = cancel,
			wait_kind = "approval",
			wait_title = ("[%s] Allow %s?"):format(run.label, ask.summary),
		})
		if cancel and cancel:is_cancelled() then
			return { decision = "deny", reason = "approval cancelled", source = "cancelled" }
		end
		if choice == "allow" then
			return { decision = "allow", source = "user", human_approval = human_approval }
		elseif choice == "abort" then
			return { decision = "abort", reason = "aborted by the user", source = "user" }
		elseif choice == "deny" then
			local why = ask.supports_reason ~= false and ask_reason(run.label, cancel) or nil
			if cancel and cancel:is_cancelled() then
				return { decision = "deny", reason = "approval cancelled", source = "cancelled" }
			end
			user_reason = why
			return {
				decision = "deny",
				reason = why and ("declined by the user: " .. why) or "declined by the user",
				source = "user",
			}
		end
		return { decision = "deny", reason = "approval prompt dismissed or unavailable", source = "policy" }
	end, cancel)
	if result.decision == "allow" then
		return "allow", nil
	elseif result.decision == "abort" then
		return "abort", nil
	end
	return "deny", user_reason
end

---@param run external_agents.Run
---@param items mare.UiQuestionItem[]
---@param cancel mare.Token
---@return table<string, mare.UiQuestionAnswer>? answers nil when declined, gated or unavailable
function Bridge:questions(run, items, cancel)
	if (cancel and cancel:is_cancelled()) or self.approvals:gate("external_agent") then
		return nil
	end
	local res = mare.ui.questions({
		title = run.label,
		questions = items,
		cancel = cancel,
	})
	if type(res) ~= "table" or res.dismissed or type(res.answers) ~= "table" then
		return nil
	end
	return res.answers
end

return M
