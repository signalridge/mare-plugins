-- provider_bedrock.provider: the `bedrock` provider. Claude through Bedrock's Anthropic Messages
-- API (`<base>/v1/messages` under `/anthropic`, plain SSE; oh-my-pi
-- packages/catalog/src/hosts.ts:247-274), handed to the `anthropic-messages` wire. A Bedrock API
-- key goes as a bearer token; without one every request is SigV4-signed in the endpoint's `sign`
-- hook over the exact bytes sent. The two never mix (oh-my-pi
-- packages/ai/src/providers/aws-fetch.ts:90-101).
local sigv4 = require("provider_bedrock.sigv4")

local NAME, LABEL, WIRE = "bedrock", "Amazon Bedrock", "anthropic-messages"
local ENVS = { "AWS_BEARER_TOKEN_BEDROCK" }

local function env(name)
	local v = mare.env.get(name)
	return v ~= "" and v or nil
end

---@param ctx mare.Ctx
---@param cfg table
return function(ctx, cfg)
	local llm = ctx.llm
	local creds = require("provider_bedrock.creds")(cfg)

	local function region()
		return cfg.region or env("AWS_REGION") or env("AWS_DEFAULT_REGION")
	end

	local function base_url(r)
		return cfg.base_url or ("https://bedrock-runtime.%s.amazonaws.com/anthropic"):format(r)
	end

	--- The Bedrock API key, unless `credential_cmd` asks for SigV4 (Codex
	--- codex-rs/model-provider/src/amazon_bedrock/auth.rs:53-91:
	--- a configured command outranks keys and the environment).
	local function bearer_key()
		if cfg.credential_cmd == nil then
			return llm:api_key(NAME, ENVS)
		end
	end

	--- SigV4 headers for the final request (host = the URL authority, oh-my-pi
	--- packages/ai/src/providers/aws-fetch.ts:63;
	--- signed: host, x-amz-date, x-amz-content-sha256 and the session token, :61-75).
	---@async
	local function sign(wire, r)
		local c = creds.get()
		local scheme, authority, path, query = wire.url:match("^(%a+)://([^/?#]+)([^?#]*)%??([^#]*)")
		authority = authority:gsub(scheme == "https" and ":443$" or ":80$", "")
		local service = authority:match("^bedrock%-mantle%.") and "bedrock-mantle" or "bedrock"
		local body_hash = mare.crypto.sha256(mare.json.encode(wire.body))
		local amz_date = os.date("!%Y%m%dT%H%M%SZ", math.floor(mare.task.now() / 1000))
		local headers = {
			["x-amz-date"] = amz_date,
			["x-amz-content-sha256"] = body_hash,
			["x-amz-security-token"] = c.session_token,
		}
		local signed = { host = authority }
		for k, v in pairs(headers) do
			signed[k] = v
			wire.headers[k] = v
		end
		wire.headers.authorization = sigv4.authorization({
			method = wire.method,
			path = path,
			query = query,
			headers = signed,
			payload_hash = body_hash,
			amz_date = amz_date,
			region = r,
			service = service,
			access_key_id = c.access_key_id,
			secret_access_key = c.secret_access_key,
		})
	end

	---@param req mare.LlmRequest
	local function stream(req, sink)
		local r = region()
		if not r then
			error({
				message = 'Bedrock: no AWS region: set region in mare.plugin("provider-bedrock", {...}) or AWS_REGION',
				kind = "auth",
				retryable = false,
			}, 0)
		end
		local wire = llm:wire(WIRE)
		if not wire then
			error({
				message = ("Bedrock: the %s wire is unavailable (is provider-anthropic disabled?)"):format(WIRE),
				kind = "invalid",
				retryable = false,
			}, 0)
		end
		local key = bearer_key()
		local endpoint = {
			provider = NAME,
			label = LABEL,
			url = base_url(r) .. "/v1/messages",
			transport = "http",
			headers = {},
			-- the `anthropic` provider-level switch, for routes or proxies that refuse the beta header
			fine_grained_tool_streaming = (llm:provider_config(NAME) or {}).fine_grained_tool_streaming,
		}
		if key then
			endpoint.key, endpoint.auth = key, cfg.auth
		else
			endpoint.sign = function(w)
				sign(w, r)
			end
		end
		local ok, msg = pcall(wire, endpoint, req, sink)
		if not ok then
			-- a rejected signature or expired session: export afresh next time
			-- (oh-my-pi packages/ai/src/providers/aws-fetch.ts:80)
			if not key and type(msg) == "table" and rawget(msg, "status") == 403 then
				creds.clear()
			end
			error(msg, 0)
		end
		return msg
	end

	-- the efforts of provider-anthropic's seeds: Opus 5.5 always thinks
	local efforts = { "off", "low", "medium", "high", "xhigh", "max" }
	local always_on = { "low", "medium", "high", "xhigh", "max" }
	llm:register_provider({
		provider = NAME,
		label = LABEL,
		models_dev = "amazon-bedrock",
		login = {
			methods = { "api_key" },
			run = function(lio)
				llm:login_api_key(NAME, "Amazon Bedrock API key", lio)
			end,
		},
		login_label = "Bedrock API key (or AWS credentials for SigV4)",
		default_model = "global.anthropic.claude-sonnet-5-5",
		default_context = 1000000,
		default_max_output = 32000,
		default_reasoning = true,
		tool_id_policy = { max = 64 },
		route = "anthropic",
		-- a key, or any sign of AWS credentials; an explicit plugin region or base_url counts too,
		-- since the AWS CLI's default chain (shared files, SSO, instance roles) is not visible
		-- without running it, while an ambient AWS_REGION is no opt-in
		is_configured = function()
			return llm:has_api_key(NAME, ENVS)
				or cfg.credential_cmd ~= nil
				or env("AWS_ACCESS_KEY_ID") ~= nil
				or env("AWS_PROFILE") ~= nil
				or cfg.region ~= nil
				or cfg.base_url ~= nil
		end,
		stream = stream,
		errors = {
			-- Bedrock's own errors are `{ "message": … }`, not Anthropic's `{ "error": {…} }`
			-- (vercel packages/amazon-bedrock/src/anthropic/amazon-bedrock-anthropic-fetch.ts:28-47)
			map = function(raw, _, body)
				if type(body) == "table" and type(body.message) == "string" and body.error == nil then
					return { message = ("%s %s: %s"):format(LABEL, tostring(raw.status), body.message) }
				end
			end,
		},
		-- global cross-region inference profiles; names, limits and pricing come from models.dev
		models = {
			{ model_id = "global.anthropic.claude-opus-5-5", adaptive = true, efforts = always_on },
			{ model_id = "global.anthropic.claude-sonnet-5-5", adaptive = true, efforts = efforts },
			{ model_id = "global.anthropic.claude-haiku-5-5", adaptive = true, efforts = efforts },
		},
	})

	-- `mare doctor`: region, endpoint and where credentials come from (never the secret)
	ctx:on("kernel/doctor", function(checks)
		local r = region()
		local key_source = cfg.credential_cmd == nil and llm:api_key_source(NAME, ENVS) or nil
		checks[#checks + 1] = {
			name = LABEL,
			ok = true,
			detail = r and ("%s → %s (%s)"):format(
				r,
				base_url(r),
				key_source and ("bearer, " .. key_source) or ("SigV4, " .. creds.source())
			) or "no region: set region or AWS_REGION",
		}
	end)
end
