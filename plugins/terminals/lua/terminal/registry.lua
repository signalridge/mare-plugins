local Buffer = require("terminal.buffer")
local Config = require("terminal.config")
return function(ctx, cfg, backends, normalize_cfg)
	local records, count, generation, disposed = {}, 0, 0, false
	local pending, reserved = 0, {}
	local R = {}
	local closed, closed_order = {}, {}
	function R:closed(id)
		return closed[id]
	end
	local function owner()
		return mare.agent_id or "main"
	end
	function R:get(id)
		local r = records[id]
		if not r or r.owner ~= owner() or r.generation ~= generation or r.retired then
			error("Unknown or expired terminal", 0)
		end
		return r
	end
	function R:get_for_close(id)
		local r = records[id]
		if not r or r.owner ~= owner() or (r.generation ~= generation and not r.retired) then
			error("Unknown or expired terminal", 0)
		end
		return r
	end
	function R:list(max_screen_bytes)
		local list = {}
		for _, r in pairs(records) do
			if r.owner == owner() and (r.generation == generation or (r.retired and r.stop_unconfirmed)) then
				list[#list + 1] = R:snapshot(r, max_screen_bytes)
			end
		end
		table.sort(list, function(a, b)
			return a.session_id < b.session_id
		end)
		return mare.json.array(list)
	end
	function R:snapshot(r, max_screen_bytes)
		local outcome = r.pty:exit_status()
		local code = outcome and outcome.code
		local view_bytes = max_screen_bytes and math.min(cfg.read_max_bytes, max_screen_bytes) or cfg.read_max_bytes
		local view = r.pty:view({ max_bytes = view_bytes })
		return {
			session_id = r.id,
			name = r.name,
			type = r.backend.name,
			pid = r.pty.pid and r.pty:pid() or nil,
			job_id = r.job and (r.job.job_id or r.job.id),
			status = r.closing and "closing" or (outcome ~= nil and "exited" or "running"),
			exit_code = code,
			exit_signal = outcome and outcome.signal,
			command_exit_code = view.command_exit_code,
			prompt_seq = view.prompt_generation,
			screen = view.screen,
			view_truncated = view.view_truncated,
			alternate_screen = view.alternate_screen,
			stop_unconfirmed = r.stop_unconfirmed or false,
			retired = r.retired or nil,
			cleanup_error = r.cleanup_error,
		}
	end
	local function pty_signal(pty)
		if type(pty.exit_status) ~= "function" then
			return nil
		end
		local ok, es = pcall(pty.exit_status, pty)
		return ok and type(es) == "table" and es.signal or nil
	end
	local function begin_operation_close(r)
		if not r.operation or r.operation.done then
			return
		end
		if type(r.operation.begin_close) == "function" then
			r.operation:begin_close()
		else
			r.operation:kill()
		end
	end
	local function resolve_jobs_service(op)
		if type(op) ~= "table" or type(op.job_id) ~= "string" or type(op.jobs_of) ~= "function" then
			return nil
		end
		local ok_svc, svc = pcall(op.jobs_of)
		if ok_svc and type(svc) == "table" and type(svc.cancel) == "function" then
			return svc
		end
		return nil
	end
	local function terminate_operation(r, reason, stop_unconfirmed, signal)
		if not r.operation or r.operation.done then
			return
		end
		if type(r.operation.terminate) == "function" then
			r.operation:terminate(reason, {
				stop_unconfirmed = stop_unconfirmed or nil,
				signal = signal,
				reason = "session_exit",
			})
		else
			r.operation:kill()
		end
	end
	local function settle_close_operation(r, op, reason, stop_unconfirmed)
		if not op or op.done or op.pending_close then
			return
		end
		local sig = pty_signal(r.pty)
		local svc = resolve_jobs_service(op)
		if svc and type(op.defer_settlement) == "function" then
			-- Arm pending_close BEFORE jobs:cancel() can yield to bus listeners / stop_handle.
			op:defer_settlement(reason, sig)
			local ok_cancel = pcall(svc.cancel, svc, op.job_id, reason)
			if not ok_cancel and not op.done then
				op.pending_close = nil
				terminate_operation(r, reason, stop_unconfirmed, sig)
			end
		else
			terminate_operation(r, reason, stop_unconfirmed, sig)
		end
	end
	local function prompt_idle_exit(r, op, effective_grace_ms)
		if
			r.busy
			or op
			or r.eof
			or r.closing
			or effective_grace_ms <= 0
			or not r.backend
			or (r.backend.shell ~= "bash" and r.backend.shell ~= "powershell")
			or r.shell_pgid == nil
			or type(r.pty.try_wait) ~= "function"
			or type(r.pty.write) ~= "function"
			or type(r.pty.foreground) ~= "function"
			or type(r.pty.view) ~= "function"
		then
			return
		end
		local ok_wait, exited = pcall(r.pty.try_wait, r.pty)
		if not ok_wait or exited ~= nil then
			return
		end
		local ok_fg, fg = pcall(r.pty.foreground, r.pty)
		if not ok_fg or type(fg) ~= "table" or fg.pgid ~= r.shell_pgid then
			return
		end
		local ok_v, view = pcall(r.pty.view, r.pty, { screen = false })
		if
			not ok_v
			or type(view) ~= "table"
			or view.alternate_screen
			or type(view.prompt_generation) ~= "number"
			or view.prompt_generation <= 0
		then
			return
		end
		if not Config.has_prompt_tail(r.pty, view, cfg.cols) then
			return
		end
		local at_prompt = r.idle_at_prompt == true
			or (
				r.last_wait_reason ~= "stdin_read"
				and type(r.pending_prompt_generation) == "number"
				and view.prompt_generation > r.pending_prompt_generation
			)
		if not at_prompt then
			return
		end
		local exit_cmd = r.backend.shell == "bash" and "\x15exit\r" or "exit\r"
		local ok_w = pcall(r.pty.write, r.pty, exit_cmd)
		if ok_w and coroutine.isyieldable() then
			for _ = 1, 15 do
				mare.task.sleep(10)
				local ok_p, code = pcall(r.pty.try_wait, r.pty)
				if not ok_p or code ~= nil then
					break
				end
			end
		end
	end
	local function close_record(r, grace_ms, settle_on_unconfirmed, plugin_owned)
		local op = r.operation
		local effective_grace_ms = grace_ms or cfg.stop_grace_ms
		prompt_idle_exit(r, op, effective_grace_ms)
		begin_operation_close(r)
		r.closing = true
		local stop_opts = { grace_ms = effective_grace_ms }
		local ok_stop, stopped_or_err
		if op and type(op.close_pty) == "function" then
			ok_stop, stopped_or_err = pcall(op.close_pty, op, stop_opts, nil, plugin_owned)
		else
			ok_stop, stopped_or_err = pcall(r.pty.stop, r.pty, stop_opts)
		end
		local stopped = ok_stop and type(stopped_or_err) == "table" and stopped_or_err
			or { stopped = false, stop_unconfirmed = true }
		r.stop_unconfirmed = stopped.stop_unconfirmed
		if stopped.stopped then
			r.cleanup_error = nil
			r.eof = true
			if r.reader and type(r.reader.abort) == "function" then
				r.reader:abort()
			end
			closed[r.id] = true
			closed_order[#closed_order + 1] = r.id
			if #closed_order > 64 then
				closed[table.remove(closed_order, 1)] = nil
			end
			if records[r.id] == r then
				records[r.id] = nil
				if not r.retired then
					count = math.max(0, count - 1)
				end
			end
		else
			r.cleanup_error = ok_stop and "Terminal stop unconfirmed" or tostring(stopped_or_err)
		end
		if op and not op.done and (stopped.stopped or settle_on_unconfirmed) then
			local reason = ok_stop
					and (stopped.stop_unconfirmed and "Terminal stop unconfirmed during close" or "Terminal session closed")
				or ("Terminal close error: " .. tostring(stopped_or_err))
			settle_close_operation(r, op, reason, stopped.stop_unconfirmed)
		end
		if not ok_stop then
			error(stopped_or_err, 0)
		end
		return stopped
	end
	function R:close(r, grace_ms)
		return close_record(r, grace_ms, true)
	end
	function R:cleanup()
		-- Bump generation before snapshotting or yielding so any in-flight open fails the check.
		generation = generation + 1
		local failures = {}
		local snapshot = {}
		for _, r in pairs(records) do
			snapshot[#snapshot + 1] = r
		end
		for _, r in ipairs(snapshot) do
			local ok, result = pcall(close_record, r, nil, false)
			if not ok or not result.stopped then
				-- Bounded retry on transient stop failure before retiring to cleanup-only status.
				local retry_grace = math.min(cfg.stop_grace_ms, 250)
				for _ = 1, 2 do
					ok, result = pcall(close_record, r, retry_grace, false)
					if ok and result.stopped then
						break
					end
				end
			end
			if not ok or not result.stopped then
				if not r.retired then
					r.retired = true
					count = math.max(0, count - 1)
				end
				r.stop_unconfirmed = true
				r.cleanup_error = ok and "Terminal stop unconfirmed; close via terminal_close" or tostring(result)
				settle_close_operation(r, r.operation, r.cleanup_error, true)
				failures[#failures + 1] = r.id
			end
		end
		if #failures > 0 then
			error("Terminal stop unconfirmed: " .. table.concat(failures, ", "), 0)
		end
	end
	local function retain_unconfirmed_open(pty, name, cwd, backend, open_gen, stop_res, ok_stop)
		local id = mare.crypto.random_hex(16)
		local stale = {
			id = id,
			name = name,
			cwd = cwd,
			backend = backend,
			owner = owner(),
			generation = open_gen,
			pty = pty,
			buffer = Buffer.new(cfg.buffer_bytes, cfg.scrollback_lines),
			busy = false,
			closing = true,
			retired = true,
			eof = true,
			stop_unconfirmed = true,
			cleanup_error = ok_stop and "Terminal stop unconfirmed; close via terminal_close" or tostring(stop_res),
			last_output = mare.task.clock(),
		}
		records[id] = stale
		mare.log("warn", stale.cleanup_error)
	end
	function R:open(name, cwd, tool, backend_type, expected_launch)
		if type(normalize_cfg) == "function" then
			normalize_cfg(cfg)
		else
			Config.validate(cfg)
		end
		if disposed then
			error("Terminals plugin disposed", 0)
		end
		local open_gen = generation
		if count + pending >= cfg.max_sessions then
			error("Terminal session limit reached; close one first", 0)
		end
		local reservation = name and (owner() .. "\0" .. name)
		assert(not reservation or not reserved[reservation], "Terminal name already reserved")
		for _, r in pairs(records) do
			if name and not r.retired and r.owner == owner() and r.name == name then
				error("Terminal name already exists", 0)
			end
		end
		if tool.cancel:is_cancelled() then
			error("Terminal creation cancelled", 0)
		end
		local backend = backends.get(backend_type)
		local launch_spec
		if expected_launch then
			assert(backend == expected_launch.backend, "Terminal backend changed after permission analysis")
			if expected_launch.argv then
				assert(type(backend.launch) == "function", "Terminal backend launch resolver missing")
				launch_spec = backend.launch()
				assert(
					Config.same_argv(launch_spec.argv, expected_launch.argv),
					"Terminal launch configuration changed after permission analysis"
				)
			end
		elseif type(backend.launch) == "function" then
			launch_spec = backend.launch()
		end
		pending = pending + 1
		if reservation then
			reserved[reservation] = true
		end
		local released = false
		local function release_reservation()
			if not released then
				released = true
				pending = math.max(0, pending - 1)
				if reservation then
					reserved[reservation] = nil
				end
			end
		end
		local _reservation_guard <close> = setmetatable({}, {
			__close = release_reservation,
		})
		local ps1 = "mare> "
		if launch_spec and backend.shell == "bash" and not Config.is_bash_executable(launch_spec.cmd) then
			ps1 = "\x1b]133;D;$?\x07mare> "
		end
		local options = {
			emulate = true,
			cmd = launch_spec and launch_spec.cmd or nil,
			args = launch_spec and table.copy(launch_spec.args or {}) or nil,
			cwd = cwd,
			cols = cfg.cols,
			rows = cfg.rows,
			buffer_bytes = cfg.buffer_bytes,
			scrollback_lines = cfg.scrollback_lines,
			env = {
				TERM = "dumb",
				PS1 = ps1,
				PS2 = "",
				PROMPT_COMMAND = 'printf "\\033]133;D;%s\\007" "$?"; PS1=\'mare> \'',
				BASH_ENV = "",
				ENV = "",
				NO_COLOR = "1",
				PAGER = "cat",
				HISTFILE = "",
				HISTSIZE = "0",
				HISTFILESIZE = "0",
			},
		}
		local opened, pty = pcall(function()
			local _, transport = mare.task.select(function()
				return backend.open(options, tool.cancel)
			end, function()
				backend.removed:wait()
				error("Terminal backend removed during creation", 0)
			end, function()
				tool.cancel:wait()
				error("Terminal creation cancelled", 0)
			end)
			return transport
		end)
		if not opened then
			error(pty, 0)
		end
		if disposed or generation ~= open_gen then
			local ok_stop, stop_res = false, "pty.stop unavailable"
			if type(pty.stop) == "function" then
				ok_stop, stop_res = pcall(pty.stop, pty, { grace_ms = 0 })
			end
			local stopped = ok_stop and type(stop_res) == "table" and stop_res or nil
			local confirmed = stopped and stopped.stopped == true and not stopped.stop_unconfirmed
			if not confirmed and type(pty.kill) == "function" then
				local ok_kill, kill_err = pcall(pty.kill, pty)
				if not ok_stop then
					stop_res = ok_kill and "Terminal stop unconfirmed" or kill_err
				end
				if type(pty.stop) ~= "function" and ok_kill then
					confirmed = true
				end
			end
			if not confirmed and not disposed then
				retain_unconfirmed_open(pty, name, cwd, backend, open_gen, stop_res, ok_stop)
			end
			error("Terminal closed while opening", 0)
		end
		local r = {
			id = mare.crypto.random_hex(16),
			name = name,
			cwd = cwd,
			backend = backend,
			owner = owner(),
			generation = generation,
			pty = pty,
			buffer = Buffer.new(cfg.buffer_bytes, cfg.scrollback_lines),
			busy = false,
			last_output = mare.task.clock(),
		}
		records[r.id], count = r, count + 1
		release_reservation()
		r.reader = ctx:spawn(function()
			local ok, err = pcall(function()
				while true do
					local text = pty:read_text()
					if not text then
						break
					end
					r.buffer:append(text)
					if r.operation and not r.operation.done then
						r.operation.buffer:append(text)
					end
					r.last_output = mare.task.clock()
				end
			end)
			if pty:try_wait() ~= nil then
				local stopped_ok, stopped = pcall(pty.stop, pty, { grace_ms = 0 })
				r.stop_unconfirmed = not stopped_ok or stopped.stop_unconfirmed
			end
			r.eof, r.read_error = true, not ok and Config.clean_error(err) or nil
		end)
		if not backend.active then
			R:close(r, 0)
			error("Terminal backend was removed during creation", 0)
		end
		if backend.bootstrap then
			local ok, err = pcall(pty.write, pty, backend.bootstrap)
			if not ok then
				R:close(r)
				error(err, 0)
			end
		end
		if disposed or generation ~= open_gen or r.closing or r.retired then
			if records[r.id] == r and not r.closing and not r.retired then
				pcall(R.close, R, r, 0)
			end
			error("Terminal closed while opening", 0)
		end
		if tool.cancel:is_cancelled() then
			R:close(r)
			error("Terminal creation cancelled", 0)
		end
		return r
	end
	backends.on_remove(function(backend)
		for _, r in pairs(records) do
			if r.backend == backend then
				local op = r.operation
				begin_operation_close(r)
				r.closing = true
				r.stop_unconfirmed = true
				pcall(r.pty.kill, r.pty)
				if r.reader and type(r.reader.abort) == "function" then
					r.reader:abort()
				end
				local scheduled, spawn_error = pcall(ctx.spawn, ctx, function()
					local ok, stopped = pcall(close_record, r, 0, true, true)
					if not ok or not stopped.stopped then
						r.cleanup_error = ok and "Backend removal: stop_unconfirmed" or Config.clean_error(stopped)
						mare.log("warn", r.cleanup_error)
						settle_close_operation(r, op, r.cleanup_error, true)
					end
				end)
				if not scheduled then
					r.cleanup_error = "Backend removal cleanup could not be scheduled: " .. tostring(spawn_error)
					mare.log("warn", r.cleanup_error)
					settle_close_operation(r, op, r.cleanup_error, true)
				end
			end
		end
	end)
	if ctx.inject then
		ctx:inject({ "session" }, function(sub)
			if sub.session and sub.session.on_drain then
				sub.session:on_drain(function()
					R:cleanup()
				end)
			end
		end)
	end
	for _, event in ipairs({ "app/shutdown", "session/changed", "workspace/changed" }) do
		ctx:on(event, function()
			R:cleanup()
		end)
	end
	-- Dispose callbacks are synchronous: kill PTYs and either defer settlement to jobs' surviving
	-- stop_handle via jobs:cancel (closing the prune window) or settle immediately if untracked.
	ctx:effect(function()
		return function()
			disposed = true
			for _, r in pairs(records) do
				local op = r.operation
				begin_operation_close(r)
				if op and type(op.abort_plugin_stop) == "function" then
					op:abort_plugin_stop()
				end
				r.closing = true
				r.eof = true
				pcall(r.pty.kill, r.pty)
				r.stop_unconfirmed = true
				settle_close_operation(r, op, "Terminals plugin reloaded", true)
				if r.reader and type(r.reader.abort) == "function" then
					r.reader:abort()
				end
			end
		end
	end)
	return R
end
