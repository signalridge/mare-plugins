-- Records each request's system prompt so the E2E can see which notes reach the model, and runs
-- MEMORY_COMMAND (a slash command line) once the app is ready, writing its result to
-- MEMORY_COMMAND_REPORT.
return {
	name = "memory-probe",
	inject = { "commands" },
	apply = function(ctx)
		local capture = mare.env("MEMORY_CAPTURE")
		ctx:on("request/build", function(req, ev)
			if capture then
				local old = mare.fs.read(capture) or ""
				assert(mare.fs.write(capture, old .. mare.json.encode({ system = req.system }) .. "\n"))
			end
			return ev.next(req)
		end)
		ctx:on("app/ready", function()
			local line, report = mare.env("MEMORY_COMMAND"), mare.env("MEMORY_COMMAND_REPORT")
			if line and report then
				local ok, res = pcall(ctx.commands.run, ctx.commands, line)
				assert(
					mare.fs.write(report, mare.json.encode({ ok = ok, result = ok and res.result or tostring(res) }))
				)
			end
		end)
	end,
}
