local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("ask_user_question", {
	"ask_user_question.schema",
	"ask_user_question.validate",
	"ask_user_question.text",
	"ask_user_question.editor",
	"ask_user_question.questions",
	"ask_user_question.runtime",
})
local schema = require("ask_user_question.schema")
local validate = require("ask_user_question.validate").validate
local runtime_mod = require("ask_user_question.runtime")

local function base_q(overrides)
	local q = {
		id = "q1",
		header = "Target",
		question = "Which target?",
		options = {
			{ label = "Alpha", description = "First", recommended = true, preview = "preview" },
			{ label = "Beta", description = "Second" },
		},
	}
	for k, v in pairs(overrides or {}) do
		q[k] = v
	end
	return q
end

describe("ask_user_question", function()
	local events, disposers, tool
	local session_info, stored_records
	local record_should_nil, save_should_fail
	local ui_responders, select_fn, input_fn, notices
	local orig_mode, orig_can_respond, orig_select, orig_input, orig_notify
	local ctx

	local function run_tool(qs, steps, tctx)
		local idx = 0
		select_fn = function(opts)
			idx = idx + 1
			local step = assert(steps[idx], "unexpected select: " .. tostring(opts.title))
			if step.check then
				step.check(opts)
			end
			if step.disconnect then
				ui_responders = false
			end
			if step.cancel then
				tctx.cancel:cancel()
			end
			if step.raw ~= nil then
				return step.raw, step.reason
			end
			if step.reason then
				return nil, step.reason
			end
			if step.index then
				return step.index, step.tab
			end
			local active_tab = step.tab or opts.tab or 1
			local rows = (opts.tabs and opts.tabs[active_tab] and opts.tabs[active_tab].items) or opts.items or {}
			for i, row in ipairs(rows) do
				local label = type(row) == "string" and row or row.label
				if label:find(step.label, 1, true) then
					expect.falsy(type(row) ~= "string" and row.disabled, "clicked disabled row: " .. label)
					expect.falsy(type(row) ~= "string" and row.header, "clicked header row: " .. label)
					return i, opts.tabs and active_tab or nil, step.key
				end
			end
			error("missing row " .. tostring(step.label))
		end
		input_fn = function(opts)
			idx = idx + 1
			local step = assert(steps[idx], "unexpected input: " .. tostring(opts.title))
			if step.reason then
				return nil, step.reason
			end
			return step.text
		end
		local res = tool.execute({ questions = qs }, tctx)
		expect.eq(idx, #steps)
		return res
	end

	before_each(function()
		events, disposers, tool = {}, {}, nil
		session_info = { session_id = "s1", session_epoch = "g1", ephemeral = false, readonly = false }
		stored_records = {}
		record_should_nil, save_should_fail = false, false
		ui_responders = true
		select_fn, input_fn = nil, nil
		notices = {}

		orig_mode = mare.mode
		orig_can_respond = mare.ui.can_respond
		orig_select = mare.ui.select
		orig_input = mare.ui.input
		orig_notify = mare.ui.notify

		mare.mode = "main"
		mare.ui.can_respond = function()
			return ui_responders
		end
		mare.ui.select = function(opts)
			return select_fn(opts)
		end
		mare.ui.input = function(opts)
			return input_fn(opts)
		end
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end

		ctx = {
			tools = {
				register = function(_, name, def)
					expect.eq(name, "ask_user_question")
					tool = def
				end,
			},
			session = {
				info = function()
					return session_info
				end,
				identity = function()
					return session_info.identity
						or (
							"owner:"
							.. tostring(session_info.session_id)
							.. ":"
							.. tostring(session_info.session_epoch)
						)
				end,
				list_records = function(self, kind, opts)
					expect.eq(kind, "ask-user/draft")
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on list_records"
					)
					if opts and opts.owner ~= nil and opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if record_should_nil then
						return nil
					end
					local out = {}
					for _, rec in ipairs(stored_records) do
						if not opts or not opts.owner or rec.owner == opts.owner then
							out[#out + 1] = rec.data
						end
					end
					return { data = out }
				end,
				add_record = function(self, kind, data, opts)
					expect.eq(kind, "ask-user/draft")
					expect.truthy(opts and opts.persist)
					assert(
						not (opts and (opts.session_id ~= nil or opts.session_epoch ~= nil)),
						"legacy session_id/session_epoch forbidden on add_record"
					)
					assert(opts and type(opts.owner) == "string" and opts.owner ~= "", "owner token required")
					if opts.owner ~= self:identity() then
						return nil, "stale_session"
					end
					if save_should_fail then
						error("disk write failed", 0)
					end
					stored_records[#stored_records + 1] = {
						owner = opts.owner,
						data = data,
					}
					return { durable = true }
				end,
			},
			on = function(_, name, fn)
				events[name] = fn
			end,
			effect = function(_, setup)
				local fn = setup()
				disposers[#disposers + 1] = fn
			end,
		}
		plugin.apply(ctx)
	end)

	after_each(function()
		mare.mode = orig_mode
		mare.ui.can_respond = orig_can_respond
		mare.ui.select = orig_select
		mare.ui.input = orig_input
		mare.ui.notify = orig_notify
	end)

	it("registers tool metadata, schema invariants, and validates questions", function()
		expect.truthy(tool)
		expect.eq(tool.side_effect, "read")
		expect.eq(tool.timeout_ms, false)
		expect.truthy(tool.description:find("Empty selected with no custom means skipped", 1, true))
		expect.truthy(tool.description:find("empty answers with a note means dismissed", 1, true))

		expect.eq(schema.additionalProperties, false)
		expect.eq(schema.properties.questions.minItems, 1)
		expect.eq(schema.properties.questions.maxItems, 4)
		expect.eq(schema.properties.questions.items.additionalProperties, false)
		expect.eq(schema.properties.questions.items.properties.id.minLength, 1)
		expect.eq(schema.properties.questions.items.properties.id.maxLength, 64)
		expect.eq(schema.properties.questions.items.properties.header.maxLength, 12)
		expect.eq(schema.properties.questions.items.properties.question.maxLength, 2000)
		expect.eq(schema.properties.questions.items.properties.options.minItems, 2)
		expect.eq(schema.properties.questions.items.properties.options.maxItems, 4)
		expect.eq(schema.properties.questions.items.properties.options.items.additionalProperties, false)
		expect.eq(schema.properties.questions.items.properties.options.items.properties.label.maxLength, 120)
		expect.eq(schema.properties.questions.items.properties.options.items.properties.description.maxLength, 1000)
		expect.eq(schema.properties.questions.items.properties.options.items.properties.preview.maxLength, 10000)

		local compiled = mare.schema.compile(tool.parameters)
		local q_no_opts = base_q()
		q_no_opts.options = nil

		local bad_schema_args = {
			{ questions = "not a table" },
			{ questions = mare.json.array({}) },
			{
				questions = {
					base_q({ id = "1" }),
					base_q({ id = "2" }),
					base_q({ id = "3" }),
					base_q({ id = "4" }),
					base_q({ id = "5" }),
				},
			},
			{ questions = { base_q({ id = "" }) } },
			{ questions = { base_q({ id = string.rep("x", 65) }) } },
			{ questions = { base_q({ header = string.rep("h", 13) }) } },
			{ questions = { base_q({ header = "\xff" }) } },
			{ questions = { base_q({ multi_select = "yes" }) } },
			{ questions = { base_q({ options = { { label = "Only", description = "1" } } }) } },
			{ questions = { base_q({ options = mare.json.array({}) }) } },
			{ questions = { "not-a-table" } },
			{ questions = { base_q({ options = { "a", "b" } }) } },
			{ questions = { [1] = base_q({ id = "1" }), [3] = base_q({ id = "3" }) } },
			{
				questions = {
					base_q({
						options = {
							{ label = "A", description = "1" },
							{ label = "B", description = "2" },
							{ label = "C", description = "3" },
							{ label = "D", description = "4" },
							{ label = "E", description = "5" },
						},
					}),
				},
			},
			{
				questions = {
					base_q({
						options = {
							{ label = "A", description = "1", preview = string.rep("p", 10001) },
							{ label = "B", description = "2" },
						},
					}),
				},
			},
			{
				questions = {
					base_q({
						options = {
							{ label = "A", description = "1", recommended = "yes" },
							{ label = "B", description = "2" },
						},
					}),
				},
			},
			{ questions = { q_no_opts } },
		}
		for _, bad in ipairs(bad_schema_args) do
			expect.error(function()
				compiled:validate(bad)
			end)
		end

		local bad_semantic = {
			"not a table",
			{ base_q(), base_q() },
			{ base_q({ id = "   " }) },
			{ base_q({ header = "\xff" }) },
			{ base_q({ options = { { label = "A", description = "1" }, { label = "A", description = "2" } } }) },
			{ base_q({ options = { { label = "A", description = "1" }, { label = " A ", description = "2" } } }) },
			{ base_q({ options = { { label = "A", description = "1" }, { label = "  Other ", description = "2" } } }) },
			{
				base_q({
					options = {
						{ label = "A", description = "1", recommended = true },
						{ label = "B", description = "2", recommended = true },
					},
				}),
			},
		}
		for _, bad in ipairs(bad_semantic) do
			expect.error(function()
				validate(bad)
			end)
		end

		local bad_res = tool.execute({ questions = { base_q(), base_q() } })
		expect.truthy(bad_res.is_error)
		expect.truthy(bad_res.content:find("duplicate question id", 1, true))

		local nil_res = tool.execute(nil)
		expect.truthy(nil_res.is_error)
		expect.truthy(nil_res.content:find("questions", 1, true))
	end)

	it("refuses child mode, missing UI responder, and review disconnect", function()
		mare.mode = "child"
		local child_res = tool.execute({ questions = { base_q() } })
		expect.truthy(child_res.is_error)
		expect.eq(child_res.details.error.code, "NO_PROVIDER")
		mare.mode = "main"

		ui_responders = false
		local no_ui_res = tool.execute({ questions = { base_q() } }, { execution_id = "exec-no-ui" })
		expect.truthy(no_ui_res.is_error)
		expect.eq(no_ui_res.details.error.code, "NO_PROVIDER")
		expect.eq(#stored_records, 0)
		ui_responders = true

		local step = 0
		select_fn = function(opts)
			step = step + 1
			if step == 1 then
				expect.truthy(opts.tabs and #opts.tabs == 2)
				return 2, 1
			end
			expect.eq(opts.tab, 2)
			expect.eq(opts.tabs[2].name, "Review")
			ui_responders = false
			return nil
		end
		local disc_review = tool.execute({ questions = { base_q() } })
		expect.truthy(disc_review.is_error)
		expect.eq(disc_review.details.error.code, "DISCONNECTED")
	end)

	it("handles text editor, invalid UI answers, cancellation, and interruption", function()
		local text_res = run_tool({ base_q() }, {
			{ label = "Add notes" },
			{ text = string.rep("z", 10001) },
			{ label = "Other" },
			{ text = "first custom" },
			{ label = "Target — answered" },
			{ label = "Edit notes" },
			{ label = "Keep text" },
			{ label = "Edit notes" },
			{ label = "Replace text" },
			{ text = "   " },
			{
				label = "Alpha",
				check = function(opts)
					local active_rows = opts.tabs and opts.tabs[opts.tab].items or opts.items
					for _, row in ipairs(active_rows) do
						if row.label == "Done" then
							expect.truthy(row.disabled)
						end
					end
				end,
			},
			{ label = "Submit answers" },
		})
		expect.falsy(text_res.is_error)
		expect.eq(text_res.details.answers[1].selected[1], "Alpha")
		expect.eq(text_res.details.answers[1].custom, nil)
		expect.eq(#notices, 1)
		expect.eq(notices[1].level, "warning")

		local bad_ui = run_tool({ base_q() }, { { index = 99 } })
		expect.truthy(bad_ui.is_error)
		expect.eq(bad_ui.details.error.code, "BAD_ANSWER")

		local bad_review = run_tool({ base_q() }, { { label = "Alpha" }, { index = 99 } })
		expect.truthy(bad_review.is_error)
		expect.eq(bad_review.details.error.code, "BAD_ANSWER")

		local bad_skip_confirm = run_tool({ base_q() }, {
			{ label = "Skip this question" },
			{ label = "Submit answers" },
			{ index = 3 },
		})
		expect.truthy(bad_skip_confirm.is_error)
		expect.eq(bad_skip_confirm.details.error.code, "BAD_ANSWER")

		local bad_text_menu = run_tool({ base_q() }, {
			{ label = "Add notes" },
			{ text = "note" },
			{ label = "Edit notes" },
			{ index = 9 },
		})
		expect.truthy(bad_text_menu.is_error)
		expect.eq(bad_text_menu.details.error.code, "BAD_ANSWER")

		local bad_input_type = run_tool({ base_q() }, {
			{ label = "Other" },
			{ text = 123 },
		})
		expect.truthy(bad_input_type.is_error)
		expect.eq(bad_input_type.details.error.code, "BAD_ANSWER")

		local tok_skip_cancel = mare.task.token()
		local skip_cancel_res = run_tool({ base_q() }, {
			{ label = "Skip this question" },
			{ label = "Submit answers" },
			{ cancel = true, reason = "disconnected" },
		}, { cancel = tok_skip_cancel })
		expect.truthy(skip_cancel_res.is_error)
		expect.eq(skip_cancel_res.details.error.code, "ASK_ABORTED")

		local interrupted_res = run_tool({ base_q() }, {
			{ reason = "interrupted" },
		})
		expect.truthy(interrupted_res.is_error)
		expect.eq(interrupted_res.details.error.code, "ASK_ABORTED")
	end)

	it("persists drafts, isolates execution_id, and handles save failures and ephemeral sessions", function()
		local saved_res = run_tool({ base_q() }, {
			{ label = "Alpha" },
			{ label = "Submit answers" },
		}, { execution_id = "exec-1" })
		expect.falsy(saved_res.is_error)
		expect.truthy(#stored_records >= 2)
		expect.eq(stored_records[#stored_records].data.closed, true)
		expect.eq(stored_records[#stored_records].data.version, 2)

		stored_records = {
			{
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "exec-bad",
					questions = { base_q() },
					draft = { position = 99, drafts = {} },
					closed = false,
				},
			},
		}
		local bad_draft_res = run_tool({ base_q() }, {
			{ label = "Beta" },
			{ label = "Submit answers" },
		}, { execution_id = "exec-bad" })
		expect.falsy(bad_draft_res.is_error)
		expect.eq(bad_draft_res.details.answers[1].selected[1], "Beta")

		stored_records = {
			{
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "exec-resume",
					questions = { base_q() },
					draft = {
						position = 2,
						drafts = { { selected = { 2 }, status = "answered", custom = "restored" } },
					},
					closed = false,
				},
			},
		}
		local resumed_res = run_tool({ base_q() }, {
			{
				label = "Submit answers",
				check = function(opts)
					expect.eq(opts.tab, 2)
					expect.eq(opts.tabs[opts.tab].name, "Review")
					expect.truthy(opts.tabs[opts.tab].items[1].detail:find("Beta", 1, true))
					expect.truthy(opts.tabs[opts.tab].items[1].detail:find("restored", 1, true))
				end,
			},
		}, { execution_id = "exec-resume" })
		expect.falsy(resumed_res.is_error)
		expect.eq(resumed_res.details.answers[1].selected[1], "Beta")
		expect.eq(resumed_res.details.answers[1].custom, "restored")
		expect.eq(stored_records[#stored_records].data.closed, true)

		local after_closed_res = run_tool({ base_q() }, {
			{
				label = "Alpha",
				check = function(opts)
					expect.eq(opts.tab, 1)
					expect.truthy(opts.tabs[1].name:find("Target", 1, true))
					expect.eq(opts.tabs[1].items[1].header, true)
					expect.eq(opts.tabs[1].items[1].label, "Which target?")
					expect.eq(opts.tabs[1].items[3].label, "Beta")
				end,
			},
			{ label = "Submit answers" },
		}, { execution_id = "exec-resume" })
		expect.falsy(after_closed_res.is_error)
		expect.eq(after_closed_res.details.answers[1].selected[1], "Alpha")

		stored_records = {
			"corrupted-non-table-record",
			{
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "exec-crashed",
					questions = { base_q() },
					draft = { position = 2, drafts = { { selected = { 2 }, status = "answered", custom = "stale" } } },
					closed = false,
				},
			},
		}
		local new_call_res = run_tool({ base_q() }, {
			{
				label = "Alpha",
				check = function(opts)
					expect.eq(opts.tab, 1)
					expect.truthy(opts.tabs[1].name:find("Target", 1, true))
					expect.eq(opts.tabs[1].items[2].label, "Alpha ★ Recommended")
					expect.eq(opts.tabs[1].items[3].label, "Beta")
				end,
			},
			{ label = "Submit answers" },
		}, { execution_id = "exec-fresh" })
		expect.falsy(new_call_res.is_error)
		expect.eq(new_call_res.details.answers[1].selected[1], "Alpha")
		expect.eq(new_call_res.details.answers[1].custom, nil)

		stored_records = {
			{
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "exec-changed-qs",
					questions = { base_q() },
					draft = { position = 2, drafts = { { selected = { 2 }, status = "answered" } } },
					closed = false,
				},
			},
		}
		local changed_qs_res = run_tool({ base_q({ question = "Different question?" }) }, {
			{
				label = "Alpha",
				check = function(opts)
					expect.eq(opts.tab, 1)
					expect.truthy(opts.tabs[1].name:find("Target", 1, true))
					expect.eq(opts.tabs[1].items[3].label, "Beta")
				end,
			},
			{ label = "Submit answers" },
		}, { execution_id = "exec-changed-qs" })
		expect.falsy(changed_qs_res.is_error)
		expect.eq(changed_qs_res.details.answers[1].selected[1], "Alpha")

		stored_records = {
			{
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "",
					questions = { base_q() },
					draft = { position = 2, drafts = { { selected = { 2 }, status = "answered" } } },
					closed = false,
				},
			},
		}
		local count_before = #stored_records
		local unnamed_res = run_tool({ base_q() }, {
			{
				label = "Alpha",
				check = function(opts)
					expect.eq(opts.tab, 1)
					expect.truthy(opts.tabs[1].name:find("Target", 1, true))
				end,
			},
			{ label = "Submit answers" },
		}, { execution_id = "" })
		expect.falsy(unnamed_res.is_error)
		expect.eq(#stored_records, count_before)

		save_should_fail = true
		expect.error(function()
			run_tool({ base_q() }, { { label = "Alpha" } }, { execution_id = "exec-fail" })
		end, "Could not save question progress")
		save_should_fail = false

		session_info.ephemeral = true
		stored_records = {}
		local eph_res = run_tool(
			{ base_q() },
			{ { label = "Alpha" }, { label = "Submit answers" } },
			{ execution_id = "exec-eph" }
		)
		expect.falsy(eph_res.is_error)
		expect.eq(#stored_records, 0)
	end)

	it("manages runtime queue, session/changed, restore nil, and dispose cancellation", function()
		local rt = runtime_mod.new(ctx)
		do
			local lease1 <close> = rt:enter()
			expect.truthy(lease1)
			events["session/changed"]()
			expect.truthy(lease1.token:is_cancelled())
		end

		record_should_nil = true
		do
			local lease2 <close> = rt:enter()
			expect.truthy(lease2)
			expect.falsy(rt:restore(lease2, "exec-nil", { base_q() }))
			expect.truthy(lease2.token:is_cancelled())
		end
		record_should_nil = false

		do
			local lease_a <close> = rt:enter()
			expect.truthy(lease_a)
			local done_tx, done_rx = mare.task.channel()
			mare.task.spawn(function()
				local lease_b <close> = rt:enter()
				done_tx:send(lease_b ~= nil)
			end)
			getmetatable(lease_a).__close(lease_a)
			expect.truthy(done_rx:recv())
		end

		disposers[#disposers]()
		local lease3 = rt:enter()
		expect.eq(lease3, nil)
	end)

	it(
		"scans drafts backwards from newest matching (version, execution_id) without resurrecting stale drafts",
		function()
			local rt = runtime_mod.new(ctx)
			local q = base_q()
			-- Oldest draft has option 1; newer matching draft has option 2; newest matching is closed.
			stored_records = {
				{
					owner = "owner:s1:g1",
					data = {
						version = 2,
						execution_id = "exec-back",
						questions = { q },
						draft = { position = 1, drafts = { { selected = { 1 }, status = "answered" } } },
						closed = false,
					},
				},
				{
					owner = "owner:s1:g1",
					data = {
						version = 2,
						execution_id = "exec-back",
						questions = { q },
						draft = { position = 2, drafts = { { selected = { 2 }, status = "answered" } } },
						closed = false,
					},
				},
				{
					owner = "owner:s1:g1",
					data = {
						version = 2,
						execution_id = "other-exec",
						questions = { q },
						draft = { position = 1, drafts = { { selected = { 1 }, status = "answered" } } },
						closed = false,
					},
				},
				{
					owner = "owner:s1:g1",
					data = {
						version = 1,
						execution_id = "exec-back",
						questions = { q },
						draft = { position = 1, drafts = { { selected = { 1 }, status = "answered" } } },
						closed = false,
					},
				},
			}
			local lease <close> = rt:enter()
			expect.truthy(lease)
			local restored = rt:restore(lease, "exec-back", { q })
			expect.truthy(restored)
			expect.eq(restored.position, 2)
			expect.eq(restored.drafts[1].selected[2], true)
			expect.falsy(restored.drafts[1].selected[1])

			-- Appending a closed record for the same execution_id must return nil (never fall back to older open draft).
			stored_records[#stored_records + 1] = {
				owner = "owner:s1:g1",
				data = {
					version = 2,
					execution_id = "exec-back",
					questions = { q },
					closed = true,
				},
			}
			expect.eq(rt:restore(lease, "exec-back", { q }), nil)
		end
	)

	it(
		"handles Esc in input/sub-dialogs, multi-select untoggle, disconnect draft, final save, and enter cleanup",
		function()
			-- Esc ("cancelled") in input and sub-dialogs keeps previous text / returns to review.
			local esc_res = run_tool({ base_q() }, {
				{ label = "Add notes" },
				{ text = "kept-note" },
				{ label = "Edit notes" },
				{ reason = "cancelled" }, -- Esc on Replace/Clear/Keep menu keeps "kept-note"
				{ label = "Edit notes" },
				{ label = "Replace text" },
				{ reason = "cancelled" }, -- Esc on mare.ui.input keeps "kept-note"
				{ label = "Alpha" },
				{ label = "Submit answers" },
			})
			expect.falsy(esc_res.is_error)
			expect.eq(esc_res.details.answers[1].selected[1], "Alpha")
			expect.eq(esc_res.details.answers[1].custom, "kept-note")

			-- Esc on "Submit with skipped questions?" returns to review; "interrupted" aborts batch.
			local skip_esc_res = run_tool({ base_q() }, {
				{ label = "Skip this question" },
				{ label = "Submit answers" },
				{ reason = "cancelled" },
				{ label = "Submit answers" },
				{ label = "Submit answers" },
			})
			expect.falsy(skip_esc_res.is_error)
			expect.eq(#skip_esc_res.details.answers[1].selected, 0)

			local skip_int_res = run_tool({ base_q() }, {
				{ label = "Skip this question" },
				{ label = "Submit answers" },
				{ reason = "interrupted" },
			})
			expect.truthy(skip_int_res.is_error)
			expect.eq(skip_int_res.details.error.code, "ASK_ABORTED")

			local sub_unavail = run_tool({ base_q() }, {
				{ label = "Add notes" },
				{ text = "x" },
				{ label = "Edit notes" },
				{ reason = "unavailable" },
			})
			expect.truthy(sub_unavail.is_error)
			expect.eq(sub_unavail.details.error.code, "NO_PROVIDER")

			-- Untoggling the last multi-select option resets draft.status to nil (Done disabled).
			local untoggle_res = run_tool({ base_q({ multi_select = true }) }, {
				{ label = "Alpha" },
				{
					label = "Alpha",
					check = function(opts)
						local active_rows = opts.tabs and opts.tabs[opts.tab].items or opts.items
						for _, row in ipairs(active_rows) do
							if row.label == "Done" then
								expect.falsy(row.disabled)
							end
						end
					end,
				},
				{
					label = "Beta",
					check = function(opts)
						local active_rows = opts.tabs and opts.tabs[opts.tab].items or opts.items
						for _, row in ipairs(active_rows) do
							if row.label == "Done" then
								expect.truthy(row.disabled)
							end
						end
					end,
				},
				{ label = "Done" },
				{ label = "Submit answers" },
			})
			expect.falsy(untoggle_res.is_error)
			expect.eq(untoggle_res.details.answers[1].selected[1], "Beta")

			-- Disconnect preserves partial draft instead of writing closed = true.
			stored_records = {}
			local disc_res = run_tool({ base_q({ id = "q1" }), base_q({ id = "q2" }) }, {
				{ label = "Alpha" },
				{ disconnect = true, reason = "cancelled" },
			}, { execution_id = "exec-disc" })
			ui_responders = true
			expect.truthy(disc_res.is_error)
			expect.eq(disc_res.details.error.code, "DISCONNECTED")
			expect.truthy(#stored_records >= 1)
			expect.eq(stored_records[#stored_records].data.closed, false)

			-- Final save() error preserves already-submitted answers.
			local orig_log = mare.log
			local warned = false
			mare.log = function(_, msg)
				if tostring(msg):find("Could not save question progress", 1, true) then
					warned = true
				end
			end
			local final_save_res = run_tool({ base_q() }, {
				{ label = "Alpha" },
				{
					label = "Submit answers",
					check = function()
						save_should_fail = true
					end,
				},
			}, { execution_id = "exec-final-fail" })
			save_should_fail = false
			mare.log = orig_log
			expect.falsy(final_save_res.is_error)
			expect.eq(final_save_res.details.answers[1].selected[1], "Alpha")
			expect.truthy(warned)

			-- runtime:enter cleans up current lock if session:info() throws.
			local orig_info = ctx.session.info
			local info_calls = 0
			local bad_ctx = {
				session = {
					info = function()
						info_calls = info_calls + 1
						if info_calls == 2 then
							error("session info exploded")
						end
						return orig_info()
					end,
					identity = ctx.session.identity,
					list_records = ctx.session.list_records,
					add_record = ctx.session.add_record,
				},
				on = function() end,
				effect = function() end,
			}
			local rt_err = runtime_mod.new(bad_ctx)
			expect.error(function()
				rt_err:enter()
			end, "session info exploded")
			local recovered <close> = rt_err:enter()
			expect.truthy(recovered)

			-- Stale-owner save after session switch does not overwrite new session and cancels old lease.
			local rt_stale = runtime_mod.new(ctx)
			local stale_lease <close> = rt_stale:enter()
			expect.truthy(stale_lease)
			local q_stale = base_q()
			local before_stale = #stored_records
			session_info = { session_id = "s2", session_epoch = "g2", ephemeral = false, readonly = false }
			rt_stale:save(stale_lease, "exec-stale", { q_stale }, { position = 1, drafts = {} }, false)
			expect.eq(#stored_records, before_stale)
			expect.truthy(stale_lease.token:is_cancelled())
		end
	)

	it(
		"renders questions + Review as ui.select tabs, preserves drafts across tab switches, and enforces answering all (#82)",
		function()
			local q1 = base_q({ id = "q1", header = "Scope", question = "Single select question?" })
			local q2 = base_q({
				id = "q2",
				header = "Features",
				question = "Multi select question?",
				multi_select = true,
			})
			local q3 = base_q({
				id = "q3",
				header = "PreviewQ",
				question = "Preview question?",
				options = {
					{ label = "Alpha", description = "With preview", preview = "line1\nline2" },
					{ label = "Beta", description = "Plain" },
				},
			})

			local res = run_tool({ q1, q2, q3 }, {
				-- Starts on tab 1; user switches straight to tab 3 (PreviewQ) via →/Tab and selects Alpha
				{
					tab = 3,
					label = "Alpha",
					check = function(opts)
						expect.eq(opts.tab, 1)
						expect.truthy(opts.tabs and #opts.tabs == 4)
						expect.eq(opts.tabs[4].name, "Review")
						-- No Previous question / Review questions navigation clutter rows
						for t = 1, 3 do
							for _, row in ipairs(opts.tabs[t].items) do
								local lbl = type(row) == "string" and row or row.label
								expect.falsy(lbl == "Previous question")
								expect.falsy(lbl == "Review questions")
							end
						end
						-- Question 3 option preserves preview node
						expect.truthy(opts.tabs[3].items[2].preview)
					end,
				},
				-- Advances to Review (tab 4), but Q1 & Q2 are still unanswered -> Submit answers must be disabled;
				-- user switches back to tab 2 (Features multi_select) and toggles Alpha
				{
					tab = 2,
					label = "Alpha",
					check = function(opts)
						expect.eq(opts.tab, 4)
						local review_rows = opts.tabs[4].items
						expect.eq(opts.tabs[4].selected, 1)
						expect.truthy(review_rows[4].label == "Submit answers" and review_rows[4].disabled)
						expect.truthy(review_rows[3].detail:find("Alpha", 1, true))
					end,
				},
				-- Multi-select stays on tab 2; user toggles Beta too, then switches directly to tab 1 to skip Q1
				{ label = "Beta" },
				{ tab = 1, label = "Skip this question" },
				-- Back on tab 2, previously toggled Alpha and Beta survived tab switches; click Done
				{
					tab = 2,
					label = "Done",
					check = function(opts)
						expect.match(opts.tabs[2].items[2].label, "^%[x%] Alpha")
						expect.match(opts.tabs[2].items[3].label, "^%[x%] Beta")
						expect.eq(opts.tabs[2].items[4].label, "Other — write an answer")
						expect.falsy(opts.tabs[2].items[6].disabled)
					end,
				},
				-- Advances to tab 3; user switches to Review (tab 4) and clicks Submit answers (now enabled)
				{
					tab = 4,
					label = "Submit answers",
					check = function(opts)
						expect.eq(opts.tabs[4].selected, 4)
						expect.falsy(opts.tabs[4].items[4].disabled)
					end,
				},
				-- Q1 was explicitly skipped, so confirmation dialog appears
				{ label = "Submit answers" },
			})
			expect.falsy(res.is_error)
			expect.eq(#res.details.answers, 3)
			expect.eq(#res.details.answers[1].selected, 0)
			expect.eq(res.details.answers[2].selected[1], "Alpha")
			expect.eq(res.details.answers[2].selected[2], "Beta")
			expect.eq(res.details.answers[3].selected[1], "Alpha")
		end
	)

	it("focuses the first unanswered question row on Review tab when answers are missing (#82)", function()
		local q1 = base_q({ id = "q1", header = "First", question = "First question?" })
		local q2 = base_q({ id = "q2", header = "Second", question = "Second question?" })

		local res = run_tool({ q1, q2 }, {
			-- Answer Q1; advances to Q2, user switches to Review while Q2 is still unanswered.
			{ label = "Alpha" },
			{
				tab = 3,
				label = "Second — unanswered",
				check = function(opts)
					expect.eq(opts.tab, 2)
					expect.eq(opts.tabs[3].name, "Review")
					expect.eq(opts.tabs[3].selected, 2)
					expect.truthy(opts.tabs[3].items[3].label == "Submit answers" and opts.tabs[3].items[3].disabled)
				end,
			},
			-- Clicking the unanswered Q2 row navigates back to tab 2; user now answers Q2.
			{ label = "Alpha" },
			{
				tab = 3,
				label = "Submit answers",
				check = function(opts)
					expect.eq(opts.tab, 3)
					expect.eq(opts.tabs[3].selected, 3)
					expect.falsy(opts.tabs[3].items[3].disabled)
				end,
			},
		})
		expect.falsy(res.is_error)
		expect.eq(#res.details.answers, 2)
		expect.eq(res.details.answers[1].selected[1], "Alpha")
		expect.eq(res.details.answers[2].selected[1], "Alpha")
	end)

	it("strips Lua file:line prefix from question validation errors", function()
		local err_res = tool.execute({ questions = { base_q({ id = "   " }) } }, { cancel = mare.task.token() })
		expect.eq(err_res.is_error, true)
		expect.falsy(err_res.content:find("%.lua:%d+:"))
		expect.truthy(err_res.content:find("id", 1, true))
	end)

	it("names exact failing fields and limits in validation errors (#126)", function()
		local compiled = mare.schema.compile(tool.parameters)
		local long_id = string.rep("x", 65)
		local ok_id, err_id = pcall(compiled.validate, compiled, { questions = { base_q({ id = long_id }) } })
		expect.falsy(ok_id)
		expect.truthy(tostring(err_id):find("id", 1, true))
		expect.truthy(tostring(err_id):find("64", 1, true))

		local ok_header, err_header =
			pcall(compiled.validate, compiled, { questions = { base_q({ header = "Database choice" }) } })
		expect.falsy(ok_header)
		expect.truthy(tostring(err_header):find("header", 1, true))
		expect.truthy(tostring(err_header):find("12", 1, true))

		local ok_label, err_label = pcall(compiled.validate, compiled, {
			questions = {
				base_q({
					options = {
						{ label = string.rep("a", 121), description = "First" },
						{ label = "Beta", description = "Second" },
					},
				}),
			},
		})
		expect.falsy(ok_label)
		expect.truthy(tostring(err_label):find("label", 1, true))
		expect.truthy(tostring(err_label):find("120", 1, true))

		local r_blank = tool.execute({
			questions = {
				base_q({
					options = {
						{ label = "   ", description = "First" },
						{ label = "Beta", description = "Second" },
					},
				}),
			},
		}, { cancel = mare.task.token() })
		expect.eq(r_blank.is_error, true)
		expect.truthy(r_blank.content:find("option.label", 1, true))
	end)

	it("omits checkboxes on single-select and supports Space toggle on multi_select (#101)", function()
		local single = base_q({ id = "single", header = "Single" })
		local multi = base_q({ id = "multi", header = "Multi", multi_select = true })
		local saw_single = false
		local saw_toggle_key = false
		local res = run_tool({ single, multi }, {
			-- Single select has no "[ ] " checkboxes; Space is ignored on single-select option
			{
				label = "Alpha",
				key = " ",
				check = function(opts)
					saw_single = true
					expect.falsy(opts.tabs[1].items[2].label:find("^%["))
					expect.truthy(type(opts.keys) == "table" and opts.keys[1].key == " ")
					saw_toggle_key = opts.keys[1].label == "toggle"
				end,
			},
			-- Still on tab 1 because Space did not select single-select item; press Enter on Alpha
			{
				label = "Alpha",
				check = function(opts)
					expect.eq(opts.tab, 1)
				end,
			},
			-- Now on tab 2 (multi_select); Space toggles Alpha without advancing
			{
				label = "Alpha",
				key = " ",
				check = function(opts)
					expect.eq(opts.tab, 2)
					expect.match(opts.tabs[2].items[2].label, "^%[ %] Alpha")
				end,
			},
			-- Alpha should now be checked [x]; toggle Beta with Enter too, then Done
			{
				label = "Beta",
				check = function(opts)
					expect.eq(opts.tab, 2)
					expect.match(opts.tabs[2].items[2].label, "^%[x%] Alpha")
				end,
			},
			{ label = "Done" },
			{ label = "Submit answers" },
		})
		expect.truthy(saw_single)
		expect.truthy(saw_toggle_key)
		expect.falsy(res.is_error)
		expect.eq(res.details.answers[1].selected[1], "Alpha")
		expect.eq(res.details.answers[2].selected[1], "Alpha")
		expect.eq(res.details.answers[2].selected[2], "Beta")
	end)

	it("wraps unspaced CJK question text within the modal width (#193)", function()
		local orig_width, orig_span, orig_line = mare.ui.width, mare.ui.Span, mare.ui.Line
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.ui.width, mare.ui.Span, mare.ui.Line = orig_width, orig_span, orig_line
			end,
		})
		mare.ui.width = function()
			return 40 -- max_w = 32 columns
		end
		mare.ui.Span = function(text)
			return setmetatable({ text = text }, {
				__index = {
					hl = function(self)
						return self
					end,
				},
			})
		end
		mare.ui.Line = function(spans)
			return spans
		end
		local editor = require("ask_user_question.editor")
		local question = ("这是一个没有空格的很长的中文问题"):rep(4) .. " tail"
		local tab = editor.build_tab(base_q({ question = question }), { selected = {} })
		local lines = tab.items[1].lines
		expect.truthy(#lines >= 5)
		local joined = {}
		for _, line in ipairs(lines) do
			local text = type(line) == "table" and line[1] and line[1].text or ""
			expect.truthy(mare.text.width(text) <= 32, text)
			joined[#joined + 1] = text
		end
		expect.eq(table.concat(joined, ""):gsub(" ", ""), (question:gsub(" ", "")))
	end)

	it("keeps the selection when Other is cancelled with existing notes (#193)", function()
		local res = run_tool({ base_q() }, {
			{ label = "Add notes" },
			{ text = "keep these notes" },
			{ label = "Alpha" },
			{ label = "Target", tab = 2 },
			{ label = "Other" },
			{ reason = "cancelled" }, -- Esc in the Replace/Clear/Keep dialog
			{
				label = "Done",
				check = function(opts)
					expect.eq(opts.tab, 1)
					expect.match(opts.tabs[1].items[2].label, "^● Alpha")
				end,
			},
			{ label = "Submit answers" },
		}, { execution_id = "exec-esc" })
		expect.falsy(res.is_error)
		expect.eq(res.details.answers[1].selected[1], "Alpha")
		expect.eq(res.details.answers[1].custom, "keep these notes")
	end)

	it("persists the draft once per UI round, and not for no-op rounds (#193)", function()
		local multi = base_q({ multi_select = true })
		local drafts_saved = 0
		local orig_add = ctx.session.add_record
		ctx.session.add_record = function(self, kind, data, opts)
			if not data.closed then
				drafts_saved = drafts_saved + 1
			end
			return orig_add(self, kind, data, opts)
		end
		local res = run_tool({ multi }, {
			{ label = "Alpha", key = " " }, -- one change
			{ label = "Skip this question", key = " " }, -- Space on a non-option row: no-op
			{ label = "Done" }, -- one change
			{ label = "Submit answers" },
		}, { execution_id = "exec-once" })
		ctx.session.add_record = orig_add
		expect.falsy(res.is_error)
		expect.eq(drafts_saved, 2)
	end)

	it("uses compact layout at 60x15 so Dismiss questions fits within 7 rows (#125)", function()
		local orig_width, orig_height = mare.ui.width, mare.ui.height
		mare.ui.width = function()
			return 60
		end
		mare.ui.height = function()
			return 15
		end
		local ok, err = pcall(function()
			local q1 = base_q({ id = "q1", header = "Database", question = "Which database engine?" })
			local q2 = base_q({
				id = "q2",
				header = "Tiers",
				question = "Select all cache tiers:",
				multi_select = true,
			})
			local function has_item(items, label)
				for _, item in ipairs(items) do
					if item.label == label then
						return true
					end
				end
				return false
			end
			local res = run_tool({ q1, q2 }, {
				{
					label = "Alpha",
					check = function(opts)
						expect.eq(opts.body, nil)
						-- Both Q1 (single-select) and Q2 (multi-select) fit in <= 7 rows initially without body pollution
						for t = 1, 2 do
							expect.eq(opts.tabs[t].items[1].header, true)
							expect.truthy(#opts.tabs[t].items <= 7)
							expect.truthy(has_item(opts.tabs[t].items, "Dismiss questions"))
						end
					end,
				},
				{
					label = "[ ] Alpha",
					key = " ",
					check = function(opts)
						expect.eq(opts.tab, 2)
						expect.eq(opts.body, nil)
						expect.eq(opts.tabs[2].items[1].header, true)
						expect.truthy(#opts.tabs[2].items <= 7)
						expect.truthy(has_item(opts.tabs[2].items, "Dismiss questions"))
					end,
				},
				{
					label = "Done",
					check = function(opts)
						-- After toggling an option, Done is enabled, body stays nil, and all rows still fit in <= 7 rows
						expect.eq(opts.tab, 2)
						expect.eq(opts.body, nil)
						expect.eq(opts.tabs[2].items[1].header, true)
						expect.truthy(#opts.tabs[2].items <= 7)
						expect.truthy(has_item(opts.tabs[2].items, "Done"))
						expect.truthy(has_item(opts.tabs[2].items, "Dismiss questions"))
					end,
				},
				{ label = "Submit answers" },
			})
			expect.falsy(res.is_error)
		end)
		mare.ui.width, mare.ui.height = orig_width, orig_height
		assert(ok, err)
	end)

	it("provides summary and render callbacks on ask_user_question (#122)", function()
		expect.eq(tool.summary({ questions = { base_q(), base_q({ id = "q2" }) } }), "AskUserQuestion(Target, Target)")
		local node = tool.render({}, {
			details = {
				answers = {
					{ id = "target", header = "Target", selected = { "Alpha" } },
				},
			},
		}, false)
		expect.truthy(node ~= nil)

		local err_rendered = mare.json.encode(tool.render({}, {
			content = { { type = "text", text = "header must be at most 12 characters" } },
			is_error = true,
		}, false))
		expect.falsy(err_rendered:find("table:", 1, true))
		expect.truthy(err_rendered:find("header must be at most 12 characters", 1, true))
	end)
end)
