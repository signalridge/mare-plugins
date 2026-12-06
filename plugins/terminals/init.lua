-- Interactive PTY terminal registry, backend, and yield-aware wait tools.
-- All process, policy and terminal-text enforcement uses public mare.Pty primitives.
return {
	name = "terminals",
	tags = {},
	inject = { "tools", "context", "task", "policy" },
	provide = { "terminals" },
	contracts = {
		terminals = {
			doc = "Interactive PTY terminal backend registry and session inspector.",
			errors = {
				unknown_terminal = { doc = "no live or unconfirmed terminal exists with the given session_id" },
				invalid_signal = { doc = "signal is not allowed or cannot target the terminal shell process group" },
				signal_unsupported = { doc = "foreground process group signalling is unavailable on this platform" },
			},
			methods = {
				register = {
					doc = "Register a named terminal backend implementation for the caller's lifetime.",
					expose = "lua",
					scope = "host",
					registration = true,
					params = {
						type = "object",
						properties = {
							name = { type = "string", description = "Unique backend name." },
							bootstrap = {
								type = "string",
								description = "Optional shell bootstrap snippet.",
							},
							shell = {
								type = "string",
								enum = { "bash", "powershell", "pwsh" },
								description = "Optional shell dialect for permission analysis.",
							},
						},
						required = { "name" },
						additionalProperties = false,
					},
					order = { "name", "..." },
					callbacks = {
						open = "fun(options: table, cancel?: any): any",
					},
				},
				list = {
					doc = "List registered terminal backend names.",
					expose = "both",
					access = "peer",
					scope = "host",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = { type = "array", items = { type = "string" } },
				},
				snapshot = {
					doc = "Return a detached read-only snapshot of live and unconfirmed PTY terminal sessions.",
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
						additionalProperties = false,
						required = { "sessions", "backends", "max_sessions", "foreground_signals" },
						properties = {
							sessions = { type = "array", items = { type = "object" } },
							backends = { type = "array", items = { type = "string" } },
							max_sessions = { type = "integer" },
							foreground_signals = { type = "boolean" },
							truncated = { type = "boolean" },
						},
					},
				},
				inspect = {
					doc = "Read a bounded page of retained output and viewport state for an active PTY session.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {
							terminal_id = { type = "string" },
							offset = { type = { "integer", "null" } },
							count = { type = { "integer", "null" } },
						},
						required = { "terminal_id" },
						additionalProperties = false,
					},
					order = { "terminal_id", "offset", "count" },
					result = { type = "object" },
					errors = { "unknown_terminal" },
				},
				signal = {
					doc = "Send an allowed signal to the verified foreground process group of an owned terminal.",
					expose = "both",
					access = "primary",
					scope = "session",
					params = {
						type = "object",
						properties = {
							terminal_id = { type = "string" },
							signal = { type = "string", enum = { "SIGINT", "SIGTERM", "SIGKILL", "SIGTSTP", "SIGHUP" } },
						},
						required = { "terminal_id", "signal" },
						additionalProperties = false,
					},
					order = { "terminal_id", "signal" },
					result = {
						type = "object",
						additionalProperties = false,
						required = { "session_id", "signal", "delivered" },
						properties = {
							session_id = { type = "string" },
							signal = { type = "string" },
							target_pgid = { type = { "integer", "null" } },
							delivered = { type = "boolean" },
						},
					},
					errors = { "unknown_terminal", "invalid_signal", "signal_unsupported" },
				},
			},
		},
	},
	config_schema = {
		max_sessions = {
			type = "integer",
			default = 4,
			min = 1,
			max = 16,
			desc = "Maximum concurrent PTY sessions.",
			apply = "live",
		},
		buffer_bytes = {
			type = "integer",
			default = 4 * 1024 * 1024,
			min = 1024,
			max = 16 * 1024 * 1024,
			unit = "bytes",
			desc = "Maximum retained output buffer size per terminal session in bytes.",
			apply = "next_op",
		},
		scrollback_lines = {
			type = "integer",
			default = 10000,
			min = 1,
			max = 100000,
			unit = "lines",
			desc = "Maximum retained scrollback lines per terminal session.",
			apply = "next_op",
		},
		read_max_bytes = {
			type = "integer",
			default = 256 * 1024,
			min = 1,
			max = 4 * 1024 * 1024,
			unit = "bytes",
			desc = "Maximum bytes returned by a single terminal read (must be <= buffer_bytes).",
			apply = "next_op",
		},
		rows = {
			type = "integer",
			default = 40,
			min = 1,
			max = 1000,
			unit = "rows",
			desc = "Default terminal viewport rows (rows * cols must be <= 200000).",
			apply = "next_op",
		},
		cols = {
			type = "integer",
			default = 160,
			min = 1,
			max = 1000,
			unit = "cols",
			desc = "Default terminal viewport columns (rows * cols must be <= 200000).",
			apply = "next_op",
		},
		shell = {
			type = "string",
			default = nil,
			nullable = true,
			desc = "Optional explicit shell executable path or name.",
			apply = "next_op",
		},
		shell_dialect = {
			type = "enum",
			choices = { "bash", "pwsh" },
			default = "bash",
			desc = "Shell dialect used for default argument selection.",
			apply = "next_op",
		},
		shell_args = {
			type = "list",
			items = { type = "string", desc = "Shell launch argument." },
			default = {},
			desc = "Extra arguments passed when launching the shell.",
			apply = "next_op",
		},
		enable_run_in_background = {
			type = "boolean",
			default = true,
			desc = "Allow terminal sessions to continue running in the background. Runtime writes (including same-value writes) reload terminals, closing open terminals, attempting to stop their processes, and invalidating existing session_ids; writes commit to config immediately, while the running instance keeps its previously applied value across busy/pre-switch reload failures until a retry reload succeeds.",
			apply = "reload",
		},
		timeout_ms = {
			type = "integer",
			default = 30000,
			min = 1,
			max = 30000,
			unit = "ms",
			desc = "Default wait timeout in milliseconds for terminal operations.",
			apply = "next_op",
		},
		idle_silence_ms = {
			type = "integer",
			default = 1000,
			min = 1,
			max = 30000,
			unit = "ms",
			desc = "Idle silence threshold in milliseconds before returning output.",
			apply = "next_op",
		},
		handoff_grace_ms = {
			type = "integer",
			default = 500,
			min = 0,
			max = 30000,
			unit = "ms",
			desc = "Grace period in milliseconds when handing off a running terminal (0 or >= poll_interval_ms).",
			apply = "next_op",
		},
		prompt_tail_grace_ms = {
			type = "integer",
			default = 1000,
			min = 0,
			max = 30000,
			unit = "ms",
			desc = "Grace period in milliseconds waiting for prompt tail output (0 or >= poll_interval_ms).",
			apply = "next_op",
		},
		poll_interval_ms = {
			type = "integer",
			default = 50,
			min = 1,
			max = 1000,
			unit = "ms",
			desc = "Polling interval in milliseconds for PTY output checks (non-zero handoff_grace_ms and prompt_tail_grace_ms must be >= poll_interval_ms).",
			apply = "next_op",
		},
		stop_grace_ms = {
			type = "integer",
			default = 3000,
			min = 0,
			max = 30000,
			unit = "ms",
			desc = "Grace period in milliseconds before force-stopping a terminal process.",
			apply = "next_op",
		},
	},
	apply = function(ctx, raw_cfg)
		assert(mare.pty and type(mare.pty.capabilities) == "function", "terminal requires public bounded PTY support")
		local caps = mare.pty.capabilities()
		assert(
			caps.streaming_text and caps.terminal_view and caps.policy_fence and caps.max_write_bytes >= 16384,
			"terminal requires safe PTY text and policy fencing"
		)
		local Config = require("terminal.config")
		local function normalize_cfg(target)
			local ok_norm, warnings = pcall(Config.normalize, target)
			if not ok_norm then
				target = table.copy(target)
				warnings = Config.normalize(target)
			end
			for _, warning in ipairs(warnings) do
				mare.log("warn", warning)
				if mare.mode ~= "child" and mare.ui and type(mare.ui.notify) == "function" then
					pcall(mare.ui.notify, warning, "warning")
				end
			end
			Config.validate(target)
			return target
		end
		local cfg = normalize_cfg(raw_cfg)
		if type(ctx.on) == "function" then
			ctx:on("option/changed", function(ev)
				local name = type(ev) == "table" and ev.name or nil
				if type(name) ~= "string" or name == "plugins.terminals" or name:sub(1, 18) == "plugins.terminals." then
					normalize_cfg(cfg)
				end
			end)
		end
		-- Freeze for this plugin instance so schema and execute() stay aligned even if a runtime
		-- write commits a new cfg value while a reload fails (takes effect once reload succeeds).
		local allow_run_in_background = cfg.enable_run_in_background == true
		-- Follow optional jobs before registry so jobs_of() stays readable during registry's LIFO dispose.
		local jobs_of = require("mare_lib").follow(ctx, "jobs")
		local backends = require("terminal.backends")(ctx, cfg)
		local registry = require("terminal.registry")(ctx, cfg, backends, normalize_cfg)
		local lib = require("mare_lib")
		local PANEL_MAX_PAYLOAD_BYTES = 512 * 1024
		local PANEL_MAX_INSPECT_BYTES = 256 * 1024
		local PANEL_MAX_SCREEN_BYTES = 32 * 1024
		local function encoded_size(val)
			local ok_enc, encoded = pcall(mare.json.encode_strict, val)
			if ok_enc and type(encoded) == "string" then
				return #encoded
			end
			return PANEL_MAX_PAYLOAD_BYTES + 1
		end
		local function clip_utf8(s, max_bytes, keep)
			if type(s) ~= "string" then
				return s, false
			end
			if max_bytes <= 0 then
				return "", #s > 0
			end
			if #s <= max_bytes then
				return s, false
			end
			local mode = keep or "tail"
			if mode == "tail" then
				local idx = #s - max_bytes + 1
				if idx < 1 then
					idx = 1
				end
				while idx <= #s do
					local b = string.byte(s, idx)
					if not b or b < 0x80 or b >= 0xC0 then
						break
					end
					idx = idx + 1
				end
				return s:sub(idx), true
			end
			if type(lib.truncate_utf8) == "function" then
				return lib.truncate_utf8(s, { max_bytes = max_bytes, keep = "head" })
			end
			local cut = max_bytes
			while cut > 0 do
				local b = string.byte(s, cut + 1)
				if not b or b < 0x80 or b >= 0xC0 then
					break
				end
				cut = cut - 1
			end
			return s:sub(1, cut), true
		end
		local function count_lines(s)
			if type(s) ~= "string" or #s == 0 then
				return 0
			end
			local n = 1
			for _ in s:gmatch("\n") do
				n = n + 1
			end
			if s:sub(-1) == "\n" then
				n = n - 1
			end
			return n
		end
		local function clip_tail_lines(s, max_bytes)
			if type(s) ~= "string" then
				return s, false
			end
			if max_bytes <= 0 then
				return "", #s > 0
			end
			if #s <= max_bytes then
				return s, false
			end
			local tail = clip_utf8(s, max_bytes, "tail")
			local start_idx = #s - #tail + 1
			if start_idx > 1 and string.byte(s, start_idx - 1) ~= 10 then
				local nl = tail:find("\n", 1, true)
				if nl and nl < #tail then
					tail = tail:sub(nl + 1)
				end
			end
			return tail, true
		end
		backends.bind_session({
			snapshot = function()
				local sessions = registry:list(PANEL_MAX_SCREEN_BYTES)
				local payload = {
					sessions = sessions,
					backends = backends.names(),
					max_sessions = cfg.max_sessions,
					foreground_signals = caps.foreground_signals == true,
				}
				if encoded_size(payload) > PANEL_MAX_PAYLOAD_BYTES and #sessions > 0 then
					local per_cap = math.max(1024, math.floor((PANEL_MAX_PAYLOAD_BYTES - 16384) / #sessions))
					for _, s in ipairs(sessions) do
						if type(s.screen) == "string" and #s.screen > per_cap then
							s.screen = clip_utf8(s.screen, per_cap, "tail")
							s.view_truncated = true
						end
					end
					if encoded_size(payload) > PANEL_MAX_PAYLOAD_BYTES then
						for _, s in ipairs(sessions) do
							if type(s.screen) == "string" and #s.screen > 0 then
								s.screen = ""
								s.view_truncated = true
							end
						end
					end
				end
				if encoded_size(payload) > PANEL_MAX_PAYLOAD_BYTES then
					payload.truncated = true
					for _, s in ipairs(sessions) do
						if type(s.cleanup_error) == "string" and #s.cleanup_error > 256 then
							s.cleanup_error = clip_utf8(s.cleanup_error, 256, "head")
							s.view_truncated = true
						end
						if type(s.name) == "string" and #s.name > 256 then
							s.name = clip_utf8(s.name, 256, "head")
							s.view_truncated = true
						end
					end
					if encoded_size(payload) > PANEL_MAX_PAYLOAD_BYTES then
						local clipped_backends = mare.json.array({})
						for _, b in ipairs(payload.backends or {}) do
							if #clipped_backends >= 64 then
								break
							end
							clipped_backends[#clipped_backends + 1] = clip_utf8(tostring(b), 64, "head")
						end
						payload.backends = clipped_backends
						local base_bytes = encoded_size({
							sessions = mare.json.array({}),
							backends = payload.backends,
							max_sessions = payload.max_sessions,
							foreground_signals = payload.foreground_signals,
							truncated = true,
						})
						if base_bytes > PANEL_MAX_PAYLOAD_BYTES - 1024 then
							payload.backends = mare.json.array({})
							base_bytes = encoded_size({
								sessions = mare.json.array({}),
								backends = payload.backends,
								max_sessions = payload.max_sessions,
								foreground_signals = payload.foreground_signals,
								truncated = true,
							})
						end
						local kept_sessions = mare.json.array({})
						local used_bytes = base_bytes
						for _, s in ipairs(sessions) do
							local c = encoded_size(s) + 1
							if used_bytes + c <= PANEL_MAX_PAYLOAD_BYTES then
								kept_sessions[#kept_sessions + 1] = s
								used_bytes = used_bytes + c
							else
								break
							end
						end
						payload.sessions = kept_sessions
						if encoded_size(payload) > PANEL_MAX_PAYLOAD_BYTES then
							payload.sessions = mare.json.array({})
						end
					end
				end
				return payload
			end,
			inspect = function(session_id, offset, count)
				local ok_get, r = pcall(registry.get, registry, session_id)
				if not ok_get or not r then
					lib.fail("terminals.unknown_terminal", tostring(r or "Unknown or expired terminal"))
				end
				local off = offset == nil and 0
					or math.max(0, math.min(cfg.scrollback_lines, math.floor(tonumber(offset) or 0)))
				local cnt = count == nil and 200
					or math.max(1, math.min(cfg.scrollback_lines, math.floor(tonumber(count) or 200)))
				local page = r.pty:page({
					offset = off,
					count = cnt,
					max_bytes = math.min(cfg.read_max_bytes, PANEL_MAX_INSPECT_BYTES),
				})
				local snap = registry:snapshot(r, PANEL_MAX_SCREEN_BYTES)
				page.session_id = r.id
				page.status = snap.status
				page.screen = snap.screen
				page.view_truncated = snap.view_truncated
				page.alternate_screen = snap.alternate_screen
				page.command_exit_code = snap.command_exit_code
				page.read_error = r.read_error
				local total = encoded_size(page)
				if total > PANEL_MAX_PAYLOAD_BYTES then
					local line_base = tonumber(page.line_begin) or off
					page.line_begin = line_base
					if type(page.read_error) == "string" and #page.read_error > 1024 then
						page.read_error = clip_utf8(page.read_error, 1024, "head")
					end
					if type(page.screen) == "string" and #page.screen > 8192 then
						page.screen = clip_utf8(page.screen, 8192, "tail")
						page.view_truncated = true
					end
					if
						encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES
						and type(page.text) == "string"
						and #page.text > 0
					then
						local saved_text = page.text
						page.text = ""
						page.truncated = true
						page.line_end = line_base
						local overhead = encoded_size(page)
						if overhead >= PANEL_MAX_PAYLOAD_BYTES - 1024 then
							page.screen = ""
							page.view_truncated = true
							if type(page.read_error) == "string" and #page.read_error > 128 then
								page.read_error = clip_utf8(page.read_error, 128, "head")
							end
							overhead = encoded_size(page)
						end
						local budget = math.max(0, PANEL_MAX_PAYLOAD_BYTES - overhead - 128)
						local target_bytes = math.min(#saved_text, budget)
						page.text = clip_tail_lines(saved_text, target_bytes)
						page.line_end = line_base + count_lines(page.text)
						local tries = 0
						while encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES and target_bytes > 0 and tries < 16 do
							tries = tries + 1
							target_bytes = math.floor(target_bytes / 2)
							page.text = clip_tail_lines(saved_text, target_bytes)
							page.line_end = line_base + count_lines(page.text)
						end
					end
					if encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES then
						page.screen = ""
						page.view_truncated = true
						if type(page.read_error) == "string" then
							page.read_error = clip_utf8(page.read_error, 128, "head")
						end
						if encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES then
							page.read_error = nil
						end
						if encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES then
							page.text = ""
							page.truncated = true
							page.line_end = line_base
						end
					end
				end
				return page
			end,
			signal = function(session_id, sig)
				local ok_get, r = pcall(registry.get, registry, session_id)
				if not ok_get or not r then
					lib.fail("terminals.unknown_terminal", tostring(r or "Unknown or expired terminal"))
				end
				if r.closing or r.eof then
					lib.fail("terminals.invalid_signal", "Terminal closing or exited")
				end
				if not caps.foreground_signals then
					lib.fail(
						"terminals.signal_unsupported",
						"PTY_SIGNAL_UNSUPPORTED: foreground signalling unavailable"
					)
				end
				local allowed = {
					SIGINT = true,
					SIGTERM = true,
					SIGKILL = true,
					SIGTSTP = true,
					SIGHUP = true,
				}
				if not allowed[sig] then
					lib.fail("terminals.invalid_signal", "Unsupported terminal signal: " .. tostring(sig))
				end
				local foreground = r.pty:foreground()
				if sig == "SIGKILL" and foreground and foreground.pgid == r.shell_pgid then
					lib.fail("terminals.invalid_signal", "Refusing SIGKILL on terminal shell; use terminal_close")
				end
				local ok_sig, pgid_or_err = pcall(r.pty.signal, r.pty, sig, { protected_pgid = r.shell_pgid })
				if not ok_sig then
					lib.fail("terminals.invalid_signal", tostring(pgid_or_err))
				end
				return {
					session_id = r.id,
					signal = sig,
					target_pgid = pgid_or_err,
					delivered = true,
				}
			end,
		})
		local operations = require("terminal.operation")(ctx, cfg, registry, caps, normalize_cfg)
		local track = require("terminal.jobs")(ctx, jobs_of)
		local function has_tool(name)
			if type(ctx.tools.get) ~= "function" then
				return false
			end
			local ok, def = pcall(ctx.tools.get, ctx.tools, name)
			return ok and def ~= nil
		end
		local function one_shot_guidance()
			local has_bash, has_pwsh = has_tool("bash"), has_tool("powershell")
			if cfg.shell_dialect == "pwsh" and has_pwsh then
				return "Use powershell for one-shot commands."
			elseif has_bash then
				return "Use bash for one-shot commands."
			elseif has_pwsh then
				return "Use powershell for one-shot commands."
			end
			return "Use a one-shot shell tool when available for non-interactive commands."
		end
		ctx.context:section({
			name = "terminal:guidance",
			order = 850,
			interpolate = false,
			text = function()
				return "Use terminal tools only when state must persist across calls or a program needs interactive input (REPLs, read scripts, question-and-answer CLIs). "
					.. one_shot_guidance()
					.. " Keep the terminal session_id and close the terminal when finished. A wait timeout returns control; it does not mean the command ended."
			end,
		})
		local function result(value)
			return { content = mare.json.encode(value), details = value, is_error = value.stop_unconfirmed or nil }
		end
		local function integer(value, default, min, max, name)
			if value == nil then
				return default
			end
			if math.type(value) ~= "integer" or value < min or value > max then
				error(string.format("%s must be an integer between %d and %d", name or "Integer argument", min, max), 0)
			end
			return value
		end
		local function ready(r, token)
			local deadline = mare.task.clock() + cfg.timeout_ms
			while true do
				if token:is_cancelled() then
					error("Terminal creation cancelled", 0)
				end
				if r.backend and r.backend.active == false then
					error("Terminal backend was removed during creation", 0)
				end
				if r.eof then
					error(r.read_error or "Terminal exited before startup readiness", 0)
				end
				local view, foreground = r.pty:view({ screen = false }), r.pty:foreground()
				if
					view.prompt_generation > 0
					and Config.has_prompt_tail(r.pty, view, cfg.cols)
					and mare.task.clock() - r.last_output >= cfg.poll_interval_ms
					and (foreground or not caps.foreground)
				then
					r.shell_pgid = foreground and foreground.pgid
					r.idle_at_prompt = true
					r.last_wait_reason = "prompt"
					r.pending_prompt_generation = nil
					return "prompt"
				end
				if mare.task.clock() >= deadline then
					error("Terminal startup readiness timeout", 0)
				end
				mare.task.sleep(cfg.poll_interval_ms, token)
			end
		end

		local function resolve_open_cwd(raw_cwd, base_cwd)
			local base = (type(base_cwd) == "string" and base_cwd ~= "") and base_cwd or mare.cwd
			if raw_cwd == nil or raw_cwd == "" or raw_cwd == "." then
				return mare.fs.resolve(base)
			end
			local raw = raw_cwd
			local is_win = mare and mare.os == "windows"
			local is_abs = raw:sub(1, 1) == "/"
				or (is_win and (raw:match("^%a:[/\\]") ~= nil or raw:match("^[/\\][/\\][^/\\]+[/\\][^/\\]+") ~= nil))
			if not is_abs then
				local trimmed_base = is_win and base:gsub("[/\\]+$", "") or base:gsub("/+$", "")
				raw = trimmed_base .. "/" .. raw
			end
			return mare.fs.resolve(raw)
		end
		local function register(name, description, properties, required, effect, execute, extra)
			-- the schema follows the config only (reloaded via apply = "reload" on change):
			-- jobs is followed and may come up after apply, so its availability is checked
			-- when a call asks for run_in_background
			if not allow_run_in_background then
				properties.run_in_background = nil
			end
			local def = {
				description = description,
				side_effect = effect,
				idempotent = effect == "read",
				summary = function(args)
					return name .. "(" .. (args.name or args.session_id or "") .. ")"
				end,
				render = function(args, value, expanded)
					return require("terminal.view")(name, args, value, expanded)
				end,
				timeout_ms = 60000,
				parameters = {
					type = "object",
					additionalProperties = false,
					properties = properties,
					required = mare.json.array(required),
				},
				execute = function(args, tool)
					local ok, value = pcall(execute, args, tool)
					if ok then
						return result(value)
					end
					if type(value) == "table" and value.cancelled then
						return {
							content = require("terminal.config").clean_error(value.message),
							is_error = true,
							cancelled = true,
						}
					end
					return {
						content = require("terminal.config").clean_error(value),
						is_error = true,
						cancelled = tool and tool.cancel and tool.cancel:is_cancelled() or nil,
					}
				end,
			}
			for k, v in pairs(extra or {}) do
				def[k] = v
			end
			ctx.tools:register(name, def)
		end
		local function abort_error(msg)
			error({ message = msg, cancelled = true }, 0)
		end
		local function backend_shell(backend)
			return backend and backend.shell or nil
		end
		local direct_by_args = setmetatable({}, { __mode = "k" })
		local bound_by_exec, bound_order, policy_bound = {}, {}, false
		local function clear_bound_exec()
			bound_by_exec, bound_order = {}, {}
		end
		local function bind_exec(exec_id, entry)
			if bound_by_exec[exec_id] == nil then
				bound_order[#bound_order + 1] = exec_id
				if #bound_order > 256 then
					local oldest = table.remove(bound_order, 1)
					bound_by_exec[oldest] = nil
				end
			end
			bound_by_exec[exec_id] = entry
		end
		local function take_exec_binding(exec_id)
			local entry = bound_by_exec[exec_id]
			bound_by_exec[exec_id] = nil
			if entry ~= nil then
				for i = #bound_order, 1, -1 do
					if bound_order[i] == exec_id then
						table.remove(bound_order, i)
						break
					end
				end
			end
			return entry
		end
		local function resolve_execution_id(tool)
			return (type(tool) == "table" and tool.execution_id) or nil
		end
		if type(ctx.policy) == "table" and type(ctx.policy.voter) == "function" then
			policy_bound = true
			ctx.policy:voter("tool/before", function(call, info)
				local tool_name = (type(call) == "table" and call.name) or (type(info) == "table" and info.tool) or nil
				local call_args = type(call) == "table" and call.arguments or nil
				if tool_name == "terminal_send" then
					local sid = type(call_args) == "table" and call_args.session_id or nil
					local ok_get, r = pcall(registry.get, registry, sid)
					if not ok_get or not r then
						return { decision = "deny", reason = Config.clean_error(r or "Unknown or expired terminal") }
					end
					return
				end
				if tool_name ~= "terminal_open" then
					return
				end
				if type(call_args) == "table" then
					direct_by_args[call_args] = nil
				end
				local exec_id = (type(info) == "table" and info.execution_id)
					or (type(call) == "table" and call.execution_id)
					or nil
				if type(exec_id) ~= "string" or exec_id == "" then
					return { decision = "deny", reason = "Missing execution_id for terminal_open" }
				end
				local backend = backends.find(type(call_args) == "table" and call_args.type or nil)
				if info and info.command ~= nil then
					if
						type(info.command) ~= "table"
						or type(info.command.argv) ~= "table"
						or #info.command.argv == 0
						or not backend
						or type(backend.launch) ~= "function"
					then
						return {
							decision = "deny",
							reason = "Terminal launch configuration changed after permission analysis",
						}
					end
					local ok, launch = pcall(backend.launch)
					if not ok or type(launch) ~= "table" or not Config.same_argv(launch.argv, info.command.argv) then
						return {
							decision = "deny",
							reason = "Terminal launch configuration changed after permission analysis",
						}
					end
					bind_exec(exec_id, {
						backend = backend,
						argv = table.copy(info.command.argv),
					})
					return
				end
				if not backend then
					return {
						decision = "deny",
						reason = "Unknown terminal backend type",
					}
				end
				if type(backend.launch) == "function" then
					local ok, launch_or_err = pcall(backend.launch)
					if ok then
						return {
							decision = "deny",
							reason = "Terminal launch configuration changed after permission analysis",
						}
					end
					return {
						decision = "deny",
						reason = Config.clean_error(launch_or_err),
					}
				end
				bind_exec(exec_id, {
					backend = backend,
					argv = nil,
					expect_launch_error = false,
				})
			end)
		end
		if type(ctx.on) == "function" then
			ctx:on("session/changed", clear_bound_exec)
			ctx:on("app/shutdown", clear_bound_exec)
		end
		local function verify_launch_snapshot(prior, backend)
			if type(backend.launch) == "function" then
				assert(
					not prior.expect_launch_error and prior.argv and prior.backend == backend,
					"Terminal launch configuration changed after permission analysis"
				)
				local launch = backend.launch()
				assert(
					Config.same_argv(launch.argv, prior.argv),
					"Terminal launch configuration changed after permission analysis"
				)
				return { backend = prior.backend, argv = prior.argv }
			end
			assert(
				prior.backend == backend and prior.argv == nil and not prior.expect_launch_error,
				"Terminal backend changed after permission analysis"
			)
			return { backend = prior.backend }
		end
		local id = { type = "string", description = "Owned live terminal session_id from terminal_open/list" }
		register(
			"terminal_open",
			"Open a persistent interactive shell PTY (defaults to the configured shell_dialect; select another registered backend via `type`) for REPLs or multi-step input. Use a one-shot shell tool when available for non-interactive commands. Returns an owned session_id; keep it and close when finished. Returns only after the controlled shell prompt is observed; startup failures close the new terminal.",
			{
				name = { type = "string" },
				cwd = { type = "string" },
				type = {
					type = "string",
					description = "Registered terminal backend type; defaults to configured shell dialect",
				},
			},
			{},
			"external",
			function(args, tool)
				local name = args.name and args.name:match("^%s*(.-)%s*$")
				Config.ensure(not name or (#name > 0 and #name <= 64), "Terminal name must contain 1..64 bytes")
				local cwd = resolve_open_cwd(args.cwd, tool.cwd or mare.cwd)
				local st = mare.fs.stat(cwd)
				Config.ensure(st and st.kind == "dir", "Terminal cwd is not an accessible directory")
				local exec_id = resolve_execution_id(tool)
				local entry = exec_id ~= nil and take_exec_binding(exec_id) or nil
				local prior = direct_by_args[args]
				direct_by_args[args] = nil
				if exec_id ~= nil then
					Config.ensure(policy_bound and entry ~= nil, "Missing permission launch binding for terminal_open")
				end
				local backend = backends.get(args.type)
				local expected_launch
				if entry ~= nil then
					expected_launch = verify_launch_snapshot(entry, backend)
				elseif prior ~= nil then
					expected_launch = verify_launch_snapshot(prior, backend)
				elseif type(backend.launch) == "function" then
					expected_launch = { backend = backend, argv = backend.launch().argv }
				end
				local r = registry:open(name, cwd, tool, args.type, expected_launch)
				local ok, reason = pcall(ready, r, tool.cancel)
				if not ok then
					registry:close(r)
					if tool.cancel:is_cancelled() then
						abort_error(reason)
					end
					error(reason, 0)
				end
				local snapshot = registry:snapshot(r)
				snapshot.output, snapshot.cursor, snapshot.truncated = r.buffer:delta(0, cfg.read_max_bytes)
				snapshot.wait_reason = reason
				return snapshot
			end,
			{
				command_tool = true,
				command = function(args)
					local backend = backends.find(type(args) == "table" and args.type or nil)
					if not backend or type(backend.launch) ~= "function" then
						if type(args) == "table" then
							direct_by_args[args] = { backend = backend, argv = nil }
						end
						return nil
					end
					local ok, launch = pcall(backend.launch)
					if not ok or type(launch) ~= "table" or type(launch.argv) ~= "table" or #launch.argv == 0 then
						if type(args) == "table" then
							direct_by_args[args] = { backend = backend, argv = nil, expect_launch_error = true }
						end
						return nil
					end
					local argv_copy = table.copy(launch.argv)
					if type(args) == "table" then
						direct_by_args[args] = { backend = backend, argv = argv_copy }
					end
					return { argv = table.copy(argv_copy) }
				end,
			}
		)
		register(
			"terminal_send",
			"Send UTF-8 text to an owned interactive terminal; submit appends Enter. Waits for at most wait_ms, then returns output and current shell status. wait_elapsed does not mean the command ended. Cancellation interrupts the foreground operation and preserves shell state. Background mode creates an independent send job for job_output/job_kill.",
			{
				session_id = id,
				text = { type = "string" },
				submit = { type = "boolean" },
				wait_ms = { type = "integer" },
				run_in_background = { type = "boolean" },
			},
			{ "session_id", "text" },
			"external",
			function(args, tool)
				local r = registry:get(args.session_id)
				Config.ensure(utf8.len(args.text), "Terminal input must be valid UTF-8")
				local text = args.text .. (args.submit ~= false and "\r" or "")
				Config.ensure(
					#text <= 16384 and not text:find("\0", 1, true),
					"Terminal input must be at most 16384 bytes and contain no NUL"
				)
				local ms = integer(args.wait_ms, cfg.timeout_ms, 0, cfg.timeout_ms, "wait_ms")
				if args.run_in_background then
					Config.ensure(allow_run_in_background, "Background send is disabled by enable_run_in_background")
					Config.ensure(jobs_of(), "Background send requires the jobs service")
				end
				if tool.cancel:is_cancelled() then
					abort_error("Terminal send cancelled before write")
				end
				local bg = args.run_in_background == true
				local job
				local op =
					operations:start(r, text, bg and cfg.timeout_ms or ms, bg and mare.task.token() or tool.cancel, {
						background = bg,
						before_write = bg and function(started_op)
							job = track(r, started_op)
							r.job = job
						end or nil,
					})
				if not bg then
					op:wait({
						timeout_ms = ms,
						cancel = tool.cancel,
						update = tool.update and function()
							local partial = registry:snapshot(r)
							partial.output, partial.cursor, partial.truncated =
								r.buffer:delta(op.initial_cursor, cfg.read_max_bytes)
							partial.wait_reason = op.reason or "running"
							tool.update(result(partial))
						end,
					})
				end
				if op.error then
					error(op.error, 0)
				end
				if op.cancelled then
					if not op.done then
						abort_error(
							"Terminal send cancelled; interrupt delivered, foreground still draining and terminal busy"
						)
					end
					if op.stop_unconfirmed then
						abort_error("Terminal send cancelled: foreground stop_unconfirmed; shell retained")
					end
					abort_error("Terminal send cancelled; foreground settled and shell retained")
				end
				local snapshot = registry:snapshot(r)
				snapshot.output, snapshot.cursor, snapshot.truncated =
					r.buffer:delta(op.initial_cursor, cfg.read_max_bytes)
				snapshot.wait_reason = job and "background" or (op.reason or "wait_elapsed")
				snapshot.job_id = job and (job.job_id or job.id)
				return snapshot
			end,
			{
				command_tool = true,
				command = function(args)
					local sid = type(args) == "table" and args.session_id or nil
					local ok, r = pcall(registry.get, registry, sid)
					local shell = ok and backend_shell(r and r.backend) or nil
					if not shell then
						return nil
					end
					return { shell = shell, arg = "text" }
				end,
			}
		)
		register(
			"terminal_read",
			"Read a bounded page of retained terminal output without sending input. offset counts backward from newest retained lines; old output may have been dropped. This snapshot does not wait for or assert command completion.",
			{
				session_id = id,
				offset = { type = "integer" },
				count = { type = "integer" },
			},
			{ "session_id" },
			"read",
			function(args)
				local r = registry:get(args.session_id)
				local page = r.pty:page({
					offset = integer(args.offset, 0, 0, cfg.scrollback_lines, "offset"),
					count = integer(args.count, 500, 1, cfg.scrollback_lines, "count"),
					max_bytes = cfg.read_max_bytes,
				})
				local snapshot = registry:snapshot(r)
				page.session_id, page.status = r.id, snapshot.status
				page.screen, page.alternate_screen = snapshot.screen, snapshot.alternate_screen
				page.command_exit_code = snapshot.command_exit_code
				if r.read_error then
					error(r.read_error, 0)
				end
				return page
			end
		)
		register(
			"terminal_list",
			"List this agent's terminal sessions and shell status. Exited shells are distinct from commands still running inside live shells; close unused sessions.",
			{},
			{},
			"read",
			function()
				return { sessions = registry:list() }
			end
		)
		register(
			"terminal_signal",
			"Send an allowed signal to the verified foreground process group of an owned terminal. Shell-targeted SIGKILL is rejected; use terminal_close to discard shell state. Delivery does not imply command completion.",
			{
				session_id = id,
				signal = { type = "string", enum = { "SIGINT", "SIGTERM", "SIGKILL", "SIGTSTP", "SIGHUP" } },
			},
			{ "session_id", "signal" },
			"external",
			function(args, tool)
				local r = registry:get(args.session_id)
				Config.ensure(not r.closing and not r.eof, "Terminal closing or exited")
				Config.ensure(caps.foreground_signals, "PTY_SIGNAL_UNSUPPORTED: foreground signalling unavailable")
				if tool.cancel:is_cancelled() then
					abort_error("Terminal signal cancelled before delivery")
				end
				local foreground = r.pty:foreground()
				Config.ensure(
					args.signal ~= "SIGKILL" or not foreground or foreground.pgid ~= r.shell_pgid,
					"Refusing SIGKILL on terminal shell; use terminal_close"
				)
				local pgid = r.pty:signal(args.signal, { protected_pgid = r.shell_pgid })
				return { session_id = r.id, signal = args.signal, target_pgid = pgid, delivered = true }
			end
		)
		register(
			"terminal_close",
			"Close an owned terminal and stop its whole process tree. Reports confirmed stopped or stop_unconfirmed; shell state is discarded. Close terminals when finished, before changing permission mode.",
			{ session_id = id },
			{ "session_id" },
			"external",
			function(args)
				if registry:closed(args.session_id) then
					return {
						session_id = args.session_id,
						stopped = true,
						stop_unconfirmed = false,
						already_closed = true,
					}
				end
				local r = registry:get_for_close(args.session_id)
				local stopped = registry:close(r)
				stopped.session_id = args.session_id
				return stopped
			end
		)
	end,
}
