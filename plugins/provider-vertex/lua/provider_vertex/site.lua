-- provider_vertex.site: where a Vertex AI request goes — the project, the location, the host
-- for that location and the publisher URL of each route. Pure functions over the plugin options
-- and an environment lookup.
local M = {}

--- the API host of `location`: the global endpoint, the multi-region `us` / `eu` endpoints, or
--- the regional one (vercel google-vertex-anthropic-provider.ts:245-253, opencode
--- plugin/provider/google-vertex.ts:38-42)
function M.host(location)
	if location == "global" then
		return "aiplatform.googleapis.com"
	elseif location == "us" or location == "eu" then
		return ("aiplatform.%s.rep.googleapis.com"):format(location)
	end
	return location .. "-aiplatform.googleapis.com"
end

local function fail(message)
	error({ message = "Vertex AI: " .. message, kind = "invalid", retryable = false }, 0)
end

local function trim(s)
	return type(s) == "string" and s:match("^%s*(.-)%s*$") or nil
end

--- the first value set: an option (even empty: it never falls back to the environment), else
--- the first non-empty environment variable (Codex model-provider/src/gcp/mod.rs:201-241)
local function pick(option, name, env, vars)
	if option ~= nil then
		return trim(option), name
	end
	for _, var in ipairs(vars) do
		local v = trim(env(var))
		if v and v ~= "" then
			return v, var
		end
	end
end

--- resolve(opts, env) -> { project, location, origin }; raises when the project is missing or a
--- value would leave its URL segment (it is spliced into the host name and the path)
function M.resolve(opts, env)
	local project, project_src = pick(opts.project, "project", env, { "GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT" })
	if not project then
		fail('no Google Cloud project: set GOOGLE_CLOUD_PROJECT or mare.plugin("provider-vertex", { project = "…" })')
	end
	local location, location_src = pick(opts.location, "location", env, { "GOOGLE_CLOUD_LOCATION" })
	location, location_src = location or "global", location_src or "location"
	-- Codex model-provider/src/gcp/mod.rs:243-262 (letters, digits, hyphens); vercel rejects a
	-- location that is not one DNS label (google-vertex-anthropic-provider.ts:233-239)
	for _, field in ipairs({ { project_src, project }, { location_src, location } }) do
		if not field[2]:match("^[%w%-]+$") then
			fail(("%s must be non-empty and contain only ASCII letters, digits, and hyphens"):format(field[1]))
		end
	end
	local origin = opts.base_url and opts.base_url:gsub("/+$", "") or ("https://" .. M.host(location))
	return { project = project, location = location, origin = origin }
end

local function root(s, version)
	return ("%s/%s/projects/%s/locations/%s"):format(s.origin, version, s.project, s.location)
end

--- Claude's streaming URL: v1 rawPredict (goose providers/gcpvertexai.rs:102-117)
function M.anthropic_url(s, model_id)
	return root(s, "v1") .. "/publishers/anthropic/models/" .. model_id .. ":streamRawPredict"
end

--- Gemini's base: v1beta1, which the global endpoint requires (goose gcpvertexai.rs:111-117,
--- vercel google-vertex-provider-base.ts:397); the google wire appends
--- /models/<id>:streamGenerateContent?alt=sse
function M.google_base(s)
	return root(s, "v1beta1") .. "/publishers/google"
end

return M
