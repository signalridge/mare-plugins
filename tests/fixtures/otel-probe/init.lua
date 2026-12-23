-- Test fixture for tests/e2e-otel.sh: with E2E_FOLLOW_UP=1, a `turn/completed` listener that
-- runs ahead of otel's runs one whole follow-up turn, so that turn starts and ends while the
-- first turn's end dispatch is still running.
return {
	name = "otel-probe",
	inject = { "agent" },
	apply = function(ctx)
		if mare.env("E2E_FOLLOW_UP") ~= "1" then
			return
		end
		local sent = false
		ctx:on("turn/completed", function()
			if not sent then
				sent = true
				ctx.agent:wait(ctx.agent:prompt("SENTINEL_FOLLOW_UP").turn_id)
			end
		end, { prepend = true })
	end,
}
