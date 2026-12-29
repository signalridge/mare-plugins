-- /loop tasks kept as session records, so they come back when the same session is opened again.
-- Every record is a full snapshot of one loop; the highest `rev` per loop wins on read.
local KIND = "schedule/loop"
-- mare.g key: loops the restore notice already named in this process, by session id
local ANNOUNCED = "schedule.loops_announced"
-- mare.g key: `ui/ready` was seen, so a `--fork-session` start has left its source session
local UI_READY = "schedule.ui_ready"
-- A one-shot run has no idle time to fire a loop in, and a due loop would run before its prompt.
local MODES = { tui = true, rpc = true, acp = true }

local function format_interval(ms)
	for _, unit in ipairs({ { 86400000, "d" }, { 3600000, "h" }, { 60000, "m" } }) do
		if ms % unit[1] == 0 then
			return ("%d%s"):format(ms // unit[1], unit[2])
		end
	end
	return ("%ds"):format(ms // 1000)
end

local function describe(task)
	return ('#%s %s%s "%s"'):format(
		task.id,
		task.status == "paused" and "paused, " or "",
		task.mode == "fixed" and "every " .. format_interval(task.effective_delay) or "adaptive",
		mare.text.trunc_width((task.prompt:gsub("%s+", " ")), 60)
	)
end

return function(ctx)
	local enabled = MODES[mare.mode] == true
	local tx, rx = mare.task.channel()
	local M = {}
	local waiting -- a restore not announced yet: startup has not settled

	if enabled then
		-- The scheduler's write points must not yield, and add_record does inside a tool call. One
		-- task spawned here, outside any tool context, writes the snapshots in the order sent.
		ctx:spawn(function()
			while true do
				local item = rx:recv()
				if not item then
					return
				end
				local ok, err = pcall(
					ctx.session.add_record,
					ctx.session,
					KIND,
					item.record,
					{ persist = true, owner = item.owner }
				)
				if not ok then
					local reason = require("mare_lib").error_message(err) or err
					mare.log("warn", ("schedule: could not save /loop %s: %s"):format(item.record.loop_id, reason))
				end
			end
		end)
	end

	--- Queue a snapshot of `task` without yielding; `status` overrides the task's own. An expired loop
	--- has ended, as a stopped one has.
	function M.save(task, status)
		local info = ctx.session:info()
		if not enabled or info.ephemeral or info.readonly or info.unstable then
			return
		end
		task.store_rev = (task.store_rev or 0) + 1
		status = status or task.status
		tx:send({
			owner = ctx.session:identity(),
			record = {
				v = 1,
				loop_id = task.id,
				rev = task.store_rev,
				session_id = task.session_id,
				prompt = task.prompt,
				mode = task.mode,
				interval_ms = task.effective_delay,
				delay_reason = task.delay_reason,
				created_at = task.created_at,
				expires_at = task.expires_at,
				status = status == "expired" and "stopped" or status,
				revision = task.revision,
				next_due = task.next_due,
				error = task.error,
			},
		})
	end

	--- Read the current session's loops back as scheduler tasks. `last_id` covers ended loops too:
	--- a reused id would lose to the ended loop's higher rev.
	---@return { tasks: table[], expired: table[], last_id: integer }?
	function M.restore()
		local info = ctx.session:info()
		if not enabled or info.ephemeral or info.readonly or info.unstable then
			return nil
		end
		local owner = ctx.session:identity()
		local ok, records, err = pcall(require("mare_lib").all_records, ctx.session, KIND, { owner = owner })
		if not ok or not records then
			local failure = not ok and records or err
			local reason = require("mare_lib").error_message(failure) or failure
			mare.log("warn", ("schedule: could not read /loop tasks: %s"):format(tostring(reason)))
			return nil
		end
		-- the read can yield: these loops belong to the session it started in
		if ctx.session:identity() ~= owner then
			return nil
		end
		local latest, last_id = {}, 0
		for _, record in ipairs(records) do
			-- a fork copies its source's records; they keep the source's session id
			if record.v == 1 and record.session_id == info.session_id then
				local seen = latest[record.loop_id]
				if not seen or record.rev > seen.rev then
					latest[record.loop_id] = record
				end
				last_id = math.max(last_id, tonumber(record.loop_id))
			end
		end
		local out, now = { tasks = {}, expired = {}, last_id = last_id }, mare.task.now()
		for id, record in pairs(latest) do
			if record.status ~= "stopped" then
				local list = record.expires_at <= now and out.expired or out.tasks
				list[#list + 1] = {
					id = id,
					sequence = tonumber(id),
					session_id = info.session_id,
					generation = info.session_epoch,
					revision = record.revision,
					store_rev = record.rev,
					created_at = record.created_at,
					expires_at = record.expires_at,
					mode = record.mode,
					prompt = record.prompt,
					status = record.status,
					error = record.error,
					pending = false,
					-- resumed while its round still ran: no due time was set yet, so run it now
					next_due = record.next_due or (record.status == "active" and now or nil),
					effective_delay = record.interval_ms,
					delay_reason = record.delay_reason,
				}
			end
		end
		table.sort(out.tasks, function(a, b)
			return a.sequence < b.sequence
		end)
		return out
	end

	--- Tell the user which loops came back, once per loop and session in this process. The loops that
	--- expired meanwhile are counted there once: their end is saved with it.
	function M.announce(tasks, expired)
		-- `mare --rpc -c` restores before a client is there to show the notice, and `--fork-session`
		-- first opens the source session, whose loops the fork does not get.
		if not mare.ui.connected() or (mare.args.fork_session and not mare.g[UI_READY]) then
			if #tasks + #expired > 0 then
				waiting = { tasks, expired }
			end
			return
		end
		for _, task in ipairs(expired) do
			M.save(task, "stopped")
		end
		local announced, names = mare.g[ANNOUNCED] or {}, {}
		for _, task in ipairs(tasks) do
			local seen = announced[task.session_id] or {}
			if not seen[task.id] then
				seen[task.id] = true
				announced[task.session_id] = seen
				names[#names + 1] = describe(task)
			end
		end
		if #names == 0 then
			return
		end
		mare.g[ANNOUNCED] = announced
		mare.ui.notify(
			("Restored %d /loop %s from this session: %s%s. /loop stop <id> ends one."):format(
				#names,
				#names == 1 and "task" or "tasks",
				table.concat(names, ", "),
				#expired > 0 and ("; %d expired"):format(#expired) or ""
			),
			"info"
		)
	end

	--- The session was left: its loops are not announced any more.
	function M.forget()
		waiting = nil
	end

	ctx:on("ui/ready", function()
		mare.g[UI_READY] = true
		if waiting then
			local tasks, expired = waiting[1], waiting[2]
			waiting = nil
			M.announce(tasks, expired)
		end
	end)

	return M
end
