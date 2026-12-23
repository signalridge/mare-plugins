-- memory: notes the model saves for later sessions, kept in private `mare.state` namespaces
-- (never in the repository), listed in each new session's prompt as reference data.
return {
	name = "memory",
	inject = { "tools", "context", "commands", "ui", "task" },
	apply = function(ctx)
		local store, index = require("memory.store"), require("memory.index")
		-- The index is read when the plugin starts and when the session changes, never after a
		-- write: a note saved mid-session reaches the prompt from the next session, even when
		-- something else rebuilds the prompt in between.
		local rendered
		local function reload()
			local text = index.render(store.load())
			if text ~= rendered then
				rendered = text
				ctx.context:invalidate()
			end
		end
		require("memory.tools")(ctx)
		require("memory.command")(ctx)
		ctx.context:section({
			name = "memory_notes",
			tag = "memory",
			order = 1600,
			interpolate = false,
			text = function()
				return rendered
			end,
		})
		ctx:on("session/changed", function()
			ctx:spawn(reload)
		end)
		ctx:spawn(reload)
	end,
}
