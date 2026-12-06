local policy = require("schedule.policy")

local function format_relative(delta_ms)
	if delta_ms <= 0 then
		return "due now"
	end
	local total_sec = math.floor(delta_ms / 1000)
	if total_sec < 60 then
		return ("in %ds"):format(total_sec)
	end
	local mins = math.floor(total_sec / 60)
	if mins < 60 then
		return ("in %dm"):format(mins)
	end
	local hours = math.floor(mins / 60)
	if hours < 48 then
		return ("in %dh%02dm"):format(hours, mins % 60)
	end
	local days = math.floor(hours / 24)
	return ("in %dd%02dh"):format(days, hours % 24)
end

local function format_timestamp(ms, now)
	if type(ms) ~= "number" or ms ~= ms then
		return "none"
	end
	local secs = math.floor(ms / 1000)
	local clock_str = os.date("%Y-%m-%d %H:%M:%S", secs)
	return ("%s (%s)"):format(tostring(clock_str), format_relative(ms - now))
end

local INTERVAL_UNITS = {
	s = true,
	sec = true,
	secs = true,
	m = true,
	min = true,
	mins = true,
	h = true,
	hr = true,
	hrs = true,
	d = true,
	day = true,
	days = true,
	w = true,
	wk = true,
	wks = true,
	y = true,
	yr = true,
	yrs = true,
	ms = true,
}

local function looks_like_interval(token)
	if type(token) ~= "string" then
		return false
	end
	local num, unit = token:match("^([-+]?%d+%.?%d*)([%a]*)$")
	if not num then
		num, unit = token:match("^([-+]?%.%d+)([%a]*)$")
	end
	if not num then
		return false
	end
	return unit == "" or INTERVAL_UNITS[unit:lower()] == true
end

return function(ctx, scheduler)
	local function notify(text, level)
		mare.ui.notify(text, level or "info")
	end
	ctx.commands:register("loop", {
		description = "Repeat a prompt: [interval] prompt, list, pause/resume/stop id",
		args = "[interval] <prompt> | list | pause|resume|stop <id>",
		run = function(raw)
			local args = raw:match("^%s*(.-)%s*$")
			if args == "list" then
				local now = mare.task.now()
				local lines = {}
				for _, task in ipairs(scheduler.list()) do
					lines[#lines + 1] = string.format(
						"%s %s %s; delay=%sms (%s); due=%s expires=%s pending=%s%s",
						task.id,
						task.mode,
						task.status,
						task.effective_delay,
						task.delay_reason,
						format_timestamp(task.next_due, now),
						format_timestamp(task.expires_at, now),
						tostring(task.pending),
						task.error and "; " .. task.error or ""
					)
				end
				notify(#lines > 0 and table.concat(lines, "\n") or "No scheduled prompts")
				return
			end
			local action, id = args:match("^(%S+)%s+(.+)$")
			if action == "stop" or action == "pause" or action == "resume" then
				if not id:match("^%d+$") then
					notify("Invalid loop ID '" .. id .. "'. Usage: /loop pause|resume|stop <id>", "error")
					return
				end
				local ok, message = scheduler.control(nil, nil, action, id)
				notify(message, ok and "info" or "error")
				return
			end
			if args == "" or args == "stop" or args == "pause" or args == "resume" then
				notify("Usage: /loop [interval] <prompt> | list | pause|resume|stop <id>", "warning")
				return
			end
			if not args:find("%s") and looks_like_interval(args) then
				local parsed, perr = policy.interval(args)
				if not parsed then
					notify(tostring(perr) .. "; missing prompt. Usage: /loop [interval] <prompt>", "error")
				else
					notify("Missing prompt. Usage: /loop [interval] <prompt>", "warning")
				end
				return
			end
			local first, rest = args:match("^(%S+)%s+(.+)$")
			local interval, prompt = nil, args
			if first and looks_like_interval(first) then
				local err
				interval, err = policy.interval(first)
				if not interval then
					notify(err, "error")
					return
				end
				prompt = rest
			end
			local task_id, err = scheduler.create(nil, nil, prompt, interval)
			if not task_id then
				notify(err, "error")
				return
			end
			notify(
				"Scheduled prompt "
					.. task_id
					.. (interval and " (fixed)" or " (adaptive, initial delay 60000ms)")
					.. "; this session only; expires in seven days"
			)
		end,
	})
	ctx.tools:register("schedule_set_next_delay", {
		description = "Set the next delay for this running adaptive scheduled prompt using its task ID, revision and run token. Delay is 60000–3600000 milliseconds. Does not start or resume tasks.",
		side_effect = "write",
		idempotent = false,
		parameters = {
			type = "object",
			additionalProperties = false,
			required = { "task_id", "revision", "run_token", "delay_ms", "reason" },
			properties = {
				task_id = { type = "string" },
				revision = { type = "integer" },
				run_token = { type = "string" },
				delay_ms = { type = "integer" },
				reason = { type = "string" },
			},
		},
		execute = function(args)
			local ok, err = scheduler.submit(nil, nil, args)
			return {
				content = ok and "Next interval recorded; it takes effect after this run succeeds" or err,
				is_error = not ok,
			}
		end,
	})
end
