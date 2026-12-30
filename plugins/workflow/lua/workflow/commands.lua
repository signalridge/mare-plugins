-- The /workflow command: toggle the tool, list/run saved workflows, list recent runs, and resume or pause a run.
local records = require("workflow.records")
local policy = require("workflow.policy")
local library_mod = require("workflow.library")

local M = {}

local MAX_STATUS_RUNS = 10

local function notify(msg, level)
	pcall(mare.ui.notify, msg, level or "info")
end

local function relative_age(started_at_ms, now_ms)
	if type(started_at_ms) ~= "number" or type(now_ms) ~= "number" then
		return "-"
	end
	local sec = math.max(0, math.floor((now_ms - started_at_ms) / 1000))
	if sec < 60 then
		return sec .. "s ago"
	elseif sec < 3600 then
		return (sec // 60) .. "m ago"
	elseif sec < 86400 then
		return (sec // 3600) .. "h ago"
	end
	return (sec // 86400) .. "d ago"
end

local function counts_of(run)
	if type(run.counts) == "table" then
		return run.counts
	end
	return records.count_agents(run.agents or {})
end

local function sanitize(s)
	return mare.text.sanitize(tostring(s or ""))
end

local function build_phase_preview(run)
	local lines = {
		mare.ui.Line({ mare.ui.Span(run.run_id .. "  " .. sanitize(run.name)):hl("MareBold") }),
		mare.ui.Line({ mare.ui.Span("status: " .. tostring(run.status or "unknown")):hl("MareDim") }),
	}
	if run.resume_of then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span("resumed from: " .. sanitize(run.resume_of)):hl("MareDim") })
	end
	if type(run.description) == "string" and run.description ~= "" then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(sanitize(run.description)):hl("MareMuted") })
	end

	local order = {}
	local by_title = {}
	local function ensure(title)
		local key = (type(title) == "string" and title ~= "") and title or "(default)"
		local entry = by_title[key]
		if not entry then
			entry = { title = key, total = 0, completed = 0, failed = 0, cancelled = 0, interrupted = 0, running = 0 }
			by_title[key] = entry
			order[#order + 1] = entry
		end
		return entry
	end
	if type(run.meta) == "table" and type(run.meta.phases) == "table" then
		for _, mp in ipairs(run.meta.phases) do
			if type(mp) == "table" and type(mp.title) == "string" and mp.title ~= "" then
				ensure(mp.title)
			end
		end
	end
	for _, agent in ipairs(run.agents or {}) do
		local entry = ensure(agent.phase)
		entry.total = entry.total + 1
		local st = agent.status
		if st == "completed" then
			entry.completed = entry.completed + 1
		elseif st == "running" or st == "queued" then
			entry.running = entry.running + 1
		elseif st == "cancelled" then
			entry.cancelled = entry.cancelled + 1
		elseif st == "interrupted" or st == "stop_unconfirmed" then
			entry.interrupted = entry.interrupted + 1
		else
			entry.failed = entry.failed + 1
		end
	end
	if #order > 0 then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(""):hl("MareDim") })
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span("phases:"):hl("MareBold") })
		for _, p in ipairs(order) do
			local extra = {}
			if p.running > 0 then
				extra[#extra + 1] = p.running .. " running"
			end
			if p.failed > 0 then
				extra[#extra + 1] = p.failed .. " failed"
			end
			if p.cancelled > 0 then
				extra[#extra + 1] = p.cancelled .. " cancelled"
			end
			if p.interrupted > 0 then
				extra[#extra + 1] = p.interrupted .. " interrupted"
			end
			local suffix = #extra > 0 and (" (" .. table.concat(extra, ", ") .. ")") or ""
			lines[#lines + 1] = mare.ui.Line({
				mare.ui.Span(("  %s: %d/%d%s"):format(sanitize(p.title), p.completed, p.total, suffix)):hl("MareMuted"),
			})
		end
	end
	return mare.ui.Lines(lines)
end

local function format_started_notice(verb, res, fallback_name)
	local d = res and res.details
	if type(d) == "table" and d.background == true and type(d.run_id) == "string" then
		local label = sanitize(d.name or fallback_name or d.run_id)
		return ("%s %s in the background (%s). Check /workflow status."):format(verb, label, d.run_id)
	end
	return res and res.content and tostring(res.content) or nil
end

local function format_run_error(content, name)
	local msg = tostring(content or "workflow run failed")
	local stripped = (msg:gsub("^Error:%s*workflow run failed:%s*", ""))
	if stripped:match("^saved workflow .+ not found$") then
		return ("No saved workflow named %s. Run /workflow list to see available workflows."):format(sanitize(name))
	end
	return stripped
end

local function build_saved_preview(entry)
	local lines = {
		mare.ui.Line({ mare.ui.Span(entry.scope .. ":" .. sanitize(entry.name)):hl("MareBold") }),
	}
	if entry.shadowed then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span("shadowed by a higher-precedence workflow"):hl("MareDim") })
	end
	if entry.problem then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span("error: " .. sanitize(entry.problem)):hl("MareError") })
	elseif entry.description and entry.description ~= "" then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(sanitize(entry.description)):hl("MareMuted") })
	end
	if type(entry.when_to_use) == "string" and entry.when_to_use ~= "" then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span("when to use: " .. sanitize(entry.when_to_use)):hl("MareDim") })
	end
	if entry.path then
		lines[#lines + 1] = mare.ui.Line({ mare.ui.Span(sanitize(entry.path)):hl("MareDim") })
	end
	return mare.ui.Lines(lines)
end

--- Build the `/workflow` command controller.
--- `deps`: `{svc, engine, summary, library?, get_enabled, set_enabled, plan_mode_of, on_library_changed?}`.
function M.new(deps)
	local svc = deps.svc
	local engine = deps.engine
	local summary = deps.summary
	local library = deps.library or library_mod.new()
	local get_enabled = deps.get_enabled
	local set_enabled = deps.set_enabled
	local plan_mode_of = deps.plan_mode_of
	local on_library_changed = deps.on_library_changed

	local usage =
		"Usage: /workflow on|off|status|list|run <name> [json-args]|save <name> [run_id] [--project] [--force]|resume [run_id]|pause [run_id]"

	-- Follow plan_mode the same way schedule does (plugins/schedule/lua/schedule/policy.lua):
	-- fail closed if state() errors or returns a non-table.
	local function is_planning()
		local plan_mode = plan_mode_of and plan_mode_of() or nil
		if not plan_mode then
			return false
		end
		local ok, state = pcall(plan_mode.state, plan_mode)
		if not ok or type(state) ~= "table" then
			return true
		end
		return state.active == true or state.pending == true
	end

	local function is_resumable(run)
		return run.resumable == true and not engine.is_active(run.run_id)
	end

	local function build_run_item(run, now, mark_resumable)
		local c = counts_of(run)
		local suffix = (mark_resumable and is_resumable(run)) and "  resumable" or ""
		return {
			label = ("%s  %s  %d/%d  %s%s"):format(
				tostring(run.status or "unknown"),
				sanitize(run.name or run.run_id),
				c.completed or 0,
				c.total or 0,
				relative_age(run.started_at_ms, now),
				suffix
			),
			detail = tostring(run.run_id),
			preview = build_phase_preview(run),
		}
	end

	local function latest_runs()
		local runs = summary.list()
		local out = {}
		local start_idx = math.max(1, #runs - MAX_STATUS_RUNS + 1)
		for i = #runs, start_idx, -1 do
			out[#out + 1] = runs[i]
		end
		return out, #runs
	end

	local function format_status()
		local recent, total = latest_runs()
		local now = math.floor(mare.task.now())
		local lines = {
			("Workflow is %s (recorded runs in session: %d)."):format(get_enabled() and "on" or "off", total),
		}
		for _, run in ipairs(recent) do
			local c = counts_of(run)
			local flag = is_resumable(run) and "  resumable" or ""
			lines[#lines + 1] = ("  %s  %s  %s  %d/%d  %s%s"):format(
				tostring(run.run_id),
				tostring(run.status or "unknown"),
				sanitize(run.name or run.run_id),
				c.completed or 0,
				c.total or 0,
				relative_age(run.started_at_ms, now),
				flag
			)
		end
		lines[#lines + 1] = usage
		return table.concat(lines, "\n")
	end

	local function resumable_runs()
		local runs = summary.list()
		local out = {}
		for i = #runs, 1, -1 do
			local run = runs[i]
			if is_resumable(run) then
				out[#out + 1] = run
			end
		end
		return out
	end

	local function pick_run(candidates)
		if not (mare.ui and type(mare.ui.select) == "function") then
			notify("No picker UI available; pass /workflow resume <run_id>.", "warning")
			return nil
		end
		local now = math.floor(mare.task.now())
		local items = {}
		for i, run in ipairs(candidates) do
			items[i] = build_run_item(run, now, false)
		end
		local idx, reason = mare.ui.select({
			title = "Resume workflow run",
			items = items,
		})
		if reason == "unavailable" then
			notify("No picker UI available; pass /workflow resume <run_id>.", "warning")
			return nil
		end
		if not idx or not candidates[idx] then
			return nil
		end
		return candidates[idx].run_id
	end

	local function run_resume(rest)
		if is_planning() then
			notify("workflows cannot start in plan mode", "warning")
			return
		end
		if not (svc.jobs and type(svc.jobs.track) == "function") then
			notify("Resuming a workflow with /workflow resume needs the jobs service.", "warning")
			return
		end
		local run_id = nil
		if rest ~= "" then
			run_id = rest:match("^%s*(%S+)%s*$")
			if not run_id then
				notify("Usage: /workflow resume [run_id]", "warning")
				return
			end
		else
			local candidates = resumable_runs()
			if #candidates == 0 then
				notify("No resumable workflow runs in this session.", "info")
				return
			end
			run_id = pick_run(candidates)
			if not run_id then
				return
			end
		end
		-- Explicit command-origin context: engine.run uses the stored cwd, permissions=nil keeps live
		-- policy (background.start falls back to mare.proc.sandbox.current()), and nil declared_tools
		-- and model make the ceiling come from llm:current() only.
		local origin = {
			cwd = nil,
			permissions = nil,
			declared_tools = nil,
			model = nil,
		}
		local res = engine.run({ resume = run_id, run_in_background = true }, origin)
		if res and res.is_error then
			notify(tostring(res.content or "workflow resume failed"), "error")
		else
			local msg = format_started_notice("Resumed", res, run_id)
			if msg then
				notify(msg, "info")
			end
		end
	end

	local function run_pause(rest)
		local run_id = nil
		if rest ~= "" then
			run_id = rest:match("^%s*(%S+)%s*$")
			if not run_id then
				notify("Usage: /workflow pause [run_id]", "warning")
				return
			end
		else
			local ids = engine.active_ids and engine.active_ids() or {}
			if #ids == 0 then
				notify("No active workflow runs to pause.", "info")
				return
			elseif #ids == 1 then
				run_id = ids[1]
			elseif mare.ui and type(mare.ui.select) == "function" then
				local by_id = {}
				for _, run in ipairs(summary.list()) do
					by_id[run.run_id] = run
				end
				local items = {}
				for _, id in ipairs(ids) do
					local run = by_id[id]
					local c = run and counts_of(run) or { completed = 0, total = 0 }
					items[#items + 1] = {
						label = ("%s  %d/%d"):format(sanitize(run and run.name or id), c.completed or 0, c.total or 0),
						detail = id,
					}
				end
				local idx = mare.ui.select({ title = "Pause workflow run", items = items })
				if not idx or not ids[idx] then
					return
				end
				run_id = ids[idx]
			else
				notify("Multiple workflow runs are active; pass /workflow pause <run_id>.", "warning")
				return
			end
		end
		local ok, msg = engine.pause(run_id)
		notify(tostring(msg or (ok and "Pausing workflow." or "Cannot pause workflow.")), ok and "info" or "warning")
	end

	local function run_status()
		local recent, total = latest_runs()
		if #recent == 0 or not (mare.ui and type(mare.ui.select) == "function") then
			notify(format_status(), "info")
			return
		end
		local now = math.floor(mare.task.now())
		local items = {}
		for i, run in ipairs(recent) do
			items[i] = build_run_item(run, now, true)
		end
		local count_note = total > #recent and ("%d latest of %d runs"):format(#recent, total)
			or ("%d run%s"):format(total, total == 1 and "" or "s")
		local title = ("Workflow is %s (%s)"):format(get_enabled() and "on" or "off", count_note)
		local idx, reason = mare.ui.select({
			title = title,
			items = items,
		})
		if reason == "unavailable" then
			notify(format_status(), "info")
			return
		end
		local chosen = idx and recent[idx] or nil
		if not chosen or not is_resumable(chosen) then
			return
		end
		-- Keep resuming behind an explicit second choice so Enter alone never starts a run.
		local action = mare.ui.select({
			title = ("%s (%s)"):format(sanitize(chosen.name or chosen.run_id), tostring(chosen.run_id)),
			items = {
				{ label = "Close", detail = "Return without starting a run" },
				{ label = "Resume", detail = "Continue this run in the background" },
			},
		})
		if action == 2 then
			run_resume(chosen.run_id)
		end
	end

	local function run_saved(rest)
		if is_planning() then
			notify("workflows cannot start in plan mode", "warning")
			return
		end
		if not (svc.jobs and type(svc.jobs.track) == "function") then
			notify("Running a workflow with /workflow run needs the jobs service.", "warning")
			return
		end
		local name, raw_args = rest:match("^(%S+)%s*(.*)$")
		if not name then
			notify("Usage: /workflow run <name> [json-args]", "warning")
			return
		end
		local parsed_args = nil
		if raw_args and raw_args:find("%S") then
			local decoded, dec_err = mare.json.decode_unique(raw_args)
			if decoded == nil or not policy.is_plain_object(decoded) then
				notify(
					"Invalid workflow args (expected a JSON object): " .. tostring(dec_err or "not an object"),
					"warning"
				)
				return
			end
			parsed_args = decoded
		end
		local origin = {
			cwd = mare.cwd,
			permissions = nil,
			declared_tools = nil,
			model = nil,
		}
		local res = engine.run({ name = name, args = parsed_args, run_in_background = true }, origin)
		if res and res.is_error then
			notify(format_run_error(res.content, name), "error")
		else
			local msg = format_started_notice("Started", res, name)
			if msg then
				notify(msg, "info")
			end
		end
	end

	local function format_saved_list(entries)
		local lines = { ("Saved workflows (%d):"):format(#entries) }
		for _, e in ipairs(entries) do
			local tags = {}
			if e.shadowed then
				tags[#tags + 1] = "shadowed"
			end
			if e.problem then
				tags[#tags + 1] = "invalid: " .. sanitize(e.problem)
			end
			local suffix = #tags > 0 and ("  [" .. table.concat(tags, ", ") .. "]") or ""
			local desc = (not e.problem and e.description ~= "") and ("  " .. sanitize(e.description)) or ""
			lines[#lines + 1] = ("  %s  %s%s%s"):format(e.scope, sanitize(e.name), desc, suffix)
		end
		return table.concat(lines, "\n")
	end

	local function run_list()
		local entries = library.list()
		if #entries == 0 then
			notify("No saved workflows found.", "info")
			return
		end
		if not (mare.ui and type(mare.ui.select) == "function") then
			notify(format_saved_list(entries), "info")
			return
		end
		local items = {}
		for i, e in ipairs(entries) do
			local flags = {}
			if e.shadowed then
				flags[#flags + 1] = "shadowed"
			end
			if e.problem then
				flags[#flags + 1] = "invalid"
			end
			local tail = #flags > 0 and ("  [" .. table.concat(flags, ", ") .. "]") or ""
			local detail = e.problem and sanitize(e.problem) or sanitize(e.description)
			items[i] = {
				label = ("%s  %s%s"):format(e.scope, sanitize(e.name), tail),
				detail = detail,
				preview = build_saved_preview(e),
			}
		end
		local idx, reason = mare.ui.select({
			title = ("Saved workflows (%d)"):format(#entries),
			items = items,
		})
		if reason == "unavailable" then
			notify(format_saved_list(entries), "info")
			return
		end
		local chosen = idx and entries[idx] or nil
		if not chosen then
			return
		end
		if chosen.problem then
			notify(("Saved workflow %s:%s is invalid: %s"):format(chosen.scope, chosen.name, chosen.problem), "warning")
			return
		end
		local ref = chosen.shadowed and (chosen.scope .. ":" .. chosen.name) or chosen.name
		local action = mare.ui.select({
			title = ("%s (%s)"):format(sanitize(chosen.name), chosen.scope),
			items = {
				{ label = "Close", detail = "Return without starting a run" },
				{ label = "Run", detail = "Run " .. ref .. " in the background" },
			},
		})
		if action == 2 then
			run_saved(ref)
		end
	end

	local function run_save(rest)
		local save_usage = "Usage: /workflow save <name> [run_id] [--project] [--force]"
		local name, run_id = nil, nil
		local project, force = false, false
		for tok in rest:gmatch("%S+") do
			if tok == "--project" then
				project = true
			elseif tok == "--force" then
				force = true
			elseif tok:sub(1, 2) == "--" then
				notify(("Unknown option %s. %s"):format(tok, save_usage), "warning")
				return
			elseif not name then
				name = tok
			elseif not run_id then
				run_id = tok
			else
				notify(save_usage, "warning")
				return
			end
		end
		if not name then
			notify(save_usage, "warning")
			return
		end
		if not svc.session then
			notify("No active session to save a workflow run from.", "warning")
			return
		end
		local runs, rec_err = records.reconstruct(svc.session)
		if not runs then
			notify("Could not read workflow runs: " .. tostring(rec_err), "error")
			return
		end
		local target = nil
		if run_id then
			for _, r in ipairs(runs) do
				if r.run_id == run_id then
					target = r
					break
				end
			end
			if not target then
				notify(("run %s is not recorded in this session"):format(run_id), "warning")
				return
			end
		elseif #runs > 0 then
			target = runs[#runs]
		else
			notify("No recorded workflow runs in this session.", "info")
			return
		end
		if not target.resumable then
			notify(("run %s was recorded without its script; it cannot be saved"):format(target.run_id), "warning")
			return
		end
		local inputs, input_err = records.list(svc.session, "workflow/run-input")
		if not inputs then
			notify("Could not read workflow run input: " .. tostring(input_err), "error")
			return
		end
		local stored = nil
		for _, rec in ipairs(inputs) do
			if rec.run_id == target.run_id then
				stored = rec
				break
			end
		end
		if not stored or type(stored.script) ~= "string" then
			notify(("run %s was recorded without its script; it cannot be saved"):format(target.run_id), "warning")
			return
		end
		local saved, save_err = library.save({
			name = name,
			meta = target.meta,
			script = stored.script,
			project = project,
			force = force,
		})
		if not saved then
			notify(tostring(save_err or "failed to save workflow"), "warning")
			return
		end
		if on_library_changed then
			on_library_changed()
		end
		notify(("Saved workflow %s (%s) to %s."):format(saved.name, saved.scope, saved.path), "info")
	end

	local C = {}

	function C.complete()
		return { "on", "off", "status", "list", "run", "save", "resume", "pause" }
	end

	function C.run(arg)
		local raw = tostring(arg or ""):match("^%s*(.-)%s*$")
		local cmd, rest = raw:match("^(%S+)%s*(.*)$")
		cmd = cmd and cmd:lower() or ""
		rest = rest or ""
		if cmd == "on" and rest == "" then
			set_enabled(true)
		elseif cmd == "off" and rest == "" then
			set_enabled(false)
		elseif cmd == "" or (cmd == "status" and rest == "") then
			run_status()
		elseif cmd == "list" and rest == "" then
			run_list()
		elseif cmd == "run" then
			run_saved(rest)
		elseif cmd == "save" then
			run_save(rest)
		elseif cmd == "resume" then
			run_resume(rest)
		elseif cmd == "pause" then
			run_pause(rest)
		else
			notify(usage, "warning")
		end
	end

	function C.register(sub)
		sub.commands:register("workflow", {
			description = "Toggle, inspect, list, run, save, resume or pause multi-agent workflow orchestration (/workflow on|off|status|list|run|save|resume|pause)",
			args = "[on|off|status|list|run <name> [json-args]|save <name> [run_id] [--project] [--force]|resume [run_id]|pause [run_id]]",
			complete = C.complete,
			run = C.run,
		})
	end

	return C
end

return M
