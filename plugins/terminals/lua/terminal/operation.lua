-- A send owns its slot through interrupt delivery; jobs refer to this send, never the shell.
local Buffer = require("terminal.buffer")
local Config = require("terminal.config")
local function poll_operation(cfg, caps, r, op, token, op_cancel)
	while true do
		local now = mare.task.clock()
		if (token:is_cancelled() or op.cancelled) and not op.interrupted then
			op.cancelled, op.interrupted = true, true
			-- Synchronous verified delivery completes before the send slot can be released.
			if caps.foreground_signals then
				r.pty:signal("SIGINT")
			else
				r.pty:write("\3")
			end
		end
		if r.closing then
			op.reason = "session_exit"
			break
		end
		if r.read_error then
			error(r.read_error, 0)
		end
		if r.eof then
			op.reason = "session_exit"
			break
		end
		local view, foreground = r.pty:view({ screen = false }), r.pty:foreground()
		local last_activity = math.max(r.last_output, op.started)
		local idle_for = now - last_activity
		local quiet = idle_for >= cfg.poll_interval_ms
		if
			view.prompt_generation > op.generation
			and quiet
			and Config.has_prompt_tail(r.pty, view, cfg.cols)
			and (not caps.foreground or (foreground and foreground.pgid == r.shell_pgid))
		then
			op.reason = "prompt"
			op.command_exit_code = view.command_exit_code
			break
		end
		if
			not op.cancelled
			and not op.background
			and now - op.started >= cfg.poll_interval_ms * 2
			and quiet
			and foreground
			and foreground.input_waiting == true
			-- an empty poll sent nothing: a process already waiting for input is no reason to stop
			-- before new output (collects until the deadline)
			and r.buffer.finish > op.initial_cursor
		then
			op.reason = "stdin_read"
			break
		end
		local tail_pending = view.prompt_generation > op.generation
			and view.tail:sub(-6) ~= "mare> "
			and (#view.tail == 0 or ("mare> "):sub(1, #view.tail) == view.tail)
		local idle_limit = cfg.idle_silence_ms
			+ (view.prompt_generation > op.generation and cfg.handoff_grace_ms or 0)
			+ (tail_pending and cfg.prompt_tail_grace_ms or 0)
		if
			not op.cancelled
			and not op.background
			and (op.empty or r.buffer.finish > op.initial_cursor)
			and idle_for >= idle_limit
		then
			op.reason = "inferred_idle"
			break
		end
		local active_deadline = op.started + ((op.cancelled or op.background) and cfg.timeout_ms or op.timeout_ms)
		if now >= active_deadline then
			op.reason = (op.cancelled or op.background or op.timeout_ms >= cfg.timeout_ms) and "timeout"
				or "wait_elapsed"
			op.stop_unconfirmed = op.cancelled or nil
			break
		end
		local step_ms = math.min(cfg.poll_interval_ms, math.max(1, active_deadline - now))
		mare.task.sleep(step_ms, not op.interrupted and op_cancel or nil)
	end
end

return function(ctx, cfg, registry, caps, normalize_cfg)
	local M = {}
	function M:start(r, text, timeout_ms, token, opts)
		if type(normalize_cfg) == "function" then
			normalize_cfg(cfg)
		else
			Config.validate(cfg)
		end
		Config.ensure(not r.busy and not r.closing and not r.eof, "Terminal busy, closing or exited")
		Config.ensure(not token:is_cancelled(), "Terminal send cancelled before write")
		opts = opts or {}
		local done_token = mare.task.token()
		local op_cancel = token:child()
		local stop_wait_token, stop_error, stop_owner, stop_attempt = nil, nil, nil, 0
		local op = {
			started = mare.task.clock(),
			cursor = 0,
			buffer = Buffer.new(cfg.read_max_bytes, cfg.scrollback_lines),
			initial_cursor = r.buffer.finish,
			generation = r.pty:view({ screen = false }).prompt_generation,
			timeout_ms = timeout_ms,
			background = opts.background == true,
			empty = #text == 0,
			op_cancel = op_cancel,
			stop_state = "idle",
		}
		r.busy, r.operation = true, op
		if not op.empty then
			r.idle_at_prompt = false
			r.last_wait_reason = nil
			r.pending_prompt_generation = op.generation
		end
		local function pty_exit_status()
			if type(r.pty.exit_status) ~= "function" then
				return nil
			end
			local ok, es = pcall(r.pty.exit_status, r.pty)
			return ok and type(es) == "table" and es or nil
		end
		local function pty_signal()
			local es = pty_exit_status()
			return es and es.signal or nil
		end
		local function pty_exit_code()
			local es = pty_exit_status()
			return es and es.code or nil
		end
		local function settle(err, settle_opts)
			if op.done then
				return
			end
			if err ~= nil then
				op.error = Config.clean_error(err)
				op.reason = op.reason or "read_error"
			end
			if settle_opts then
				if settle_opts.cancelled ~= nil then
					op.cancelled = settle_opts.cancelled
				end
				if settle_opts.stop_unconfirmed ~= nil then
					op.stop_unconfirmed = settle_opts.stop_unconfirmed
				end
				if settle_opts.signal ~= nil then
					op.signal = settle_opts.signal
				end
				if settle_opts.code ~= nil then
					op.exit_code = settle_opts.code
				end
				if settle_opts.reason ~= nil then
					op.reason = settle_opts.reason
				end
			end
			if op.reason == "session_exit" then
				if op.exit_code == nil then
					op.exit_code = pty_exit_code()
				end
				if op.signal == nil then
					op.signal = pty_signal()
				end
			end
			if op.background and not op.closing and not op.cancelled then
				if op.error then
					op.buffer:append("\n[terminal read error: " .. op.error .. "]\n")
				elseif op.reason == "timeout" then
					op.buffer:append("\n[wait_reason: timeout; command may still be running in terminal]\n")
				end
			end
			if r.operation == op then
				r.busy, r.operation, r.job = false, nil, nil
			end
			if op.reason == "prompt" then
				r.idle_at_prompt = true
				r.last_wait_reason = "prompt"
				r.pending_prompt_generation = nil
			elseif not op.empty then
				r.idle_at_prompt = false
				r.last_wait_reason = op.reason
				r.pending_prompt_generation = op.generation
			elseif r.idle_at_prompt == false then
				if r.last_wait_reason ~= "stdin_read" then
					r.last_wait_reason = op.reason
				end
				if r.pending_prompt_generation == nil then
					r.pending_prompt_generation = op.generation
				end
			end
			op.pending_close = nil
			op.done = true
			done_token:cancel()
		end
		function op:status()
			local code
			if self.done then
				if self.error or self.stop_unconfirmed or self.cancelled or self.reason == "timeout" then
					code = nil
				elseif self.reason == "session_exit" then
					code = self.exit_code
					if code == nil then
						code = pty_exit_code()
					end
				elseif self.reason == "prompt" then
					if self.command_exit_code ~= nil then
						code = self.command_exit_code
					else
						code = 0
					end
				else
					code = 0
				end
			end
			return {
				state = self.done and "exited" or "running",
				code = code,
				signal = self.done and self.signal or nil,
				wait_reason = self.done and self.reason or nil,
				elapsed_ms = mare.task.clock() - self.started,
				unread = self.buffer.finish - self.cursor,
				bytes = self.buffer.finish,
				cancelled = self.cancelled or false,
				stop_unconfirmed = self.stop_unconfirmed or false,
			}
		end
		function op:read(read_opts)
			local max_bytes = math.min((read_opts or {}).max_bytes or cfg.read_max_bytes, cfg.read_max_bytes)
			local text, next_pos, dropped = self.buffer:read_at(self.cursor, max_bytes)
			self.cursor = next_pos
			return {
				text = text,
				dropped = dropped,
				done = self.done == true and self.cursor >= self.buffer.finish,
			}
		end
		function op:read_at(offset, read_opts)
			local max_bytes = math.min((read_opts or {}).max_bytes or cfg.read_max_bytes, cfg.read_max_bytes)
			local text, next_pos, dropped = self.buffer:read_at(offset or 0, max_bytes)
			return { text = text, next = next_pos, dropped = dropped }
		end
		function op:tail(n)
			return self.buffer:delta(self.buffer.start, n)
		end
		function op:kill()
			if self.done then
				return
			end
			self.cancelled = true
			self.op_cancel:cancel()
		end
		function op:begin_close()
			if self.done then
				return
			end
			self.closing = true
			self.cancelled = true
			self.op_cancel:cancel()
		end
		function op:defer_settlement(reason, signal)
			if self.done then
				return
			end
			self.pending_close = { reason = reason or "Terminal operation closed", signal = signal }
		end
		function op:terminate(reason, terminate_opts)
			if self.done then
				return
			end
			self:kill()
			settle(reason or "Terminal operation aborted", terminate_opts)
		end
		function op:wait(wait_opts)
			wait_opts = wait_opts or {}
			if not wait_opts.timeout_ms and not wait_opts.cancel and not wait_opts.update then
				if not self.done then
					done_token:wait()
				end
				return self:status()
			end
			local PROGRESS_INTERVAL_MS = 200
			local deadline = wait_opts.timeout_ms and mare.task.clock() + wait_opts.timeout_ms
			local updated = self.initial_cursor
			local last_update_clock = nil
			while not self.done do
				if wait_opts.update and r.buffer.finish ~= updated then
					local now_clock = mare.task.clock()
					if not last_update_clock or now_clock - last_update_clock >= PROGRESS_INTERVAL_MS then
						wait_opts.update()
						updated = r.buffer.finish
						last_update_clock = now_clock
					end
				end
				if wait_opts.cancel and wait_opts.cancel:is_cancelled() then
					local interrupt_deadline = mare.task.clock() + math.max(cfg.poll_interval_ms * 2, 100)
					while not self.interrupted and not self.done and mare.task.clock() < interrupt_deadline do
						mare.task.sleep(10, done_token)
					end
					if self.interrupted and not self.done then
						local drain_ms = math.min(
							120,
							wait_opts.timeout_ms and wait_opts.timeout_ms > 0 and wait_opts.timeout_ms or 120
						)
						mare.task.sleep(drain_ms, done_token)
					end
					local state = self:status()
					state.cancelled = true
					return state
				end
				if
					deadline
					and mare.task.clock() >= deadline
					and (self.background or self.cancelled or wait_opts.timeout_ms < self.timeout_ms)
				then
					break
				end
				mare.task.sleep(cfg.poll_interval_ms, done_token)
			end
			if self.done and wait_opts.timeout_ms then
				-- Let any wait({}) watcher (e.g. jobs registry) observe completion first.
				mare.task.sleep(0)
			end
			return self:status()
		end
		function op:abort_plugin_stop()
			if self.stop_state == "running" and stop_owner == "plugin" then
				local tok = stop_wait_token
				stop_attempt = stop_attempt + 1
				self.stop_state = "idle"
				stop_owner = nil
				stop_wait_token = nil
				if tok then
					tok:cancel()
				end
			end
		end
		local function settle_pending_close()
			if not op.done and op.pending_close then
				settle(op.pending_close.reason, {
					stop_unconfirmed = op.stop_unconfirmed,
					signal = op.pending_close.signal or pty_signal(),
					reason = "session_exit",
				})
			end
		end
		local function run_pty_stop(stop_opts, propagate_error, allow_retry, owner_kind)
			local waited = false
			while true do
				if op.stop_state == "done" and (waited or not (allow_retry and op.stop_unconfirmed)) then
					if stop_error ~= nil and propagate_error then
						error(stop_error, 0)
					end
					return { stopped = not op.stop_unconfirmed, stop_unconfirmed = op.stop_unconfirmed == true }
				end
				if op.stop_state == "running" then
					if coroutine.isyieldable() and stop_wait_token then
						local tok = stop_wait_token
						waited = true
						tok:wait()
					else
						return { stopped = false, stop_unconfirmed = true }
					end
				else
					break
				end
			end
			if type(r.pty.stop) ~= "function" then
				pcall(r.pty.kill, r.pty)
				op.stop_unconfirmed = true
				stop_error = nil
				op.stop_state = "done"
				stop_owner = nil
				if stop_wait_token then
					local tok = stop_wait_token
					stop_wait_token = nil
					tok:cancel()
				end
				return { stopped = false, stop_unconfirmed = true }
			end
			if not coroutine.isyieldable() then
				pcall(r.pty.kill, r.pty)
				return { stopped = false, stop_unconfirmed = true }
			end
			stop_attempt = stop_attempt + 1
			local my_attempt = stop_attempt
			local my_token = mare.task.token()
			op.stop_state = "running"
			stop_owner = owner_kind or "external"
			stop_wait_token = my_token
			local completed = false
			local _stop_guard <close> = setmetatable({}, {
				__close = function()
					if not completed and stop_attempt == my_attempt then
						if op.stop_state == "running" then
							op.stop_state = "idle"
						end
						stop_owner = nil
						if stop_wait_token == my_token then
							stop_wait_token = nil
						end
						my_token:cancel()
					end
				end,
			})
			local sok, res = pcall(r.pty.stop, r.pty, stop_opts or { grace_ms = cfg.stop_grace_ms })
			if stop_attempt ~= my_attempt then
				completed = true
				if not sok and propagate_error then
					error(res, 0)
				end
				if op.stop_state == "done" then
					return { stopped = not op.stop_unconfirmed, stop_unconfirmed = op.stop_unconfirmed == true }
				end
				return { stopped = false, stop_unconfirmed = true }
			end
			local confirmed = sok and type(res) == "table" and res.stopped == true and not res.stop_unconfirmed
			op.stop_unconfirmed = not confirmed
			stop_error = not sok and res or nil
			op.stop_state = "done"
			stop_owner = nil
			if stop_wait_token == my_token then
				stop_wait_token = nil
			end
			completed = true
			my_token:cancel()
			if not sok and propagate_error then
				error(res, 0)
			end
			return { stopped = confirmed, stop_unconfirmed = not confirmed }
		end
		function op:close_pty(stop_opts, retry, plugin_owned)
			return run_pty_stop(stop_opts, true, retry ~= false, plugin_owned and "plugin" or "external")
		end
		function op:stop(stop_opts)
			if not self.closing and not self.done then
				self:kill()
				self:wait({ timeout_ms = (stop_opts or {}).grace_ms or cfg.stop_grace_ms })
			end
			if self.closing then
				local res = run_pty_stop(stop_opts, false, false, "job")
				if self.stop_state == "done" then
					settle_pending_close()
				end
				return res
			end
			local stopped = self.done == true and not self.stop_unconfirmed
			return { stopped = stopped, stop_unconfirmed = not stopped }
		end
		if type(opts.before_write) == "function" then
			local bok, berr = pcall(opts.before_write, op)
			if not bok then
				settle(berr)
				error(berr, 0)
			end
		end
		local ok, err = pcall(r.pty.write, r.pty, text)
		if not ok then
			settle(err)
			error(err, 0)
		end
		op.worker = ctx:spawn(function()
			local wok, werr = pcall(poll_operation, cfg, caps, r, op, token, op_cancel)
			if op.closing then
				return
			end
			settle(not wok and werr or nil)
		end)
		return op
	end
	return M
end
