return {
	name = "ask_user_question",
	inject = { "tools", "session" },
	apply = function(ctx)
		local runtime = require("ask_user_question.runtime").new(ctx)
		ctx.tools:register("ask_user_question", {
			description = "Ask 1–4 questions when user input is necessary. Give each a unique id, short header, 2–4 distinct options and optional preview. Put the recommended option first and set recommended=true. Other/free text and Skip are supplied by the UI. Waits for a real answer; unavailable means nobody can answer and no choice was made. Empty selected with no custom means skipped, and empty answers with a note means dismissed: do not treat either as selecting the recommended option or granting permission, and do not re-ask.",
			side_effect = "read",
			timeout_ms = false,
			parameters = require("ask_user_question.schema"),
			summary = function(args)
				local qs = type(args) == "table" and type(args.questions) == "table" and args.questions or nil
				if not qs or #qs == 0 then
					return "AskUserQuestion"
				end
				local headers = {}
				for i, q in ipairs(qs) do
					if i > 3 then
						headers[#headers + 1] = "..."
						break
					end
					if type(q) == "table" and type(q.header) == "string" and q.header ~= "" then
						headers[#headers + 1] = q.header
					end
				end
				if #headers == 0 then
					return ("AskUserQuestion(%d)"):format(#qs)
				end
				return ("AskUserQuestion(%s)"):format(table.concat(headers, ", "))
			end,
			render = function(args, result, expanded)
				if not result then
					local qs = type(args) == "table" and type(args.questions) == "table" and args.questions or {}
					return mare.ui.Line({
						mare.ui.Span(("Asking %d question(s)..."):format(#qs)):hl("MareDim"),
					})
				end
				local details = type(result.details) == "table" and result.details or nil
				local text = (type(result.content) == "string" or type(result.content) == "table")
						and require("mare_lib").tool_result_text(result)
					or (result.content ~= nil and tostring(result.content) or "")
				if not details and text:sub(1, 1) == "{" then
					local ok, dec = pcall(mare.json.decode, text)
					if ok and type(dec) == "table" then
						details = dec
					end
				end
				if not details then
					return mare.ui.Line({
						mare.ui.Span(text):hl(result.is_error and "MareError" or "MareDim"),
					})
				end
				if type(details.error) == "table" and details.error.message then
					return mare.ui.Line({
						mare.ui.Span(tostring(details.error.message)):hl("MareError"),
					})
				end
				local answers = type(details.answers) == "table" and details.answers or {}
				if #answers == 0 then
					return mare.ui.Line({
						mare.ui.Span(tostring(details.note or "No answers were submitted.")):hl("MareDim"),
					})
				end
				local lines = {}
				local limit = expanded and #answers or math.min(#answers, 4)
				for i = 1, limit do
					local ans = answers[i]
					local parts = {}
					if type(ans.selected) == "table" and #ans.selected > 0 then
						for _, label in ipairs(ans.selected) do
							parts[#parts + 1] = tostring(label)
						end
					end
					if type(ans.custom) == "string" and ans.custom ~= "" then
						parts[#parts + 1] = (#parts > 0 and ("note: " .. ans.custom) or ans.custom)
					end
					local summary_text = #parts > 0 and table.concat(parts, "; ") or "skipped"
					lines[#lines + 1] = mare.ui.Line({
						mare.ui.Span("• " .. tostring(ans.id or i) .. ": "):hl("MareAccent"),
						mare.ui.Span(summary_text):hl(#parts > 0 and "MareText" or "MareDim"),
					})
				end
				if not expanded and #answers > limit then
					lines[#lines + 1] = mare.ui.Line({
						mare.ui.Span(("… %d more"):format(#answers - limit)):hl("MareDim"),
					})
				end
				return mare.ui.Lines(lines)
			end,
			execute = function(args, tctx)
				local ok, err = pcall(
					require("ask_user_question.questions").validate,
					type(args) == "table" and args.questions or nil
				)
				if not ok then
					local msg = tostring(err):gsub("^[^\r\n]-:%d+:%s*", "")
					return { content = msg, is_error = true }
				end
				local lease <close> = runtime:enter(tctx and tctx.cancel)
				if not lease then
					local result = {
						answers = mare.json.array({}),
						error = {
							code = "ASK_ABORTED",
							message = "The question call was cancelled before it could open.",
						},
					}
					return { content = mare.json.encode(result), details = result, is_error = true }
				end
				local execution_id = type(tctx) == "table" and (tctx --[[@as { execution_id?: string }]]).execution_id
					or nil
				local restored = runtime:restore(lease, execution_id, args.questions)
				local dirty = false
				local result = require("ask_user_question.questions").ask(
					args.questions,
					lease.token,
					restored,
					function(draft)
						runtime:save(lease, execution_id, args.questions, draft, false)
						dirty = true
					end
				)
				if (dirty or restored) and result.status ~= "disconnected" then
					local save_ok, save_err =
						pcall(runtime.save, runtime, lease, execution_id, args.questions, nil, true)
					if not save_ok and mare and type(mare.log) == "function" then
						mare.log("warn", tostring(save_err))
					end
				end
				-- Structured answers shape with optional dismiss note; flow status stays internal.
				local payload = { answers = result.answers }
				local failed = result.status ~= "answered" and result.status ~= "dismissed"
				if result.status == "dismissed" then
					payload.note = result.message
				elseif failed then
					payload.error = {
						code = ({
							cancelled = "ASK_ABORTED",
							interrupted = "ASK_ABORTED",
							unavailable = "NO_PROVIDER",
							invalid_ui_answer = "BAD_ANSWER",
							disconnected = "DISCONNECTED",
						})[result.status] or "BAD_ANSWER",
						message = result.message,
					}
				end
				return { content = mare.json.encode(payload), details = payload, is_error = failed }
			end,
		})
	end,
}
