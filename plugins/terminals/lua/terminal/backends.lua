-- Backend registrations belong to the registering public context, matching other mare services.
local Config = require("terminal.config")

return function(ctx, cfg)
	---@type fun(entry: table)
	local cleanup = function(_entry) end
	local entries, disposing = {}, false
	local session_handlers = nil
	local service = {}
	local function normalize_shell(shell)
		if shell == nil then
			return nil
		end
		Config.ensure(
			shell == "bash" or shell == "powershell" or shell == "pwsh",
			"Terminal backend shell must be bash, powershell, or pwsh"
		)
		return shell == "pwsh" and "powershell" or shell
	end
	function service:register(caller, name, backend)
		Config.ensure(not disposing, "Terminal service is disposing")
		Config.ensure(type(name) == "string" and name:match("^[a-z][a-z0-9_-]*$"), "Invalid terminal backend type")
		Config.ensure(type(backend) == "table" and type(backend.open) == "function", "Terminal backend requires open")
		Config.ensure(not entries[name], "Terminal backend type already registered")
		Config.ensure(
			backend.bootstrap == nil or type(backend.bootstrap) == "string",
			"Terminal backend bootstrap must be a string"
		)
		local shell = normalize_shell(backend.shell)
		local entry = {
			name = name,
			open = backend.open,
			bootstrap = backend.bootstrap,
			shell = shell,
			active = true,
			removed = mare.task.token(),
		}
		entries[name] = entry
		local function remove()
			if entries[name] == entry then
				entries[name] = nil
				entry.active = false
				entry.removed:cancel()
				cleanup(entry)
			end
		end
		caller:effect(function()
			return remove
		end)
		return remove
	end
	function service:list()
		local names = {}
		for name in pairs(entries) do
			names[#names + 1] = name
		end
		table.sort(names)
		return mare.json.array(names)
	end
	function service:snapshot()
		if not (session_handlers and type(session_handlers.snapshot) == "function") then
			error("Terminal session registry unavailable", 0)
		end
		return session_handlers.snapshot()
	end
	function service:inspect(_, session_id, offset, count)
		if not (session_handlers and type(session_handlers.inspect) == "function") then
			error("Terminal session registry unavailable", 0)
		end
		return session_handlers.inspect(session_id, offset, count)
	end
	function service:signal(_, session_id, sig)
		if not (session_handlers and type(session_handlers.signal) == "function") then
			error("Terminal session registry unavailable", 0)
		end
		return session_handlers.signal(session_id, sig)
	end
	local function native_launch(dialect)
		local effective = table.copy(cfg)
		effective.shell_dialect = dialect
		if dialect ~= cfg.shell_dialect then
			effective.shell, effective.shell_args = nil, {}
		end
		local cmd, args = Config.shell(effective)
		local argv = { cmd }
		for _, arg in ipairs(args or {}) do
			argv[#argv + 1] = arg
		end
		return { cmd = cmd, args = args or {}, argv = argv }
	end
	local function native(dialect)
		return {
			shell = dialect == "pwsh" and "powershell" or "bash",
			launch = function()
				return native_launch(dialect)
			end,
			open = function(opts)
				local spec = native_launch(dialect)
				if opts.cmd ~= nil then
					local actual = { opts.cmd }
					for _, arg in ipairs(opts.args or {}) do
						actual[#actual + 1] = arg
					end
					assert(Config.same_argv(spec.argv, actual), "Terminal launch configuration changed before spawn")
				else
					opts.cmd, opts.args = spec.cmd, spec.args
				end
				return mare.pty.spawn(opts)
			end,
			bootstrap = dialect == "pwsh"
					and "[Console]::InputEncoding = [Text.UTF8Encoding]::new(); [Console]::OutputEncoding = [Text.UTF8Encoding]::new(); function global:prompt { $code = if ($?) { 0 } elseif ($LASTEXITCODE -is [int]) { $LASTEXITCODE } else { 1 }; [Console]::Write([char]27 + ']133;D;' + $code + [char]7); 'mare> ' }\r"
				or nil,
		}
	end
	local function register_native(dialect)
		local spec = native(dialect)
		service:register(ctx, dialect, spec)
		entries[dialect].launch = spec.launch
	end
	register_native("bash")
	register_native("pwsh")
	ctx:effect(function()
		return function()
			disposing = true
		end
	end)
	require("mare_lib").service(ctx, "terminals", service)
	return {
		find = function(name)
			return entries[name or cfg.shell_dialect]
		end,
		get = function(name)
			return Config.ensure(entries[name or cfg.shell_dialect], "Unknown terminal backend type")
		end,
		on_remove = function(fn)
			cleanup = fn
		end,
		names = function()
			return service:list()
		end,
		bind_session = function(handlers)
			session_handlers = handlers
		end,
	}
end
