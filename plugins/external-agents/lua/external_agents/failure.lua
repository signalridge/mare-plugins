-- Failures cross the driver, the supervisor and the tool as raised `{code, message}` tables. A message
-- is a fixed line plus closed facts (stage, exit code, category), never stderr or a vendor payload.
local M = {}

---@param code string suffix of an `external_agent.*` error code
---@param message string
function M.raise(code, message)
	error({ code = "external_agent." .. code, message = message }, 0)
end

--- The failure behind a caught error. Anything not raised above came from decoding a frame of an
--- unexpected shape, so it is a protocol error; its text only goes to the debug log.
---@param err any
---@param label string
---@return external_agents.Failure
function M.from(err, label)
	if type(err) == "table" and err.code then
		return err
	end
	mare.log("debug", ("external-agents: %s: %s"):format(label, tostring(err)))
	return {
		code = "external_agent.protocol_error",
		message = label .. " sent a message mare does not understand.",
	}
end

return M
