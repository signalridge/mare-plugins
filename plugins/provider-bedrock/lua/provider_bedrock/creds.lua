-- AWS credentials for SigV4: a configured `credential_cmd`, else the AWS_* environment variables
-- of the mare process, else `aws configure export-credentials` (the AWS CLI resolves profiles,
-- SSO, assume-role and instance roles). A command prints credential_process JSON, cached until
-- 5 minutes before its Expiration; errors never quote its output, which holds the secret (Codex
-- codex-rs/model-provider/src/amazon_bedrock/credential_export.rs:72-117).
local lib = require("mare_lib")

local DEFAULT_CMD = { "aws", "configure", "export-credentials", "--format", "process" }
-- The child environment drops names containing TOKEN; the AWS CLI needs these on EKS / ECS.
local ENV_INCLUDE = {
	"AWS_WEB_IDENTITY_TOKEN_FILE",
	"AWS_CONTAINER_AUTHORIZATION_TOKEN",
	"AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE",
}
local EARLY_MS = 5 * 60 * 1000
local FAILED_MS = 5000

local function env(name)
	local v = mare.env.get(name)
	return v ~= "" and v or nil
end

local function auth_error(message)
	return { message = message, kind = "auth", retryable = false }
end

---@param cfg table plugin options (`credential_cmd`)
return function(cfg)
	local lock = lib.mutex()
	local cached -- { creds = …, expires = ms } or { failed = message, expires = ms }

	local function from_env()
		local id, secret = env("AWS_ACCESS_KEY_ID"), env("AWS_SECRET_ACCESS_KEY")
		if id and secret then
			return { access_key_id = id, secret_access_key = secret, session_token = env("AWS_SESSION_TOKEN") }
		end
	end

	---@async
	local function export(cmd)
		local name = tostring(cmd[1])
		local r = mare.proc.run({
			cmd = cmd[1],
			args = { table.unpack(cmd, 2) },
			timeout_ms = 30000,
			env_include = ENV_INCLUDE,
		})
		if not r.success then
			error(
				auth_error(
					("Bedrock: credential command %s %s"):format(
						name,
						r.timed_out and "timed out" or ("failed (exit " .. tostring(r.code) .. ")")
					)
				),
				0
			)
		end
		local j = mare.json.decode(r.stdout or "")
		if
			type(j) ~= "table"
			or type(j.AccessKeyId) ~= "string"
			or j.AccessKeyId == ""
			or type(j.SecretAccessKey) ~= "string"
			or j.SecretAccessKey == ""
		then
			error(auth_error(("Bedrock: credential command %s did not print credential_process JSON"):format(name)), 0)
		end
		local expires
		if type(j.Expiration) == "string" then
			local t = mare.time.query({ action = "instant", value = j.Expiration })
			if not t or t.action ~= "instant" then
				error(auth_error(("Bedrock: credential command %s printed an unreadable Expiration"):format(name)), 0)
			end
			expires = t.instant_ms
			if expires <= mare.task.now() then
				error(auth_error(("Bedrock: credential command %s returned expired credentials"):format(name)), 0)
			end
		end
		local creds = {
			access_key_id = j.AccessKeyId,
			secret_access_key = j.SecretAccessKey,
			session_token = type(j.SessionToken) == "string" and j.SessionToken ~= "" and j.SessionToken or nil,
		}
		return creds, expires and expires - EARLY_MS
	end

	local M = {}

	--- Credentials for one signature; runs the command at most once per validity window
	--- (concurrent callers wait for it). Raises an auth error when there are none.
	---@async
	function M.get()
		local cmd = cfg.credential_cmd
		if not cmd then
			local creds = from_env()
			if creds then
				return creds
			end
			cmd = DEFAULT_CMD
		end
		return lock:with(function()
			local now = mare.task.now()
			if cached and cached.expires and now >= cached.expires then
				cached = nil
			end
			if not cached then
				local ok, creds, expires = pcall(export, cmd)
				if ok then
					cached = { creds = creds, expires = expires }
				else
					local msg = type(creds) == "table" and creds.message
						or ("Bedrock: credential command %s could not run: %s"):format(
							tostring(cmd[1]),
							tostring(creds)
						)
					cached = { failed = msg, expires = now + FAILED_MS }
				end
			end
			if cached.failed then
				error(auth_error(cached.failed), 0)
			end
			return cached.creds
		end)
	end

	--- Forget exported credentials (after a 403) so the next request exports again.
	function M.clear()
		cached = nil
	end

	--- Where credentials come from, without running anything (doctor).
	function M.source()
		local cmd = cfg.credential_cmd
		if cmd then
			return "command " .. tostring(cmd[1])
		elseif from_env() then
			return "env AWS_ACCESS_KEY_ID"
		end
		return "command aws" .. (env("AWS_PROFILE") and (" (AWS_PROFILE " .. env("AWS_PROFILE") .. ")") or "")
	end

	return M
end
