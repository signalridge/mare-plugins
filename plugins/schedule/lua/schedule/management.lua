-- Schedule model management tools; CLI is a Mare UI adapter.
return function(ctx, domain, engine)
	local function call_domain(method, args, opts)
		local by_actor = engine and (method == "create" or method == "edit") and engine[method .. "_by"]
		if by_actor then
			return by_actor(ctx.session:info().session_id, args, opts)
		end
		return domain[method](nil, nil, args, opts)
	end
	local function invoke(method, args, tctx)
		if mare.agent_id then
			return {
				content = mare.json.encode({
					code = "subagent_session",
					message = "Delegated agents cannot manage scheduled tasks",
				}),
				is_error = true,
			}
		end
		local opts = tctx and { cancel = tctx.cancel }
		local result, err = call_domain(method, args, opts)
		return { content = mare.json.encode(result or err), is_error = result == nil }
	end
	local function destination(choice)
		return choice == "current" and { kind = "session", session_id = ctx.session:info().session_id }
			or { kind = choice }
	end
	local function object(properties, required)
		return {
			type = "object",
			additionalProperties = false,
			properties = properties,
			required = mare.json.array(required or {}),
		}
	end
	local function register(name, description, parameters, method, adapt, read)
		ctx.tools:register(name, {
			description = description,
			side_effect = read and "read" or "write",
			idempotent = read == true,
			parameters = parameters,
			execute = function(args, tctx)
				return invoke(method, adapt and adapt(args) or args, tctx)
			end,
		})
	end
	register(
		"schedule_create",
		"Save a durable scheduled instruction for the current durable session. RRULE has DTSTART then RRULE; use COUNT=1 for a one-shot. For approximate recurring times (e.g. hourly or around top/half hour), prefer off-peak minutes rather than 0 or 30 to avoid thundering herds. Current durable session targets use native inbox receipts. A saved definition or reservation is not delivery, and an inbox receipt is not model completion.",
		object({
			title = { type = "string" },
			prompt = { type = "string" },
			rrule = { type = "string" },
			target = { type = "string", enum = { "current" } },
		}, { "title", "prompt", "rrule", "target" }),
		"create",
		function(a)
			return {
				title = a.title,
				prompt = a.prompt,
				timing = { kind = "rrule", rrule = a.rrule },
				target = destination(a.target),
			}
		end
	)
	register(
		"schedule_list",
		"List durable Host definitions with active filter and bounded pagination; not the temporary /loop list.",
		object({ active = { type = "boolean" }, limit = { type = "integer" }, offset = { type = "integer" } }),
		"list",
		nil,
		true
	)
	register(
		"schedule_view",
		"Read one durable definition, committed occurrence, target, outstanding reservation and delivery error. A reservation is not an input receipt.",
		object({ id = { type = "string" } }, { "id" }),
		"view",
		nil,
		true
	)
	register(
		"schedule_edit",
		"Edit title/prompt/RRULE/target, pause/resume, or delete a durable task. Send expected_updated_at from the latest view for CAS. Deletion stops future dispatch; it is not cancellation of a delivered message.",
		object({
			id = { type = "string" },
			action = { type = "string", enum = { "update", "delete" } },
			title = { type = "string" },
			prompt = { type = "string" },
			rrule = { type = "string" },
			target = { type = "string", enum = { "current" } },
			active = { type = "boolean" },
			expected_updated_at = { type = "string" },
		}, { "id", "action" }),
		"edit",
		function(a)
			local request = { id = a.id, action = a.action, expected_updated_at = a.expected_updated_at }
			local patch = {
				title = a.title,
				prompt = a.prompt,
				active = a.active,
				timing = a.rrule and { kind = "rrule", rrule = a.rrule },
				target = a.target and destination(a.target),
			}
			if a.action == "update" or next(patch) ~= nil then
				request.patch = patch
			end
			return request
		end
	)
	ctx.commands:register("schedule", {
		description = "Durable definitions: list/view/create/edit/history/pause/resume/delete/run; JSON inputs for creation/editing",
		args = "<action> [JSON|id]",
		run = function(raw)
			local action, body = raw:match("^(%S+)%s*(.-)%s*$")
			action = action or "list"
			local method, args = action, {}
			if action == "pause" or action == "resume" or action == "delete" then
				local task, err = domain.view(nil, nil, { id = body })
				if not task then
					mare.ui.notify(err.message, "error")
					return { status = "rejected", reason = err.message }
				end
				method = "edit"
				args = {
					id = body,
					action = action == "delete" and "delete" or "update",
					expected_updated_at = task.updated_at,
					patch = action ~= "delete" and { active = action == "resume" } or nil,
				}
			elseif action == "view" or action == "run" then
				args = { id = body }
			elseif action == "history" then
				args = { id = body, limit = 20 }
			elseif action == "delete-inactive" then
				method = "delete_inactive"
			elseif action ~= "list" and action ~= "create" and action ~= "edit" and action ~= "limits" then
				mare.ui.notify("Unknown schedule action", "error")
				return { status = "rejected", reason = "Unknown action" }
			elseif action == "limits" then
				method = "delivery_limits"
			elseif body and body ~= "" then
				local decoded, err = mare.json.decode_lossless(body)
				if not decoded then
					mare.ui.notify(tostring(err), "error")
					return { status = "rejected", reason = tostring(err) }
				end
				args = decoded
			end
			local result, err = call_domain(method, args)
			local function format_list(res)
				local items = type(res) == "table" and res.items or nil
				if type(items) ~= "table" or #items == 0 then
					return "No scheduled tasks."
				end
				local lines = { "Scheduled tasks:" }
				for _, item in ipairs(items) do
					local rec = type(item) == "table" and type(item.record) == "table" and item.record or item
					local title = (type(rec) == "table" and (rec.title or rec.id)) or tostring(item)
					local id = type(rec) == "table" and rec.id or nil
					local details = {}
					if type(rec) == "table" and rec.kind then
						details[#details + 1] = tostring(rec.kind)
					end
					if type(item) == "table" and item.status then
						details[#details + 1] = tostring(item.status)
					end
					if type(rec) == "table" and rec.scheduled_at then
						details[#details + 1] = "next: " .. tostring(rec.scheduled_at)
					end
					local prefix = (id and id ~= title) and ("[" .. tostring(id) .. "] ") or ""
					local suffix = #details > 0 and (" (" .. table.concat(details, ", ") .. ")") or ""
					lines[#lines + 1] = "• " .. prefix .. tostring(title) .. suffix
				end
				return table.concat(lines, "\n")
			end
			local msg
			if not result then
				msg = err.code .. ": " .. err.message
			elseif action == "list" then
				msg = format_list(result)
			else
				msg = "Definition/history data (inbox receipt is not execution completion):\n"
					.. mare.json.encode(result)
			end
			mare.ui.notify(msg, result and "info" or "error")
			return result and { status = "completed" } or { status = "rejected", reason = err.message }
		end,
	})
end
