local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("todo", { "todo.disclosure", "todo.model", "todo.view" })
local model = require("todo.model")
local view = require("todo.view")

describe("todo", function()
	local events, tool, sections, widget, cmd, participant, participant_opts
	local info, records, writes, invalidations, tool_invalidations
	local fail, switch_during_write
	local activity_provider, provided
	local last_select, last_notice
	local orig_select, orig_notify, orig_mode
	local ctx, live_cfg

	local function put(content)
		return tool.execute({ todos = mare.json.array({ { content = content, status = "pending" } }) })
	end
	-- what the checklist service reports (the plugin's public view of its state)
	local function checklist()
		return mare.json.encode(provided.snapshot())
	end

	before_each(function()
		events, tool, sections, widget, cmd, participant, participant_opts = {}, nil, {}, nil, nil, nil, nil
		info = { session_epoch = "one", readonly = false }
		records, writes, invalidations, tool_invalidations = {}, 0, 0, 0
		fail, switch_during_write = false, false
		activity_provider, provided = nil, nil
		last_select, last_notice = nil, nil

		orig_select = mare.ui.select
		orig_notify = mare.ui.notify
		orig_mode = mare.mode
		mare.ui.select = function(opts)
			last_select = opts
		end
		mare.ui.notify = function(msg, level)
			last_notice = { msg = msg, level = level }
		end

		ctx = {
			agent = {
				register_activity = function(_, name, callback)
					expect.eq(name, "todo")
					activity_provider = callback
				end,
				step_participant = function(_, name, fn, opts)
					expect.eq(name, "todo")
					participant, participant_opts = fn, opts
				end,
			},
			tools = {
				register = function(_, _, def)
					tool = def
				end,
				invalidate = function()
					tool_invalidations = tool_invalidations + 1
				end,
			},
			context = {
				invalidate = function() end,
				section = function(_, def)
					sections[#sections + 1] = def
				end,
			},
			ui = {
				invalidate = function()
					invalidations = invalidations + 1
				end,
				widget = function(_, _, def)
					widget = def
				end,
			},
			commands = {
				register = function(_, _, def)
					cmd = def
				end,
			},
			session = {
				info = function()
					return {
						session_id = info.session_id,
						session_epoch = info.session_epoch,
						readonly = info.readonly,
						ephemeral = info.ephemeral,
					}
				end,
				identity = function()
					return "owner:" .. tostring(info.session_id) .. ":" .. tostring(info.session_epoch)
				end,
				list_records = function(self, _, lopts)
					if lopts and lopts.owner ~= nil and lopts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					return { data = records }
				end,
				add_record = function(self, _, data, sopts)
					assert(sopts and type(sopts.owner) == "string" and sopts.owner ~= "", "opts.owner required")
					if sopts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					writes = writes + 1
					if fail then
						error("disk failure", 0)
					end
					if switch_during_write then
						info.session_epoch = "other"
					end
					records[#records + 1] = data
					return { durable = true }
				end,
			},
			provide = function(_, name, service)
				expect.eq(name, "todo")
				provided = service
			end,
			on = function(_, name, fn)
				events[name] = fn
			end,
		}
		live_cfg = { allow_parallel_in_progress = false }
		plugin.apply(ctx, live_cfg)
	end)

	after_each(function()
		mare.ui.select = orig_select
		mare.ui.notify = orig_notify
		mare.mode = orig_mode
	end)

	it("handles persistence failure, readonly, clear retry, session switch, and cancellation", function()
		expect.eq(provided.snapshot().todos, mare.json.null)
		expect.eq(activity_provider(), mare.json.null)

		expect.falsy(put("kept").is_error)
		local before = invalidations
		fail = true
		local fail_res = put("lost")
		expect.truthy(fail_res.is_error)
		expect.eq(fail_res.error_code, "persist_failed")
		expect.eq(invalidations, before)
		expect.match(checklist(), "kept")

		info.readonly = true
		local prior_writes = writes
		local ro_res = put("readonly")
		expect.truthy(ro_res.is_error)
		expect.eq(ro_res.error_code, "readonly_session")
		expect.eq(writes, prior_writes)
		expect.match(checklist(), "kept")

		-- Read-only sessions allow prompts without bricking request/ready.
		events["turn/started"]({ text = "new work" })
		expect.eq(events["request/ready"](), nil)
		expect.eq(writes, prior_writes)
		expect.eq(provided.snapshot().todos, mare.json.null)

		info.readonly = false
		fail = false
		expect.falsy(put("kept").is_error)
		fail = true
		events["turn/started"]({ text = "new work" })
		expect.eq(events["request/ready"]().decision, "deny")
		expect.match(checklist(), "kept")

		fail = false
		expect.eq(events["request/ready"](), nil)
		expect.falsy(checklist():find("kept", 1, true))
		expect.truthy(invalidations > before)
		expect.eq(provided.snapshot().todos, mare.json.null)
		expect.falsy(put("restored").is_error)

		records = { { version = 1, todos = mare.json.array({ { content = "other session", status = "completed" } }) } }
		info.session_epoch = "two"
		events["session/changed"]()
		expect.match(checklist(), "other session")
		expect.falsy(checklist():find("restored", 1, true))
		expect.eq(#widget.render(5, 0), 0)
		expect.truthy(#widget.render(5, 1) <= 1)

		local cancel_writes = writes
		local tok = mare.task.token()
		tok:cancel()
		local cancelled = tool.execute(
			{ todos = mare.json.array({ { content = "cancelled", status = "completed" } }) },
			{ cancel = tok }
		)
		expect.truthy(cancelled.is_error)
		expect.truthy(cancelled.cancelled)
		expect.eq(cancelled.error_code, "cancelled")
		expect.eq(writes, cancel_writes)
		expect.falsy(checklist():find("cancelled", 1, true))
	end)

	it("validates canonical items and computes diffs", function()
		expect.error(function()
			model.canonical(mare.json.array({ { content = "\u{00a0}\u{3000}", status = "pending" } }), false)
		end, "todos%[0%]%.content must be a non%-empty string")

		expect.error(function()
			model.canonical(
				mare.json.array({ { content = "x", status = "pending" }, { content = " x ", status = "completed" } }),
				false
			)
		end, 'todos%[1%]%.content duplicates "x"')

		expect.error(function()
			model.canonical(mare.json.array({ { content = "x", status = "pending", extra = 1 } }), false)
		end, "todos%[0%] unknown field: extra")

		expect.error(function()
			model.canonical(mare.json.array({ { content = "x", status = "bad" } }), false)
		end, "todos%[0%]%.status must be pending, in_progress, or completed")

		expect.error(function()
			model.canonical(
				mare.json.array({ { content = "a", status = "in_progress" }, { content = "b", status = "in_progress" } }),
				false
			)
		end, "at most one task may be in_progress %(got 2%)")

		local trimmed =
			model.canonical(mare.json.array({ { content = "\u{feff}Unicode\u{202f}", status = "pending" } }), false)
		expect.eq(trimmed[1].content, "Unicode")

		local diff = model.diff(
			mare.json.array({
				{ content = "one", status = "pending" },
				{ content = "two", status = "pending" },
				{ content = "removed", status = "completed" },
			}),
			mare.json.array({
				{ content = "two", status = "completed" },
				{ content = "added", status = "pending" },
				{ content = "one", status = "pending" },
			})
		)
		expect.eq(diff.counts.added, 1)
		expect.eq(diff.counts.removed, 1)
		expect.eq(diff.counts.updated, 2)
		expect.eq(diff.items[1].previous_status, "pending")
		expect.truthy(diff.items[1].moved)

		local inserted = model.diff(
			mare.json.array({ { content = "one", status = "pending" } }),
			mare.json.array({
				{ content = "added", status = "pending" },
				{ content = "one", status = "pending" },
			})
		)
		expect.eq(inserted.counts.unchanged, 1)
		expect.eq(inserted.counts.updated, 0)
	end)

	it("rejects stale sessions, invalid config, and child mode", function()
		switch_during_write = true
		local stale_res = put("stale")
		expect.truthy(stale_res.is_error)
		expect.eq(stale_res.error_code, "stale_session")
		expect.falsy(checklist():find("stale", 1, true))
		switch_during_write = false

		expect.eq(plugin.config_schema.allow_parallel_in_progress.type, "boolean")
		expect.eq(plugin.config_schema.allow_parallel_in_progress.default, false)
		expect.truthy(tool.parameters.properties.todos.description)
		expect.truthy(tool.parameters.properties.todos.items.properties.content.description)
		expect.truthy(tool.parameters.properties.todos.items.properties.status.description)
		expect.error(function()
			tool.execute({ todos = mare.json.array({ { content = "x", status = "pending" } }), explanation = 123 })
		end)

		records = {}
		events["session/changed"]()
		local child_writes = writes
		mare.mode = "child"
		local child_res = put("child-item")
		expect.truthy(child_res.is_error)
		expect.eq(child_res.error_code, "tool_context_unavailable")
		expect.match(child_res.content, "child session storage is unavailable")
		expect.eq(writes, child_writes)
		expect.eq(provided.snapshot().todos, mare.json.null)
		expect.falsy(checklist():find("child-item", 1, true))
	end)

	it("renders view cards, bounded widget overflow, and /todos modal states", function()
		expect.match(mare.json.encode(view.render({}, nil, false)), "Updating todo list…")
		local cancelled_card = mare.json.encode(view.render({}, { cancelled = true, content = "aborted" }, false))
		expect.match(cancelled_card, "Todo update cancelled: ")
		expect.match(cancelled_card, "aborted")

		local error_card = mare.json.encode(
			view.render({}, { is_error = true, content = { { type = "text", text = "boom" } } }, false)
		)
		expect.match(error_card, "Todo update failed: ")
		expect.match(error_card, "boom")

		local legacy_ok = mare.json.encode(
			view.render(
				{ todos = mare.json.array({ { content = "a", status = "pending" } }) },
				{ content = "raw" },
				true
			)
		)
		expect.match(legacy_ok, "Baseline unavailable")
		expect.match(legacy_ok, "raw")

		local legacy_bad = mare.json.encode(view.render({}, { content = "raw" }, true))
		expect.match(legacy_bad, "baseline unavailable")

		local empty_expanded = mare.json.encode(view.render({}, {
			details = {
				todos = mare.json.array({}),
				diff = {
					baseline = "previous",
					counts = { added = 0, updated = 0, removed = 1, unchanged = 0 },
					items = { { content = "gone", status = "completed", kind = "removed" } },
				},
			},
		}, true))
		expect.match(empty_expanded, "No todos")
		expect.match(empty_expanded, "removed · %[x%] gone")

		local three = {
			{ content = "one", status = "in_progress" },
			{ content = "two", status = "pending" },
			{ content = "three", status = "completed" },
		}
		local overflow = view.widget({ todos = three, collapsed = false }, 40, 3)
		local overflow_json = mare.json.encode(overflow)
		expect.match(overflow_json, "2 more · /todos")
		local exact = view.widget({ todos = three, collapsed = false }, 40, 4)
		expect.falsy(mare.json.encode(exact):find("more · /todos", 1, true))

		local narrow_parallel = view.widget({
			todos = {
				{ content = "very long first concurrent task name", status = "in_progress" },
				{ content = "second concurrent task", status = "in_progress" },
			},
			collapsed = true,
		}, 42, 1)
		local narrow_json = mare.json.encode(narrow_parallel)
		expect.match(narrow_json, "%+1")

		view.show({ todos = nil })
		expect.eq(last_select.body, "No checklist has been written for this work")
		view.show({ todos = {} })
		expect.eq(last_select.body, "No todos (explicitly cleared)")
		view.show({ todos = three })
		expect.eq(last_select.body, nil)
		expect.eq(#last_select.items, 3)

		expect.falsy(put("cmd item").is_error)
		local expanded = widget.render(40, 5)
		expect.eq(#expanded.items, 2)
		expect.match(mare.json.encode(expanded), "cmd item")
		cmd.run("collapse")
		expect.eq(#widget.render(40, 5).items, 1)
		cmd.run("expand")
		expect.eq(#widget.render(40, 5).items, 2)
		cmd.run("toggle")
		expect.eq(#widget.render(40, 5).items, 1)
		cmd.run("toggle")
		expect.eq(#widget.render(40, 5).items, 2)
		last_notice = nil
		cmd.run("bogus")
		expect.truthy(last_notice)
		expect.eq(last_notice.level, "warning")
		expect.match(last_notice.msg, "Usage: /todos")
	end)

	it("isolates corrupted restore() records and clears stale checklists on session/changed", function()
		expect.falsy(put("session-a-task").is_error)
		expect.match(checklist(), "session%-a%-task")

		local logs = {}
		local orig_log = mare.log
		mare.log = function(level, msg)
			logs[#logs + 1] = { level = level, msg = msg }
		end
		records = { { version = 99, todos = mare.json.array({}) } }
		info.session_epoch = "corrupted-gen"
		events["session/changed"]()
		mare.log = orig_log

		expect.eq(provided.snapshot().todos, mare.json.null)
		expect.falsy(checklist():find("session-a-task", 1, true))
		expect.truthy(#logs >= 1)
	end)

	it("keeps todo_write description synchronized with live allow_parallel_in_progress updates", function()
		local function eval_desc()
			if type(tool.description) == "function" then
				return tool.description({}, "replace")
			end
			return tool.description
		end

		expect.eq(type(tool.description), "function")
		expect.match(eval_desc(), "Keep at most one step in_progress")

		local before_inv = tool_invalidations
		live_cfg.allow_parallel_in_progress = true
		events["option/changed"]({ name = "plugins.todo.allow_parallel_in_progress", value = true })
		expect.eq(tool_invalidations, before_inv + 1)
		expect.match(eval_desc(), "Mark all actively worked steps in_progress")

		live_cfg.allow_parallel_in_progress = false
		events["option/changed"]({ name = "plugins.todo.allow_parallel_in_progress", value = false })
		expect.eq(tool_invalidations, before_inv + 2)
		expect.match(eval_desc(), "Keep at most one step in_progress")

		-- Stale notification carrying value = true must not overwrite live_cfg == false.
		events["option/changed"]({ name = "plugins.todo.allow_parallel_in_progress", value = true })
		expect.eq(live_cfg.allow_parallel_in_progress, false)
		expect.eq(tool_invalidations, before_inv + 3)
		expect.match(eval_desc(), "Keep at most one step in_progress")
	end)

	it("preserves confirmed checklist when all_records fails in the same session", function()
		expect.falsy(put("keep-on-error").is_error)
		expect.match(checklist(), "keep%-on%-error")

		local logs = {}
		local orig_log = mare.log
		local orig_list = ctx.session.list_records
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.log = orig_log
				ctx.session.list_records = orig_list
			end,
		})
		mare.log = function(level, msg)
			logs[#logs + 1] = { level = level, msg = msg }
		end
		ctx.session.list_records = function()
			return nil, "todo store unavailable"
		end

		-- Same session identity: preserve confirmed checklist and log warning.
		events["session/changed"]()
		expect.truthy(#logs >= 1)
		local snap = provided.snapshot()
		expect.eq(#snap.todos, 1)
		expect.eq(snap.todos[1].content, "keep-on-error")
		expect.match(checklist(), "keep%-on%-error")

		-- Different session identity: still clears stale prior session checklist and logs structured error message.
		logs = {}
		ctx.session.list_records = function()
			return nil, { message = "structured todo failure" }
		end
		info.session_epoch = "new-epoch-fail"
		events["session/changed"]()
		expect.truthy(#logs >= 1)
		expect.truthy(logs[1].msg:find("structured todo failure", 1, true))
		expect.eq(provided.snapshot().todos, mare.json.null)
	end)

	it("passes caller-observed opts.owner on saved and ephemeral todo writes (#78)", function()
		local recorded_opts = {}
		ctx.session.add_record = function(self, _, data, sopts)
			recorded_opts[#recorded_opts + 1] = sopts
			assert(sopts and sopts.owner == self:identity(), "expected caller-observed opts.owner")
			records[#records + 1] = data
			return { durable = true }
		end
		info = { session_id = "eph-sess", session_epoch = "eph-ep-1", readonly = false, ephemeral = true }
		expect.falsy(put("ephemeral task").is_error)
		expect.eq(#recorded_opts, 1)
		expect.eq(recorded_opts[1].owner, "owner:eph-sess:eph-ep-1")
	end)

	it("provides concise todo_write summary and places widget above-editor (#87)", function()
		expect.eq(type(tool.summary), "function")
		expect.eq(tool.summary({ todos = {} }), "TodoWrite(clear)")
		expect.eq(tool.summary({ todos = { { content = "First", status = "in_progress" } } }), "TodoWrite(1 item)")
		expect.eq(
			tool.summary({
				todos = {
					{ content = "First", status = "completed" },
					{ content = "Second", status = "in_progress" },
				},
			}),
			"TodoWrite(2 items)"
		)
		expect.eq(widget.slot, "above-editor")
	end)

	it("emits confirmation notifications for /todos expand, collapse, and toggle (#108)", function()
		plugin.apply(ctx, { allow_parallel_in_progress = false })
		last_notice = nil
		cmd.run("collapse")
		expect.eq(last_notice.level, "info")
		expect.truthy(last_notice.msg:find("collapsed", 1, true))

		last_notice = nil
		cmd.run("expand")
		expect.eq(last_notice.level, "info")
		expect.truthy(last_notice.msg:find("expanded", 1, true))

		last_notice = nil
		cmd.run("toggle")
		expect.eq(last_notice.level, "info")
		expect.truthy(last_notice.msg:find("collapsed", 1, true))

		last_notice = nil
		cmd.run("toggle")
		expect.eq(last_notice.level, "info")
		expect.truthy(last_notice.msg:find("expanded", 1, true))
	end)
	-- Port of Codex core/src/context/world_state/collaboration_mode_tests.rs:40
	-- (instruction_updates_are_applied_once_in_retained_history): an update is sent once, never
	-- again while it stays in history, and again once compaction removed it.
	it("keeps the system prompt unchanged across todo_write and discloses the checklist only when unseen", function()
		local function prompt_text()
			local parts = {}
			for _, def in ipairs(sections) do
				parts[#parts + 1] = tostring(def.text() or "")
			end
			return table.concat(parts, "\0")
		end
		local function step(messages)
			return participant(nil, { messages = messages, turn_id = "t1", step = 1 })
		end
		local function result_message(res)
			return {
				role = "tool_result",
				tool_name = "todo_write",
				content = { { type = "text", text = res.content } },
			}
		end
		local function disclosure_message(out)
			return {
				role = "user",
				notification = true,
				content = { { type = "text", text = out.disclosures[1].text } },
				context_disclosure = { namespace = "todo", state = out.state },
			}
		end
		local user = { role = "user", content = { { type = "text", text = "track work" } } }

		local before = prompt_text()
		local res = put("first step")
		expect.falsy(res.is_error)
		expect.eq(prompt_text(), before)
		expect.eq(participant_opts.output, "transaction")

		-- the todo_write result already shows the current list
		expect.eq(step({ user, result_message(res) }), nil)
		-- after compaction neither carrier is left: exactly one disclosure carries the list
		local restored = step({ user })
		expect.eq(#restored.disclosures, 1)
		expect.match(restored.disclosures[1].text, "first step")
		expect.eq(step({ user, disclosure_message(restored) }), nil)
		-- a failed write is not what the model sees: the earlier result still is
		expect.eq(
			step({
				user,
				result_message(res),
				{
					role = "tool_result",
					tool_name = "todo_write",
					is_error = true,
					content = { { type = "text", text = "boom" } },
				},
			}),
			nil
		)

		-- a new user prompt resets the list; the stale list in view gets one short notice
		events["turn/started"]({ text = "new work" })
		expect.eq(prompt_text(), before)
		local cleared = step({ result_message(res), user })
		expect.eq(#cleared.disclosures, 1)
		expect.eq(cleared.disclosures[1].text, "Task checklist cleared.")
		expect.eq(step({ result_message(res), user, disclosure_message(cleared) }), nil)
		expect.eq(step({ user }), nil)

		-- a child session owns no checklist
		expect.falsy(put("again").is_error)
		mare.mode = "child"
		expect.eq(step({ user }), nil)
	end)
end)
