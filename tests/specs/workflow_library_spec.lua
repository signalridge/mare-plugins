local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local wf_plugin = support.load_plugin("workflow", {
	"workflow.config",
	"workflow.schema",
	"workflow.events",
	"workflow.records",
	"workflow.canon",
	"workflow.replay",
	"workflow.resume",
	"workflow.notice",
	"workflow.vm",
	"workflow.projection",
	"workflow.summary",
	"workflow.policy",
	"workflow.runner",
	"workflow.child_tools",
	"workflow.members",
	"workflow.agent_spawn",
	"workflow.background",
	"workflow.pause",
	"workflow.library",
	"workflow.engine",
	"workflow.commands",
})

local config = require("workflow.config")
local library_mod = require("workflow.library")
local engine_mod = require("workflow.engine")
local commands_mod = require("workflow.commands")
local records = require("workflow.records")
local call_label = require("workflow.policy").call_label

local function new_session()
	local S = { stored = {} }
	function S.info()
		return { session_id = "s-lib", session_epoch = "e-1", ephemeral = false, readonly = false }
	end
	function S.identity()
		return "owner:s-lib:e-1"
	end
	function S.add_record(_, kind, data)
		S.stored[#S.stored + 1] = { kind = kind, data = mare.json.clone(data) }
		return { durable = true }
	end
	function S.list_records(_, kind)
		return { data = S.of(kind) }
	end
	function S.of(kind)
		local out = {}
		for _, r in ipairs(S.stored) do
			if r.kind == kind then
				out[#out + 1] = mare.json.clone(r.data)
			end
		end
		return out
	end
	function S.drop(kind)
		for i = #S.stored, 1, -1 do
			if S.stored[i].kind == kind then
				table.remove(S.stored, i)
			end
		end
	end
	return S
end

local function make_temp_layout()
	local base = mare.fs.resolve((mare.env.get("TMPDIR") or "/tmp") .. "/mare-wf-lib-" .. mare.crypto.random_hex(6))
	local dirs = {
		base = base,
		config = base .. "/config",
		project = base .. "/project",
		pkg = base .. "/pkg",
	}
	mare.fs.mkdir(dirs.config .. "/workflows")
	mare.fs.mkdir(dirs.project .. "/.mare/workflows")
	mare.fs.mkdir(dirs.pkg .. "/workflows")
	return dirs
end

local function write_wf(dir, name, meta, body, eq)
	eq = eq or "="
	local encoded = type(meta) == "string" and meta or mare.json.encode(meta)
	local content = "--["
		.. eq
		.. "[workflow\n"
		.. encoded
		.. "\n]"
		.. eq
		.. "]\n"
		.. (body or "return { ok = true }\n")
	local path = dir .. "/" .. name .. ".lua"
	assert(mare.fs.write(path, content, { atomic = true }))
	return path
end

local function new_process(session, library, reply)
	local cfg = config.normalize(support.default_config(wf_plugin))
	local P = { prompts = {}, specs = {}, jobs = {} }
	local ctx = {
		emit = function() end,
		spawn = function(_, fn)
			return mare.task.spawn(fn)
		end,
	}
	local jobs = {
		track = function(_, spec)
			P.jobs[#P.jobs + 1] = spec
			return { job_id = "job-" .. #P.jobs }
		end,
	}
	P.engine = engine_mod.new({
		ctx = ctx,
		get_cfg = function()
			return cfg
		end,
		svc = { session = session, jobs = jobs },
		library = library,
		runner = function(spec)
			P.prompts[#P.prompts + 1] = spec.prompt
			P.specs[#P.specs + 1] = spec
			local out = reply and reply(spec) or ("re:" .. spec.prompt)
			if type(out) == "string" then
				return { ok = true, status = "completed", text = out }
			end
			return out
		end,
	})
	return P
end

describe("workflow library", function()
	local orig_config, orig_project, orig_trusted, orig_plugins_dirs, orig_no_user_plugins, orig_notify, orig_select, orig_cwd, orig_state_read
	local dirs

	before_each(function()
		orig_config = mare.paths.config
		orig_project = mare.project
		orig_trusted = mare.trusted
		orig_plugins_dirs = mare.plugins.dirs
		orig_no_user_plugins = mare.no_user_plugins
		orig_notify = mare.ui.notify
		orig_select = mare.ui.select
		orig_cwd = mare.cwd
		orig_state_read = mare.state.read

		dirs = make_temp_layout()
		mare.paths.config = dirs.config
		mare.project = { root = dirs.project, start = dirs.project, ignored = {}, rejected = {} }
		mare.trusted = false
		mare.no_user_plugins = false
		mare.plugins.dirs = function()
			return { { name = "test-pkg", dir = dirs.pkg } }
		end
		mare.cwd = dirs.project
		mare.ui.notify = function() end
		mare.state.read = function()
			return { workflow_enabled = true }
		end
	end)

	after_each(function()
		mare.paths.config = orig_config
		mare.project = orig_project
		mare.trusted = orig_trusted
		mare.plugins.dirs = orig_plugins_dirs
		mare.no_user_plugins = orig_no_user_plugins
		mare.ui.notify = orig_notify
		mare.ui.select = orig_select
		mare.cwd = orig_cwd
		mare.state.read = orig_state_read
		pcall(mare.fs.remove, dirs.base, true)
	end)

	it("hides project scripts until trust/changed fires", function()
		write_wf(
			dirs.project .. "/.mare/workflows",
			"local-check",
			{ name = "local-check", description = "Check project locally" },
			'return { out = agent("check") }\n'
		)
		local handlers, sections, services, tools = {}, {}, {}, {}
		local ctx_invalidated = 0
		wf_plugin.apply({
			tools = {
				register = function(_, name, def)
					tools[name] = def
				end,
				touch = function() end,
			},
			commands = { register = function() end },
			context = {
				section = function(_, def)
					sections[def.name] = def
				end,
				invalidate = function()
					ctx_invalidated = ctx_invalidated + 1
				end,
			},
			ui = { register_entry_renderer = function() end },
			session = new_session(),
			emit = function() end,
			on = function(_, name, fn)
				handlers[name] = fn
			end,
			provide = function(_, name, svc)
				services[name] = svc
			end,
			spawn = function(_, fn)
				return mare.task.spawn(fn)
			end,
		}, support.default_config(wf_plugin))

		expect.eq(#services.workflows:list_saved(), 0)
		expect.falsy((sections["workflow:guidance"].text() or ""):find("local-check", 1, true))
		local refused = tools.workflow.execute({ name = "local-check" }, {})
		expect.truthy(refused.is_error)
		local qualified_refused = tools.workflow.execute({ name = "project:local-check" }, {})
		expect.truthy(qualified_refused.is_error)
		expect.match(qualified_refused.content, "untrusted")

		mare.trusted = true
		handlers["trust/changed"]({ trusted = true })
		expect.truthy(ctx_invalidated >= 1)
		local listed = services.workflows:list_saved()
		expect.eq(#listed, 1)
		expect.eq(listed[1].name, "local-check")
		expect.eq(listed[1].scope, "project")
		expect.truthy((sections["workflow:guidance"].text() or ""):find("local-check", 1, true))
	end)

	it("runs a saved workflow by name with the same result and records source", function()
		mare.trusted = true
		local body = 'local r = agent("inspect " .. args.target)\nreturn { result = r }\n'
		local meta = { name = "pr-review", description = "Review target", when_to_use = "before merge" }
		local path = write_wf(dirs.config .. "/workflows", "pr-review", meta, body)
		local full_script = mare.fs.read(path)
		local lib = library_mod.new()

		local s_inline = new_session()
		local p_inline = new_process(s_inline, lib)
		local r_inline = p_inline.engine.run({ meta = meta, script = full_script, args = { target = "a.lua" } })
		expect.falsy(r_inline.is_error, r_inline.content)

		local s_saved = new_session()
		local p_saved = new_process(s_saved, lib)
		local r_saved = p_saved.engine.run({ name = "pr-review", args = { target = "a.lua" } })
		expect.falsy(r_saved.is_error, r_saved.content)
		expect.eq(r_saved.details.result, r_inline.details.result)
		expect.eq(p_saved.prompts, p_inline.prompts)
		expect.eq(s_saved.of("workflow/run-start")[1].source, { kind = "saved", name = "pr-review", scope = "user" })
		expect.eq(s_inline.of("workflow/run-start")[1].source, { kind = "inline" })
		expect.eq(call_label({ name = "pr-review" }), "pr-review")

		-- Argument matrix checks
		expect.truthy(p_saved.engine.run({ name = "pr-review", meta = meta }).is_error)
		expect.truthy(p_saved.engine.run({ name = "pr-review", script = "return 1" }).is_error)
		expect.truthy(p_saved.engine.run({ name = "pr-review", resume = "wf-1" }).is_error)
		expect.truthy(p_saved.engine.run({ script = "return 1", meta = meta, resume = "wf-1" }).is_error)
		expect.truthy(p_saved.engine.run({}).is_error)
		expect.truthy(p_saved.engine.run({ name = "pr-review", args = mare.json.array({ 1 }) }).is_error)
	end)

	it("orders user over project over package and supports scope qualifiers", function()
		mare.trusted = true
		write_wf(
			dirs.config .. "/workflows",
			"shared",
			{ name = "shared", description = "from user" },
			'return "user"\n'
		)
		write_wf(
			dirs.project .. "/.mare/workflows",
			"shared",
			{ name = "shared", description = "from project" },
			'return "project"\n'
		)
		write_wf(dirs.pkg .. "/workflows", "shared", { name = "shared", description = "from pkg" }, 'return "pkg"\n')

		local lib = library_mod.new()
		local listed = lib.list_saved()
		expect.eq(#listed, 3)
		expect.eq({ listed[1].scope, listed[1].shadowed }, { "user", nil })
		expect.eq({ listed[2].scope, listed[2].shadowed }, { "project", true })
		expect.eq({ listed[3].scope, listed[3].shadowed }, { "package", true })

		local p = new_process(new_session(), lib)
		expect.eq(p.engine.run({ name = "shared" }).details.result, "user")
		expect.eq(p.engine.run({ name = "project:shared" }).details.result, "project")
		expect.eq(p.engine.run({ name = "package:shared" }).details.result, "pkg")
		expect.eq(p.engine.run({ name = "user:shared" }).details.result, "user")
	end)

	it("reports invalid headers and mismatched names without falling through", function()
		mare.trusted = true
		write_wf(
			dirs.config .. "/workflows",
			"bad-stem",
			{ name = "other-name", description = "wrong stem" },
			'return "user"\n'
		)
		write_wf(
			dirs.project .. "/.mare/workflows",
			"bad-stem",
			{ name = "bad-stem", description = "valid project" },
			'return "project"\n'
		)
		write_wf(
			dirs.config .. "/workflows",
			"dup-key",
			'{"name":"dup-key","name":"dup-key","description":"dup"}',
			'return "dup"\n'
		)
		local lib = library_mod.new()
		local p = new_process(new_session(), lib)
		local r1 = p.engine.run({ name = "bad-stem" })
		expect.truthy(r1.is_error)
		expect.match(r1.content, "does not match")
		expect.eq(p.engine.run({ name = "project:bad-stem" }).details.result, "project")
		local r2 = p.engine.run({ name = "dup-key" })
		expect.truthy(r2.is_error)
		expect.match(r2.content, "invalid")
	end)

	it("parses long-bracket headers whose JSON contains closing brackets", function()
		local meta = { name = "brackets", description = "has ]] inside", when_to_use = "also ]=] inside" }
		write_wf(dirs.config .. "/workflows", "brackets", meta, 'return "ok"\n', "==")
		local lib = library_mod.new()
		local p = new_process(new_session(), lib)
		local res = p.engine.run({ name = "brackets" })
		expect.falsy(res.is_error, res.content)
		expect.eq(res.details.result, "ok")
		expect.eq(lib.list_saved()[1].when_to_use, "also ]=] inside")
	end)

	it("discovers newly added files on the next prompt and caps guidance at 20", function()
		local lib = library_mod.new()
		expect.eq(lib.guidance_text(), nil)
		for i = 1, 22 do
			local name = ("wf-%02d"):format(i)
			write_wf(dirs.config .. "/workflows", name, { name = name, description = "desc " .. i })
		end
		local text = lib.guidance_text()
		expect.truthy(text)
		expect.truthy(text:find("wf-01", 1, true), text)
		expect.truthy(text:find("wf-20", 1, true), text)
		expect.falsy(text:find("wf-21", 1, true), text)
		expect.truthy(text:find("and 2 more", 1, true), text)
	end)

	it("resumes a saved workflow run from its snapshot after the file is deleted", function()
		local path = write_wf(
			dirs.config .. "/workflows",
			"snap-test",
			{ name = "snap-test", description = "Snapshot survives deletion" },
			'local a = agent("one")\nreturn { a = a, b = agent("two") }\n'
		)
		local session = new_session()
		local lib = library_mod.new()
		local p1 = new_process(session, lib, function(spec)
			return spec.prompt == "two" and { ok = false, status = "failed", error = "boom" } or "first-val"
		end)
		p1.engine.run({ name = "snap-test" })
		local run_id = session.of("workflow/run-start")[1].run_id
		session.drop("workflow/run-end")
		session.drop("workflow/run-result")
		mare.fs.remove(path)
		expect.eq(records.reconstruct(session)[1].source, { kind = "saved", name = "snap-test", scope = "user" })

		local p2 = new_process(session, lib, function(spec)
			return "second-val:" .. spec.prompt
		end)
		local res = p2.engine.run({ resume = run_id })
		expect.falsy(res.is_error, res.content)
		expect.eq(p2.prompts, { "two" })
		expect.eq(res.details.result, { a = "first-val", b = "second-val:two" })
	end)

	it("runs /workflow list and /workflow run with plan-mode refusal and live origin", function()
		write_wf(
			dirs.config .. "/workflows",
			"echo-job",
			{ name = "echo-job", description = "Echo args" },
			'return { v = args.v, res = agent("hi") }\n'
		)
		local lib = library_mod.new()
		local session = new_session()
		local p = new_process(session, lib)
		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local plan_active = true
		local cmd = commands_mod.new({
			svc = {
				session = session,
				jobs = {
					track = function(_, spec)
						p.jobs[#p.jobs + 1] = spec
						return { job_id = "job-1" }
					end,
				},
			},
			engine = p.engine,
			summary = {
				list = function()
					return {}
				end,
			},
			library = lib,
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
			plan_mode_of = function()
				return {
					state = function()
						return { active = plan_active, pending = false }
					end,
				}
			end,
		})

		cmd.run("run echo-job")
		expect.match(notices[#notices].msg, "plan mode")
		expect.eq(#p.jobs, 0)

		plan_active = false
		cmd.run("run echo-job [1,2]")
		expect.match(notices[#notices].msg, "JSON object")
		expect.eq(#p.jobs, 0)

		mare.ui.select = nil
		cmd.run("list")
		expect.truthy(notices[#notices].msg:find("echo-job", 1, true), notices[#notices].msg)

		cmd.run('run echo-job {"v":42}')
		expect.eq(#p.jobs, 1)
		local run_notice = notices[#notices].msg
		expect.match(run_notice, "^Started echo%-job in the background %(wf%-%x+%)%. Check /workflow status%.$")
		expect.falsy(run_notice:find("job_output", 1, true), run_notice)
		p.jobs[1].handle:wait({ timeout_ms = 5000 })
		expect.eq(p.prompts, { "hi" })
		expect.eq(session.of("workflow/run-start")[1].source, { kind = "saved", name = "echo-job", scope = "user" })

		cmd.run("run missing-wf")
		local missing_notice = notices[#notices].msg
		expect.eq(missing_notice, "No saved workflow named missing-wf. Run /workflow list to see available workflows.")
		expect.falsy(missing_notice:find("Error: workflow run failed:", 1, true), missing_notice)
	end)

	it("saves a run, strips any existing header, chooses a safe bracket level, and enforces --force", function()
		local session = new_session()
		local lib = library_mod.new()
		local p = new_process(session, lib)
		local notices = {}
		mare.ui.notify = function(msg, level)
			notices[#notices + 1] = { msg = msg, level = level }
		end
		local changed = 0
		local cmd = commands_mod.new({
			svc = { session = session },
			engine = p.engine,
			summary = {
				list = function()
					return {}
				end,
			},
			library = lib,
			get_enabled = function()
				return true
			end,
			set_enabled = function() end,
			on_library_changed = function()
				changed = changed + 1
			end,
		})

		-- Run with ]] and ]=] inside meta so save must pick level 2 (--[==[workflow)
		local meta = { name = "inline-wf", description = "contains ]] and ]=]" }
		local inline_res = p.engine.run({ meta = meta, script = 'return { msg = agent("step") }\n' })
		expect.falsy(inline_res.is_error, inline_res.content)

		cmd.run("save round-trip")
		expect.match(notices[#notices].msg, "Saved workflow round%-trip %(user%)")
		expect.eq(changed, 1)

		local saved_path = dirs.config .. "/workflows/round-trip.lua"
		local saved_text = mare.fs.read(saved_path)
		expect.match(saved_text, "^%-%-%[==%[workflow\n")
		expect.eq(lib.list_saved()[1].description, "contains ]] and ]=]")

		-- Overwrite refused without --force, allowed with --force
		cmd.run("save round-trip")
		expect.match(notices[#notices].msg, "already saved; use %-%-force")
		cmd.run("save round-trip --force")
		expect.match(notices[#notices].msg, "Saved workflow round%-trip %(user%)")

		-- Run from the saved file, then re-save under a new name: exactly one header
		local from_saved = p.engine.run({ name = "round-trip" })
		expect.falsy(from_saved.is_error, from_saved.content)
		expect.eq(from_saved.details.result, inline_res.details.result)
		local saved_run_id = session.of("workflow/run-start")[2].run_id
		cmd.run("save resaved " .. saved_run_id)
		local resaved_text = mare.fs.read(dirs.config .. "/workflows/resaved.lua")
		local _, header_count = resaved_text:gsub("%-%-%[=*%[workflow\n", "")
		expect.eq(header_count, 1)
		expect.match(resaved_text, "^%-%-%[==%[workflow\n")
		expect.eq(library_mod.strip_header(resaved_text), 'return { msg = agent("step") }\n')

		-- Pre-v2 run without stored script cannot be saved
		session:add_record("workflow/run-start", {
			run_id = "wf-legacy",
			name = "legacy",
			description = "old",
			meta = { name = "legacy", description = "old" },
			started_at_ms = 1,
		})
		cmd.run("save from-legacy wf-legacy")
		expect.match(notices[#notices].msg, "without its script")
	end)

	it("requires trust and a project root for --project saves and refuses symlinks out", function()
		local session = new_session()
		local lib = library_mod.new()
		local p = new_process(session, lib)
		p.engine.run({ meta = { name = "demo", description = "demo" }, script = "return 1\n" })
		local run_id = session.of("workflow/run-start")[1].run_id

		-- Untrusted workspace refuses --project
		mare.trusted = false
		local _, err_untrusted = lib.save({
			name = "demo",
			meta = { name = "demo", description = "demo" },
			script = "return 1\n",
			project = true,
		})
		expect.match(err_untrusted, "trusted")

		-- Trusted without project root refuses --project
		mare.trusted = true
		mare.project = { root = nil, start = dirs.project, ignored = {}, rejected = {} }
		local _, err_no_root = lib.save({
			name = "demo",
			meta = { name = "demo", description = "demo" },
			script = "return 1\n",
			project = true,
		})
		expect.match(err_no_root, "project root")

		-- Symlinked workflows directory pointing outside is refused
		mare.project = { root = dirs.project, start = dirs.project, ignored = {}, rejected = {} }
		local outside = dirs.base .. "/outside"
		mare.fs.mkdir(outside)
		mare.fs.write(outside .. "/secret.lua", "ORIG\n")
		local link_dir = dirs.base .. "/link-project"
		mare.fs.mkdir(link_dir .. "/.mare")
		local function make_symlink(target, link)
			local st = mare.proc.spawn({ cmd = "ln", args = { "-sfn", target, link } }):wait()
			return st and st.code == 0
		end
		if mare.os ~= "windows" then
			expect.truthy(make_symlink(outside, link_dir .. "/.mare/workflows"))
			mare.project = { root = link_dir, start = link_dir, ignored = {}, rejected = {} }
			local saved_dir_link, err_dir_link = lib.save({
				name = "escape",
				meta = { name = "escape", description = "escape" },
				script = "return 2\n",
				project = true,
			})
			expect.falsy(saved_dir_link)
			expect.truthy(err_dir_link)
			expect.falsy(mare.fs.exists(outside .. "/escape.lua"))
		end

		-- Symlinked target file pointing outside is never overwritten (with or without --force)
		mare.project = { root = dirs.project, start = dirs.project, ignored = {}, rejected = {} }
		local file_link = dirs.project .. "/.mare/workflows/linked.lua"
		if mare.os ~= "windows" then
			expect.truthy(make_symlink(outside .. "/secret.lua", file_link))
			local s1 = lib.save({
				name = "linked",
				meta = { name = "linked", description = "linked" },
				script = "return 3\n",
				project = true,
			})
			expect.falsy(s1)
			expect.eq(mare.fs.read(outside .. "/secret.lua"), "ORIG\n")
			lib.save({
				name = "linked",
				meta = { name = "linked", description = "linked" },
				script = "return 4\n",
				project = true,
				force = true,
			})
			expect.eq(mare.fs.read(outside .. "/secret.lua"), "ORIG\n")
		end

		-- Normal trusted --project save succeeds
		local saved_ok, save_err = lib.save({
			name = "proj-ok",
			meta = { name = "proj-ok", description = "ok" },
			script = "return 5\n",
			project = true,
		})
		expect.truthy(saved_ok, tostring(save_err))
		expect.eq(saved_ok.scope, "project")
		expect.truthy(run_id)
	end)
end)
