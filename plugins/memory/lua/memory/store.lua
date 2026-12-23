-- Note storage: one private `mare.state` namespace per scope (`memory.user`, and one per project
-- worktree root), outside the repository. Every write re-reads the namespace and publishes it with
-- compare_exchange, so two sessions writing at once both keep their notes; a namespace that does
-- not decode is reported and never overwritten.
local M = {}

M.MAX_ENTRIES = 200
M.MAX_CHARS = 300
M.SCOPES = { "project", "user" }

local PARENT = mare.os == "windows" and "^(.*)[/\\][^/\\]+$" or "^(.*)/[^/]+$"

local function fail(code, message)
	return nil, { code = code, message = message }
end

-- The project key is the git worktree root at or above project_root(): in a repository without
-- `.mare/` or `.mcp.json`, project_root() is the session cwd, so a session started in a
-- subdirectory would otherwise land in another scope. Outside git it is project_root() itself.
function M.project_root()
	local root = mare.fs.project_root()
	local dir = root
	while dir and dir ~= "" do
		local gitdir, stop = mare.fs.git_dir(dir)
		if gitdir then
			return dir
		elseif stop then
			break -- an invalid `.git` file: not a repository, as Git's discovery sees it
		end
		dir = dir:match(PARENT)
	end
	return root
end

local function namespace(scope)
	if scope == "user" then
		return "memory.user"
	end
	return "memory.p." .. mare.crypto.sha256(M.project_root()):sub(1, 32)
end

local function decode(snapshot)
	if not snapshot.exists then
		return mare.json.array({})
	end
	local value = snapshot.value
	if type(value) ~= "table" or value.version ~= 1 or type(value.entries) ~= "table" then
		return nil
	end
	for _, entry in ipairs(value.entries) do
		if
			type(entry) ~= "table"
			or type(entry.id) ~= "string"
			or type(entry.text) ~= "string"
			or type(entry.created_at) ~= "string"
		then
			return nil
		end
	end
	return value.entries
end

local function read(ns, scope)
	local res = mare.state.snapshot({ namespace = ns })
	if res.status ~= "ok" then
		return fail(res.error.code, ("%s notes are unavailable: %s"):format(scope, res.error.message))
	end
	local entries = decode(res.snapshot)
	if not entries then
		return fail("corrupt", ("%s notes are stored in an unexpected format"):format(scope))
	end
	return entries, res.snapshot.revision
end

--- Entries of one scope, oldest first, or nil and an error.
function M.read(scope)
	return read(namespace(scope), scope)
end

-- fn(entries) edits the fresh entries in place and returns changed, result, err.
local function mutate(scope, fn, cancel)
	local ns = namespace(scope)
	for _ = 1, 8 do
		local entries, revision = read(ns, scope)
		if not entries then
			return nil, revision
		end
		local changed, result, err = fn(entries)
		if not changed then
			return result, err
		end
		local saved = mare.state.compare_exchange(
			{ namespace = ns, expected_revision = revision, value = { version = 1, entries = entries } },
			{ cancel = cancel }
		)
		if saved.status == "ok" then
			return result
		elseif saved.status == "rejected" then
			if saved.error.code == "unknown_state" then
				return fail("unknown_state", "the change may or may not have been saved; check memory_list")
			end
			return fail(saved.error.code, saved.error.message)
		end
		mare.task.yield()
	end
	return fail("memory_conflict", "the notes kept changing concurrently; try again")
end

--- One-line note text: whitespace runs folded to one space, credentials redacted.
---@return string|nil text, boolean|table redacted_or_err
function M.clean(text)
	if type(text) ~= "string" then
		return fail("invalid_text", "text is required to add a note")
	end
	text = text:gsub("%s+", " "):match("^ ?(.-) ?$")
	if text == "" then
		return fail("invalid_text", "text is required to add a note")
	end
	if (utf8.len(text) or #text) > M.MAX_CHARS then
		return fail("invalid_text", ("a note is at most %d characters; shorten it"):format(M.MAX_CHARS))
	end
	local redacted = mare.text.redact(text)
	return redacted, redacted ~= text
end

function M.add(scope, text, cancel)
	return mutate(scope, function(entries)
		local used = {}
		for _, entry in ipairs(entries) do
			if entry.text == text then
				return false, { id = entry.id, scope = scope, text = entry.text, duplicate = true }
			end
			used[entry.id] = true
		end
		if #entries >= M.MAX_ENTRIES then
			return false,
				nil,
				{
					code = "memory_full",
					message = ("%s notes are full (%d); forget an outdated note first"):format(scope, M.MAX_ENTRIES),
				}
		end
		local id
		repeat
			id = mare.crypto.random_hex(4)
		until not used[id]
		entries[#entries + 1] = { id = id, text = text, created_at = os.date("!%Y-%m-%dT%H:%M:%SZ") }
		return true, { id = id, scope = scope, text = text }
	end, cancel)
end

--- Delete the note `id` from whichever scope holds it; returns {id, scope, text}.
function M.forget(id, cancel)
	local first_err
	for _, scope in ipairs(M.SCOPES) do
		local removed, err = mutate(scope, function(entries)
			for i, entry in ipairs(entries) do
				if entry.id == id then
					table.remove(entries, i)
					return true, { id = id, scope = scope, text = entry.text }
				end
			end
			return false
		end, cancel)
		if removed then
			return removed
		end
		first_err = first_err or err
	end
	if first_err then
		return nil, first_err
	end
	return fail("not_found", ("no saved note has id %q"):format(tostring(id)))
end

--- Both scopes for the prompt index; a scope that cannot be read is left out (and logged).
function M.load()
	---@type table<string, any>
	local notes = { root = M.project_root() }
	for _, scope in ipairs(M.SCOPES) do
		local entries, err = M.read(scope)
		if entries then
			notes[scope] = entries
		else
			mare.log("warn", "memory: " .. err.message)
		end
	end
	return notes
end

return M
