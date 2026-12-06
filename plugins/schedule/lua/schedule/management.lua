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
			local payload = {
				code = "subagent_session",
				message = "Delegated agents cannot manage scheduled tasks",
			}
			return {
				content = mare.json.encode(payload),
				details = payload,
				is_error = true,
			}
		end
		local opts = tctx and { cancel = tctx.cancel }
		local result, err = call_domain(method, args, opts)
		return { content = mare.json.encode(result or err), details = result or err, is_error = result == nil }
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
	local function extract_text(res, fallback)
		if type(res) ~= "table" then
			return fallback
		end
		if type(res.content) == "string" or type(res.content) == "table" then
			local txt = require("mare_lib").tool_result_text(res)
			if txt ~= "" then
				return txt
			end
			return fallback
		end
		return res.content ~= nil and tostring(res.content) or fallback
	end
	local function decode_result(res)
		if type(res) ~= "table" then
			return nil
		end
		if type(res.details) == "table" then
			return res.details
		end
		local text = extract_text(res)
		if type(text) ~= "string" or text == "" then
			return nil
		end
		local ok, decoded = pcall(mare.json.decode, text)
		return ok and type(decoded) == "table" and decoded or nil
	end
	local function task_summary_text(task)
		local rec = type(task) == "table" and type(task.record) == "table" and task.record or task
		local title = type(rec) == "table" and (rec.title or rec.id) or "?"
		local id = type(rec) == "table" and rec.id or nil
		local parts = {}
		if type(rec) == "table" and rec.kind then
			parts[#parts + 1] = tostring(rec.kind)
		end
		if type(task) == "table" and task.status then
			parts[#parts + 1] = tostring(task.status)
		end
		if type(rec) == "table" and rec.scheduled_at then
			parts[#parts + 1] = "next: " .. tostring(rec.scheduled_at)
		end
		local prefix = (id and id ~= title) and ("[" .. tostring(id) .. "] ") or ""
		local suffix = #parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or ""
		return prefix .. tostring(title) .. suffix
	end
	local function format_list_lines(res)
		local items = type(res) == "table" and res.items or nil
		if type(items) ~= "table" or #items == 0 then
			return { "No scheduled tasks." }
		end
		local lines = { ("Scheduled tasks (%d):"):format(#items) }
		for _, item in ipairs(items) do
			lines[#lines + 1] = "• " .. task_summary_text(item)
		end
		return lines
	end
	local function format_task_detail(task)
		local rec = type(task) == "table" and type(task.record) == "table" and task.record or {}
		local lines = {
			"Task: " .. task_summary_text(task),
		}
		if rec.prompt and rec.prompt ~= "" then
			lines[#lines + 1] = "Prompt: " .. tostring(rec.prompt)
		end
		if type(task.target) == "table" and task.target.kind then
			local tdesc = tostring(task.target.kind)
			if task.target.session_id then
				tdesc = tdesc .. " (" .. tostring(task.target.session_id) .. ")"
			end
			lines[#lines + 1] = "Target: " .. tdesc
		end
		if type(task.delivery_history) == "table" and type(task.delivery_history.records) == "table" then
			lines[#lines + 1] = "Delivery receipts: " .. tostring(#task.delivery_history.records)
		end
		if task.recovery_required then
			lines[#lines + 1] = "Recovery required: pending reservation"
		end
		if task.delivery_floor_ends_at then
			lines[#lines + 1] = "Delivery floor ends at: " .. tostring(task.delivery_floor_ends_at)
		end
		if task.last_error then
			lines[#lines + 1] = "Last error: "
				.. tostring(
					type(task.last_error) == "table" and (task.last_error.message or task.last_error.code)
						or task.last_error
				)
		end
		lines[#lines + 1] = "Note: an inbox receipt is not execution completion."
		return lines
	end
	local function format_history_text(res)
		local records = type(res) == "table" and res.records or nil
		local id = type(res) == "table" and res.id or "?"
		if type(records) ~= "table" or #records == 0 then
			return ("No delivery receipts for task %s (inbox receipt is not execution completion)."):format(
				tostring(id)
			)
		end
		local lines = {
			("Delivery history for %s (%d shown, inbox receipt is not execution completion):"):format(
				tostring(id),
				#records
			),
		}
		for _, r in ipairs(records) do
			if type(r) == "table" then
				local parts = {}
				if r.recorded_at or r.occurred_at or r.at then
					parts[#parts + 1] = tostring(r.recorded_at or r.occurred_at or r.at)
				end
				if r.outcome or r.status or r.phase then
					parts[#parts + 1] = tostring(r.outcome or r.status or r.phase)
				end
				local rid = r.input_id or r.message_id
				if rid then
					parts[#parts + 1] = "receipt=" .. tostring(rid)
				end
				if r.error or r.reason then
					parts[#parts + 1] = tostring(r.error or r.reason)
				end
				lines[#lines + 1] = "• " .. (#parts > 0 and table.concat(parts, " | ") or "receipt")
			end
		end
		return table.concat(lines, "\n")
	end
	local function ui_text(text, hl)
		if mare and mare.ui and type(mare.ui.Line) == "function" and type(mare.ui.Span) == "function" then
			local span = mare.ui.Span(text)
			if hl then
				span = span:hl(hl)
			end
			return mare.ui.Line({ span })
		end
		return text
	end
	local function ui_lines(nodes)
		if mare and mare.ui and type(mare.ui.Lines) == "function" then
			return mare.ui.Lines(nodes)
		end
		local parts = {}
		for i, n in ipairs(nodes) do
			parts[i] = tostring(n)
		end
		return table.concat(parts, "\n")
	end
	local function render_json_error(res)
		local d = decode_result(res)
		local msg = (d and type(d.message) == "string" and d.message ~= "" and d.message)
			or extract_text(res, "Schedule error")
		return ui_text(tostring(msg), "MareError")
	end
	local function register(name, description, parameters, method, adapt, read, meta)
		ctx.tools:register(name, {
			description = description,
			side_effect = read and "read" or "write",
			idempotent = read == true,
			parameters = parameters,
			summary = meta and meta.summary or nil,
			render = meta and meta.render or nil,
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
		end,
		false,
		{
			summary = function(a)
				return ("ScheduleCreate(%s)"):format(tostring(a and a.title or "?"))
			end,
			render = function(_, res, expanded)
				if res and res.is_error then
					return render_json_error(res)
				end
				local d = decode_result(res)
				if not d then
					return ui_text(extract_text(res, "Scheduled task created"))
				end
				if expanded then
					local out = {}
					for _, line in ipairs(format_task_detail(d)) do
						out[#out + 1] = ui_text(line)
					end
					return ui_lines(out)
				end
				return ui_text("Scheduled " .. task_summary_text(d))
			end,
		}
	)
	register(
		"schedule_list",
		"List durable Host definitions with active filter and bounded pagination; not the temporary /loop list.",
		object({ active = { type = "boolean" }, limit = { type = "integer" }, offset = { type = "integer" } }),
		"list",
		nil,
		true,
		{
			summary = function(a)
				if type(a) == "table" and a.active ~= nil then
					return ("ScheduleList(active=%s)"):format(tostring(a.active))
				end
				return "ScheduleList"
			end,
			render = function(_, res, expanded)
				if res and res.is_error then
					return render_json_error(res)
				end
				local d = decode_result(res)
				if not d then
					return ui_text(extract_text(res, "Schedule list"))
				end
				local lines = format_list_lines(d)
				if not expanded then
					return ui_text(lines[1])
				end
				local out = {}
				for _, line in ipairs(lines) do
					out[#out + 1] = ui_text(line)
				end
				return ui_lines(out)
			end,
		}
	)
	register(
		"schedule_view",
		"Read one durable definition, committed occurrence, target, outstanding reservation and delivery error. A reservation is not an input receipt.",
		object({ id = { type = "string" } }, { "id" }),
		"view",
		nil,
		true,
		{
			summary = function(a)
				return ("ScheduleView(%s)"):format(tostring(a and a.id or "?"))
			end,
			render = function(_, res, expanded)
				if res and res.is_error then
					return render_json_error(res)
				end
				local d = decode_result(res)
				if not d then
					return ui_text(extract_text(res, "Schedule view"))
				end
				if expanded then
					local out = {}
					for _, line in ipairs(format_task_detail(d)) do
						out[#out + 1] = ui_text(line)
					end
					return ui_lines(out)
				end
				return ui_text(task_summary_text(d))
			end,
		}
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
		end,
		false,
		{
			summary = function(a)
				return ("ScheduleEdit(%s: %s)"):format(
					tostring(a and a.action or "update"),
					tostring(a and a.id or "?")
				)
			end,
			render = function(_, res, expanded)
				if res and res.is_error then
					return render_json_error(res)
				end
				local d = decode_result(res)
				if not d then
					return ui_text(extract_text(res, "Schedule updated"))
				end
				if d.deleted then
					return ui_text(("Deleted scheduled task %s"):format(tostring(d.id or "?")))
				end
				if expanded then
					local out = {}
					for _, line in ipairs(format_task_detail(d)) do
						out[#out + 1] = ui_text(line)
					end
					return ui_lines(out)
				end
				return ui_text("Updated " .. task_summary_text(d))
			end,
		}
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
			local msg
			if not result then
				msg = err.message
			elseif action == "list" then
				msg = table.concat(format_list_lines(result), "\n")
			elseif action == "limits" then
				msg = table.concat({
					"Schedule delivery limits (inbox receipt is not execution completion):",
					("• Minimum interval: %ss"):format(tostring(result.minimum_seconds or "?")),
					("• New session interval: %ss"):format(tostring(result.new_session_interval_seconds or "?")),
					("• Delivery available: %s"):format(tostring(result.delivery_available == true)),
					("• Background targets available: %s"):format(
						tostring(result.background_targets_available == true)
					),
				}, "\n")
			elseif action == "delete-inactive" then
				msg = ("Deleted %d inactive scheduled task(s)."):format(tonumber(result.deleted) or 0)
			elseif action == "history" then
				msg = format_history_text(result)
			elseif action == "delete" or result.deleted then
				msg = ("Deleted scheduled task %s."):format(tostring(result.id or args.id or "?"))
			elseif action == "run" then
				if result.admitted == false then
					msg = ("Delivery deferred until %s (delivery floor)."):format(
						tostring(result.delivery_floor_ends_at or "later")
					)
				else
					msg = ("Triggered scheduled task %s (inbox receipt is not execution completion)."):format(
						tostring(result.id or args.id or "?")
					)
				end
			else
				msg = table.concat(format_task_detail(result), "\n")
			end
			mare.ui.notify(msg, result and "info" or "error")
			return result and { status = "completed" } or { status = "rejected", reason = err.message }
		end,
	})
end
