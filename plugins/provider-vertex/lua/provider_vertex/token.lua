-- provider_vertex.token: the Google OAuth access token sent as Bearer on every Vertex request.
-- The user's `mare.provider("vertex", { api_key = … })` (a literal, an environment variable or a
-- `{ cmd = … }` helper, resolved by the llm service) wins; without one the token comes from
-- Application Default Credentials through gcloud, the default Codex supplies for its Vertex
-- provider (config/src/model_provider_defaults.rs:9-26): one run at a time, cached in memory
-- for 50 minutes, dropped on a 401.
return function(llm, name)
	local lock = require("mare_lib").mutex()
	local ADC_ARGS = { "auth", "application-default", "print-access-token" }
	local REFRESH_MS = 3000000
	local cached -- { token, expires } of the default command

	local function configured()
		local pc = llm:provider_config(name)
		return type(pc) == "table" and pc.api_key or nil
	end

	local function adc()
		return lock:with(function()
			local now = mare.task.now()
			if cached and now < cached.expires then
				return cached.token
			end
			cached = nil
			local cmd = mare.os == "windows" and "gcloud.cmd" or "gcloud"
			local ok, r = pcall(mare.proc.run, { cmd = cmd, args = ADC_ARGS, timeout_ms = 30000 })
			local token = ok and r.success and (r.stdout or ""):match("^%s*(.-)%s*$") or ""
			if token == "" then
				-- the command's output is the secret: report how it ended, never what it printed
				local why = not ok and "could not start"
					or r.timed_out and "timed out"
					or ("exited with %s"):format(tostring(r.code))
				error({
					message = ("Vertex AI: `gcloud auth application-default print-access-token` %s; run `gcloud auth application-default login`, or set mare.provider(%q, { api_key = { cmd = { … } } })"):format(
						why,
						name
					),
					kind = "auth",
					retryable = false,
				}, 0)
			end
			cached = { token = token, expires = now + REFRESH_MS }
			return token
		end)
	end

	local T = {}

	--- the token for the next request; raises (nothing is sent) when there is none
	function T.get()
		if configured() == nil then
			return adc()
		end
		local key = llm:api_key(name, {})
		if not key then
			error({
				message = ("Vertex AI: the api_key configured for %s gave no token (%s)"):format(
					name,
					llm:api_key_source(name, {}) or "unset"
				),
				kind = "auth",
				retryable = false,
			}, 0)
		end
		return key
	end

	--- a 401: forget a command's token and send once more; a fixed key would only fail again
	function T.on_unauthorized()
		local k = configured()
		if k == nil then
			cached = nil
			return true
		elseif type(k) == "table" and k.cmd then
			llm:invalidate_api_key(name)
			return true
		end
		return false
	end

	--- where the token comes from, for `mare doctor` (never the token, never runs a command)
	function T.source()
		if configured() == nil then
			return "gcloud application-default credentials"
		end
		return llm:api_key_source(name, {}) or "init.lua api_key (unset)"
	end

	return T
end
