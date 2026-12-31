-- Limits are validated before any process starts; shell backends select explicit argv.
local M = {}

function M.clean_error(err)
	local lib = require("mare_lib")
	local text = type(lib.clean_error) == "function" and lib.clean_error(err)
		or ((type(err) == "table" and type(err.message) == "string") and err.message or tostring(err or ""))
	while true do
		local prev = text
		while text:sub(1, 15) == "runtime error: " do
			text = text:sub(16)
		end
		text = text:gsub("\r?\nstack traceback:.*$", "")
		text = text:gsub("^%s*stack traceback:.*$", "")
		local stripped = text:gsub('^%s*%[string "[^"]*"%]:%d+:%s*', "")
		if stripped == text then
			stripped = text:gsub("^%s*sandbox:%d*:?%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?%a:[^:\r\n]-%.lua:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?[^:\r\n]-%.lua:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?%a:[^:\r\n]-:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?[/\\][^:\r\n]-:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?[^:\r\n]-plugins/[^:\r\n]-:%d+:%s*", "")
		end
		if type(lib.clean_error) == "function" then
			stripped = lib.clean_error(stripped)
		end
		text = stripped:match("^%s*(.-)%s*$") or ""
		if text == prev or text == "" then
			break
		end
	end
	return text
end

function M.ensure(cond, msg)
	if not cond then
		error(msg or "assertion failed", 0)
	end
	return cond
end

function M.normalize(cfg)
	local warnings = {}
	if cfg.rows * cfg.cols > 200000 then
		warnings[#warnings + 1] = string.format(
			"terminals: rows*cols (%d*%d=%d) exceeds 200000 cell budget; falling back to 40x160",
			cfg.rows,
			cfg.cols,
			cfg.rows * cfg.cols
		)
		cfg.rows = 40
		cfg.cols = 160
	end
	if cfg.read_max_bytes > cfg.buffer_bytes then
		local clamped = math.min(cfg.buffer_bytes, 256 * 1024)
		warnings[#warnings + 1] = string.format(
			"terminals: read_max_bytes (%d) exceeds buffer_bytes (%d); clamping read_max_bytes to %d",
			cfg.read_max_bytes,
			cfg.buffer_bytes,
			clamped
		)
		cfg.read_max_bytes = clamped
	end
	if cfg.handoff_grace_ms ~= 0 and cfg.handoff_grace_ms < cfg.poll_interval_ms then
		warnings[#warnings + 1] = string.format(
			"terminals: handoff_grace_ms (%d) must be 0 or >= poll_interval_ms (%d); adjusting handoff_grace_ms to %d",
			cfg.handoff_grace_ms,
			cfg.poll_interval_ms,
			cfg.poll_interval_ms
		)
		cfg.handoff_grace_ms = cfg.poll_interval_ms
	end
	if cfg.prompt_tail_grace_ms ~= 0 and cfg.prompt_tail_grace_ms < cfg.poll_interval_ms then
		warnings[#warnings + 1] = string.format(
			"terminals: prompt_tail_grace_ms (%d) must be 0 or >= poll_interval_ms (%d); adjusting prompt_tail_grace_ms to %d",
			cfg.prompt_tail_grace_ms,
			cfg.poll_interval_ms,
			cfg.poll_interval_ms
		)
		cfg.prompt_tail_grace_ms = cfg.poll_interval_ms
	end
	local count = 0
	local valid_args = type(cfg.shell_args) == "table"
	if valid_args then
		for i, arg in pairs(cfg.shell_args) do
			count = count + 1
			if
				math.type(i) ~= "integer"
				or i < 1
				or i > #cfg.shell_args
				or type(arg) ~= "string"
				or arg:find("\0", 1, true) ~= nil
			then
				valid_args = false
				break
			end
		end
		if count ~= #cfg.shell_args then
			valid_args = false
		end
	end
	if not valid_args then
		warnings[#warnings + 1] = "terminals: invalid shell_args; falling back to {}"
		cfg.shell_args = {}
	end
	if
		cfg.shell ~= nil and (type(cfg.shell) ~= "string" or cfg.shell == "" or cfg.shell:find("\0", 1, true) ~= nil)
	then
		warnings[#warnings + 1] = "terminals: invalid shell option; falling back to default shell"
		cfg.shell = nil
	end
	return warnings
end

function M.validate(cfg)
	assert(cfg.rows * cfg.cols <= 200000, "Terminal viewport exceeds cell budget")
	assert(cfg.read_max_bytes <= cfg.buffer_bytes, "read_max_bytes exceeds retained buffer")
	assert(
		cfg.handoff_grace_ms == 0 or cfg.handoff_grace_ms >= cfg.poll_interval_ms,
		"Invalid terminal.handoff_grace_ms"
	)
	assert(
		cfg.prompt_tail_grace_ms == 0 or cfg.prompt_tail_grace_ms >= cfg.poll_interval_ms,
		"Invalid terminal.prompt_tail_grace_ms"
	)
	local count = 0
	for i, arg in pairs(cfg.shell_args) do
		count = count + 1
		assert(
			math.type(i) == "integer"
				and i >= 1
				and i <= #cfg.shell_args
				and type(arg) == "string"
				and not arg:find("\0", 1, true),
			"Invalid terminal shell_args"
		)
	end
	assert(count == #cfg.shell_args, "terminal shell_args must be a dense array")
	assert(cfg.shell == nil or (cfg.shell ~= "" and not cfg.shell:find("\0", 1, true)), "Invalid terminal shell")
end
local function stat_file(candidate)
	local ok, st = pcall(mare.fs.stat, candidate)
	if ok and st then
		return candidate
	end
	return nil
end

local function resolve_windows_bash()
	local ok, sh = pcall(mare.proc.shell)
	if ok and type(sh) == "table" and sh.kind == "bash" and sh.path then
		return sh.path
	end
	for _, env_name in ipairs({ "ProgramFiles", "ProgramFiles(x86)" }) do
		local root = mare.env(env_name)
		if type(root) == "string" and root ~= "" then
			local candidate = root:gsub("[/\\]+$", "") .. "\\Git\\bin\\bash.exe"
			if stat_file(candidate) then
				return candidate
			end
		end
	end
	return mare.proc.which("bash.exe") or mare.proc.which("bash")
end

local function resolve_windows_pwsh()
	local path = mare.proc.which("pwsh") or mare.proc.which("pwsh.exe")
	if path then
		return path
	end
	for _, env_name in ipairs({ "ProgramFiles", "ProgramFiles(x86)" }) do
		local root = mare.env(env_name)
		if type(root) == "string" and root ~= "" then
			local candidate = root:gsub("[/\\]+$", "") .. "\\PowerShell\\7\\pwsh.exe"
			if stat_file(candidate) then
				return candidate
			end
		end
	end
	path = mare.proc.which("powershell.exe") or mare.proc.which("powershell")
	if path then
		return path
	end
	local sysroot = mare.env("SystemRoot")
	if type(sysroot) == "string" and sysroot ~= "" then
		local candidate = sysroot:gsub("[/\\]+$", "") .. "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
		if stat_file(candidate) then
			return candidate
		end
	end
	return nil
end

local function resolve_shell_path(cfg)
	if cfg.shell then
		if not cfg.shell:find("[/\\]") then
			return mare.proc.which(cfg.shell) or cfg.shell
		end
		return cfg.shell
	end
	if cfg.shell_dialect == "pwsh" then
		if mare.os == "windows" then
			return resolve_windows_pwsh()
		end
		return mare.proc.which("pwsh")
	end
	if mare.os == "windows" then
		return resolve_windows_bash()
	end
	return mare.proc.which("bash")
end

function M.same_argv(a, b)
	if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i] ~= b[i] then
			return false
		end
	end
	return true
end

local NON_BASH_SHELLS = {
	sh = true,
	dash = true,
	ash = true,
	busybox = true,
	ksh = true,
	mksh = true,
	pdksh = true,
	zsh = true,
	fish = true,
	csh = true,
	tcsh = true,
}

function M.is_bash_executable(path)
	if type(path) ~= "string" or path == "" then
		return true
	end
	local base = (path:match("([^/\\]+)$") or path):lower():gsub("%.exe$", "")
	return not NON_BASH_SHELLS[base]
end

function M.has_prompt_tail(pty, view, cols)
	if type(view) == "table" and type(view.tail) == "string" and view.tail:sub(-6) == "mare> " then
		return true
	end
	if type(cols) == "number" and cols < 9 and pty and type(pty.page) == "function" then
		local ok_page, page = pcall(pty.page, pty, { offset = 0, count = 8, max_bytes = 256 })
		if ok_page and type(page) == "table" and type(page.text) == "string" then
			return page.text:gsub("\r?\n", ""):sub(-6) == "mare> "
		end
	end
	return false
end

function M.shell(cfg)
	local path = resolve_shell_path(cfg)
	assert(path, "Terminal shell executable unavailable")
	local args = {}
	for i, arg in ipairs(cfg.shell_args) do
		args[i] = arg
	end
	if #args == 0 then
		if cfg.shell_dialect == "pwsh" then
			args = { "-NoLogo", "-NoProfile" }
		elseif M.is_bash_executable(path) then
			if type(cfg.cols) == "number" and cfg.cols < 9 then
				-- TERM=dumb forces GNU Readline horizontal-scroll-mode, truncating PS1 at cols 2..8.
				args = { "--noprofile", "--norc", "--noediting", "-i" }
			else
				args = { "--noprofile", "--norc", "-i" }
			end
		else
			args = { "-i" }
		end
	end
	return path, args
end

-- Set target = "local" only on mare versions with mare.target (older releases reject unknown tool fields).
function M.local_tool(def)
	local target_ns = (mare --[[@as { target?: table }]]).target
	if type(target_ns) == "table" then
		(def --[[@as { target?: string }]]).target = "local"
	end
	return def
end

return M
