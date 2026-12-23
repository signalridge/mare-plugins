-- The model-facing tools: `memory` (add/forget, hidden in subagents) and read-only `memory_list`.
local store = require("memory.store")

local SAVED = "Saved; it enters the prompt from the next session."
local DUPLICATE = "Already saved; nothing changed."
local FORGOTTEN = "Forgotten; later sessions no longer see it."

local function failure(err)
	return { content = err.message, is_error = true, error_code = err.code }
end

local function result_text(result)
	if type(result.content) == "string" then
		return result.content
	end
	local parts = {}
	for _, block in ipairs(type(result.content) == "table" and result.content or {}) do
		if type(block) == "table" and type(block.text) == "string" then
			parts[#parts + 1] = block.text
		end
	end
	return table.concat(parts, "\n")
end

-- The one-line transcript notice every write leaves.
local function render(args, result)
	if not result then
		return mare.ui.Line("Updating memory…")
	end
	if result.is_error or result.cancelled then
		return mare.ui.Line({ mare.ui.Span("Memory not changed: ", "error"), result_text(result) })
	end
	local d = result.details or {}
	local verb = args.action == "forget" and "Forgot" or d.duplicate and "Already remembered" or "Remembered"
	return mare.ui.Line({
		mare.ui.Span(("%s %s note [%s]: "):format(verb, tostring(d.scope), tostring(d.id)), { fg = "muted" }),
		mare.ui.Span(tostring(d.text or "")),
	})
end

return function(ctx)
	ctx.tools:register("memory", {
		description = "Save a short fact worth knowing in later sessions (how to build or test this project, "
			.. "a user preference, a decision and its reason) or forget a saved note by id. `project` notes "
			.. "apply only to this project, `user` notes to every project. Keep a note to one line. Don't save "
			.. "secrets, one-off task details, or rules every contributor must follow (those belong in "
			.. "AGENTS.md). Forget a note as soon as you find it is wrong or stale. A saved note reaches the "
			.. "prompt from the next session.",
		side_effect = "write",
		idempotent = false,
		-- Subagents read the index but do not write to it.
		enabled = function()
			return mare.mode ~= "child"
		end,
		parameters = {
			type = "object",
			additionalProperties = false,
			required = { "action" },
			properties = {
				action = {
					type = "string",
					enum = { "add", "forget" },
					description = "add saves `text`; forget deletes the note `id`.",
				},
				scope = {
					type = "string",
					enum = { "project", "user" },
					description = "For add: project (default) or user.",
				},
				text = { type = "string", description = "For add: the note, one line, at most 300 characters." },
				id = { type = "string", description = "For forget: the note id, as shown in brackets in the index." },
			},
		},
		summary = function(args)
			if args.action == "forget" then
				return ("Memory(forget %s)"):format(tostring(args.id))
			end
			return ("Memory(add %s)"):format(args.scope or "project")
		end,
		render = render,
		execute = function(args, tctx)
			local cancel = tctx and tctx.cancel
			local res, err
			if args.action == "add" then
				local scope = args.scope or "project"
				local text, redacted = store.clean(args.text)
				if not text then
					return failure(redacted)
				end
				res, err = store.add(scope, text, cancel)
				if res then
					res.redacted = redacted or nil
					res.message = res.duplicate and DUPLICATE or SAVED
				end
			else
				if type(args.id) ~= "string" or args.id == "" then
					return failure({ code = "invalid_id", message = "id is required to forget a note" })
				end
				res, err = store.forget(args.id, cancel)
				if res then
					res.message = FORGOTTEN
				end
			end
			if not res then
				return failure(err)
			end
			return { content = mare.json.encode(res), details = res }
		end,
	})

	ctx.tools:register("memory_list", {
		description = "List every saved memory note with its id, scope and creation time. The notes index in "
			.. "the prompt leaves notes out when it is full and does not show changes made in this session.",
		side_effect = "read",
		parameters = {
			type = "object",
			additionalProperties = false,
			properties = {
				scope = {
					type = "string",
					enum = { "project", "user", "all" },
					description = "Which notes to list (default all).",
				},
			},
		},
		summary = function(args)
			return ("MemoryList(%s)"):format(args.scope or "all")
		end,
		execute = function(args)
			local wanted = args.scope or "all"
			local out = { notes = mare.json.array({}) }
			for _, scope in ipairs(store.SCOPES) do
				if wanted == "all" or wanted == scope then
					local entries, err = store.read(scope)
					if entries then
						for i = #entries, 1, -1 do
							local e = entries[i]
							out.notes[#out.notes + 1] =
								{ id = e.id, scope = scope, text = e.text, created_at = e.created_at }
						end
					else
						out.errors = out.errors or {}
						out.errors[scope] = err.message
					end
				end
			end
			if out.errors and #out.notes == 0 then
				local msgs = {}
				for _, msg in pairs(out.errors) do
					msgs[#msgs + 1] = msg
				end
				return failure({ code = "unavailable", message = table.concat(msgs, "; ") })
			end
			return { content = mare.json.encode(out) }
		end,
	})
end
