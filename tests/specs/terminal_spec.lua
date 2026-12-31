local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("terminals", {
	"terminal.config",
	"terminal.view",
	"terminal.backends",
	"terminal.buffer",
	"terminal.registry",
	"terminal.operation",
	"terminal.jobs",
	"terminal.panel_service",
})
local Config = require("terminal.config")
local View = require("terminal.view")
local Backends = require("terminal.backends")
local Buffer = require("terminal.buffer")
local Registry = require("terminal.registry")
local Operation = require("terminal.operation")
local TerminalJobs = require("terminal.jobs")

describe("terminal", function()
	local orig_os, orig_which, orig_shell, orig_stat, orig_env, orig_agent_id, orig_pty_caps, orig_pty_spawn

	local function copy_cfg()
		local c = support.default_config(plugin)
		c.shell_args = {}
		return c
	end

	local function ui_json(node)
		return mare.json.decode(mare.json.encode(node))
	end

	local function capture_pty_spawns()
		local spawned_opts = {}
		mare.pty.capabilities = function()
			return {
				streaming_text = true,
				terminal_view = true,
				policy_fence = true,
				max_write_bytes = 16384,
				foreground = false,
				foreground_signals = false,
			}
		end
		mare.pty.spawn = function(opts)
			spawned_opts[#spawned_opts + 1] = {
				cmd = opts and opts.cmd or nil,
				args = opts and opts.args and support.copy_table(opts.args) or nil,
			}
			return {
				write = function() end,
				page = function()
					return { lines = {}, total = 0 }
				end,
				view = function()
					return { prompt_generation = 1, tail = "mare> " }
				end,
				foreground = function()
					return nil
				end,
				exit_status = function()
					return nil
				end,
				try_wait = function()
					return nil
				end,
				read_text = function()
					return nil
				end,
				kill = function() end,
				stop = function()
					return { stopped = true }
				end,
			}
		end
		return spawned_opts
	end

	before_each(function()
		orig_os = mare.os
		orig_which = mare.proc.which
		orig_shell = mare.proc.shell
		orig_stat = mare.fs.stat
		orig_env = mare.env
		orig_agent_id = mare.agent_id
		orig_pty_caps = mare.pty and mare.pty.capabilities
		orig_pty_spawn = mare.pty and mare.pty.spawn
	end)

	after_each(function()
		mare.os = orig_os
		mare.proc.which = orig_which
		mare.proc.shell = orig_shell
		mare.fs.stat = orig_stat
		mare.env = orig_env
		mare.agent_id = orig_agent_id
		if mare.pty then
			mare.pty.capabilities = orig_pty_caps
			mare.pty.spawn = orig_pty_spawn
		end
	end)

	it("detects shells cross-platform and validates budgets and grace intervals", function()
		-- Bare cfg.shell resolves via mare.proc.which
		mare.proc.which = function(name)
			if name == "custom-bash" then
				return "/opt/bin/custom-bash"
			end
			return nil
		end
		local cfg = copy_cfg()
		cfg.shell = "custom-bash"
		local path, args = Config.shell(cfg)
		expect.eq(path, "/opt/bin/custom-bash")
		expect.eq(args[1], "--noprofile")

		-- Windows pwsh -> powershell.exe fallback
		mare.os = "windows"
		mare.proc.which = function(name)
			if name == "powershell.exe" then
				return "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
			end
			return nil
		end
		cfg = copy_cfg()
		cfg.shell_dialect = "pwsh"
		path, args = Config.shell(cfg)
		expect.eq(path, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
		expect.eq(args[1], "-NoLogo")
		expect.eq(args[2], "-NoProfile")

		-- Windows bash -> mare.proc.shell() fallback
		mare.proc.which = function()
			return nil
		end
		mare.proc.shell = function()
			return { kind = "bash", path = "C:\\Program Files\\Git\\bin\\bash.exe" }
		end
		cfg = copy_cfg()
		path = Config.shell(cfg)
		expect.eq(path, "C:\\Program Files\\Git\\bin\\bash.exe")

		-- Windows bash -> ProgramFiles mare.fs.stat fallback
		local git_bash = "C:\\Program Files (x86)\\Git\\bin\\bash.exe"
		mare.proc.shell = function()
			return nil
		end
		mare.env = support.mock_env(function(name)
			if name == "ProgramFiles(x86)" then
				return "C:\\Program Files (x86)"
			end
			return nil
		end, orig_env)
		mare.fs.stat = function(p)
			if p == git_bash then
				return { kind = "file" }
			end
			return nil
		end
		cfg = copy_cfg()
		path = Config.shell(cfg)
		expect.eq(path, git_bash)

		-- Budget validation: viewport cells > 200000 rejected, == 200000 accepted
		cfg = copy_cfg()
		cfg.rows = 200
		cfg.cols = 1000
		Config.validate(cfg)
		cfg.rows = 500
		cfg.cols = 500
		expect.error(function()
			Config.validate(cfg)
		end)

		-- Grace composition: must be 0 or >= poll_interval_ms
		cfg = copy_cfg()
		cfg.poll_interval_ms = 50
		cfg.handoff_grace_ms = 25
		expect.error(function()
			Config.validate(cfg)
		end)
		cfg.handoff_grace_ms = 0
		Config.validate(cfg)
		cfg.prompt_tail_grace_ms = 25
		expect.error(function()
			Config.validate(cfg)
		end)
		cfg.prompt_tail_grace_ms = 50
		Config.validate(cfg)
	end)

	it("renders view folding, CJK/wide output, alternate screen, and session lists", function()
		-- Spinner with nil args
		local spinner = ui_json(View("terminal_open", nil, nil, false))
		expect.eq(spinner.type, "spinner")
		expect.match(mare.json.encode(spinner), "terminal_open · opening")

		-- Error folding: compact clips, expanded does not
		local err_res = { is_error = true, content = "line1\nline2\nline3\nline4\nline5\n" }
		local err_compact = ui_json(View("terminal_send", {}, err_res, false))
		local err_expanded = ui_json(View("terminal_send", {}, err_res, true))
		expect.eq(err_compact.type, "clip")
		expect.eq(err_compact.max, 4)
		expect.eq(err_expanded.type, "paragraph")

		-- Output folding with CJK & emoji
		local lines = {}
		for i = 1, 20 do
			lines[i] = ("第%d行 中文宽字符 🌊"):format(i)
		end
		local long_out = table.concat(lines, "\n") .. "\n"
		local send_res = {
			details = {
				name = "dev",
				wait_reason = "prompt",
				command_exit_code = 0,
				output = long_out,
				truncated = true,
				dropped_lines = 12,
			},
		}
		local compact = ui_json(View("terminal_send", {}, send_res, false))
		expect.eq(compact.type, "lines")
		expect.match(mare.json.encode(compact.items[1]), "cmd 0")
		expect.eq(compact.items[2].type, "clip")
		expect.eq(compact.items[2].max, 8)
		expect.eq(compact.items[2].tail, true)
		expect.eq(compact.items[2].child.type, "code")
		expect.falsy(compact.items[2].child.code:find("\n$"))
		expect.eq(compact.items[3].type, "paragraph")
		expect.eq(compact.items[3].style, "muted")
		expect.match(mare.json.encode(compact.items[3].spans), "Older output was truncated")

		local expanded = ui_json(View("terminal_send", {}, send_res, true))
		expect.eq(expanded.items[2].type, "code")

		-- Alternate screen in expanded mode
		local alt_res = {
			details = {
				session_id = "abc",
				status = "running",
				alternate_screen = true,
				text = "history line",
				screen = "alt screen content",
			},
		}
		local alt_view = ui_json(View("terminal_read", {}, alt_res, true))
		expect.match(mare.json.encode(alt_view.items[1]), "alt%-screen")
		expect.eq(alt_view.items[3].type, "paragraph")
		expect.eq(alt_view.items[3].style, "muted")
		expect.match(mare.json.encode(alt_view.items[3].spans), "Alternate screen viewport")
		expect.eq(alt_view.items[4].code, "alt screen content")

		-- Sessions list folding & empty state
		local empty_list = ui_json(View("terminal_list", {}, { details = { sessions = {} } }, false))
		expect.eq(empty_list.items[2].type, "paragraph")
		expect.eq(empty_list.items[2].style, "muted")
		expect.match(mare.json.encode(empty_list.items[2].spans), "No active terminal sessions")

		local sessions = {}
		for i = 1, 12 do
			sessions[i] = { session_id = "s" .. i, name = "term-" .. i, status = "running", type = "bash" }
		end
		local list_compact = ui_json(View("terminal_list", {}, { details = { sessions = sessions } }, false))
		local list_expanded = ui_json(View("terminal_list", {}, { details = { sessions = sessions } }, true))
		expect.eq(list_compact.items[2].type, "clip")
		expect.eq(list_compact.items[2].max, 8)
		expect.eq(list_expanded.items[2].type, "lines")
		expect.eq(#list_expanded.items[2].items, 12)
	end)

	it("configures pwsh bootstrap and manages backend service lifecycle", function()
		mare.proc.which = function(name)
			if name == "bash" then
				return "/bin/bash"
			elseif name == "pwsh" then
				return "/usr/bin/pwsh"
			end
			return nil
		end
		local provided = {}
		local dispose_cbs = {}
		local ctx = {
			effect = function(_, setup)
				local fn = setup()
				dispose_cbs[#dispose_cbs + 1] = fn
			end,
			provide = function(_, name, svc)
				provided[name] = svc
			end,
		}
		local mgr = Backends(ctx, copy_cfg())
		local listed = provided.terminals:list()
		expect.eq(#listed, 2)
		expect.eq(listed[1], "bash")
		expect.eq(listed[2], "pwsh")
		local pwsh = mgr.get("pwsh")
		expect.truthy(pwsh.bootstrap:find("InputEncoding", 1, true))
		expect.truthy(pwsh.bootstrap:find("OutputEncoding", 1, true))
		expect.truthy(pwsh.bootstrap:find("$LASTEXITCODE", 1, true))
		expect.truthy(pwsh.bootstrap:find("$?", 1, true))

		local removed_name
		mgr.on_remove(function(entry)
			removed_name = entry.name
		end)
		local custom_disposes = {}
		local custom_caller = {
			effect = function(_, setup)
				local fn = setup()
				custom_disposes[#custom_disposes + 1] = fn
			end,
		}
		provided.terminals:register(custom_caller, "custom", {
			open = function() end,
		})
		expect.eq(#provided.terminals:list(), 3)
		custom_disposes[1]()
		expect.eq(removed_name, "custom")
		expect.eq(#provided.terminals:list(), 2)

		-- Disposing service rejects late backend registration
		for _, fn in ipairs(dispose_cbs) do
			fn()
		end
		expect.error(function()
			provided.terminals:register(custom_caller, "late", {
				open = function() end,
			})
		end, "disposing")
	end)

	it("preserves UTF-8 boundaries when buffer drops CJK lines", function()
		local b = Buffer.new(128, 3)
		b:append("一二三\n四五六\n七八九\n十\n")
		expect.truthy(utf8.len(b.text))
		expect.truthy(b.dropped)
	end)

	it("isolates registry sessions per agent and bumps generation on cleanup", function()
		mare.agent_id = "agent-a"
		local stop_result = { stopped = true, stop_unconfirmed = false }
		local fake_pty = {
			pid = function()
				return 4242
			end,
			exit_status = function()
				return nil
			end,
			view = function()
				return { screen = "", view_truncated = false, alternate_screen = false, prompt_generation = 1 }
			end,
			read_text = function()
				return nil
			end,
			try_wait = function()
				return nil
			end,
			stop = function()
				return stop_result
			end,
			kill = function() end,
		}
		local listeners = {}
		local rctx = {
			spawn = function(_, fn)
				return {
					abort = function() end,
					_fn = fn,
				}
			end,
			on = function(_, ev, fn)
				listeners[ev] = fn
			end,
			effect = function(_, setup)
				setup()
			end,
		}
		local rcfg = copy_cfg()
		local reg = Registry(rctx, rcfg, {
			get = function()
				return {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						return fake_pty
					end,
				}
			end,
			on_remove = function() end,
		})
		local rec_a = reg:open("shared-name", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.eq(reg:snapshot(rec_a).pid, 4242)
		expect.eq(#reg:list(), 1)

		-- Different agent owner has isolated namespace & cannot see or steal agent-a's session
		mare.agent_id = "agent-b"
		expect.eq(#reg:list(), 0)
		expect.error(function()
			reg:get(rec_a.id)
		end)
		local rec_b = reg:open("shared-name", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.ne(rec_b.id, rec_a.id)
		expect.eq(#reg:list(), 1)

		-- cleanup() increments generation even when stop_unconfirmed occurs
		stop_result = { stopped = false, stop_unconfirmed = true }
		expect.error(function()
			reg:cleanup()
		end, "stop unconfirmed")
		expect.error(function()
			reg:get(rec_b.id)
		end)
		mare.agent_id = "agent-a"
		expect.error(function()
			reg:get(rec_a.id)
		end)
	end)

	it("falls back to Ctrl+C write and rejects terminal_signal when foreground_signals is false", function()
		mare.pty.capabilities = function()
			return {
				streaming_text = true,
				terminal_view = true,
				policy_fence = true,
				max_write_bytes = 16384,
				foreground = false,
				foreground_signals = false,
			}
		end

		local writes = {}
		local spawned = {}
		local op_ctx = {
			spawn = function(_, fn)
				spawned[#spawned + 1] = fn
				return {}
			end,
		}
		local ocfg = copy_cfg()
		local ops = Operation(op_ctx, ocfg, {}, { foreground = false, foreground_signals = false })
		local fake_rec = {
			busy = false,
			closing = false,
			eof = false,
			last_output = mare.task.clock(),
			buffer = Buffer.new(1024, 10),
			pty = {
				view = function()
					return { prompt_generation = 1, tail = "" }
				end,
				foreground = function()
					return nil
				end,
				write = function(_, data)
					writes[#writes + 1] = data
				end,
				signal = function()
					error("signal must not be called when foreground_signals is false")
				end,
			},
		}
		local tok = mare.task.token()
		local op = ops:start(fake_rec, "sleep 30\r", 1000, tok)
		tok:cancel()
		fake_rec.closing = true
		spawned[1]()
		expect.truthy(op.interrupted)
		expect.eq(writes[2], "\3")

		-- terminal_signal tool refuses when foreground_signals = false
		local registered = {}
		local pctx = {
			tools = {
				register = function(_, name, def)
					registered[name] = def
				end,
			},
			context = { section = function() end },
			on = function() end,
			effect = function(_, setup)
				setup()
			end,
			provide = function() end,
		}
		plugin.apply(pctx, copy_cfg())
		local sig_res = registered.terminal_signal.execute(
			{ session_id = "missing", signal = "SIGINT" },
			{ cancel = mare.task.token() }
		)
		expect.truthy(sig_res.is_error)

		-- Combined viewport budget is re-validated on runtime writes before opening a PTY
		local bad_cfg = copy_cfg()
		local bad_reg = Registry(
			{
				agent = {
					id = function()
						return "agent-bad"
					end,
				},
				on = function() end,
				effect = function(_, setup)
					setup()
				end,
			},
			bad_cfg,
			{
				open = function()
					return {}
				end,
				on_remove = function() end,
			}
		)
		bad_cfg.rows = 1000
		bad_cfg.cols = 300
		expect.error(function()
			bad_reg:open("oversized", "/tmp", { cancel = mare.task.token() })
		end, "Terminal viewport exceeds cell budget")

		-- op:tail aligns to valid UTF-8 boundaries even when avail == max_bytes.
		local tail_rec = {
			busy = false,
			closing = false,
			eof = false,
			buffer = Buffer.new(1024, 100),
			pty = {
				view = function()
					return { prompt_generation = 1, tail = "" }
				end,
				write = function() end,
			},
		}
		local tail_op = Operation({
			spawn = function()
				return {}
			end,
		}, copy_cfg(), {}, { foreground = false, foreground_signals = false }):start(
			tail_rec,
			"echo hi\r",
			1000,
			mare.task.token()
		)
		tail_op.buffer:append("A界")
		local t2, f2, tr2 = tail_op:tail(2)
		expect.truthy(utf8.len(t2) ~= nil)
		expect.eq(t2, "")
		expect.eq(f2, 4)
		expect.eq(tr2, true)
		local t3, f3, tr3 = tail_op:tail(3)
		expect.truthy(utf8.len(t3) ~= nil)
		expect.eq(t3, "界")
		expect.eq(f3, 4)
		expect.eq(tr3, true)
		local t4, f4, tr4 = tail_op:tail(4)
		expect.truthy(utf8.len(t4) ~= nil)
		expect.eq(t4, "A界")
		expect.eq(f4, 4)
		expect.eq(tr4, false)
	end)

	it(
		"sets command_tool/command/resolve_cwd, decouples background cancel, supports read_at, enforces over_limit before write, and keeps stop_unconfirmed closeable",
		function()
			mare.pty.capabilities = function()
				return {
					streaming_text = true,
					terminal_view = true,
					policy_fence = true,
					max_write_bytes = 16384,
					foreground = false,
					foreground_signals = false,
				}
			end

			-- op:read_at and status().bytes
			local buf_op = Operation({
				spawn = function()
					return {}
				end,
			}, copy_cfg(), {}, { foreground = false, foreground_signals = false }):start({
				busy = false,
				closing = false,
				eof = false,
				buffer = Buffer.new(1024, 100),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					write = function() end,
				},
			}, "echo ok\r", 1000, mare.task.token())
			buf_op.buffer:append("AB界CD")
			local st = buf_op:status()
			expect.eq(st.bytes, 7)
			local r1 = buf_op:read_at(0, { max_bytes = 3 })
			expect.eq(r1.text, "AB")
			expect.eq(r1.next, 2)
			local r2 = buf_op:read_at(r1.next, { max_bytes = 10 })
			expect.eq(r2.text, "界CD")
			expect.eq(r2.next, 7)

			-- stop_unconfirmed retired PTY does not strand max_sessions/names and stays closeable
			local stop_calls = 0
			local retired_backend = {
				open = function()
					return {
						write = function() end,
						page = function()
							return { lines = {}, total = 0 }
						end,
						view = function()
							return { prompt_generation = 1, tail = "mare> " }
						end,
						foreground = function()
							return nil
						end,
						exit_status = function()
							return nil
						end,
						kill = function() end,
						try_wait = function()
							return nil
						end,
						read_text = function()
							return nil
						end,
						stop = function()
							stop_calls = stop_calls + 1
							if stop_calls <= 3 then
								return { stopped = false, stop_unconfirmed = true }
							end
							return { stopped = true }
						end,
					}
				end,
				on_remove = function() end,
			}
			local cfg1 = copy_cfg()
			cfg1.max_sessions = 1
			local r_reg = Registry(
				{
					agent = {
						id = function()
							return "agent-retire"
						end,
					},
					spawn = function()
						return { abort = function() end }
					end,
					on = function() end,
					effect = function(_, setup)
						setup()
					end,
				},
				cfg1,
				{
					get = function()
						return {
							name = "bash",
							active = true,
							removed = mare.task.token(),
							open = retired_backend.open,
						}
					end,
					on_remove = retired_backend.on_remove,
				}
			)
			mare.agent_id = "agent-retire"
			local first = r_reg:open("work", "/tmp", { cancel = mare.task.token() })
			expect.error(function()
				r_reg:cleanup()
			end, "Terminal stop unconfirmed")
			expect.eq(#r_reg:list(), 1)
			expect.eq(r_reg:list()[1].status, "closing")
			expect.eq(r_reg:list()[1].stop_unconfirmed, true)
			expect.eq(r_reg:list()[1].retired, true)
			expect.error(function()
				r_reg:get(first.id)
			end)
			local close_only = r_reg:get_for_close(first.id)
			expect.eq(close_only.id, first.id)
			-- Duplicate name and max_sessions=1 must both allow opening a new live session
			local second = r_reg:open("work", "/tmp", { cancel = mare.task.token() })
			expect.ne(second.id, first.id)
			expect.eq(r_reg:close(close_only).stopped, true)

			-- command_tool metadata, background cancel decoupling, over_limit before PTY write
			local tools = {}
			local spawned = {}
			local pty_writes = {}
			local over_limit_flag = false
			local cancelled_jobs = {}
			local tracked_handles = {}
			mare.os = "linux"
			mare.proc.shell = function()
				return nil
			end
			mare.env = support.mock_env(function()
				return nil
			end, orig_env)
			mare.proc.which = function(n)
				if n == "bash" then
					return "/bin/bash"
				end
				return nil
			end
			mare.fs.stat = function(p)
				return { kind = "dir" }
			end
			mare.pty.spawn = function()
				return {
					write = function(_, d)
						pty_writes[#pty_writes + 1] = d
					end,
					page = function()
						return { lines = {}, total = 0 }
					end,
					view = function()
						return { prompt_generation = 1, tail = "mare> " }
					end,
					foreground = function()
						return nil
					end,
					exit_status = function()
						return nil
					end,
					try_wait = function()
						return nil
					end,
					read_text = function()
						return nil
					end,
					kill = function() end,
					stop = function()
						return { stopped = true }
					end,
				}
			end
			local jobs_svc = {
				track = function(_, spec)
					tracked_handles[#tracked_handles + 1] = spec.handle
					return { id = "job-1", over_limit = over_limit_flag }
				end,
				cancel = function(_, id)
					cancelled_jobs[#cancelled_jobs + 1] = id
				end,
			}
			local svc_ctx = {
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				context = { section = function() end },
				on = function() end,
				effect = function(_, setup)
					setup()
				end,
				provide = function() end,
				spawn = function(_, fn)
					spawned[#spawned + 1] = fn
					return { abort = function() end }
				end,
				jobs = jobs_svc,
				get = function(_, name)
					if name == "jobs" then
						return jobs_svc
					end
					return nil
				end,
			}
			local pcfg = copy_cfg()
			pcfg.poll_interval_ms = 10
			pcfg.handoff_grace_ms = 10
			pcfg.prompt_tail_grace_ms = 10
			plugin.apply(svc_ctx, pcfg)

			-- command_tool metadata assertions
			expect.eq(tools.terminal_open.command_tool, true)
			expect.eq(type(tools.terminal_open.command), "function")
			expect.eq(
				tools.terminal_open.command({}, { cwd = "/tmp" }).argv,
				{ "/bin/bash", "--noprofile", "--norc", "-i" }
			)
			expect.eq(tools.terminal_send.command_tool, true)
			expect.eq(type(tools.terminal_send.command), "function")

			local open_res = tools.terminal_open.execute({ name = "bg", cwd = "/tmp" }, { cancel = mare.task.token() })
			expect.falsy(open_res.is_error, tostring(open_res.content))
			local sid = open_res.details.session_id
			local send_cmd = tools.terminal_send.command({ session_id = sid, text = "echo hi" }, { cwd = "/tmp" })
			expect.eq(send_cmd.shell, "bash")
			expect.eq(send_cmd.arg, "text")

			-- over_limit rejects BEFORE writing to PTY
			pty_writes = {}
			over_limit_flag = true
			local ol_res = tools.terminal_send.execute(
				{ session_id = sid, text = "echo blocked", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.eq(ol_res.is_error, true)
			expect.eq(ol_res.content, "Background job limit reached")
			expect.eq(#pty_writes, 0)
			expect.eq(cancelled_jobs[1], "job-1")

			-- Cancelling tool.cancel after background return does NOT kill operation
			over_limit_flag = false
			pty_writes = {}
			local call_tok = mare.task.token()
			local bg_res = tools.terminal_send.execute(
				{ session_id = sid, text = "sleep 5", run_in_background = true },
				{ cancel = call_tok }
			)
			expect.falsy(bg_res.is_error)
			expect.eq(bg_res.details.wait_reason, "background")
			expect.eq(bg_res.details.job_id, "job-1")
			expect.eq(#pty_writes, 1)
			call_tok:cancel()
			expect.falsy(tracked_handles[#tracked_handles].cancelled)
			expect.eq(tracked_handles[#tracked_handles].op_cancel:is_cancelled(), false)
		end
	)

	it("registers session:on_drain cleanup before session/changed and propagates stop_unconfirmed", function()
		mare.agent_id = "agent-drain"
		local drain_hooks = {}
		local stop_calls = 0
		local stop_res = { stopped = true }
		local drain_ctx = {
			spawn = function()
				return { abort = function() end }
			end,
			on = function() end,
			effect = function(_, setup)
				setup()
			end,
			inject = function(_, deps, fn)
				if deps[1] == "session" then
					fn({
						session = {
							on_drain = function(_, cb)
								drain_hooks[#drain_hooks + 1] = cb
							end,
						},
					})
				end
			end,
		}
		local drain_reg = Registry(drain_ctx, copy_cfg(), {
			get = function()
				return {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						return {
							pid = function()
								return 5150
							end,
							exit_status = function()
								return nil
							end,
							view = function()
								return {
									screen = "",
									view_truncated = false,
									alternate_screen = false,
									prompt_generation = 1,
								}
							end,
							read_text = function()
								return nil
							end,
							try_wait = function()
								return nil
							end,
							stop = function()
								stop_calls = stop_calls + 1
								return stop_res
							end,
							kill = function() end,
						}
					end,
				}
			end,
			on_remove = function() end,
		})
		expect.eq(#drain_hooks, 1)

		local rec = drain_reg:open("pre-switch", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.eq(#drain_reg:list(), 1)
		drain_hooks[1]()
		expect.eq(stop_calls, 1)
		expect.eq(#drain_reg:list(), 0)
		expect.error(function()
			drain_reg:get(rec.id)
		end)

		-- When stop_unconfirmed occurs during session drain, the error propagates to abort the switch.
		stop_res = { stopped = false, stop_unconfirmed = true }
		drain_reg:open("stubborn", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.error(function()
			drain_hooks[1]()
		end, "Terminal stop unconfirmed")
	end)

	it(
		"derives permission command shell and terminal_open declaration from the target backend rather than registration dialect",
		function()
			mare.os = "linux"
			mare.proc.shell = function()
				return nil
			end
			mare.env = support.mock_env(function()
				return nil
			end, orig_env)
			mare.proc.which = function(n)
				if n == "bash" then
					return "/bin/bash"
				elseif n == "pwsh" then
					return "/usr/bin/pwsh"
				end
				return nil
			end
			mare.fs.stat = function()
				return { kind = "dir" }
			end
			local spawned_opts = capture_pty_spawns()

			local tools, provided, sections = {}, {}, {}
			local available_tools = { bash = true }
			local svc_ctx = {
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
					get = function(_, name)
						return available_tools[name] and { name = name } or nil
					end,
				},
				context = {
					section = function(_, spec)
						sections[spec.name] = spec
					end,
				},
				on = function() end,
				effect = function(_, setup)
					setup()
				end,
				provide = function(_, name, svc)
					provided[name] = svc
				end,
				spawn = function()
					return { abort = function() end }
				end,
			}
			local pcfg = copy_cfg()
			pcfg.shell_dialect = "bash"
			pcfg.poll_interval_ms = 10
			pcfg.handoff_grace_ms = 10
			pcfg.prompt_tail_grace_ms = 10
			plugin.apply(svc_ctx, pcfg)

			local function resolve_cmd(def, args)
				if type(def.command) == "function" then
					return def.command(args, { cwd = "/tmp" })
				end
				return def.command
			end

			-- Non-default type = "pwsh" on terminal_open resolves the full launch argv, not bash.
			local open_pwsh = resolve_cmd(tools.terminal_open, { type = "pwsh" })
			expect.eq(open_pwsh.argv, { "/usr/bin/pwsh", "-NoLogo", "-NoProfile" })

			-- Explicit cfg.shell and cfg.shell_args are shared with terminal_open's command declaration.
			pcfg.shell = "/opt/bin/custom-bash"
			pcfg.shell_args = { "--login", "-i" }
			expect.eq(resolve_cmd(tools.terminal_open, {}).argv, { "/opt/bin/custom-bash", "--login", "-i" })
			expect.eq(
				resolve_cmd(tools.terminal_open, { type = "pwsh" }).argv,
				{ "/usr/bin/pwsh", "-NoLogo", "-NoProfile" }
			)
			-- Capture terminal_open.command BEFORE execute and assert exact agreement with mare.pty.spawn arguments.
			local custom_args = { name = "custom-args", cwd = "/tmp" }
			local expected_custom = resolve_cmd(tools.terminal_open, custom_args)
			local custom_args_open = tools.terminal_open.execute(custom_args, { cancel = mare.task.token() })
			expect.falsy(custom_args_open.is_error, tostring(custom_args_open.content))
			local last_spawn = spawned_opts[#spawned_opts]
			local spawned_argv = { last_spawn.cmd }
			for _, a in ipairs(last_spawn.args or {}) do
				spawned_argv[#spawned_argv + 1] = a
			end
			expect.eq(spawned_argv, expected_custom.argv)
			tools.terminal_close.execute(
				{ session_id = custom_args_open.details.session_id },
				{ cancel = mare.task.token() }
			)

			-- If launch config changes between permission analysis (command) and execute, execute rejects without spawning.
			local drift_args = { name = "drift-check", cwd = "/tmp" }
			local pre_drift = resolve_cmd(tools.terminal_open, drift_args)
			expect.eq(pre_drift.argv, { "/opt/bin/custom-bash", "--login", "-i" })
			pcfg.shell_args = { "--restricted" }
			local spawn_count_before_drift = #spawned_opts
			local drift_res = tools.terminal_open.execute(drift_args, { cancel = mare.task.token() })
			expect.eq(drift_res.is_error, true)
			expect.truthy(tostring(drift_res.content):find("changed after permission analysis", 1, true))
			expect.eq(#spawned_opts, spawn_count_before_drift)

			pcfg.shell = nil
			pcfg.shell_args = {}

			-- Open both a default bash terminal and a non-default pwsh terminal, verifying spawn args match command(...).
			local bash_args = { name = "b1", cwd = "/tmp" }
			local bash_cmd = resolve_cmd(tools.terminal_open, bash_args)
			local bash_open = tools.terminal_open.execute(bash_args, { cancel = mare.task.token() })
			expect.falsy(bash_open.is_error, tostring(bash_open.content))
			local bash_spawn = spawned_opts[#spawned_opts]
			expect.eq(bash_cmd.argv, { bash_spawn.cmd, table.unpack(bash_spawn.args) })

			local pwsh_args = { name = "p1", cwd = "/tmp", type = "pwsh" }
			local pwsh_cmd = resolve_cmd(tools.terminal_open, pwsh_args)
			local pwsh_open = tools.terminal_open.execute(pwsh_args, { cancel = mare.task.token() })
			expect.falsy(pwsh_open.is_error, tostring(pwsh_open.content))
			local pwsh_spawn = spawned_opts[#spawned_opts]
			expect.eq(pwsh_cmd.argv, { pwsh_spawn.cmd, table.unpack(pwsh_spawn.args) })

			-- Guidance reflects registered one-shot tools rather than promising an unavailable powershell tool on Unix,
			-- and terminal_open description does not freeze a dialect or unavailable tool name.
			pcfg.shell_dialect = "pwsh"
			local unix_guidance = sections["terminal:guidance"].text()
			expect.truthy(unix_guidance:find("Use bash for one-shot commands", 1, true))
			expect.eq(unix_guidance:find("Use powershell", 1, true), nil)
			available_tools.powershell = true
			expect.truthy(sections["terminal:guidance"].text():find("Use powershell for one-shot commands", 1, true))
			available_tools.bash = false
			available_tools.powershell = false
			expect.eq(sections["terminal:guidance"].text():find("Use powershell", 1, true), nil)
			expect.eq(sections["terminal:guidance"].text():find("Use bash", 1, true), nil)
			pcfg.shell_dialect = "bash"

			local bash_send =
				resolve_cmd(tools.terminal_send, { session_id = bash_open.details.session_id, text = "echo ok" })
			expect.eq(bash_send.shell, "bash")

			local ps_cmd = "Get-ChildItem | Remove-Item -Force"
			local pwsh_send =
				resolve_cmd(tools.terminal_send, { session_id = pwsh_open.details.session_id, text = ps_cmd })
			expect.eq(pwsh_send.shell, "powershell")
			expect.eq(pwsh_send.arg, "text")

			-- PowerShell dangerous-command detection triggers under the resolved backend shell,
			-- and a bash-only fixed-sink allow pattern (`echo hello > /dev/null`) is NOT analyzable under powershell.
			local danger = mare.text.dangerous(ps_cmd, { shell = pwsh_send.shell })
			expect.eq(danger, "windows_force_delete")
			local bash_parsed = mare.text.shell_parse("echo hello > /dev/null", { shell = bash_send.shell })
			expect.eq(bash_parsed.analyzable, true)
			local pwsh_parsed = mare.text.shell_parse("echo hello > /dev/null", { shell = pwsh_send.shell })
			expect.eq(pwsh_parsed.analyzable, false)

			-- Custom backend with explicit shell = "pwsh": open is non-analyzable (unknown launch command),
			-- while terminal_send uses the declared shell.
			local custom_disposes = {}
			local custom_caller = {
				effect = function(_, setup)
					local fn = setup()
					custom_disposes[#custom_disposes + 1] = fn
				end,
			}
			provided.terminals:register(custom_caller, "custom-ps", {
				shell = "pwsh",
				open = function()
					return mare.pty.spawn({})
				end,
			})
			expect.eq(resolve_cmd(tools.terminal_open, { type = "custom-ps" }), nil)
			local custom_open = tools.terminal_open.execute(
				{ name = "cp1", cwd = "/tmp", type = "custom-ps" },
				{ cancel = mare.task.token() }
			)
			expect.falsy(custom_open.is_error, tostring(custom_open.content))
			expect.eq(
				resolve_cmd(tools.terminal_send, { session_id = custom_open.details.session_id, text = "Get-Date" }).shell,
				"powershell"
			)

			-- Custom backend without shell is non-analyzable for both terminal_open and terminal_send.
			provided.terminals:register(custom_caller, "custom-opaque", {
				open = function()
					return mare.pty.spawn({})
				end,
			})
			expect.eq(resolve_cmd(tools.terminal_open, { type = "custom-opaque" }), nil)
			local opaque_open = tools.terminal_open.execute(
				{ name = "co1", cwd = "/tmp", type = "custom-opaque" },
				{ cancel = mare.task.token() }
			)
			expect.falsy(opaque_open.is_error, tostring(opaque_open.content))
			expect.eq(
				resolve_cmd(tools.terminal_send, { session_id = opaque_open.details.session_id, text = "echo hi" }),
				nil
			)

			expect.error(function()
				provided.terminals:register(custom_caller, "bad-shell", {
					shell = "fish",
					open = function() end,
				})
			end, "Terminal backend shell")

			-- Unknown backend type / session_id fail closed (nil -> non-analyzable) in command resolver.
			expect.eq(resolve_cmd(tools.terminal_open, { type = "missing-backend" }), nil)
			expect.eq(resolve_cmd(tools.terminal_send, { session_id = "missing-session", text = "echo hi" }), nil)

			-- When shell_dialect = "pwsh", terminal_open description remains dialect-neutral and never claims a bash PTY.
			local ps_tools = {}
			local ps_ctx = {
				tools = {
					register = function(_, name, def)
						ps_tools[name] = def
					end,
				},
				context = { section = function() end },
				on = function() end,
				effect = function(_, setup)
					setup()
				end,
				provide = function() end,
				spawn = function()
					return { abort = function() end }
				end,
			}
			local ps_cfg = copy_cfg()
			ps_cfg.shell_dialect = "pwsh"
			plugin.apply(ps_ctx, ps_cfg)
			expect.eq(ps_tools.terminal_open.description:find("interactive bash PTY", 1, true), nil)
			expect.eq(ps_tools.terminal_open.description:find("Use bash", 1, true), nil)
			expect.eq(ps_tools.terminal_open.description:find("Use powershell", 1, true), nil)
		end
	)

	it("binds terminal_open launch snapshots per execution_id and deterministically resolves Windows shells", function()
		mare.os = "linux"
		mare.proc.shell = function()
			return nil
		end
		mare.env = support.mock_env(function()
			return nil
		end, orig_env)
		mare.proc.which = function(n)
			if n == "bash" then
				return "/bin/bash"
			elseif n == "pwsh" then
				return "/usr/bin/pwsh"
			end
			return nil
		end
		mare.fs.stat = function()
			return { kind = "dir" }
		end
		local spawned_opts = capture_pty_spawns()

		local tools, hooks, voters = {}, {}, {}
		local ctx = {
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
				get = function()
					return nil
				end,
			},
			context = { section = function() end },
			policy = {
				voter = function(_, ev, fn)
					voters[ev] = voters[ev] or {}
					voters[ev][#voters[ev] + 1] = fn
				end,
			},
			on = function(_, ev, fn)
				hooks[ev] = hooks[ev] or {}
				hooks[ev][#hooks[ev] + 1] = fn
			end,
			effect = function(_, setup)
				setup()
			end,
			provide = function() end,
			spawn = function()
				return { abort = function() end }
			end,
		}
		local cfg = copy_cfg()
		cfg.shell_dialect = "bash"
		cfg.poll_interval_ms = 10
		cfg.handoff_grace_ms = 10
		cfg.prompt_tail_grace_ms = 10
		plugin.apply(ctx, cfg)
		expect.truthy(voters["tool/before"] and #voters["tool/before"] == 1)

		local function run_tool_before(args, exec_id, cmd_eval)
			local call = {
				id = "call-" .. exec_id,
				name = "terminal_open",
				arguments = args,
			}
			local info = {
				execution_id = exec_id,
				command = cmd_eval,
			}
			for _, fn in ipairs(voters["tool/before"]) do
				local vote = fn(call, info)
				if vote ~= nil then
					return vote
				end
			end
			return nil
		end

		-- 1. Missing permission binding fails closed without spawning.
		local spawns_before = #spawned_opts
		local missing = tools.terminal_open.execute(
			{ name = "missing-bind", cwd = "/tmp" },
			{ cancel = mare.task.token(), execution_id = "exec-missing" }
		)
		expect.eq(missing.is_error, true)
		expect.truthy(tostring(missing.content):find("Missing permission launch binding", 1, true))
		expect.eq(#spawned_opts, spawns_before)

		-- 2. Interleaved concurrent calls with identical args stay bound per execution_id.
		local shared_args = { name = "same-name", cwd = "/tmp" }
		local cmd_a = tools.terminal_open.command(support.copy_table(shared_args), { cwd = "/tmp" })
		expect.eq(run_tool_before(shared_args, "exec-a", cmd_a), nil)
		cfg.shell = "/opt/bin/alt-bash"
		local cmd_b = tools.terminal_open.command(support.copy_table(shared_args), { cwd = "/tmp" })
		expect.eq(cmd_b.argv[1], "/opt/bin/alt-bash")
		expect.eq(run_tool_before(shared_args, "exec-b", cmd_b), nil)

		local spawns_before_interleaved = #spawned_opts
		local res_a = tools.terminal_open.execute(
			support.copy_table(shared_args),
			{ cancel = mare.task.token(), execution_id = "exec-a" }
		)
		expect.eq(res_a.is_error, true)
		expect.truthy(tostring(res_a.content):find("changed after permission analysis", 1, true))
		expect.eq(#spawned_opts, spawns_before_interleaved)

		local res_b = tools.terminal_open.execute(
			support.copy_table(shared_args),
			{ cancel = mare.task.token(), execution_id = "exec-b" }
		)
		expect.falsy(res_b.is_error, tostring(res_b.content))
		expect.eq({ spawned_opts[#spawned_opts].cmd, table.unpack(spawned_opts[#spawned_opts].args) }, cmd_b.argv)
		tools.terminal_close.execute({ session_id = res_b.details.session_id }, { cancel = mare.task.token() })

		-- 3. Drift between command() and tool/before is denied inside tool/before.
		local pre_drift_args = { name = "pre-drift", cwd = "/tmp" }
		local pre_drift_cmd = tools.terminal_open.command(pre_drift_args, { cwd = "/tmp" })
		cfg.shell_args = { "--norc" }
		local deny_vote = run_tool_before(pre_drift_args, "exec-deny", pre_drift_cmd)
		expect.eq(deny_vote.decision, "deny")
		expect.truthy(tostring(deny_vote.reason):find("changed after permission analysis", 1, true))

		-- 4. session/changed and app/shutdown clear unused bindings, and >256 eviction fails closed.
		local stale_args = { name = "stale-exec", cwd = "/tmp" }
		cfg.shell = nil
		cfg.shell_args = {}
		local stale_cmd = tools.terminal_open.command(stale_args, { cwd = "/tmp" })
		expect.eq(run_tool_before(stale_args, "exec-stale", stale_cmd), nil)
		for _, fn in ipairs(hooks["session/changed"] or {}) do
			fn()
		end
		local spawns_before_stale = #spawned_opts
		local stale_res =
			tools.terminal_open.execute(stale_args, { cancel = mare.task.token(), execution_id = "exec-stale" })
		expect.eq(stale_res.is_error, true)
		expect.truthy(tostring(stale_res.content):find("Missing permission launch binding", 1, true))
		expect.eq(#spawned_opts, spawns_before_stale)

		local shutdown_args = { name = "shutdown-exec", cwd = "/tmp" }
		local shutdown_cmd = tools.terminal_open.command(shutdown_args, { cwd = "/tmp" })
		expect.eq(run_tool_before(shutdown_args, "exec-shutdown", shutdown_cmd), nil)
		for _, fn in ipairs(hooks["app/shutdown"] or {}) do
			fn()
		end
		local spawns_before_shutdown = #spawned_opts
		local shutdown_res =
			tools.terminal_open.execute(shutdown_args, { cancel = mare.task.token(), execution_id = "exec-shutdown" })
		expect.eq(shutdown_res.is_error, true)
		expect.truthy(tostring(shutdown_res.content):find("Missing permission launch binding", 1, true))
		expect.eq(#spawned_opts, spawns_before_shutdown)

		local evict_args = { name = "evict-exec", cwd = "/tmp" }
		local evict_cmd = tools.terminal_open.command(evict_args, { cwd = "/tmp" })
		for i = 1, 257 do
			expect.eq(run_tool_before(evict_args, "exec-cap-" .. i, evict_cmd), nil)
		end
		local spawns_before_evict = #spawned_opts
		local evicted_res =
			tools.terminal_open.execute(evict_args, { cancel = mare.task.token(), execution_id = "exec-cap-1" })
		expect.eq(evicted_res.is_error, true)
		expect.truthy(tostring(evicted_res.content):find("Missing permission launch binding", 1, true))
		expect.eq(#spawned_opts, spawns_before_evict)
		local kept_res =
			tools.terminal_open.execute(evict_args, { cancel = mare.task.token(), execution_id = "exec-cap-257" })
		expect.falsy(kept_res.is_error, tostring(kept_res.content))
		expect.eq({ spawned_opts[#spawned_opts].cmd, table.unpack(spawned_opts[#spawned_opts].args) }, evict_cmd.argv)
		tools.terminal_close.execute({ session_id = kept_res.details.session_id }, { cancel = mare.task.token() })
		for _, fn in ipairs(hooks["session/changed"] or {}) do
			fn()
		end

		-- 5. Deterministic Windows mocks for terminal_open.command + mare.pty.spawn.
		local win_git_bash = "C:\\Program Files (x86)\\Git\\bin\\bash.exe"
		local win_powershell = "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
		mare.os = "windows"
		mare.proc.which = function(n)
			if n == "powershell.exe" then
				return win_powershell
			end
			return nil
		end
		mare.proc.shell = function()
			return nil
		end
		mare.env = support.mock_env(function(name)
			if name == "ProgramFiles(x86)" then
				return "C:\\Program Files (x86)"
			end
			return nil
		end, orig_env)
		mare.fs.stat = function(p)
			if p == win_git_bash then
				return { kind = "file" }
			elseif p == "C:\\repo" or p:sub(-8) == "/C:\\repo" then
				return { kind = "dir" }
			end
			return nil
		end

		local win_bash_args = { name = "win-bash", cwd = "C:\\repo" }
		local win_bash_cmd = tools.terminal_open.command(win_bash_args, { cwd = "C:\\repo" })
		expect.eq(win_bash_cmd.argv, { win_git_bash, "--noprofile", "--norc", "-i" })
		expect.eq(run_tool_before(win_bash_args, "exec-win-bash", win_bash_cmd), nil)
		local win_bash_open =
			tools.terminal_open.execute(win_bash_args, { cancel = mare.task.token(), execution_id = "exec-win-bash" })
		expect.falsy(win_bash_open.is_error, tostring(win_bash_open.content))
		expect.eq(
			{ spawned_opts[#spawned_opts].cmd, table.unpack(spawned_opts[#spawned_opts].args) },
			win_bash_cmd.argv
		)
		tools.terminal_close.execute({ session_id = win_bash_open.details.session_id }, { cancel = mare.task.token() })

		local win_pwsh_args = { name = "win-pwsh", cwd = "C:\\repo", type = "pwsh" }
		local win_pwsh_cmd = tools.terminal_open.command(win_pwsh_args, { cwd = "C:\\repo" })
		expect.eq(win_pwsh_cmd.argv, { win_powershell, "-NoLogo", "-NoProfile" })
		expect.eq(run_tool_before(win_pwsh_args, "exec-win-pwsh", win_pwsh_cmd), nil)
		local win_pwsh_open =
			tools.terminal_open.execute(win_pwsh_args, { cancel = mare.task.token(), execution_id = "exec-win-pwsh" })
		expect.falsy(win_pwsh_open.is_error, tostring(win_pwsh_open.content))
		expect.eq(
			{ spawned_opts[#spawned_opts].cmd, table.unpack(spawned_opts[#spawned_opts].args) },
			win_pwsh_cmd.argv
		)
		tools.terminal_close.execute({ session_id = win_pwsh_open.details.session_id }, { cancel = mare.task.token() })
	end)

	it(
		"keeps enable_run_in_background reload metadata, compiled schema, and execution consistent across false -> true -> false",
		function()
			expect.eq(plugin.config_schema.enable_run_in_background.apply, "reload")

			mare.os = "linux"
			mare.proc.shell = function()
				return nil
			end
			mare.env = support.mock_env(function()
				return nil
			end, orig_env)
			mare.proc.which = function(n)
				if n == "bash" then
					return "/bin/bash"
				end
				return nil
			end
			mare.fs.stat = function()
				return { kind = "dir" }
			end
			capture_pty_spawns()

			local function boot(enabled)
				local tools, cleanups, job_counter = {}, {}, 0
				local jobs_svc = {
					track = function(_, spec)
						job_counter = job_counter + 1
						return { id = "job-" .. job_counter, over_limit = false, handle = spec.handle }
					end,
					cancel = function() end,
				}
				local svc_ctx = {
					tools = {
						register = function(_, name, def)
							tools[name] = def
						end,
					},
					context = { section = function() end },
					on = function() end,
					effect = function(_, setup)
						local fn = setup()
						if type(fn) == "function" then
							cleanups[#cleanups + 1] = fn
						end
					end,
					provide = function() end,
					spawn = function()
						return { abort = function() end }
					end,
					jobs = jobs_svc,
					get = function(_, name)
						if name == "jobs" then
							return jobs_svc
						end
						return nil
					end,
				}
				local cfg = copy_cfg()
				cfg.enable_run_in_background = enabled
				cfg.poll_interval_ms = 10
				cfg.handoff_grace_ms = 10
				cfg.prompt_tail_grace_ms = 10
				plugin.apply(svc_ctx, cfg)
				local schema = mare.schema.compile(tools.terminal_send.parameters)
				local open_res = tools.terminal_open.execute(
					{ name = "bg-cfg", cwd = "/tmp" },
					{ cancel = mare.task.token() }
				)
				expect.falsy(open_res.is_error, tostring(open_res.content))
				return {
					cfg = cfg,
					tools = tools,
					schema = schema,
					sid = open_res.details.session_id,
					dispose = function()
						for i = #cleanups, 1, -1 do
							pcall(cleanups[i])
						end
					end,
				}
			end

			-- 1. Initially disabled: compiled schema hides run_in_background and rejects it;
			--    both schema and execute remain aligned even if cfg is mutated before reload.
			local phase1 = boot(false)
			expect.eq(phase1.schema:value().properties.run_in_background, nil)
			expect.error(function()
				phase1.schema:validate({ session_id = phase1.sid, text = "echo off", run_in_background = true })
			end)
			local p1_res = phase1.tools.terminal_send.execute(
				{ session_id = phase1.sid, text = "echo off", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.eq(p1_res.is_error, true)
			expect.truthy(tostring(p1_res.content):find("Background send is disabled", 1, true))
			phase1.cfg.enable_run_in_background = true
			expect.error(function()
				phase1.schema:validate({ session_id = phase1.sid, text = "echo still-off", run_in_background = true })
			end)
			local p1_mutated = phase1.tools.terminal_send.execute(
				{ session_id = phase1.sid, text = "echo still-off", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.eq(p1_mutated.is_error, true)
			expect.truthy(tostring(p1_mutated.content):find("Background send is disabled", 1, true))
			phase1.dispose()

			-- 2. Reloaded with true: compiled schema exposes run_in_background and execute runs background job;
			--    both remain aligned even if cfg is mutated before the next reload.
			local phase2 = boot(true)
			expect.eq(phase2.schema:value().properties.run_in_background, { type = "boolean" })
			phase2.schema:validate({ session_id = phase2.sid, text = "echo on", run_in_background = true })
			local p2_res = phase2.tools.terminal_send.execute(
				{ session_id = phase2.sid, text = "echo on", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.falsy(p2_res.is_error, tostring(p2_res.content))
			expect.eq(p2_res.details.wait_reason, "background")
			expect.eq(p2_res.details.job_id, "job-1")
			local p2_list = phase2.tools.terminal_list.execute({}, { cancel = mare.task.token() })
			expect.eq(p2_list.details.sessions[1].job_id, "job-1")
			phase2.cfg.enable_run_in_background = false
			local phase2_open2 = phase2.tools.terminal_open.execute(
				{ name = "bg-cfg-2", cwd = "/tmp" },
				{ cancel = mare.task.token() }
			)
			expect.falsy(phase2_open2.is_error, tostring(phase2_open2.content))
			phase2.schema:validate({
				session_id = phase2_open2.details.session_id,
				text = "echo still-on",
				run_in_background = true,
			})
			local p2_mutated = phase2.tools.terminal_send.execute(
				{ session_id = phase2_open2.details.session_id, text = "echo still-on", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.falsy(p2_mutated.is_error, tostring(p2_mutated.content))
			expect.eq(p2_mutated.details.wait_reason, "background")
			phase2.dispose()

			-- 3. Reloaded back to false: compiled schema hides run_in_background and rejects it again.
			local phase3 = boot(false)
			expect.eq(phase3.schema:value().properties.run_in_background, nil)
			expect.error(function()
				phase3.schema:validate({ session_id = phase3.sid, text = "echo off-again", run_in_background = true })
			end)
			local p3_res = phase3.tools.terminal_send.execute(
				{ session_id = phase3.sid, text = "echo off-again", run_in_background = true },
				{ cancel = mare.task.token() }
			)
			expect.eq(p3_res.is_error, true)
			expect.truthy(tostring(p3_res.content):find("Background send is disabled", 1, true))
			phase3.dispose()
		end
	)

	it("terminates active background operations cleanly and surfaces stop_unconfirmed on close and dispose", function()
		mare.pty.capabilities = function()
			return {
				streaming_text = true,
				terminal_view = true,
				policy_fence = true,
				max_write_bytes = 16384,
				foreground = false,
				foreground_signals = false,
			}
		end

		local function make_case(opts)
			local disposers = {}
			local tasks = {}
			local exit_val = nil
			local pty_killed = false
			local ctx = {
				agent = {
					id = function()
						return "agent-op-dispose"
					end,
				},
				on = function() end,
				effect = function(_, setup)
					local fn = setup()
					if type(fn) == "function" then
						disposers[#disposers + 1] = fn
					end
				end,
				spawn = function(_, fn)
					local handle = {
						aborted = false,
						abort = function(self)
							self.aborted = true
						end,
					}
					tasks[#tasks + 1] = { handle = handle, fn = fn }
					return handle
				end,
			}
			local cfg = copy_cfg()
			cfg.poll_interval_ms = 10
			cfg.handoff_grace_ms = 10
			cfg.prompt_tail_grace_ms = 10
			local caps = mare.pty.capabilities()
			local reg = Registry(ctx, cfg, {
				get = function()
					return {
						name = "bash",
						active = true,
						removed = mare.task.token(),
						open = function()
							return {
								write = function() end,
								page = function()
									return { lines = {}, total = 0 }
								end,
								view = function()
									return { prompt_generation = 1, tail = "" }
								end,
								foreground = function()
									return nil
								end,
								exit_status = function()
									return exit_val
								end,
								try_wait = function()
									return exit_val and exit_val.code or nil
								end,
								read_text = function()
									return nil
								end,
								kill = function()
									pty_killed = true
									if opts.confirmed_on_kill then
										exit_val = { signal = 9 }
									end
								end,
								stop = function()
									if opts.confirmed_on_stop then
										exit_val = { signal = 15 }
										return { stopped = true, stop_unconfirmed = false }
									end
									return { stopped = false, stop_unconfirmed = true }
								end,
							}
						end,
					}
				end,
				on_remove = function() end,
			})
			mare.agent_id = "agent-op-dispose"
			local ops = Operation(ctx, cfg, reg, caps)
			local rec = reg:open("bg-dispose", "/tmp", { cancel = mare.task.token() }, "bash")
			local op = ops:start(rec, "sleep 30\r", cfg.timeout_ms, mare.task.token(), { background = true })
			return {
				reg = reg,
				rec = rec,
				op = op,
				tasks = tasks,
				pty_killed = function()
					return pty_killed
				end,
				dispose = function()
					for i = #disposers, 1, -1 do
						disposers[i]()
					end
				end,
			}
		end

		-- 1. Confirmed stop on dispose: operation completes, wait() unblocks, code is nil (never 0),
		--    sync dispose keeps stop_unconfirmed = true until op:stop() verifies full tree exit via pty:stop().
		local c1 = make_case({ confirmed_on_stop = true })
		c1.dispose()
		expect.eq(c1.op.done, true)
		local st1 = c1.op:wait({})
		expect.eq(st1.state, "exited")
		expect.eq(st1.code, nil)
		expect.eq(st1.cancelled, true)
		expect.eq(st1.stop_unconfirmed, true)
		expect.eq(c1.op:stop(), { stopped = true, stop_unconfirmed = false })
		expect.eq(c1.op:status().stop_unconfirmed, false)

		-- 2. Unconfirmed stop on dispose: operation still completes so watchers unblock, but surfaces stop_unconfirmed = true.
		local c2 = make_case({ confirmed_on_stop = false, confirmed_on_kill = false })
		c2.dispose()
		expect.eq(c2.pty_killed(), true)
		expect.eq(c2.op.done, true)
		local st2 = c2.op:wait({})
		expect.eq(st2.state, "exited")
		expect.eq(st2.code, nil)
		expect.eq(st2.cancelled, true)
		expect.eq(st2.stop_unconfirmed, true)
		expect.eq(c2.op:stop(), { stopped = false, stop_unconfirmed = true })

		-- 3. R:close with active operation settles operation immediately and preserves stop_unconfirmed.
		local c3 = make_case({ confirmed_on_stop = false })
		local closed3 = c3.reg:close(c3.rec, 10)
		expect.eq(closed3.stop_unconfirmed, true)
		expect.eq(c3.op.done, true)
		expect.eq(c3.op:status().code, nil)
		expect.eq(c3.op:status().stop_unconfirmed, true)
		expect.eq(c3.op:stop(), { stopped = false, stop_unconfirmed = true })
	end)

	it(
		"prevents close/on_remove worker races, keeps settled state immutable, wakes pre-waiting coroutines, deduplicates stop, handles direct close errors, and prevents max_jobs prune eviction",
		function()
			mare.pty.capabilities = function()
				return {
					streaming_text = true,
					terminal_view = true,
					policy_fence = true,
					max_write_bytes = 16384,
					foreground = false,
					foreground_signals = false,
				}
			end

			local function make_live_harness(opts)
				opts = opts or {}
				local disposers = {}
				local spawned = {}
				local remove_cb = nil
				local exit_val = nil
				local pty_stop_calls = 0
				local pty_kill_calls = 0
				local jobs_state = {}
				local job_order = {}
				local stop_gate = opts.stop_gate
				local stop_entered = opts.stop_entered
				local poll_entered = opts.poll_entered
				local view_calls = 0
				local ctx = {
					agent = {
						id = function()
							return "agent-race"
						end,
					},
					on = function() end,
					effect = function(_, setup)
						local fn = setup()
						if type(fn) == "function" then
							disposers[#disposers + 1] = fn
						end
					end,
					spawn = opts.spawn or function(_, fn)
						local h = mare.task.spawn(fn)
						spawned[#spawned + 1] = h
						return h
					end,
				}
				local cfg = copy_cfg()
				cfg.poll_interval_ms = 10
				cfg.handoff_grace_ms = 10
				cfg.prompt_tail_grace_ms = 10
				cfg.stop_grace_ms = 50
				local backend_obj = {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						return {
							write = function() end,
							page = function()
								return { lines = {}, total = 0 }
							end,
							view = function()
								view_calls = view_calls + 1
								if poll_entered and view_calls >= 2 then
									poll_entered:cancel()
								end
								return { prompt_generation = 1, tail = opts.prompt_tail or "" }
							end,
							foreground = function()
								return nil
							end,
							exit_status = function()
								return exit_val
							end,
							try_wait = function()
								return exit_val and exit_val.code or nil
							end,
							read_text = function()
								if opts.eof_immediate then
									return nil
								end
								mare.task.sleep(200)
								return nil
							end,
							kill = function()
								pty_kill_calls = pty_kill_calls + 1
							end,
							stop = (not opts.no_pty_stop) and function()
								pty_stop_calls = pty_stop_calls + 1
								if stop_entered then
									stop_entered:cancel()
								end
								if type(opts.stop_fn) == "function" then
									return opts.stop_fn(pty_stop_calls, function(sig)
										exit_val = { signal = sig or 15 }
									end)
								end
								if opts.stop_error then
									error(opts.stop_error, 0)
								end
								if stop_gate then
									stop_gate:wait()
								end
								if opts.confirmed_on_stop then
									exit_val = { signal = 15 }
									return { stopped = true, stop_unconfirmed = false }
								end
								return { stopped = false, stop_unconfirmed = true }
							end or nil,
						}
					end,
				}
				local reg = Registry(ctx, cfg, {
					get = function()
						return backend_obj
					end,
					on_remove = function(fn)
						remove_cb = fn
					end,
				})
				mare.agent_id = "agent-race"
				local ops = Operation(ctx, cfg, reg, mare.pty.capabilities())
				local max_jobs = opts.max_jobs or 64
				local job_seq = 0
				local function prune_jobs()
					local excess = #job_order - max_jobs
					if excess <= 0 then
						return
					end
					local finished = {}
					for _, id in ipairs(job_order) do
						local j = jobs_state[id]
						if j and j.status ~= "running" and not j.stop_unconfirmed then
							finished[#finished + 1] = j
						end
					end
					local drop = {}
					for i = 1, math.min(excess, #finished) do
						local fid = finished[i].id or finished[i].job_id
						drop[fid] = true
						jobs_state[fid] = nil
					end
					local kept = {}
					for _, id in ipairs(job_order) do
						if not drop[id] then
							kept[#kept + 1] = id
						end
					end
					job_order = kept
				end
				local jobs_missing = opts.jobs_missing == true
				local svc
				if not jobs_missing then
					svc = {
						track = function(_, spec)
							job_seq = job_seq + 1
							local id = "terminal-" .. job_seq
							local j = {
								-- Mare v1.0.0 jobs:track returns internal `id`, not `job_id`.
								id = (not opts.job_id_only) and id or nil,
								job_id = opts.job_id_only and id or nil,
								status = "running",
								handle = spec.handle,
								stop_unconfirmed = false,
								kill_requested = false,
							}
							jobs_state[id] = j
							job_order[#job_order + 1] = id
							prune_jobs()
							mare.task.spawn(function()
								local ok, st = pcall(spec.handle.wait, spec.handle, {})
								if j.status == "running" then
									j.code = ok and st and st.code or nil
									j.signal = ok and st and st.signal or nil
									if j.kill_requested then
										j.status = "killed"
									elseif j.code == 0 then
										j.status = "completed"
									else
										j.status = "failed"
									end
									if type(opts.on_before_finish) == "function" then
										opts.on_before_finish(j, svc)
									end
								end
								if opts.watcher_done then
									opts.watcher_done:cancel()
								end
							end)
							return j
						end,
						cancel = function(_, id, reason)
							if opts.unknown_job_on_cancel then
								error("jobs.unknown_job: unknown job: " .. tostring(id), 0)
							end
							local j = jobs_state[id]
							if not j or j.status ~= "running" then
								return {}
							end
							j.kill_requested = true
							j.kill_reason = reason
							mare.task.spawn(function()
								if opts.stop_handle_entered then
									opts.stop_handle_entered:cancel()
								end
								local ok, r = pcall(j.handle.stop, j.handle, { grace_ms = 50 })
								if ok and r and r.stop_unconfirmed then
									j.stop_unconfirmed = true
								end
								if opts.stop_handle_done then
									opts.stop_handle_done:cancel()
								end
							end)
							if type(opts.on_cancel_yield) == "function" then
								opts.on_cancel_yield(j, id)
							end
							return {}
						end,
					}
				end
				local track = TerminalJobs(ctx, function()
					return svc
				end)
				return {
					reg = reg,
					ops = ops,
					cfg = cfg,
					backend = backend_obj,
					jobs = jobs_state,
					svc = svc,
					track = track,
					pty_stop_calls = function()
						return pty_stop_calls
					end,
					pty_kill_calls = function()
						return pty_kill_calls
					end,
					trigger_remove = function()
						remove_cb(backend_obj)
					end,
					dispose = function()
						for _, h in ipairs(spawned) do
							pcall(h.abort, h)
						end
						for i = #disposers, 1, -1 do
							disposers[i]()
						end
					end,
				}
			end

			local function wait_token(tok, label, ms)
				if tok:is_cancelled() then
					return
				end
				local which = mare.task.select(function()
					tok:wait()
				end, function()
					mare.task.sleep(ms or 1500)
				end)
				expect.eq(which, 1, "timed out waiting for " .. label)
			end
			local function wait_task(task, label, ms)
				if task:done() then
					return task:wait()
				end
				local which = mare.task.select(function()
					task:wait()
				end, function()
					mare.task.sleep(ms or 1500)
				end)
				expect.eq(which, 1, "timed out waiting for task " .. label)
			end

			-- 1. Async pty:stop interleaving with worker exit: R:close() and operation agree on stop_unconfirmed = true
			--    and v1.0.0 job.id cancel settles via op:stop without extra pty:stop calls.
			local stop_gate1 = mare.task.token()
			local stop_entered1 = mare.task.token()
			local poll_entered1 = mare.task.token()
			local watcher_done1 = mare.task.token()
			local stop_handle_done1 = mare.task.token()
			local h1 = make_live_harness({
				confirmed_on_stop = false,
				stop_gate = stop_gate1,
				stop_entered = stop_entered1,
				poll_entered = poll_entered1,
				watcher_done = watcher_done1,
				stop_handle_done = stop_handle_done1,
			})
			local rec1 = h1.reg:open("race-close", "/tmp", { cancel = mare.task.token() }, "bash")
			local op1 = h1.ops:start(rec1, "sleep 30\r", h1.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec1.job = h1.track(rec1, started)
				end,
			})
			wait_token(poll_entered1, "poll_entered1")
			local close_res1
			local close_task1 = mare.task.spawn(function()
				close_res1 = h1.reg:close(rec1, 50)
			end)
			wait_token(stop_entered1, "stop_entered1")
			-- Operation must still be unsettled while pty:stop is awaiting stop_gate1, even after worker exited on r.closing.
			expect.falsy(op1.done)
			stop_gate1:cancel()
			wait_task(close_task1, "close_task1")
			wait_token(watcher_done1, "watcher_done1")
			wait_token(stop_handle_done1, "stop_handle_done1")
			expect.eq(close_res1.stop_unconfirmed, true)
			expect.eq(op1.done, true)
			expect.eq(op1:status().code, nil)
			expect.eq(op1:status().stop_unconfirmed, true)
			expect.eq(op1:stop(), { stopped = false, stop_unconfirmed = true })
			expect.eq(h1.pty_stop_calls(), 1)
			expect.eq(h1.jobs["terminal-1"].kill_requested, true)
			expect.eq(h1.jobs["terminal-1"].stop_unconfirmed, true)
			h1.dispose()

			-- 2. Direct R:close() throwing inside pty:stop() still settles op (done = true, stop_unconfirmed = true) and clears busy.
			local h_err = make_live_harness({ stop_error = "direct close stop boom" })
			local rec_err = h_err.reg:open("close-err", "/tmp", { cancel = mare.task.token() }, "bash")
			local op_err = h_err.ops:start(rec_err, "sleep 30\r", h_err.cfg.timeout_ms, mare.task.token(), {
				background = true,
			})
			expect.error(function()
				h_err.reg:close(rec_err, 50)
			end, "direct close stop boom")
			expect.eq(op_err.done, true)
			expect.eq(op_err:status().code, nil)
			expect.eq(op_err:status().stop_unconfirmed, true)
			expect.eq(rec_err.busy, false)
			h_err.dispose()

			-- 3. backends.on_remove: worker never settles with code = 0; error inside R:close() and spawn-failure both settle op.
			local h2 = make_live_harness({ stop_error = "boom in pty:stop" })
			local rec2 = h2.reg:open("race-remove", "/tmp", { cancel = mare.task.token() }, "bash")
			local op2 = h2.ops:start(rec2, "sleep 30\r", h2.cfg.timeout_ms, mare.task.token(), { background = true })
			h2.trigger_remove()
			op2:wait({})
			expect.eq(op2.done, true)
			expect.eq(op2:status().code, nil)
			expect.eq(op2:status().cancelled, true)
			expect.eq(op2:status().stop_unconfirmed, true)
			h2.dispose()

			local spawn_count = 0
			local h2b = make_live_harness({
				spawn = function(_, fn)
					spawn_count = spawn_count + 1
					-- Allow reader (1) and worker (2), fail backend removal cleanup spawn (3).
					if spawn_count >= 3 then
						error("cannot spawn cleanup", 0)
					end
					return mare.task.spawn(fn)
				end,
			})
			local rec2b = h2b.reg:open("remove-spawn-fail", "/tmp", { cancel = mare.task.token() }, "bash")
			local op2b =
				h2b.ops:start(rec2b, "sleep 30\r", h2b.cfg.timeout_ms, mare.task.token(), { background = true })
			h2b.trigger_remove()
			expect.eq(op2b.done, true)
			expect.eq(op2b:status().code, nil)
			expect.eq(op2b:status().stop_unconfirmed, true)
			h2b.dispose()

			-- 4. Overlapping concurrent op:stop() calls invoke pty:stop() exactly once, and non-yieldable op:stop()
			--    (even with active pending_close, idle or running) never prematurely settles or blocks yieldable confirmation.
			local gate_conc = mare.task.token()
			local entered_conc = mare.task.token()
			local h_conc = make_live_harness({
				confirmed_on_stop = true,
				stop_gate = gate_conc,
				stop_entered = entered_conc,
			})
			local rec_conc = h_conc.reg:open("conc-stop", "/tmp", { cancel = mare.task.token() }, "bash")
			local op_conc = h_conc.ops:start(
				rec_conc,
				"sleep 30\r",
				h_conc.cfg.timeout_ms,
				mare.task.token(),
				{ background = true }
			)
			op_conc:begin_close()
			op_conc:defer_settlement("deferred during sync stop")
			local orig_isyieldable = coroutine.isyieldable
			coroutine.isyieldable = function()
				return false
			end
			local sync_res = op_conc:stop()
			coroutine.isyieldable = orig_isyieldable
			expect.eq(sync_res, { stopped = false, stop_unconfirmed = true })
			expect.eq(h_conc.pty_stop_calls(), 0)
			expect.falsy(op_conc.done)
			-- Now two concurrent yieldable op:stop() calls overlap while stop_gate holds pty:stop(),
			-- plus a non-yieldable op:stop() call while stop_state == "running".
			local s_res1, s_res2
			local t_stop1 = mare.task.spawn(function()
				s_res1 = op_conc:stop()
			end)
			wait_token(entered_conc, "entered_conc")
			coroutine.isyieldable = function()
				return false
			end
			local sync_running_res = op_conc:stop()
			coroutine.isyieldable = orig_isyieldable
			expect.eq(sync_running_res, { stopped = false, stop_unconfirmed = true })
			expect.falsy(op_conc.done)
			local stop2_entered = mare.task.token()
			local t_stop2 = mare.task.spawn(function()
				stop2_entered:cancel()
				s_res2 = op_conc:stop()
			end)
			-- stop2_entered:cancel() does not yield, so t_stop2 advances directly into stop_wait_token:wait().
			wait_token(stop2_entered, "stop2_entered")
			expect.eq(t_stop1:done(), false)
			expect.eq(t_stop2:done(), false)
			gate_conc:cancel()
			wait_task(t_stop1, "t_stop1")
			wait_task(t_stop2, "t_stop2")
			expect.eq(h_conc.pty_stop_calls(), 1)
			expect.eq(s_res1, { stopped = true, stop_unconfirmed = false })
			expect.eq(s_res2, { stopped = true, stop_unconfirmed = false })
			expect.eq(op_conc.done, true)
			expect.eq(op_conc:status().stop_unconfirmed, false)
			h_conc.dispose()

			-- 5. Immutable post-settlement state across kill / begin_close / terminate / stop.
			local h3 = make_live_harness({ confirmed_on_stop = true, prompt_tail = "mare> " })
			local rec3 = h3.reg:open("immutable", "/tmp", { cancel = mare.task.token() }, "bash")
			local op3 = h3.ops:start(rec3, "echo ok\r", h3.cfg.timeout_ms, mare.task.token(), { background = true })
			rec3.pty.view = function()
				return { prompt_generation = 2, tail = "mare> " }
			end
			local waited3 = op3:wait({})
			expect.eq(waited3.state, "exited")
			expect.eq(waited3.code, 0)
			expect.eq(waited3.cancelled, false)
			local calls_before = h3.pty_stop_calls()
			op3:kill()
			op3:begin_close()
			op3:terminate("late terminate", { stop_unconfirmed = true, signal = 9 })
			local stop3 = op3:stop()
			expect.eq(op3:status().code, 0)
			expect.eq(op3:status().signal, nil)
			expect.eq(op3:status().cancelled, false)
			expect.eq(op3:status().stop_unconfirmed, false)
			expect.eq(op3.error, nil)
			expect.eq(stop3, { stopped = true, stop_unconfirmed = false })
			expect.eq(h3.pty_stop_calls(), calls_before)
			h3.dispose()

			-- 6. Pre-waiting op:wait({}) coroutine wakes deterministically; missing jobs & unknown_job settle cleanly.
			for _, case_opts in ipairs({
				{ name = "missing-jobs", jobs_missing = true },
				{ name = "unknown-job", unknown_job_on_cancel = true },
			}) do
				local h_iso = make_live_harness(case_opts)
				local rec_iso = h_iso.reg:open(case_opts.name, "/tmp", { cancel = mare.task.token() }, "bash")
				local op_iso = h_iso.ops:start(rec_iso, "sleep 30\r", h_iso.cfg.timeout_ms, mare.task.token(), {
					background = true,
					before_write = function(started)
						if not case_opts.jobs_missing then
							rec_iso.job = h_iso.track(rec_iso, started)
						end
					end,
				})
				local wait_started = mare.task.token()
				local waiter_res
				local waiter_task = mare.task.spawn(function()
					wait_started:cancel()
					waiter_res = op_iso:wait({})
				end)
				wait_token(wait_started, "wait_started_iso")
				expect.eq(waiter_task:done(), false)
				h_iso.dispose()
				wait_task(waiter_task, "waiter_task_iso")
				expect.eq(waiter_res.state, "exited")
				expect.eq(waiter_res.code, nil)
				expect.eq(waiter_res.cancelled, true)
				expect.eq(waiter_res.stop_unconfirmed, true)
			end

			-- 7. max_jobs = 1 prune pressure: stop_unconfirmed is set synchronously before watcher transitions
			--    status out of running, so concurrent track() never prunes the unconfirmed job.
			for _, confirmed in ipairs({ true, false }) do
				local watcher_done = mare.task.token()
				local stop_handle_done = mare.task.token()
				local h4 = make_live_harness({
					confirmed_on_stop = confirmed,
					max_jobs = 1,
					watcher_done = watcher_done,
					stop_handle_done = stop_handle_done,
				})
				local rec4 = h4.reg:open("prune-pressure", "/tmp", { cancel = mare.task.token() }, "bash")
				local op4 = h4.ops:start(rec4, "sleep 30\r", h4.cfg.timeout_ms, mare.task.token(), {
					background = true,
					before_write = function(started)
						rec4.job = h4.track(rec4, started)
					end,
				})
				local waiter_started = mare.task.token()
				local waiter_res
				local waiter_task = mare.task.spawn(function()
					waiter_started:cancel()
					waiter_res = op4:wait({})
				end)
				wait_token(waiter_started, "waiter_started_prune")
				expect.eq(waiter_task:done(), false)
				h4.dispose()
				wait_token(stop_handle_done, "stop_handle_done_prune")
				wait_token(watcher_done, "watcher_done_prune")
				wait_task(waiter_task, "waiter_task_prune")
				expect.eq(waiter_res.state, "exited")
				expect.eq(waiter_res.code, nil)
				expect.eq(waiter_res.cancelled, true)
				expect.eq(h4.jobs["terminal-1"].kill_requested, true)
				expect.eq(h4.jobs["terminal-1"].stop_unconfirmed, not confirmed)
				-- Track a second job under max_jobs = 1: unconfirmed job must stay retained, confirmed may be pruned.
				h4.svc:track({
					description = "pressure",
					handle = {
						wait = function()
							return { state = "exited", code = 0 }
						end,
					},
				})
				expect.eq(h4.jobs["terminal-1"] ~= nil, not confirmed)
			end

			-- 8. R:cleanup() retry exhaustion settles active op when tracked via Mare v1.0.0 { id = ... } shape (job_id = nil)
			--    and retries pty:stop() 3 times; R:snapshot also handles { job_id = ... } without id.
			local cleanup_stop_done = mare.task.token()
			local cleanup_watch_done = mare.task.token()
			local h5 = make_live_harness({
				confirmed_on_stop = false,
				watcher_done = cleanup_watch_done,
				stop_handle_done = cleanup_stop_done,
			})
			local rec5 = h5.reg:open("cleanup-fail", "/tmp", { cancel = mare.task.token() }, "bash")
			local op5 = h5.ops:start(rec5, "sleep 30\r", h5.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec5.job = h5.track(rec5, started)
				end,
			})
			expect.eq(rec5.job.job_id, nil)
			expect.eq(h5.reg:snapshot(rec5).job_id, "terminal-1")
			expect.error(function()
				h5.reg:cleanup()
			end, "Terminal stop unconfirmed")
			wait_token(cleanup_stop_done, "cleanup_stop_done")
			wait_token(cleanup_watch_done, "cleanup_watch_done")
			expect.eq(h5.pty_stop_calls(), 3)
			expect.eq(rec5.retired, true)
			expect.eq(rec5.cleanup_error, "Terminal stop unconfirmed; close via terminal_close")
			expect.eq(op5.done, true)
			expect.eq(op5:status().stop_unconfirmed, true)
			expect.eq(h5.jobs["terminal-1"].stop_unconfirmed, true)
			h5.dispose()

			-- 8b. R:cleanup() transient error on attempt 1 recovers cleanly on attempt 2 while tracked by jobs.
			local recov_stop_done = mare.task.token()
			local recov_watch_done = mare.task.token()
			local h5b = make_live_harness({
				watcher_done = recov_watch_done,
				stop_handle_done = recov_stop_done,
				stop_fn = function(calls, mark_exited)
					if calls == 1 then
						error("transient stop failure", 0)
					end
					mark_exited(15)
					return { stopped = true, stop_unconfirmed = false }
				end,
			})
			local rec5b = h5b.reg:open("cleanup-recover", "/tmp", { cancel = mare.task.token() }, "bash")
			local op5b = h5b.ops:start(rec5b, "sleep 30\r", h5b.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec5b.job = h5b.track(rec5b, started)
				end,
			})
			h5b.reg:cleanup()
			wait_token(recov_stop_done, "recov_stop_done")
			wait_token(recov_watch_done, "recov_watch_done")
			expect.eq(h5b.pty_stop_calls(), 2)
			expect.eq(rec5b.cleanup_error, nil)
			expect.eq(rec5b.stop_unconfirmed, false)
			expect.eq(op5b.done, true)
			expect.eq(op5b:status().stop_unconfirmed, false)
			expect.eq(h5b.jobs["terminal-1"].stop_unconfirmed, false)
			h5b.dispose()

			-- 8c. R:cleanup() thrown-error exhaustion preserves stop_error and settles tracked job as stop_unconfirmed.
			local err_stop_done = mare.task.token()
			local err_watch_done = mare.task.token()
			local h5c = make_live_harness({
				stop_error = "persistent cleanup stop error",
				watcher_done = err_watch_done,
				stop_handle_done = err_stop_done,
			})
			local rec5c = h5c.reg:open("cleanup-throw", "/tmp", { cancel = mare.task.token() }, "bash")
			local op5c = h5c.ops:start(rec5c, "sleep 30\r", h5c.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec5c.job = h5c.track(rec5c, started)
				end,
			})
			expect.error(function()
				h5c.reg:cleanup()
			end, "Terminal stop unconfirmed")
			wait_token(err_stop_done, "err_stop_done")
			wait_token(err_watch_done, "err_watch_done")
			expect.eq(h5c.pty_stop_calls(), 3)
			expect.eq(rec5c.retired, true)
			expect.eq(rec5c.cleanup_error, "persistent cleanup stop error")
			expect.eq(op5c.done, true)
			expect.eq(op5c:status().stop_unconfirmed, true)
			expect.eq(h5c.jobs["terminal-1"].stop_unconfirmed, true)
			h5c.dispose()

			-- 8d. Direct R:close() thrown-error while tracked by jobs propagates error and marks stop_unconfirmed.
			local dclose_stop_done = mare.task.token()
			local dclose_watch_done = mare.task.token()
			local h5d = make_live_harness({
				stop_error = "direct close tracked boom",
				job_id_only = true,
				watcher_done = dclose_watch_done,
				stop_handle_done = dclose_stop_done,
			})
			local rec5d = h5d.reg:open("direct-close-tracked", "/tmp", { cancel = mare.task.token() }, "bash")
			local op5d = h5d.ops:start(rec5d, "sleep 30\r", h5d.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec5d.job = h5d.track(rec5d, started)
				end,
			})
			expect.eq(rec5d.job.id, nil)
			expect.eq(h5d.reg:snapshot(rec5d).job_id, "terminal-1")
			expect.error(function()
				h5d.reg:close(rec5d, 50)
			end, "direct close tracked boom")
			wait_token(dclose_stop_done, "dclose_stop_done")
			wait_token(dclose_watch_done, "dclose_watch_done")
			expect.eq(h5d.pty_stop_calls(), 1)
			expect.eq(rec5d.cleanup_error, "direct close tracked boom")
			expect.eq(op5d.done, true)
			expect.eq(op5d:status().stop_unconfirmed, true)
			expect.eq(h5d.jobs["terminal-1"].stop_unconfirmed, true)
			h5d.dispose()

			-- 9. Missing pty.stop settles deferred op with stop_unconfirmed = true (never false).
			local h6 = make_live_harness({ no_pty_stop = true })
			local rec6 = h6.reg:open("no-pty-stop", "/tmp", { cancel = mare.task.token() }, "bash")
			local op6 = h6.ops:start(rec6, "sleep 30\r", h6.cfg.timeout_ms, mare.task.token(), { background = true })
			op6:begin_close()
			op6:defer_settlement("missing pty stop")
			local res6 = op6:stop()
			expect.eq(res6, { stopped = false, stop_unconfirmed = true })
			expect.eq(op6.done, true)
			expect.eq(op6:status().stop_unconfirmed, true)
			h6.dispose()

			-- 10. R:close() in flight during dispose() wakes stop_handle before settling done_token,
			--     preserving job retention under max_jobs = 1 prune pressure.
			local gate_inflight = mare.task.token()
			local entered_inflight = mare.task.token()
			local watcher_inflight = mare.task.token()
			local stop_handle_entered_inflight = mare.task.token()
			local stop_handle_inflight = mare.task.token()
			local h7 = make_live_harness({
				confirmed_on_stop = false,
				max_jobs = 1,
				stop_gate = gate_inflight,
				stop_entered = entered_inflight,
				stop_handle_entered = stop_handle_entered_inflight,
				watcher_done = watcher_inflight,
				stop_handle_done = stop_handle_inflight,
			})
			local rec7 = h7.reg:open("inflight-dispose", "/tmp", { cancel = mare.task.token() }, "bash")
			local op7 = h7.ops:start(rec7, "sleep 30\r", h7.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec7.job = h7.track(rec7, started)
				end,
			})
			local close_task7 = mare.task.spawn(function()
				return h7.reg:close(rec7, 50)
			end)
			wait_token(entered_inflight, "entered_inflight")
			h7.dispose()
			wait_token(stop_handle_entered_inflight, "stop_handle_entered_inflight")
			expect.falsy(op7.done)
			gate_inflight:cancel()
			wait_task(close_task7, "close_task7")
			wait_token(stop_handle_inflight, "stop_handle_inflight")
			wait_token(watcher_inflight, "watcher_inflight")
			expect.eq(op7.done, true)
			expect.eq(op7:status().stop_unconfirmed, true)
			expect.eq(h7.jobs["terminal-1"].stop_unconfirmed, true)
			h7.svc:track({
				description = "pressure",
				handle = {
					wait = function()
						return { state = "exited", code = 0 }
					end,
				},
			})
			expect.truthy(h7.jobs["terminal-1"])

			-- 11. op:stop() entering self:wait() before concurrent begin_close + defer_settlement
			--     still runs pty:stop() and settles pending_close instead of leaving op unsettled.
			local h8 = make_live_harness({ confirmed_on_stop = false })
			local rec8 = h8.reg:open("concurrent-wait-close", "/tmp", { cancel = mare.task.token() }, "bash")
			local op8 = h8.ops:start(rec8, "sleep 30\r", h8.cfg.timeout_ms, mare.task.token(), { background = true })
			local stop8_res
			local stop8_task = mare.task.spawn(function()
				stop8_res = op8:stop({ grace_ms = 30 })
			end)
			-- op8:kill() cancels op8.op_cancel right before entering op8:wait({ timeout_ms = 30 }).
			wait_token(op8.op_cancel, "op8_cancel")
			op8:begin_close()
			op8:defer_settlement("concurrent close during wait")
			wait_task(stop8_task, "stop8_task")
			expect.eq(stop8_res, { stopped = false, stop_unconfirmed = true })
			expect.eq(op8.done, true)
			expect.eq(op8:status().stop_unconfirmed, true)
			expect.eq(h8.pty_stop_calls(), 1)
			h8.dispose()

			-- 12. Yielding jobs:cancel() (bus emit lets stop_handle run op:stop() before jobs:cancel() returns)
			--     still finds pending_close already armed and settles op, rec.busy, and job cleanly.
			local y_stop_done = mare.task.token()
			local y_watch_done = mare.task.token()
			local h9 = make_live_harness({
				confirmed_on_stop = true,
				watcher_done = y_watch_done,
				stop_handle_done = y_stop_done,
				on_cancel_yield = function()
					wait_token(y_stop_done, "y_stop_done_inside_cancel")
				end,
			})
			local rec9 = h9.reg:open("yielding-cancel", "/tmp", { cancel = mare.task.token() }, "bash")
			local op9 = h9.ops:start(rec9, "sleep 30\r", h9.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec9.job = h9.track(rec9, started)
				end,
			})
			h9.reg:close(rec9, 50)
			wait_token(y_watch_done, "y_watch_done")
			expect.eq(op9.done, true)
			expect.eq(rec9.busy, false)
			expect.eq(op9:status().stop_unconfirmed, false)
			expect.eq(h9.jobs["terminal-1"].status, "killed")
			h9.dispose()

			-- 13. Plugin-owned close task (backends.on_remove ctx:spawn) aborted mid-pty:stop() on dispose():
			--     abort_plugin_stop() wakes jobs stop_handle to take over pty:stop() and settle op cleanly.
			local p_entered1 = mare.task.token()
			local p_gate1 = mare.task.token()
			local p_stop_done = mare.task.token()
			local p_watch_done = mare.task.token()
			local h10 = make_live_harness({
				watcher_done = p_watch_done,
				stop_handle_done = p_stop_done,
				stop_fn = function(calls)
					if calls == 1 then
						p_entered1:cancel()
						p_gate1:wait()
						return { stopped = false, stop_unconfirmed = true }
					end
					return { stopped = false, stop_unconfirmed = true }
				end,
			})
			local rec10 = h10.reg:open("plugin-abort-takeover", "/tmp", { cancel = mare.task.token() }, "bash")
			local op10 = h10.ops:start(rec10, "sleep 30\r", h10.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec10.job = h10.track(rec10, started)
				end,
			})
			h10.trigger_remove()
			wait_token(p_entered1, "p_entered1")
			-- Simulate plugin unload: abort plugin-owned tasks + run registry disposer while p_gate1 stays blocked.
			h10.dispose()
			wait_token(p_stop_done, "p_stop_done")
			wait_token(p_watch_done, "p_watch_done")
			expect.eq(h10.pty_stop_calls(), 2)
			expect.eq(op10.done, true)
			expect.eq(rec10.busy, false)
			expect.eq(op10:status().stop_unconfirmed, true)
			expect.eq(h10.jobs["terminal-1"].stop_unconfirmed, true)
			expect.eq(h10.jobs["terminal-1"].status, "killed")
			p_gate1:cancel()

			-- 13b. Superseded plugin close task resolving normally before takeover stop finishes
			--      must not prematurely report stopped = true / closed[r.id] = true while op.stop_state ~= "done".
			local s_entered1 = mare.task.token()
			local s_entered2 = mare.task.token()
			local s_gate1 = mare.task.token()
			local s_gate2 = mare.task.token()
			local s_stop_done = mare.task.token()
			local s_watch_done = mare.task.token()
			local s_spawn_tasks = {}
			local h10b = make_live_harness({
				watcher_done = s_watch_done,
				stop_handle_done = s_stop_done,
				spawn = function(_, fn)
					local t = mare.task.spawn(fn)
					s_spawn_tasks[#s_spawn_tasks + 1] = t
					return t
				end,
				stop_fn = function(calls)
					if calls == 1 then
						s_entered1:cancel()
						s_gate1:wait()
						return { stopped = true, stop_unconfirmed = false }
					end
					s_entered2:cancel()
					s_gate2:wait()
					return { stopped = false, stop_unconfirmed = true }
				end,
			})
			local rec10b = h10b.reg:open("superseded-while-running", "/tmp", { cancel = mare.task.token() }, "bash")
			local op10b = h10b.ops:start(rec10b, "sleep 30\r", h10b.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec10b.job = h10b.track(rec10b, started)
				end,
			})
			h10b.trigger_remove()
			wait_token(s_entered1, "s_entered1")
			-- Abort plugin stop ownership without killing s_spawn_tasks[3] so call 1 can resolve late.
			op10b:abort_plugin_stop()
			op10b:begin_close()
			op10b:defer_settlement("superseded close")
			h10b.svc:cancel(op10b.job_id, "superseded close")
			wait_token(s_entered2, "s_entered2")
			-- Now takeover stop (call 2) is running (op10b.stop_state == "running", op10b.stop_unconfirmed == nil).
			-- Resolve superseded call 1 with { stopped = true } and wait for s_spawn_tasks[3] to exit.
			s_gate1:cancel()
			wait_task(s_spawn_tasks[#s_spawn_tasks], "superseded_remove_task")
			expect.falsy(op10b.done)
			expect.eq(rec10b.stop_unconfirmed, true)
			expect.falsy(h10b.reg:closed(rec10b.id))
			-- Now finish takeover stop (call 2) with stop_unconfirmed = true.
			s_gate2:cancel()
			wait_token(s_stop_done, "s_stop_done")
			wait_token(s_watch_done, "s_watch_done")
			expect.eq(h10b.pty_stop_calls(), 2)
			expect.eq(op10b.done, true)
			expect.eq(op10b:status().stop_unconfirmed, true)
			expect.eq(h10b.jobs["terminal-1"].stop_unconfirmed, true)
			expect.eq(h10b.jobs["terminal-1"].status, "killed")
			h10b.dispose()

			-- 14. R:cleanup() retry overlapping with jobs stop_handle waking from attempt 1 token after
			--     attempt 2 already entered running: stop_handle re-waits through attempts 2 & 3 and settles op.
			local r_e1, r_e2, r_e3 = mare.task.token(), mare.task.token(), mare.task.token()
			local r_g1, r_g2, r_g3 = mare.task.token(), mare.task.token(), mare.task.token()
			local r_stop_entered = mare.task.token()
			local r_stop_done = mare.task.token()
			local r_watch_done = mare.task.token()
			local h11 = make_live_harness({
				stop_handle_entered = r_stop_entered,
				stop_handle_done = r_stop_done,
				watcher_done = r_watch_done,
				stop_fn = function(calls)
					if calls == 1 then
						r_e1:cancel()
						r_g1:wait()
					elseif calls == 2 then
						r_e2:cancel()
						r_g2:wait()
					else
						r_e3:cancel()
						r_g3:wait()
					end
					return { stopped = false, stop_unconfirmed = true }
				end,
			})
			local rec11 = h11.reg:open("cleanup-retry-overlap", "/tmp", { cancel = mare.task.token() }, "bash")
			local op11 = h11.ops:start(rec11, "sleep 30\r", h11.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec11.job = h11.track(rec11, started)
				end,
			})
			local cleanup_err11
			local cleanup_task11 = mare.task.spawn(function()
				local ok, err = pcall(h11.reg.cleanup, h11.reg)
				if not ok then
					cleanup_err11 = err
				end
			end)
			wait_token(r_e1, "r_e1")
			-- Dispose during attempt 1 so jobs stop_handle blocks on attempt 1's stop_wait_token.
			h11.dispose()
			wait_token(r_stop_entered, "r_stop_entered")
			expect.falsy(op11.done)
			-- Release attempt 1; cleanup_task11 advances directly into attempt 2 (waiting on r_g2) before
			-- stop_handle finishes waking, forcing stop_handle to re-wait on attempt 2 and attempt 3 tokens.
			r_g1:cancel()
			wait_token(r_e2, "r_e2")
			expect.falsy(op11.done)
			r_g2:cancel()
			wait_token(r_e3, "r_e3")
			expect.falsy(op11.done)
			r_g3:cancel()
			wait_task(cleanup_task11, "cleanup_task11")
			wait_token(r_stop_done, "r_stop_done")
			wait_token(r_watch_done, "r_watch_done")
			expect.truthy(cleanup_err11 and tostring(cleanup_err11):find("Terminal stop unconfirmed", 1, true))
			expect.eq(h11.pty_stop_calls(), 3)
			expect.eq(op11.done, true)
			expect.eq(rec11.busy, false)
			expect.eq(op11:status().stop_unconfirmed, true)
			expect.eq(h11.jobs["terminal-1"].stop_unconfirmed, true)
			expect.eq(h11.jobs["terminal-1"].status, "killed")

			-- 15. max_jobs = 1 prune pressure triggered right inside watcher's finish(j) race window
			--     must retain the unconfirmed job because stop_unconfirmed is set before done_token wakes watcher.
			local race_gate = mare.task.token()
			local race_entered = mare.task.token()
			local race_stop_entered = mare.task.token()
			local race_stop_done = mare.task.token()
			local race_watch_done = mare.task.token()
			local h12
			h12 = make_live_harness({
				confirmed_on_stop = false,
				max_jobs = 1,
				stop_gate = race_gate,
				stop_entered = race_entered,
				stop_handle_entered = race_stop_entered,
				stop_handle_done = race_stop_done,
				watcher_done = race_watch_done,
				on_before_finish = function(finished_job, svc)
					if finished_job.id == "terminal-1" then
						svc:track({
							description = "in-race-pressure",
							handle = {
								wait = function()
									return { state = "exited", code = 0 }
								end,
							},
						})
					end
				end,
			})
			local rec12 = h12.reg:open("live-race-prune", "/tmp", { cancel = mare.task.token() }, "bash")
			local op12 = h12.ops:start(rec12, "sleep 30\r", h12.cfg.timeout_ms, mare.task.token(), {
				background = true,
				before_write = function(started)
					rec12.job = h12.track(rec12, started)
				end,
			})
			local close_task12 = mare.task.spawn(function()
				return h12.reg:close(rec12, 50)
			end)
			wait_token(race_entered, "race_entered")
			h12.dispose()
			wait_token(race_stop_entered, "race_stop_entered")
			race_gate:cancel()
			wait_task(close_task12, "close_task12")
			wait_token(race_stop_done, "race_stop_done")
			wait_token(race_watch_done, "race_watch_done")
			expect.eq(op12.done, true)
			expect.eq(h12.jobs["terminal-1"].stop_unconfirmed, true)
			expect.eq(h12.jobs["terminal-1"].status, "killed")
			expect.truthy(h12.jobs["terminal-1"])
			expect.truthy(h12.jobs["terminal-2"])
		end
	)

	it("preserves POSIX backslashes and recognizes Windows UNC cwd in terminal_open", function()
		local orig_os = mare.os
		local orig_resolve = mare.fs.resolve
		local orig_stat = mare.fs.stat
		local orig_spawn = mare.pty.spawn
		local orig_caps = mare.pty.capabilities

		local resolved_inputs = {}
		local tools = {}
		local ctx = {
			tools = {
				get = function()
					return nil
				end,
				register = function(_, name, def)
					tools[name] = def
				end,
			},
			context = { section = function() end },
			on = function() end,
			effect = function() end,
			provide = function() end,
			spawn = function()
				return { abort = function() end }
			end,
		}
		local cfg = copy_cfg()
		cfg.poll_interval_ms = 1
		cfg.handoff_grace_ms = 1
		cfg.prompt_tail_grace_ms = 1

		mare.pty.capabilities = function()
			return {
				streaming_text = true,
				terminal_view = true,
				policy_fence = true,
				max_write_bytes = 16384,
				foreground = false,
				foreground_signals = false,
			}
		end
		mare.fs.resolve = function(p)
			resolved_inputs[#resolved_inputs + 1] = p
			return p
		end
		mare.fs.stat = function()
			return { kind = "dir" }
		end
		mare.pty.spawn = function()
			return {
				view = function()
					return { prompt_generation = 1, tail = "mare> " }
				end,
				foreground = function()
					return nil
				end,
				exit_status = function()
					return nil
				end,
				read = function()
					return nil
				end,
				stop = function()
					return { stopped = true, stop_unconfirmed = false }
				end,
				kill = function() end,
			}
		end

		plugin.apply(ctx, cfg)

		-- Windows UNC cwd must not have base cwd prepended
		mare.os = "windows"
		local unc_open = tools.terminal_open.execute(
			{ cwd = "\\\\server\\share\\proj" },
			{ cwd = "C:\\work", cancel = mare.task.token() }
		)
		expect.falsy(unc_open.is_error, tostring(unc_open.content))
		expect.eq(resolved_inputs[#resolved_inputs], "\\\\server\\share\\proj")
		tools.terminal_close.execute({ session_id = unc_open.details.session_id }, { cancel = mare.task.token() })

		-- POSIX base cwd ending in literal backslash stays intact when joining relative cwd
		mare.os = "linux"
		local posix_open = tools.terminal_open.execute(
			{ cwd = "sub\\dir" },
			{ cwd = "/tmp/dir\\", cancel = mare.task.token() }
		)
		expect.falsy(posix_open.is_error, tostring(posix_open.content))
		expect.eq(resolved_inputs[#resolved_inputs], "/tmp/dir\\/sub\\dir")
		tools.terminal_close.execute({ session_id = posix_open.details.session_id }, { cancel = mare.task.token() })

		mare.os = orig_os
		mare.fs.resolve = orig_resolve
		mare.fs.stat = orig_stat
		mare.pty.spawn = orig_spawn
		mare.pty.capabilities = orig_caps
	end)

	it("releases terminal name and slot reservations when opening is hard-cancelled", function()
		local cfg = copy_cfg()
		cfg.max_sessions = 1
		local ctx = {
			agent = {
				id = function()
					return "agent-open-abort"
				end,
			},
			on = function() end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local entered_tx, entered_rx = mare.task.channel()
		local gate_tx, gate_rx = mare.task.channel()
		local block_open = true
		local reg = Registry(ctx, cfg, {
			get = function()
				return {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						if block_open then
							entered_tx:send(true)
							gate_rx:recv()
						end
						return {
							write = function() end,
							view = function()
								return { prompt_generation = 1, screen = "" }
							end,
							exit_status = function()
								return nil
							end,
							try_wait = function()
								return nil
							end,
							read_text = function()
								return nil
							end,
							kill = function() end,
							stop = function()
								return { stopped = true, stop_unconfirmed = false }
							end,
						}
					end,
				}
			end,
			on_remove = function() end,
		})

		mare.task.select(function()
			reg:open("dev", "/tmp", { cancel = mare.task.token() }, "bash")
		end, function()
			entered_rx:recv()
			return "abort"
		end)
		gate_rx:close()

		block_open = false
		local rec = reg:open("dev", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.truthy(rec)
		expect.eq(rec.name, "dev")
		reg:close(rec, 0)
	end)

	it("fences pending open across workspace/changed cleanup without leaking orphaned terminal", function()
		local cfg = copy_cfg()
		local listeners = {}
		local ctx = {
			agent = {
				id = function()
					return "agent-open-fence"
				end,
			},
			on = function(_, ev, fn)
				listeners[ev] = fn
			end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local entered_tx, entered_rx = mare.task.channel()
		local gate_tx, gate_rx = mare.task.channel()
		local block_open = true
		local stopped_calls = 0
		local reg = Registry(ctx, cfg, {
			get = function()
				return {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						if block_open then
							entered_tx:send(true)
							gate_rx:recv()
						end
						return {
							write = function() end,
							view = function()
								return { prompt_generation = 1, screen = "" }
							end,
							exit_status = function()
								return nil
							end,
							try_wait = function()
								return nil
							end,
							read_text = function()
								return nil
							end,
							kill = function()
								stopped_calls = stopped_calls + 1
							end,
							stop = function()
								stopped_calls = stopped_calls + 1
								return { stopped = true, stop_unconfirmed = false }
							end,
						}
					end,
				}
			end,
			on_remove = function() end,
		})

		local open_res_tx, open_res_rx = mare.task.channel()
		mare.task.spawn(function()
			local ok_open, err_or_rec = pcall(function()
				return reg:open("fenced", "/tmp", { cancel = mare.task.token() }, "bash")
			end)
			open_res_tx:send({ ok = ok_open, val = err_or_rec })
		end)

		expect.eq(entered_rx:recv(), true)
		listeners["workspace/changed"]()
		gate_tx:send(true)
		local outcome = open_res_rx:recv()
		expect.falsy(outcome.ok)
		expect.truthy(tostring(outcome.val):find("closed while opening", 1, true))
		expect.eq(stopped_calls, 1)
		expect.eq(#reg:list(), 0)

		block_open = false
		local fresh = reg:open("fenced", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.truthy(fresh)
		expect.eq(fresh.generation, 1)
		expect.eq(reg:get(fresh.id), fresh)
		reg:close(fresh, 0)
	end)

	it("advances generation before yielding cleanup so late opens fail and retain unconfirmed handles", function()
		local cfg = copy_cfg()
		cfg.max_sessions = 1
		local listeners = {}
		local ctx = {
			agent = {
				id = function()
					return "agent-cleanup-gen-race"
				end,
			},
			on = function(_, ev, fn)
				listeners[ev] = fn
			end,
			effect = function() end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}

		local cleanup_stop_entered_tx, cleanup_stop_entered_rx = mare.task.channel()
		local cleanup_stop_gate_tx, cleanup_stop_gate_rx = mare.task.channel()
		local late_open_entered_tx, late_open_entered_rx = mare.task.channel()
		local late_open_gate_tx, late_open_gate_rx = mare.task.channel()
		local open_n = 0
		local late_stop_result = { stopped = false, stop_unconfirmed = true }

		local reg = Registry(ctx, cfg, {
			get = function()
				return {
					name = "bash",
					active = true,
					removed = mare.task.token(),
					open = function()
						open_n = open_n + 1
						local idx = open_n
						if idx == 1 then
							return {
								write = function() end,
								view = function()
									return { prompt_generation = 1, screen = "" }
								end,
								exit_status = function()
									return nil
								end,
								try_wait = function()
									return nil
								end,
								read_text = function()
									return nil
								end,
								kill = function() end,
								stop = function()
									cleanup_stop_entered_tx:send(true)
									cleanup_stop_gate_rx:recv()
									return { stopped = true, stop_unconfirmed = false }
								end,
							}
						elseif idx == 2 then
							late_open_entered_tx:send(true)
							late_open_gate_rx:recv()
							return {
								write = function() end,
								view = function()
									return { prompt_generation = 1, screen = "" }
								end,
								exit_status = function()
									return nil
								end,
								try_wait = function()
									return nil
								end,
								read_text = function()
									return nil
								end,
								kill = function() end,
								stop = function()
									return late_stop_result
								end,
							}
						end
						return {
							write = function() end,
							view = function()
								return { prompt_generation = 1, screen = "" }
							end,
							exit_status = function()
								return nil
							end,
							try_wait = function()
								return nil
							end,
							read_text = function()
								return nil
							end,
							kill = function() end,
							stop = function()
								return { stopped = true, stop_unconfirmed = false }
							end,
						}
					end,
				}
			end,
			on_remove = function() end,
		})

		-- Open terminal #1, close it so count=0 while keeping yield behavior testable on a live record,
		-- actually keep #1 open? Raise max_sessions to 2 so #1 and #2 can overlap cleanly.
		cfg.max_sessions = 2
		local first = reg:open("existing", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.truthy(first)

		local open2_tx, open2_rx = mare.task.channel()
		mare.task.spawn(function()
			local ok_o2, val_o2 = pcall(function()
				return reg:open("reusable", "/tmp", { cancel = mare.task.token() }, "bash")
			end)
			open2_tx:send({ ok = ok_o2, val = val_o2 })
		end)
		expect.eq(late_open_entered_rx:recv(), true)

		local cleanup_tx, cleanup_rx = mare.task.channel()
		mare.task.spawn(function()
			listeners["session/changed"]()
			cleanup_tx:send(true)
		end)
		-- Wait until cleanup is actively yielding inside first's close_record/pty:stop.
		expect.eq(cleanup_stop_entered_rx:recv(), true)

		-- While cleanup is suspended, let late open #2 finish backend.open with an unconfirmed stop.
		late_open_gate_tx:send(true)
		local o2_res = open2_rx:recv()
		expect.falsy(o2_res.ok)
		expect.truthy(tostring(o2_res.val):find("closed while opening", 1, true))

		-- Let cleanup finish closing terminal #1.
		cleanup_stop_gate_tx:send(true)
		expect.eq(cleanup_rx:recv(), true)

		-- Unconfirmed late-open handle must be retained as retired+stop_unconfirmed for visibility/retry,
		-- without blocking max_sessions or name reuse for fresh opens.
		local listed = reg:list()
		expect.eq(#listed, 1)
		expect.eq(listed[1].name, "reusable")
		expect.eq(listed[1].stop_unconfirmed, true)
		expect.eq(listed[1].retired, true)

		-- Verify max_sessions = 1 now still permits opening "reusable" in the new generation.
		cfg.max_sessions = 1
		local fresh = reg:open("reusable", "/tmp", { cancel = mare.task.token() }, "bash")
		expect.truthy(fresh)
		expect.eq(fresh.generation, 1)

		-- Retrying close on the retired handle confirms stop and clears it cleanly.
		late_stop_result = { stopped = true, stop_unconfirmed = false }
		local stale_rec = reg:get_for_close(listed[1].session_id)
		local retry_res = reg:close(stale_rec, 0)
		expect.eq(retry_res.stopped, true)
		reg:close(fresh, 0)
		expect.eq(#reg:list(), 0)
	end)

	it(
		"throttles partial progress updates to ~200 ms across 50 ms streaming output without delaying completion",
		function()
			local orig_clock, orig_sleep = mare.task.clock, mare.task.sleep
			local fake_clock = 0
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.task.clock = orig_clock
					mare.task.sleep = orig_sleep
				end,
			})
			local ocfg = copy_cfg()
			ocfg.poll_interval_ms = 50
			ocfg.read_max_bytes = 256 * 1024
			local op_ctx = {
				spawn = function(_, fn)
					return {
						fn = fn,
					}
				end,
			}
			local ops = Operation(op_ctx, ocfg, {}, { foreground = false, foreground_signals = false })
			local fake_rec = {
				busy = false,
				closing = false,
				eof = false,
				last_output = 0,
				buffer = Buffer.new(1024 * 1024, 10000),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					foreground = function()
						return nil
					end,
					write = function() end,
				},
			}
			local tok = mare.task.token()
			mare.task.clock = function()
				return fake_clock
			end
			local op = ops:start(fake_rec, "seq 1 20\r", 5000, tok)
			local chunk = string.rep("A", 16 * 1024)
			mare.task.sleep = function(ms, sleep_tok)
				if sleep_tok and sleep_tok:is_cancelled() then
					return
				end
				fake_clock = fake_clock + ms
				fake_rec.buffer:append(chunk)
				op.buffer:append(chunk)
			end

			local update_calls = 0
			local total_delta_bytes = 0
			local res = op:wait({
				timeout_ms = 1000,
				cancel = tok,
				update = function()
					update_calls = update_calls + 1
					local out = fake_rec.buffer:delta(op.initial_cursor, ocfg.read_max_bytes)
					total_delta_bytes = total_delta_bytes + #out
				end,
			})
			expect.eq(update_calls, 5)
			expect.truthy(total_delta_bytes < 1000000)
			local final_delta = fake_rec.buffer:delta(op.initial_cursor, 1024 * 1024)
			expect.eq(#final_delta, 20 * 16 * 1024)
			expect.truthy(res)
		end
	)

	it(
		"surfaces PTY read_error before eof, exposes wait_reason and nil code on background timeout (#77), and normalizes caught errors (#80)",
		function()
			local orig_clock = mare.task.clock
			local orig_sleep = mare.task.sleep
			local orig_pty_caps = mare.pty and mare.pty.capabilities or nil
			local orig_policy = mare.policy
			local orig_exec = mare.exec
			local fake_clock = 1000
			local _restore <close> = setmetatable({}, {
				__close = function()
					mare.task.clock = orig_clock
					mare.task.sleep = orig_sleep
					if mare.pty and orig_pty_caps then
						mare.pty.capabilities = orig_pty_caps
					end
					mare.policy = orig_policy
					mare.exec = orig_exec
				end,
			})
			mare.task.clock = function()
				return fake_clock
			end
			mare.task.sleep = function(ms, tok)
				if tok and tok:is_cancelled() then
					return
				end
				fake_clock = fake_clock + ms
				orig_sleep(0)
			end
			if mare.pty then
				mare.pty.capabilities = function()
					return { foreground = true, foreground_signals = true, backend = "mock" }
				end
			end

			-- 1. r.read_error checked before r.eof in poll_operation
			local ocfg = copy_cfg()
			ocfg.poll_interval_ms = 5
			ocfg.idle_silence_ms = 5000
			ocfg.timeout_ms = 200
			local op_ctx = {
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local ops = Operation(op_ctx, ocfg, {}, { foreground = false, foreground_signals = false })
			local err_rec = {
				busy = false,
				closing = false,
				eof = false,
				read_error = nil,
				last_output = 1000,
				buffer = Buffer.new(64 * 1024, 100),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					foreground = function()
						return nil
					end,
					write = function() end,
				},
			}
			local read_err_op = ops:start(err_rec, "echo hi\r", 200, mare.task.token())
			err_rec.eof = true
			err_rec.read_error = "plugins/terminals/lua/terminal/registry.lua:322: read failed\nstack traceback:\n\tx"
			local st_read_err = read_err_op:wait({})
			expect.eq(st_read_err.state, "exited")
			expect.eq(st_read_err.code, nil)
			expect.eq(st_read_err.wait_reason, "read_error")
			expect.eq(read_err_op.error, "read failed")

			-- 2. Background wait timeout propagates wait_reason = "timeout", code = nil, and output notice; normal prompt exits 0
			local bg_timeout_rec = {
				busy = false,
				closing = false,
				eof = false,
				last_output = 1000,
				buffer = Buffer.new(64 * 1024, 100),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					foreground = function()
						return nil
					end,
					write = function() end,
				},
			}
			local bg_timeout_op = ops:start(bg_timeout_rec, "sleep 10\r", 50, mare.task.token(), { background = true })
			local st_timeout = bg_timeout_op:wait({})
			expect.eq(st_timeout.state, "exited")
			expect.eq(st_timeout.code, nil)
			expect.eq(st_timeout.wait_reason, "timeout")
			expect.match(bg_timeout_op:read({}).text, "wait_reason: timeout")

			-- Normal prompt exit still returns code = 0 and wait_reason = "prompt"
			local ok_gen = 1
			local bg_ok_rec = {
				busy = false,
				closing = false,
				eof = false,
				last_output = 1000,
				buffer = Buffer.new(64 * 1024, 100),
				pty = {
					view = function()
						return { prompt_generation = ok_gen, tail = "mare> " }
					end,
					foreground = function()
						return nil
					end,
					write = function()
						ok_gen = 2
					end,
				},
			}
			local bg_ok_op = ops:start(bg_ok_rec, "echo ok\r", 200, mare.task.token(), { background = true })
			local st_ok = bg_ok_op:wait({})
			expect.eq(st_ok.state, "exited")
			expect.eq(st_ok.code, 0)
			expect.eq(st_ok.wait_reason, "prompt")

			-- Non-zero command_exit_code and session_exit exit_status code propagate accurately (#audit)
			local nz_gen = 1
			local bg_nz_rec = {
				id = "bg-nz",
				busy = false,
				closing = false,
				eof = false,
				last_output = mare.task.clock(),
				buffer = Buffer.new(1024, 100),
				pty = {
					view = function()
						return {
							prompt_generation = nz_gen,
							tail = "mare> ",
							command_exit_code = nz_gen == 2 and 7 or nil,
						}
					end,
					foreground = function()
						return { pgid = 100 }
					end,
					write = function()
						nz_gen = 2
					end,
				},
			}
			local bg_nz_op = ops:start(bg_nz_rec, "false\r", 200, mare.task.token(), { background = true })
			local st_nz = bg_nz_op:wait({})
			expect.eq(st_nz.wait_reason, "prompt")
			expect.eq(st_nz.code, 7)

			local exit_rec = {
				id = "bg-exit",
				busy = false,
				closing = false,
				eof = false,
				last_output = mare.task.clock(),
				buffer = Buffer.new(1024, 100),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					foreground = function()
						return { pgid = 100 }
					end,
					write = function() end,
					exit_status = function()
						return { code = 42 }
					end,
				},
			}
			local exit_op = ops:start(exit_rec, "exit 42\r", 200, mare.task.token(), { background = true })
			exit_rec.eof = true
			local st_exit = exit_op:wait({})
			expect.eq(st_exit.wait_reason, "session_exit")
			expect.eq(st_exit.code, 42)

			local sig_rec = {
				id = "bg-sig",
				busy = false,
				closing = false,
				eof = false,
				last_output = mare.task.clock(),
				buffer = Buffer.new(1024, 100),
				pty = {
					view = function()
						return { prompt_generation = 1, tail = "" }
					end,
					foreground = function()
						return { pgid = 100 }
					end,
					write = function() end,
					exit_status = function()
						return { signal = 9 }
					end,
				},
			}
			local sig_op = ops:start(sig_rec, "sleep 10\r", 200, mare.task.token(), { background = true })
			sig_rec.eof = true
			local st_sig = sig_op:wait({})
			expect.eq(st_sig.wait_reason, "session_exit")
			expect.eq(st_sig.signal, 9)
			expect.eq(st_sig.code, nil)

			-- 3. #80: Error normalization across backends:register, operation:start (busy), tool wrapper, and view
			local b_ctx = {
				effect = function() end,
				provide = function() end,
			}
			local b_svc_impl = nil
			b_ctx.provide = function(_, name, impl)
				if name == "terminals" then
					b_svc_impl = impl
				end
			end
			Backends(b_ctx, copy_cfg())
			local ok_reg, reg_err = pcall(b_svc_impl.register, b_svc_impl, { effect = function() end }, "Bad!Name", {
				open = function() end,
			})
			expect.falsy(ok_reg)
			expect.eq(reg_err, "Invalid terminal backend type")

			local ok_busy, busy_err = pcall(function()
				return ops:start({ busy = true, closing = false, eof = false }, "x\r", 100, mare.task.token())
			end)
			expect.falsy(ok_busy)
			expect.eq(busy_err, "Terminal busy, closing or exited")

			expect.eq(
				Config.clean_error(
					"runtime error: plugins/terminals/lua/terminal/operation.lua:74: Terminal busy\nstack traceback:\n\tx"
				),
				"Terminal busy"
			)

			local rendered_err = mare.json.encode(View("terminal_send", { session_id = "s1" }, {
				is_error = true,
				content = "plugins/terminals/init.lua:946: broken pipe\nstack traceback:\n\tfoo.lua:1",
			}, true))
			expect.match(rendered_err, "broken pipe")
			expect.falsy(rendered_err:find("init%.lua:", 1, true))
			expect.falsy(rendered_err:find("stack traceback", 1, true))
		end
	)

	it(
		"denies unknown terminal_send/open targets in tool/before, normalizes cross-field config on apply, exits idle shells promptly on close, and keeps terminal_read errors clean (#99, #100, #115, #116)",
		function()
			local orig_notify = mare.ui and mare.ui.notify
			local orig_log = mare.log
			local orig_which = mare.proc and mare.proc.which
			local orig_spawn = mare.pty and mare.pty.spawn
			local _restore <close> = setmetatable({}, {
				__close = function()
					if mare.ui then
						mare.ui.notify = orig_notify
					end
					mare.log = orig_log
					if mare.proc then
						mare.proc.which = orig_which
					end
					if mare.pty then
						mare.pty.spawn = orig_spawn
					end
				end,
			})

			local ui_warnings, log_warnings = {}, {}
			mare.ui.notify = function(msg, level)
				if level == "warning" then
					ui_warnings[#ui_warnings + 1] = msg
				end
			end
			mare.log = function(level, msg)
				if level == "warn" then
					log_warnings[#log_warnings + 1] = msg
				end
			end
			mare.proc.which = function(n)
				if n == "bash" then
					return "/bin/bash"
				end
				return nil
			end

			local writes, stop_calls = {}, 0
			mare.pty.spawn = function()
				local exited = nil
				local closed_tok = mare.task.token()
				return {
					write = function(_, data)
						writes[#writes + 1] = data
						if data:find("exit\r", 1, true) then
							exited = { code = 0 }
							closed_tok:cancel()
						end
					end,
					read_text = function()
						closed_tok:wait()
						return nil
					end,
					view = function()
						return { prompt_generation = 1, tail = "mare> ", screen = "mare> ", alternate_screen = false }
					end,
					page = function()
						return { text = "mare> ", total_lines = 1, line_begin = 0, line_end = 1, truncated = false }
					end,
					foreground = function()
						return { pgid = 123 }
					end,
					exit_status = function()
						return exited
					end,
					try_wait = function()
						return exited and exited.code or nil
					end,
					stop = function()
						stop_calls = stop_calls + 1
						closed_tok:cancel()
						return { stopped = true, stop_unconfirmed = false }
					end,
					kill = function()
						closed_tok:cancel()
					end,
					pid = function()
						return 123
					end,
				}
			end

			local tools, voters = {}, {}
			local ctx = {
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				context = { section = function() end },
				policy = {
					voter = function(_, ev, fn)
						voters[ev] = voters[ev] or {}
						voters[ev][#voters[ev] + 1] = fn
					end,
				},
				provide = function() end,
				on = function() end,
				effect = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local cfg = copy_cfg()
			cfg.poll_interval_ms = 1000
			cfg.rows = 1000
			cfg.cols = 1000
			cfg.buffer_bytes = 1024
			cfg.read_max_bytes = 2048
			plugin.apply(ctx, cfg)

			-- #100: cross-field violations warn and keep all terminal_* tools registered
			expect.truthy(tools.terminal_list)
			expect.truthy(tools.terminal_open)
			expect.truthy(#log_warnings >= 3)
			expect.truthy(#ui_warnings >= 3)

			-- Speed up polling for the mock open/close sub-assertions below
			cfg.poll_interval_ms = 10
			cfg.handoff_grace_ms = 10
			cfg.prompt_tail_grace_ms = 10

			-- #99: tool/before returns explicit deny instead of nil (unanalyzable ask)
			local voter = voters["tool/before"][1]
			local v_send = voter({ name = "terminal_send", arguments = { session_id = "nope", text = "x" } }, {})
			expect.eq(v_send.decision, "deny")
			expect.truthy(v_send.reason:find("Unknown or expired terminal", 1, true))

			local v_zsh = voter({ name = "terminal_open", arguments = { type = "zsh" } }, { execution_id = "e-zsh" })
			expect.eq(v_zsh.decision, "deny")
			expect.truthy(v_zsh.reason:find("Unknown terminal backend type", 1, true))

			local v_pwsh = voter({ name = "terminal_open", arguments = { type = "pwsh" } }, { execution_id = "e-pwsh" })
			expect.eq(v_pwsh.decision, "deny")
			expect.truthy(v_pwsh.reason:find("Terminal shell executable unavailable", 1, true))

			-- #115 & #116: idle shell close writes exit\r; out-of-range terminal_read count hides internal path
			local open_cmd = tools.terminal_open.command({ cwd = "/tmp" }, { cwd = "/tmp" })
			expect.eq(
				voter(
					{ name = "terminal_open", arguments = { cwd = "/tmp" } },
					{ execution_id = "e-ok", command = open_cmd }
				),
				nil
			)
			local open_res = tools.terminal_open.execute(
				{ cwd = "/tmp" },
				{ cancel = mare.task.token(), execution_id = "e-ok" }
			)
			expect.falsy(open_res.is_error, tostring(open_res.content))
			local sid = open_res.details.session_id

			local read_err = tools.terminal_read.execute(
				{ session_id = sid, count = 20000 },
				{ cancel = mare.task.token() }
			)
			expect.eq(read_err.is_error, true)
			expect.truthy(read_err.content:find("count must be an integer between 1 and", 1, true), read_err.content)
			expect.falsy(read_err.content:find("plugins/terminals", 1, true), read_err.content)

			writes = {}
			local close_res = tools.terminal_close.execute({ session_id = sid }, { cancel = mare.task.token() })
			expect.falsy(close_res.is_error)
			expect.truthy(stop_calls >= 1)
			expect.truthy(#writes >= 1 and writes[1]:find("exit\r", 1, true))
		end
	)

	it(
		"fails closed in prompt_idle_exit during stdin_read / unprompted / missing foreground and normalizes runtime option/changed (#100, #115)",
		function()
			local orig_notify = mare.ui and mare.ui.notify
			local orig_log = mare.log
			local orig_which = mare.proc and mare.proc.which
			local orig_spawn = mare.pty and mare.pty.spawn
			local _restore <close> = setmetatable({}, {
				__close = function()
					if mare.ui then
						mare.ui.notify = orig_notify
					end
					mare.log = orig_log
					if mare.proc then
						mare.proc.which = orig_which
					end
					if mare.pty then
						mare.pty.spawn = orig_spawn
					end
				end,
			})

			local log_warnings = {}
			mare.ui.notify = function() end
			mare.log = function(level, msg)
				if level == "warn" then
					log_warnings[#log_warnings + 1] = msg
				end
			end
			mare.proc.which = function(n)
				if n == "bash" then
					return "/bin/bash"
				end
				return nil
			end

			local pty_state = {}
			mare.pty.spawn = function()
				local tx, rx = mare.task.channel()
				local st = {
					writes = {},
					exited = nil,
					fg = { pgid = 321, input_waiting = false },
					view = { prompt_generation = 1, tail = "mare> ", screen = "mare> ", alternate_screen = false },
					closed_tok = mare.task.token(),
				}
				pty_state[#pty_state + 1] = st
				return {
					write = function(_, data)
						st.writes[#st.writes + 1] = data
						if data:find("exit\r", 1, true) then
							st.exited = { code = 0 }
							st.closed_tok:cancel()
							pcall(tx.close, tx)
						else
							pcall(tx.send, tx, data)
						end
					end,
					read_text = function()
						local ok_r, chunk = pcall(rx.recv, rx)
						if ok_r and chunk then
							return chunk
						end
						return nil
					end,
					view = function()
						return st.view
					end,
					page = function()
						return {
							text = st.view.tail or "",
							total_lines = 1,
							line_begin = 0,
							line_end = 1,
							truncated = false,
						}
					end,
					foreground = function()
						return st.fg
					end,
					exit_status = function()
						return st.exited
					end,
					try_wait = function()
						return st.exited and st.exited.code or nil
					end,
					stop = function()
						st.closed_tok:cancel()
						pcall(tx.close, tx)
						return { stopped = true, stop_unconfirmed = false }
					end,
					kill = function()
						st.closed_tok:cancel()
						pcall(tx.close, tx)
					end,
					pid = function()
						return 321
					end,
				}
			end

			local tools, listeners = {}, {}
			local ctx = {
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				context = { section = function() end },
				policy = { voter = function() end },
				provide = function() end,
				on = function(_, ev, fn)
					listeners[ev] = fn
				end,
				effect = function() end,
				spawn = function(_, fn)
					return mare.task.spawn(fn)
				end,
			}
			local cfg = copy_cfg()
			cfg.poll_interval_ms = 10
			cfg.handoff_grace_ms = 10
			cfg.prompt_tail_grace_ms = 10
			cfg.idle_silence_ms = 20
			plugin.apply(ctx, cfg)

			-- #100: runtime apply = "next_op" mutation followed by option/changed normalizes cross-field invariants
			cfg.poll_interval_ms = 1000
			cfg.buffer_bytes = 1024
			cfg.read_max_bytes = 2048
			listeners["option/changed"]({ name = "plugins.terminals.poll_interval_ms", value = 1000 })
			expect.eq(cfg.handoff_grace_ms, 1000)
			expect.eq(cfg.prompt_tail_grace_ms, 1000)
			expect.eq(cfg.read_max_bytes, 1024)
			expect.truthy(#log_warnings >= 2)
			cfg.poll_interval_ms = 10
			cfg.handoff_grace_ms = 10
			cfg.prompt_tail_grace_ms = 10
			cfg.buffer_bytes = 4 * 1024 * 1024
			cfg.read_max_bytes = 256 * 1024

			-- Case 1: foreground() returns nil before close -> fail-closed, no exit\r written
			local open1 = tools.terminal_open.execute({ cwd = "/tmp" }, { cancel = mare.task.token() })
			expect.falsy(open1.is_error)
			pty_state[1].fg = nil
			tools.terminal_close.execute({ session_id = open1.details.session_id }, { cancel = mare.task.token() })
			expect.eq(#pty_state[1].writes, 0)

			-- Case 2: stdin_read wait (e.g. bash builtin `read ans`) -> must NOT inject exit\r even when fg.pgid == shell_pgid
			local open2 = tools.terminal_open.execute({ cwd = "/tmp" }, { cancel = mare.task.token() })
			expect.falsy(open2.is_error)
			local sid2 = open2.details.session_id
			-- Simulate `read ans` blocking in shell_pgid with prompt_generation unchanged (even if tail matches "mare> ")
			pty_state[2].fg = { pgid = 321, input_waiting = true }
			local send_res = tools.terminal_send.execute(
				{ session_id = sid2, text = "read ans" },
				{ cancel = mare.task.token() }
			)
			expect.falsy(send_res.is_error)
			expect.eq(send_res.details.wait_reason, "stdin_read")
			pty_state[2].writes = {}
			tools.terminal_close.execute({ session_id = sid2 }, { cancel = mare.task.token() })
			expect.eq(#pty_state[2].writes, 0)

			-- Case 3: submit = false partial input -> must NOT inject exit\r
			local open3 = tools.terminal_open.execute({ cwd = "/tmp" }, { cancel = mare.task.token() })
			expect.falsy(open3.is_error)
			local sid3 = open3.details.session_id
			pty_state[3].view =
				{ prompt_generation = 1, tail = "mare> partial", screen = "mare> partial", alternate_screen = false }
			local partial_res = tools.terminal_send.execute(
				{ session_id = sid3, text = "partial", submit = false },
				{ cancel = mare.task.token() }
			)
			expect.falsy(partial_res.is_error)
			pty_state[3].writes = {}
			tools.terminal_close.execute({ session_id = sid3 }, { cancel = mare.task.token() })
			expect.eq(#pty_state[3].writes, 0)
		end
	)

	it("strips sandbox and plugin paths in Config.clean_error and keeps normalized cfg in open/start (#106)", function()
		local Config = require("terminal.config")
		expect.eq(
			Config.clean_error(
				"runtime error: sandbox:1: /repo/plugins/terminals:842: Terminal cwd is not an accessible directory"
			),
			"Terminal cwd is not an accessible directory"
		)
		local dirty = {
			shell_dialect = "bash",
			shell = nil,
			shell_args = {},
			max_sessions = 4,
			enable_run_in_background = true,
			buffer_bytes = 4096,
			read_max_bytes = 8192,
			scrollback_lines = 100,
			rows = 40,
			cols = 160,
			timeout_ms = 1000,
			idle_silence_ms = 100,
			poll_interval_ms = 50,
			stop_grace_ms = 100,
			handoff_grace_ms = 10,
			prompt_tail_grace_ms = 10,
		}
		local warnings = Config.normalize(dirty)
		expect.truthy(#warnings >= 2)
		expect.eq(dirty.read_max_bytes, 4096)
		expect.eq(dirty.handoff_grace_ms, 50)
	end)

	it("keeps background operations running past idle_silence_ms and stdin_read until exit or kill (#149)", function()
		local orig_clock = mare.task.clock
		local orig_sleep = mare.task.sleep
		local fake_clock = 1000
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.task.clock = orig_clock
				mare.task.sleep = orig_sleep
			end,
		})
		mare.task.clock = function()
			return fake_clock
		end
		mare.task.sleep = function(ms, tok)
			if tok and tok:is_cancelled() then
				return
			end
			fake_clock = fake_clock + ms
			orig_sleep(0)
		end

		local ocfg = copy_cfg()
		ocfg.poll_interval_ms = 5
		ocfg.idle_silence_ms = 20
		ocfg.handoff_grace_ms = 5
		ocfg.prompt_tail_grace_ms = 5
		ocfg.timeout_ms = 500
		local op_ctx = {
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}
		local ops = Operation(op_ctx, ocfg, {}, { foreground = true, foreground_signals = true })

		-- 1. Silent background command (e.g. `sleep 30`) with echoed input must NOT settle as inferred_idle (code 0).
		local sleep_gen, sleep_tail = 1, ""
		local sleep_fg = { pgid = 200, input_waiting = false }
		local sleep_rec = {
			busy = false,
			closing = false,
			eof = false,
			shell_pgid = 100,
			last_output = fake_clock,
			buffer = Buffer.new(64 * 1024, 100),
		}
		sleep_rec.pty = {
			view = function()
				return { prompt_generation = sleep_gen, tail = sleep_tail, command_exit_code = 0 }
			end,
			foreground = function()
				return sleep_fg
			end,
			write = function(_, data)
				-- PTY echoes command text, advancing r.buffer.finish past op.initial_cursor.
				sleep_rec.buffer:append(data)
				sleep_rec.last_output = fake_clock
			end,
			signal = function() end,
		}
		local bg_sleep = ops:start(sleep_rec, "sleep 30\r", ocfg.timeout_ms, mare.task.token(), { background = true })
		local mid_sleep = bg_sleep:wait({ timeout_ms = 100 })
		expect.eq(mid_sleep.state, "running")
		expect.eq(mid_sleep.wait_reason, nil)
		expect.eq(mid_sleep.code, nil)
		expect.eq(sleep_rec.busy, true)
		expect.eq(sleep_rec.operation, bg_sleep)

		-- Real command completion (shell prompt returns) settles the background operation cleanly.
		sleep_gen = 2
		sleep_tail = "mare> "
		sleep_fg = { pgid = 100, input_waiting = false }
		local done_sleep = bg_sleep:wait({})
		expect.eq(done_sleep.state, "exited")
		expect.eq(done_sleep.wait_reason, "prompt")
		expect.eq(done_sleep.code, 0)
		expect.eq(sleep_rec.busy, false)

		-- 2. Background command waiting on stdin must NOT settle as stdin_read (code 0).
		local stdin_gen, stdin_tail = 1, ""
		local stdin_fg = { pgid = 201, input_waiting = true }
		local stdin_signals = {}
		local stdin_rec = {
			busy = false,
			closing = false,
			eof = false,
			shell_pgid = 100,
			last_output = fake_clock,
			buffer = Buffer.new(64 * 1024, 100),
		}
		stdin_rec.pty = {
			view = function()
				return { prompt_generation = stdin_gen, tail = stdin_tail }
			end,
			foreground = function()
				return stdin_fg
			end,
			write = function(_, data)
				stdin_rec.buffer:append(data)
				stdin_rec.last_output = fake_clock
			end,
			signal = function(_, sig)
				stdin_signals[#stdin_signals + 1] = sig
				stdin_gen = 2
				stdin_tail = "mare> "
				stdin_fg = { pgid = 100, input_waiting = false }
			end,
		}
		local bg_stdin = ops:start(stdin_rec, "read ans\r", ocfg.timeout_ms, mare.task.token(), { background = true })
		local mid_stdin = bg_stdin:wait({ timeout_ms = 100 })
		expect.eq(mid_stdin.state, "running")
		expect.eq(mid_stdin.wait_reason, nil)
		expect.eq(mid_stdin.code, nil)

		bg_stdin:kill()
		local killed_stdin = bg_stdin:wait({})
		expect.eq(killed_stdin.state, "exited")
		expect.eq(killed_stdin.cancelled, true)
		expect.eq(killed_stdin.code, nil)
		expect.eq(stdin_signals[1], "SIGINT")

		-- 3. Foreground sends still settle via inferred_idle and stdin_read as before.
		local fg_idle_rec = {
			busy = false,
			closing = false,
			eof = false,
			shell_pgid = 100,
			last_output = fake_clock,
			buffer = Buffer.new(64 * 1024, 100),
		}
		fg_idle_rec.pty = {
			view = function()
				return { prompt_generation = 1, tail = "" }
			end,
			foreground = function()
				return { pgid = 202, input_waiting = false }
			end,
			write = function(_, data)
				fg_idle_rec.buffer:append(data)
				fg_idle_rec.last_output = fake_clock
			end,
		}
		local fg_idle = ops:start(fg_idle_rec, "sleep 30\r", ocfg.timeout_ms, mare.task.token())
		local fg_idle_st = fg_idle:wait({})
		expect.eq(fg_idle_st.wait_reason, "inferred_idle")

		local fg_stdin_rec = {
			busy = false,
			closing = false,
			eof = false,
			shell_pgid = 100,
			last_output = fake_clock,
			buffer = Buffer.new(64 * 1024, 100),
		}
		fg_stdin_rec.pty = {
			view = function()
				return { prompt_generation = 1, tail = "" }
			end,
			foreground = function()
				return { pgid = 203, input_waiting = true }
			end,
			write = function(_, data)
				fg_stdin_rec.buffer:append(data)
				fg_stdin_rec.last_output = fake_clock
			end,
		}
		local fg_stdin = ops:start(fg_stdin_rec, "read ans\r", ocfg.timeout_ms, mare.task.token())
		local fg_stdin_st = fg_stdin:wait({})
		expect.eq(fg_stdin_st.wait_reason, "stdin_read")
	end)

	it("reads operation output sequentially with exact dropped byte counts and unread-aware done (#153)", function()
		local orig_clock = mare.task.clock
		local orig_sleep = mare.task.sleep
		local fake_clock = 1000
		local _restore <close> = setmetatable({}, {
			__close = function()
				mare.task.clock = orig_clock
				mare.task.sleep = orig_sleep
			end,
		})
		mare.task.clock = function()
			return fake_clock
		end
		mare.task.sleep = function(ms, tok)
			if tok and tok:is_cancelled() then
				return
			end
			fake_clock = fake_clock + ms
			orig_sleep(0)
		end

		local op_ctx = {
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}

		-- 1. Multi-chunk sequential read (> max_bytes) preserves unread bytes and keeps done=false until drained.
		local cfg1 = copy_cfg()
		cfg1.poll_interval_ms = 5
		cfg1.handoff_grace_ms = 5
		cfg1.prompt_tail_grace_ms = 5
		cfg1.buffer_bytes = 256
		cfg1.read_max_bytes = 64
		local ops1 = Operation(op_ctx, cfg1, {}, { foreground = false, foreground_signals = false })
		local gen1 = 1
		local rec1 = {
			busy = false,
			closing = false,
			eof = false,
			last_output = fake_clock,
			buffer = Buffer.new(256, 100),
			pty = {
				view = function()
					return { prompt_generation = gen1, tail = gen1 == 2 and "mare> " or "" }
				end,
				foreground = function()
					return nil
				end,
				write = function() end,
			},
		}
		local op1 = ops1:start(rec1, "echo seq\r", 200, mare.task.token(), { background = true })
		op1.buffer:append("0123456789abcdef")
		gen1 = 2
		expect.eq(op1:wait({}).state, "exited")
		expect.eq(op1:status().unread, 16)

		local c1 = op1:read({ max_bytes = 5 })
		expect.eq(c1.text, "01234")
		expect.eq(c1.dropped, 0)
		expect.eq(c1.done, false)
		expect.eq(op1:status().unread, 11)

		local c2 = op1:read({ max_bytes = 5 })
		expect.eq(c2.text, "56789")
		expect.eq(c2.dropped, 0)
		expect.eq(c2.done, false)
		expect.eq(op1:status().unread, 6)

		local c3 = op1:read({ max_bytes = 10 })
		expect.eq(c3.text, "abcdef")
		expect.eq(c3.dropped, 0)
		expect.eq(c3.done, true)
		expect.eq(op1:status().unread, 0)

		local c4 = op1:read({ max_bytes = 10 })
		expect.eq(c4.text, "")
		expect.eq(c4.dropped, 0)
		expect.eq(c4.done, true)

		-- 2. Ring buffer overflow reports actual dropped byte count, not boolean-derived 1.
		local cfg2 = copy_cfg()
		cfg2.poll_interval_ms = 5
		cfg2.handoff_grace_ms = 5
		cfg2.prompt_tail_grace_ms = 5
		cfg2.buffer_bytes = 64
		cfg2.read_max_bytes = 16
		local ops2 = Operation(op_ctx, cfg2, {}, { foreground = false, foreground_signals = false })
		local gen2 = 1
		local rec2 = {
			busy = false,
			closing = false,
			eof = false,
			last_output = fake_clock,
			buffer = Buffer.new(64, 100),
			pty = {
				view = function()
					return { prompt_generation = gen2, tail = gen2 == 2 and "mare> " or "" }
				end,
				foreground = function()
					return nil
				end,
				write = function() end,
			},
		}
		local op2 = ops2:start(rec2, "echo overflow\r", 200, mare.task.token(), { background = true })
		-- 26 bytes into a 16-byte operation buffer drops the first 10 bytes ("abcdefghij").
		op2.buffer:append("abcdefghijklmnopqrstuvwxyz")
		local o1 = op2:read({ max_bytes = 6 })
		expect.eq(o1.text, "klmnop")
		expect.eq(o1.dropped, 10)
		expect.eq(o1.done, false)

		gen2 = 2
		expect.eq(op2:wait({}).state, "exited")

		local o2 = op2:read({ max_bytes = 6 })
		expect.eq(o2.text, "qrstuv")
		expect.eq(o2.dropped, 0)
		expect.eq(o2.done, false)

		local o3 = op2:read({ max_bytes = 16 })
		expect.eq(o3.text, "wxyz")
		expect.eq(o3.dropped, 0)
		expect.eq(o3.done, true)
	end)

	it("declares target = 'local' on all terminal tools only when mare.target exists", function()
		local orig_target = (mare --[[@as { target?: table }]]).target
		local _restore <close> = setmetatable({}, {
			__close = function()
				(mare --[[@as { target?: table }]]).target = orig_target
			end,
		})
		local all_tools = {
			"terminal_open",
			"terminal_send",
			"terminal_read",
			"terminal_list",
			"terminal_signal",
			"terminal_close",
		}
		local function register_with(target_val)
			(mare --[[@as { target?: table }]]).target = target_val
			local tools = {}
			plugin.apply({
				tools = {
					register = function(_, name, def)
						tools[name] = def
					end,
				},
				context = { section = function() end },
				on = function() end,
				effect = function(_, setup)
					setup()
				end,
				provide = function() end,
			}, copy_cfg())
			return tools
		end

		local with_target = register_with({})
		for _, name in ipairs(all_tools) do
			expect.eq(with_target[name].target, "local")
		end

		local without_target = register_with(nil)
		for _, name in ipairs(all_tools) do
			expect.eq(rawget(without_target[name], "target"), nil)
		end
	end)
end)
