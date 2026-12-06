local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local expect = mare.test.expect

local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()
local Config = support.load_lua("plugins/terminals/lua/terminal/config.lua")

describe("terminal.config", function()
	local base_cfg
	local cfg

	before_each(function()
		base_cfg = base_cfg or support.default_config(support.load_lua("plugins/terminals/init.lua"))
		cfg = support.copy_table(base_cfg)
	end)

	it("validates default config and resolves bash argv via mare.proc.which", function()
		Config.validate(cfg)
		local expected_bash = mare.proc.which("bash")
		if mare.os == "windows" then
			local ok, shell, args = pcall(Config.shell, cfg)
			if ok then
				expect.truthy(shell:lower():match("bash%.exe$") ~= nil)
				expect.eq(args, { "--noprofile", "--norc", "-i" })
			else
				expect.truthy(tostring(shell):find("Terminal shell executable unavailable", 1, true) ~= nil)
			end
		elseif expected_bash then
			local shell, args = Config.shell(cfg)
			expect.eq(shell, expected_bash)
			expect.eq(args, { "--noprofile", "--norc", "-i" })
		else
			expect.error(function()
				Config.shell(cfg)
			end, "Terminal shell executable unavailable")
		end
	end)

	it("selects pwsh default args and clones shell_args", function()
		cfg.shell_dialect = "pwsh"
		cfg.shell = "/configured/pwsh"
		local shell, args = Config.shell(cfg)
		expect.eq(shell, "/configured/pwsh")
		expect.eq(args, { "-NoLogo", "-NoProfile" })

		cfg.shell = "/configured/bash"
		cfg.shell_args = { "--custom" }
		shell, args = Config.shell(cfg)
		expect.eq(shell, "/configured/bash")
		expect.eq(args, { "--custom" })
		args[1] = "changed"
		expect.eq(cfg.shell_args[1], "--custom")
	end)

	it("rejects invalid budgets and sparse shell_args", function()
		cfg.buffer_bytes = 2048
		cfg.read_max_bytes = 2049
		expect.error(function()
			Config.validate(cfg)
		end, "read_max_bytes exceeds retained buffer")

		cfg.read_max_bytes = 1024
		cfg.shell_args = { [1] = "a", [3] = "b" }
		expect.error(function()
			Config.validate(cfg)
		end, "Invalid terminal shell_args")
	end)

	it(
		"normalizes cross-field limits with warnings, omits bash-only flags for /bin/sh, and strips raw paths (#100, #116)",
		function()
			cfg.poll_interval_ms = 1000
			cfg.rows = 1000
			cfg.cols = 1000
			cfg.buffer_bytes = 1024
			cfg.read_max_bytes = 2048
			local warnings = Config.normalize(cfg)
			expect.eq(#warnings, 3)
			Config.validate(cfg)
			expect.eq(cfg.rows, 40)
			expect.eq(cfg.cols, 160)
			expect.eq(cfg.read_max_bytes, 1024)
			expect.eq(cfg.handoff_grace_ms, 1000)

			cfg = support.copy_table(base_cfg)
			cfg.shell = "/bin/sh"
			local sh_path, sh_args = Config.shell(cfg)
			expect.eq(sh_path, "/bin/sh")
			expect.eq(sh_args, { "-i" })

			-- #116: narrow cols < 9 disables Readline line editing for bash under TERM=dumb (non-bash keeps -i)
			cfg.cols = 5
			sh_path, sh_args = Config.shell(cfg)
			expect.eq(sh_path, "/bin/sh")
			expect.eq(sh_args, { "-i" })

			cfg.shell = "/bin/bash"
			for _, narrow in ipairs({ 1, 5, 6, 8 }) do
				cfg.cols = narrow
				local bpath, bargs = Config.shell(cfg)
				expect.eq(bpath, "/bin/bash")
				expect.eq(bargs, { "--noprofile", "--norc", "--noediting", "-i" })
			end
			cfg.cols = 9
			local _, normal_args = Config.shell(cfg)
			expect.eq(normal_args, { "--noprofile", "--norc", "-i" })

			expect.eq(
				Config.clean_error("/home/u/plugins/terminals:606: count must be an integer"),
				"count must be an integer"
			)
			expect.eq(
				Config.has_prompt_tail({
					page = function()
						return { text = "m\na\nr\ne\n>\n " }
					end,
				}, { tail = " " }, 1),
				true
			)
		end
	)
end)
