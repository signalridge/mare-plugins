return {
	name = "todo",
	tags = {},
	provide = { "todo" },
	contracts = {
		todo = {
			doc = "Session-scoped task checklist state.",
			methods = {
				snapshot = {
					doc = "Return a detached read-only snapshot of the current session's checklist.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = {
						type = "object",
						properties = {
							todos = {
								type = { "array", "null" },
								items = {
									type = "object",
									properties = {
										content = { type = "string" },
										status = { type = "string" },
									},
									required = { "content", "status" },
									additionalProperties = false,
								},
							},
							explanation = { type = { "string", "null" } },
							total = { type = "integer" },
							truncated = { type = "boolean" },
						},
						required = { "todos" },
						additionalProperties = false,
					},
				},
			},
		},
	},
	inject = { "tools", "session", "context", "commands", "ui", "agent", "policy" },
	config_schema = {
		allow_parallel_in_progress = {
			type = "boolean",
			default = false,
			apply = "next_op",
			desc = "Allow more than one todo item to be in_progress at the same time.",
		},
	},
	apply = function(ctx, cfg)
		local model, view = require("todo.model"), require("todo.view")
		local state = { todos = nil, collapsed = true }
		local pending_clear
		local last_owner
		local function read_owner()
			if ctx.session and require("mare_lib").callable(ctx.session.identity) then
				local ok_id, tok = pcall(ctx.session.identity, ctx.session)
				if ok_id and type(tok) == "string" and tok ~= "" then
					return tok
				end
			end
			return nil
		end
		local function changed(value, explanation)
			state.todos, state.explanation = value, explanation
			ctx.context:invalidate()
			ctx.ui:invalidate("todo")
		end
		local function write(value, explanation, cancel)
			local info = ctx.session:info()
			local owner = read_owner()
			if mare.mode == "child" then
				return nil,
					"todo_write requires an owning agent session; child session storage is unavailable",
					nil,
					"tool_context_unavailable"
			end
			if info.readonly then
				return nil, "todo cannot be changed in a read-only session", nil, "readonly_session"
			end
			if cancel and cancel:is_cancelled() then
				return nil, "todo update cancelled before saving", true, "cancelled"
			end
			local rec_opts = { persist = true }
			if owner ~= nil then
				rec_opts.owner = owner
			end
			local ok, saved, err = pcall(
				ctx.session.add_record,
				ctx.session,
				"todo/write",
				{ version = 1, todos = value, explanation = explanation, reset = value == nil or nil },
				rec_opts
			)
			if not ok or not saved then
				local detail = not ok and (require("mare_lib").error_message(saved) or saved)
					or (require("mare_lib").error_message(err) or err)
				return nil, "todo could not be saved: " .. tostring(detail), nil, "persist_failed"
			end
			local after = ctx.session:info()
			local after_owner = read_owner()
			if (owner ~= nil and after_owner ~= owner) or after.session_epoch ~= info.session_epoch then
				return nil, "session changed while saving todos", nil, "stale_session"
			end
			last_owner = { id = after.session_id, epoch = after.session_epoch, owner = after_owner or owner }
			-- A committed snapshot remains committed even if cancellation arrives afterward.
			changed(value, explanation)
			return true
		end
		local function restore()
			local info = ctx.session:info()
			local owner = read_owner()
			local same_session = last_owner ~= nil
				and (
					(last_owner.owner ~= nil and owner ~= nil and last_owner.owner == owner)
					or (
						(last_owner.owner == nil or owner == nil)
						and last_owner.id == info.session_id
						and last_owner.epoch == info.session_epoch
					)
				)
			local ok, value, explanation = pcall(function()
				local records, rec_err =
					require("mare_lib").all_records(ctx.session, "todo/write", owner and { owner = owner } or nil)
				if type(records) ~= "table" then
					error(require("mare_lib").error_message(rec_err) or rec_err or "todo history unavailable", 0)
				end
				local v, expl = nil, nil
				for _, record in ipairs(records) do
					if type(record) ~= "table" or record.version ~= 1 then
						error("unsupported todo record version")
					end
					-- Current write policy must not invalidate a saved parallel list.
					if record.reset == true then
						v, expl = nil, nil
					else
						v, expl = model.canonical(record.todos, true), record.explanation
					end
					if expl ~= nil and type(expl) ~= "string" then
						error("invalid saved todo explanation")
					end
				end
				return v, expl
			end)
			if not ok then
				local detail = require("mare_lib").error_message(value) or value
				mare.log("warn", "todo restore failed: " .. tostring(detail))
				if not same_session then
					pending_clear = nil
					last_owner = { id = info.session_id, epoch = info.session_epoch, owner = owner }
					changed(nil, nil)
				end
				return
			end
			pending_clear = nil
			last_owner = { id = info.session_id, epoch = info.session_epoch, owner = owner }
			changed(value, explanation)
		end
		local function todo_write_description()
			return "Replace the COMPLETE task checklist for multi-step work; skip trivial single-step tasks. Mark each task completed promptly. "
				.. (cfg.allow_parallel_in_progress and "Mark all actively worked steps in_progress; use several only when work runs in parallel. " or "Keep at most one step in_progress. ")
				.. "Use an empty list to clear it. Optionally explain a change to the plan."
		end
		ctx.tools:register("todo_write", {
			description = todo_write_description,
			side_effect = "write",
			idempotent = true,
			parameters = {
				type = "object",
				additionalProperties = false,
				required = { "todos" },
				properties = {
					explanation = { type = "string", description = "Optional explanation for this checklist update." },
					todos = {
						type = "array",
						description = "The COMPLETE task checklist, replacing any previous list.",
						items = {
							type = "object",
							additionalProperties = false,
							required = { "content", "status" },
							properties = {
								content = {
									type = "string",
									description = "What the task is — a short imperative line.",
								},
								status = {
									type = "string",
									enum = { "pending", "in_progress", "completed" },
									description = "pending (not started) | in_progress (now) | completed (done).",
								},
							},
						},
					},
				},
			},
			render = view.render,
			summary = function(args)
				local todos = type(args) == "table" and type(args.todos) == "table" and args.todos or nil
				if not todos then
					return "TodoWrite"
				end
				local count = #todos
				if count == 0 then
					return "TodoWrite(clear)"
				end
				return ("TodoWrite(%d item%s)"):format(count, count == 1 and "" or "s")
			end,
			execute = function(args, tctx)
				if args.explanation ~= nil and type(args.explanation) ~= "string" then
					error("explanation must be a string")
				end
				local value = model.canonical(args.todos, cfg.allow_parallel_in_progress)
				local diff = model.diff(state.todos or mare.json.array({}), value)
				diff.baseline = state.todos == nil and "initial" or "previous"
				local ok, err, cancelled, error_code = write(value, args.explanation, tctx and tctx.cancel)
				if not ok then
					return {
						content = err or "todo update failed",
						is_error = true,
						cancelled = cancelled,
						error_code = error_code,
					}
				end
				local details =
					{ todos = value, counts = model.counts(value), explanation = args.explanation, diff = diff }
				return {
					content = mare.json.encode({
						todos = value,
						counts = details.counts,
						explanation = args.explanation,
					}),
					details = details,
				}
			end,
		})
		ctx.context:section({
			name = "todo",
			order = 11000,
			interpolate = false,
			text = function()
				return "Current task checklist (data):\n"
					.. mare.json.encode({
						todos = state.todos == nil and mare.json.null or state.todos,
						explanation = state.explanation,
					})
			end,
		})
		ctx.ui:widget("todo", {
			slot = "below-editor",
			order = 300,
			render = function(width, height)
				return view.widget(state, width, height)
			end,
		})
		ctx.commands:register("todos", {
			description = "View todos, or expand/collapse the progress panel",
			args = "[expand|collapse|toggle]",
			run = function(args)
				args = args or ""
				if args == "" then
					view.show(state)
				elseif args == "expand" or args == "collapse" or args == "toggle" then
					state.collapsed = args == "collapse" or args == "toggle" and not state.collapsed
					ctx.ui:invalidate("todo")
					mare.ui.notify(state.collapsed and "Todos panel collapsed." or "Todos panel expanded.", "info")
				else
					mare.ui.notify("Usage: /todos [expand|collapse|toggle]", "warning")
				end
			end,
		})
		ctx:on("session/changed", function()
			state.collapsed = true
			restore()
		end)
		ctx:on("option/changed", function(ev)
			if type(ev) == "table" and ev.name == "plugins.todo.allow_parallel_in_progress" then
				if ctx.tools and require("mare_lib").callable(ctx.tools.invalidate) then
					pcall(ctx.tools.invalidate, ctx.tools)
				end
			end
		end)
		ctx:on("turn/started", function(ev)
			local ev_compat = ev --[[@as { continue?: boolean, notification?: boolean }]]
			if
				ev.trigger == "continue"
				or ev.trigger == "notification"
				or ev_compat.continue
				or ev_compat.notification
				or state.todos == nil
			then
				return
			end
			local info = ctx.session:info()
			if info.readonly or mare.mode == "child" then
				pending_clear = nil
				changed(nil, nil)
				return
			end
			pending_clear = info.session_epoch
			local ok, _, _, code = write(nil)
			if ok then
				pending_clear = nil
			elseif code == "readonly_session" or code == "tool_context_unavailable" then
				pending_clear = nil
				changed(nil, nil)
			end
		end)
		-- request/ready is a decision point, so it needs a policy voter.
		ctx.policy:voter("request/ready", function()
			if pending_clear and pending_clear == ctx.session:info().session_epoch then
				local ok, err, _, code = write(nil)
				if not ok then
					if code == "readonly_session" or code == "tool_context_unavailable" then
						pending_clear = nil
						changed(nil, nil)
						return nil
					end
					return { decision = "deny", reason = err }
				end
				pending_clear = nil
			end
		end)
		restore()
		-- Public, detached read-only snapshot. null means no checklist for this
		-- work; [] means the model explicitly wrote an empty checklist.
		local function snapshot()
			local PANEL_MAX_PAYLOAD_BYTES = 512 * 1024
			local PANEL_MAX_ITEM_BYTES = 4096
			local PANEL_MAX_EXPL_BYTES = 8192
			local lib = require("mare_lib")
			local function encoded_size(val)
				local ok_enc, encoded = pcall(mare.json.encode_strict, val)
				if ok_enc and type(encoded) == "string" then
					return #encoded
				end
				return PANEL_MAX_PAYLOAD_BYTES + 1
			end
			local function clip_str(s, max_bytes)
				if type(s) ~= "string" then
					return s, false
				end
				if type(lib.truncate_utf8) == "function" then
					return lib.truncate_utf8(s, { max_bytes = max_bytes, keep = "head" })
				end
				if #s <= max_bytes then
					return s, false
				end
				return s:sub(1, max_bytes), true
			end

			local explanation = state.explanation
			local value = mare.json.null
			---@type integer?
			local total = nil
			local truncated = false
			if state.todos ~= nil then
				total = #state.todos
				value = mare.json.array({})
				for _, item in ipairs(state.todos) do
					value[#value + 1] = { content = item.content, status = item.status }
				end
			end
			local out = { todos = value, explanation = explanation }
			if total ~= nil then
				out.total = total
			end

			if encoded_size(out) > PANEL_MAX_PAYLOAD_BYTES then
				truncated = true
				if type(explanation) == "string" and #explanation > PANEL_MAX_EXPL_BYTES then
					explanation = clip_str(explanation, PANEL_MAX_EXPL_BYTES)
				end
				if type(value) == "table" then
					for _, item in ipairs(value) do
						if type(item.content) == "string" and #item.content > PANEL_MAX_ITEM_BYTES then
							item.content = clip_str(item.content, PANEL_MAX_ITEM_BYTES)
						end
					end
				end
				out = { todos = value, explanation = explanation, total = total, truncated = true }
				if encoded_size(out) > PANEL_MAX_PAYLOAD_BYTES then
					local base = encoded_size({
						todos = type(value) == "table" and mare.json.array({}) or mare.json.null,
						explanation = explanation,
						total = total,
						truncated = true,
					})
					if base > PANEL_MAX_PAYLOAD_BYTES - 1024 and type(explanation) == "string" then
						explanation = clip_str(explanation, 256)
						base = encoded_size({
							todos = type(value) == "table" and mare.json.array({}) or mare.json.null,
							explanation = explanation,
							total = total,
							truncated = true,
						})
					end
					if type(value) == "table" then
						local kept = mare.json.array({})
						local used_bytes = base
						for _, item in ipairs(value) do
							local c = encoded_size(item) + 1
							if used_bytes + c <= PANEL_MAX_PAYLOAD_BYTES then
								kept[#kept + 1] = item
								used_bytes = used_bytes + c
							else
								break
							end
						end
						value = kept
					end
					out = { todos = value, explanation = explanation, total = total, truncated = true }
					if encoded_size(out) > PANEL_MAX_PAYLOAD_BYTES then
						out = {
							todos = type(value) == "table" and mare.json.array({}) or mare.json.null,
							explanation = nil,
							total = total,
							truncated = true,
						}
					end
				end
			end
			if truncated then
				out.truncated = true
			end
			return out
		end
		require("mare_lib").service(ctx, "todo", { snapshot = snapshot })
		ctx.agent:register_activity("todo", function()
			return snapshot().todos
		end)
	end,
}
