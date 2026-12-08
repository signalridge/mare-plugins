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
	return mare.text.cut(s, max_bytes, { keep = keep or "tail", unit = "bytes" }), true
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

return function(cfg, caps, backends, registry)
	return {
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
				if encoded_size(page) > PANEL_MAX_PAYLOAD_BYTES and type(page.text) == "string" and #page.text > 0 then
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
				lib.fail("terminals.signal_unsupported", "PTY_SIGNAL_UNSUPPORTED: foreground signalling unavailable")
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
	}
end
