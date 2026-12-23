-- provider_vertex.provider: the `vertex` provider — a route per model publisher, each handed to
-- an existing wire: `google` → "google-generate" (Gemini), `anthropic` → "anthropic-messages"
-- (Claude through rawPredict). This file owns the routes' endpoints, the Claude body rewrite,
-- the catalogue seeds and the doctor line; site.lua the URLs, token.lua the access token.
return function(ctx, cfg)
	local llm = ctx.llm
	local site = require("provider_vertex.site")
	local NAME, LABEL = "vertex", "Google Vertex AI"
	local token = require("provider_vertex.token")(llm, NAME)
	local ROUTES = {
		google = { wire = "google-generate", auth = "bearer" },
		anthropic = { wire = "anthropic-messages", auth = "bearer" },
	}
	-- Claude on Vertex names the API version in the body, not the model
	-- (vercel google-vertex-anthropic-provider.ts:269-277)
	local ANTHROPIC_VERSION = "vertex-2023-10-16"

	local function where()
		return site.resolve(cfg, mare.env)
	end

	--- the endpoint of `route` for `req`, evaluated again before a 401's resend; the project and
	--- the token are checked here, so a request without them is never sent
	local function endpoint(route, req)
		local s = where()
		local e = {
			provider = NAME,
			label = LABEL,
			route = route,
			key = token.get(),
			auth = "bearer",
			transport = "auto",
			headers = {},
			on_unauthorized = token.on_unauthorized,
		}
		if route == "anthropic" then
			e.url = site.anthropic_url(s, req.model.id)
			e.drop_fields = { "model" }
		else
			e.base_url = site.google_base(s)
		end
		return e
	end

	--- why `model` can't be sent on its route, or nil (a disabled wire plugin is named)
	local function unavailable_for(model)
		local route, src, _, route_error = llm:route_of(model)
		local rc = route and ROUTES[route]
		if not rc then
			return ("provider %s has no route %s (chosen by %s; routes: anthropic, google)"):format(
				NAME,
				tostring(route),
				tostring(src)
			)
		end
		if llm:describe_wire(rc.wire) ~= nil then
			return route_error
		end
		local plugin = llm:wire_owner(rc.wire)
		local st = plugin and mare.plugins and mare.plugins.status(plugin)
		local why = st and st.disabled and ("plugin %s is disabled"):format(plugin)
			or st and st.failure and ("plugin %s failed: %s"):format(plugin, tostring(st.failure.summary))
			or ("no plugin provides the %s wire"):format(rc.wire)
		return ("provider %s route %s unavailable (%s)"):format(NAME, route, why)
	end

	local function stream(req, sink)
		local resolved = req.routes
		local route, wire
		if resolved and resolved.config and resolved.stream then
			route, wire = resolved.gateway, resolved.stream
		else
			local why = unavailable_for(req.model)
			if why then
				error({ message = why, retryable = false, kind = "invalid" }, 0)
			end
			route = llm:route_of(req.model)
			wire = llm:wire(ROUTES[route].wire)
		end
		local msg = wire(function()
			return endpoint(route, req)
		end, req, sink)
		msg.route = route
		return msg
	end

	ctx:on("provider/request", function(wire, ev)
		if
			wire.provider == NAME
			and type(wire.body) == "table"
			and type(wire.url) == "string"
			and wire.url:find(":streamRawPredict", 1, true)
		then
			wire.body.anthropic_version = ANTHROPIC_VERSION
		end
		return ev.next(wire)
	end)

	-- Seeds carry their own limits: the bundled models.dev snapshot has no google-vertex entry.
	-- Effort mappings are the routes' own (provider-google's thinkingLevel, provider-anthropic's
	-- adaptive thinking), selected by the wire of each model's route.
	local claude_efforts = { "off", "low", "medium", "high", "xhigh", "max" }
	llm:register_provider({
		provider = NAME,
		label = LABEL,
		models_dev = "google-vertex",
		default_model = "gemini-4-argon",
		default_context = 1000000,
		default_max_output = 32000,
		default_reasoning = true,
		-- shared by both routes: Anthropic's tool ids are at most 64 characters
		tool_id_policy = { max = 64 },
		is_configured = function()
			return (pcall(where))
		end,
		route = "google",
		routes = ROUTES,
		model_routes = cfg.model_routes,
		unavailable_for = unavailable_for,
		stream = stream,
		models = {
			{
				model_id = "gemini-4-argon",
				name = "Gemini 4 Argon",
				context_window = 1048576,
				max_output = 32768,
				reasoning = true,
				reasoning_level = true,
				input = { "text", "image" },
				efforts = { "low", "medium", "high" },
				default_effort = "medium",
			},
			{
				model_id = "gemini-4-carbon",
				name = "Gemini 4 Carbon",
				context_window = 1048576,
				max_output = 32768,
				reasoning = true,
				reasoning_level = true,
				input = { "text", "image" },
				efforts = { "low", "medium", "high" },
				default_effort = "medium",
			},
			{
				model_id = "claude-opus-5-5",
				name = "Claude Opus 5.5",
				context_window = 1000000,
				max_output = 128000,
				reasoning = true,
				adaptive = true,
				input = { "text", "image" },
				efforts = { "low", "medium", "high", "xhigh", "max" },
			},
			{
				model_id = "claude-sonnet-5-5",
				name = "Claude Sonnet 5.5",
				context_window = 1000000,
				max_output = 128000,
				reasoning = true,
				adaptive = true,
				input = { "text", "image" },
				efforts = claude_efforts,
			},
		},
	})

	-- `mare doctor`: the project, location, host and token source (never the token)
	ctx:on("kernel/doctor", function(checks)
		local ok, s = pcall(where)
		checks[#checks + 1] = {
			name = "Vertex AI",
			ok = true,
			detail = ok and ("project %s, location %s, %s; token: %s"):format(
				s.project,
				s.location,
				s.origin,
				token.source()
			) or ("not configured (%s)"):format(type(s) == "table" and tostring(s.message) or tostring(s)),
		}
	end)
end
