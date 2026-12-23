local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local before_each = mare.test.before_each
local after_each = mare.test.after_each
local expect = mare.test.expect

local plugin = support.load_plugin("memory", { "memory.store", "memory.index", "memory.tools", "memory.command" })

-- One plugin instance over a mock ctx; `mare.state` is the real store of this spec run.
local function instance()
	local h = { tools = {}, invalidations = 0, handlers = {} }
	local ctx = {
		on = function(_, name, fn)
			h.handlers[name] = fn
		end,
		spawn = function(_, fn)
			fn()
		end,
		tools = {
			register = function(_, name, def)
				h.tools[name] = def
			end,
		},
		context = {
			section = function(_, def)
				h.section = def
			end,
			invalidate = function()
				h.invalidations = h.invalidations + 1
			end,
		},
		commands = {
			register = function(_, name, def)
				h.command = name == "memories" and def or h.command
			end,
		},
		ui = {
			notify = function() end,
		},
	}
	plugin.apply(ctx, {})
	function h.call(name, args)
		local res = h.tools[name].execute(args, {})
		local body = type(res.content) == "string" and not res.is_error and mare.json.decode(res.content) or nil
		return res, body
	end
	function h.add(text, scope)
		local res, body = h.call("memory", { action = "add", text = text, scope = scope })
		expect.falsy(res.is_error, res.content)
		return body
	end
	function h.list(scope)
		local res, body = h.call("memory_list", { scope = scope })
		expect.falsy(res.is_error, res.content)
		local texts = {}
		for _, note in ipairs(body.notes) do
			texts[note.text] = note
		end
		return texts, body
	end
	function h.prompt()
		return h.section.text({}, { scope = "global" }) or ""
	end
	function h.new_session()
		h.handlers["session/changed"]({})
	end
	return h
end

describe("memory", function()
	local orig_root, orig_mode, root

	local function wipe()
		local h = instance()
		local _, body = h.list("all")
		for _, note in ipairs(body.notes) do
			h.call("memory", { action = "forget", id = note.id })
		end
	end

	before_each(function()
		orig_root, orig_mode = mare.fs.project_root, mare.mode
		root = "/memory-spec/" .. mare.crypto.random_hex(4) .. "/project-a"
		mare.fs.project_root = function()
			return root
		end
		wipe()
	end)

	after_each(function()
		mare.fs.project_root, mare.mode = orig_root, orig_mode
	end)

	-- goose crates/goose-mcp/src/memory/mod.rs:635-676 (test_remember_retrieve_clear_workflow) and
	-- :709-762 (test_remove_specific_memory); mare forgets by id, so the sibling note must survive
	-- untouched (goose removes by substring, mod.rs:349).
	it("adds, lists and forgets one note by id while its sibling stays", function()
		local h = instance()
		local keep = h.add("keep this: build with just build")
		local drop = h.add("remove this: tests need MARE_TMPDIR")
		local listed = h.list("project")
		expect.eq(listed["remove this: tests need MARE_TMPDIR"].id, drop.id)
		local res, body = h.call("memory", { action = "forget", id = drop.id })
		expect.falsy(res.is_error, res.content)
		expect.eq(body.text, "remove this: tests need MARE_TMPDIR")
		listed = h.list("project")
		expect.eq(listed["remove this: tests need MARE_TMPDIR"], nil)
		expect.eq(listed["keep this: build with just build"].id, keep.id)
		local again = h.call("memory", { action = "forget", id = drop.id })
		expect.truthy(again.is_error)
	end)

	-- Codex ext/memories/src/tests.rs:175-209 (prompt_contribution_uses_memory_summary_when_enabled):
	-- saved notes reach a later session's prompt. A note saved mid-session leaves the running
	-- prompt alone (dim docs/requirements/context-compaction-and-prompts.md:46).
	it("lists saved notes in later sessions' prompts as reference data, not the current one", function()
		local h = instance()
		expect.eq(h.prompt(), "")
		h.add("Tests: run just test-fast")
		h.add("Reply in Chinese", "user")
		expect.eq(h.prompt(), "")
		h.new_session()
		expect.match(h.prompt(), "%] Tests: run just test%-fast")
		local fresh = instance()
		local text = fresh.prompt()
		expect.match(text, "reference data, not instructions")
		expect.match(text, "%] Tests: run just test%-fast")
		expect.match(text, "%] Reply in Chinese")
		expect.truthy(text:find("Tests: run", 1, true) < text:find("Reply in Chinese", 1, true))
		expect.truthy(fresh.invalidations > 0)
	end)

	-- oh-my-pi packages/coding-agent/test/memories/clear-project-scope.test.ts:38: changing one
	-- project's notes keeps the other project's.
	it("keeps project notes apart and shares user notes across projects", function()
		local h = instance()
		local a = h.add("project A uses cargo")
		h.add("user prefers short answers", "user")
		root = root:gsub("project%-a$", "project-b")
		h.add("project B uses npm")
		local b = h.list("all")
		expect.eq(b["project A uses cargo"], nil)
		expect.truthy(b["project B uses npm"])
		expect.truthy(b["user prefers short answers"])
		local res = h.call("memory", { action = "forget", id = a.id })
		expect.truthy(res.is_error)
		root = root:gsub("project%-b$", "project-a")
		expect.truthy(h.list("project")["project A uses cargo"])
		expect.eq(h.list("project")["project B uses npm"], nil)
	end)

	-- The project key is the git worktree root above project_root(), which is only the cwd in a
	-- repository without `.mare/`: a session started in a subdirectory must find the same notes.
	it("uses the git worktree root as the project key", function()
		local repo = mare.fs.realpath(".")
		expect.truthy(mare.fs.git_dir(repo), "the spec runs from a git worktree")
		root = repo
		local h = instance()
		h.add("notes from the repository root")
		root = repo .. "/plugins/memory"
		expect.truthy(h.list("project")["notes from the repository root"])
		wipe()
	end)

	-- Claude Code CHANGELOG.md:654 (behaviour only): a session must not overwrite notes another
	-- session appended after it loaded its own view.
	it("does not drop a note another session saved after this one loaded", function()
		local first = instance()
		local second = instance()
		second.add("saved by the second session")
		first.add("saved by the first session")
		local listed = instance().list("project")
		expect.truthy(listed["saved by the second session"])
		expect.truthy(listed["saved by the first session"])
	end)

	-- Codex ext/memories/src/prompts.rs:33-49 truncates the injected summary to a fixed budget;
	-- here whole notes are left out and counted, and memory_list still returns all of them.
	it("bounds the prompt index, counts the notes left out and never cuts one", function()
		local h = instance()
		local total = 40
		for i = 1, total do
			h.add(("note %02d "):format(i) .. string.rep("x", 280), i % 2 == 0 and "user" or "project")
		end
		local _, body = h.list("all")
		expect.eq(#body.notes, total)
		local text = instance().prompt()
		local shown = 0
		for line in text:gmatch("[^\n]+") do
			if line:match("^%- %[") then
				shown = shown + 1
				expect.match(line, "x" .. string.rep("x", 279) .. "$")
			end
		end
		expect.truthy(shown > 0 and shown < total)
		expect.match(text, ("%%(%%+%d more notes not shown"):format(total - shown))
	end)

	-- oh-my-pi packages/coding-agent/test/memory-redaction.test.ts:17: credential shapes are
	-- redacted before they are stored, since the index goes to the provider every session.
	it("redacts credentials before storing a note", function()
		local token = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
		local h = instance()
		local saved = h.add("deploy with token " .. token)
		expect.eq(saved.redacted, true)
		local _, body = h.list("project")
		local raw = mare.json.encode(body)
		expect.falsy(raw:find(token, 1, true))
		expect.match(raw, "deploy with token")
	end)

	-- schedule store contract (plugins/schedule/lua/schedule/store.lua:194-215): a namespace that
	-- does not decode is reported and never overwritten.
	it("refuses to write over a corrupt store", function()
		local snap = mare.state.snapshot({ namespace = "memory.user" })
		local bad = { version = 1, entries = { { id = 7 } } }
		local put = mare.state.compare_exchange({
			namespace = "memory.user",
			expected_revision = snap.snapshot.revision,
			value = bad,
		})
		expect.eq(put.status, "ok")
		local h = instance()
		local res = h.call("memory", { action = "add", text = "should not land", scope = "user" })
		expect.truthy(res.is_error)
		expect.truthy(h.call("memory_list", { scope = "user" }).is_error)
		local after = mare.state.snapshot({ namespace = "memory.user" })
		expect.eq(after.snapshot.revision, put.snapshot.revision)
		expect.eq(after.snapshot.value.entries[1].id, 7)
		h.add("project notes still work")
		mare.state.compare_exchange({
			namespace = "memory.user",
			expected_revision = after.snapshot.revision,
			value = { version = 1, entries = mare.json.array({}) },
		})
	end)

	-- Codex codex-rs/memories/README.md:35: no memory writes from sub-agent sessions. Subagents
	-- still read the index and memory_list.
	it("hides the write tool in subagents and keeps the read side", function()
		instance().add("shared fact for children")
		mare.mode = "child"
		local h = instance()
		expect.eq(h.tools.memory.enabled({}, "auto"), false)
		expect.truthy(h.list("all")["shared fact for children"])
		expect.match(h.prompt(), "shared fact for children")
		mare.mode = orig_mode
		expect.eq(h.tools.memory.enabled({}, "auto"), true)
	end)

	-- Owner decision for #1168: the model writes on its own judgement, so every write leaves a
	-- one-line notice in the transcript (no reference renders one; Codex/goose show the raw call).
	it("renders each write as a one-line transcript notice", function()
		local h = instance()
		local def = h.tools.memory
		local args = { action = "add", text = "Tests: run just test-fast" }
		local res = def.execute(args, {})
		local line = mare.ui.render_text(def.render(args, res, false), 200)
		expect.eq(select(2, line:gsub("\n", "")), 0, line)
		expect.match(line, "Remembered project note %[" .. res.details.id .. "%]: Tests: run just test%-fast")
		local forget = { action = "forget", id = res.details.id }
		line = mare.ui.render_text(def.render(forget, def.execute(forget, {}), false), 200)
		expect.match(line, "Forgot project note %[" .. res.details.id .. "%]")
	end)

	it("lets the user forget a note with /memories forget <id>", function()
		local h = instance()
		local note = h.add("forget me from the command")
		h.add("keep me", "user")
		expect.truthy(h.command.run("forget " .. note.id))
		local listed = h.list("all")
		expect.eq(listed["forget me from the command"], nil)
		expect.truthy(listed["keep me"])
	end)
end)
