-- provider-vertex: Google Vertex AI as the `vertex` provider. Claude models take the
-- anthropic-messages wire (rawPredict), every other model the google-generate wire; both send a
-- Google access token as Bearer.
--
--   mare.plugin("provider-vertex", { project = "my-project", location = "us-east5" })
--   mare.setup { model = "vertex/claude-sonnet-5-5" }
return {
	name = "provider-vertex",
	inject = { "llm" },
	-- a provider: the minimal profile keeps it
	tags = { "provider" },
	providers = { "vertex" },
	config_schema = {
		project = {
			type = "string",
			default = nil,
			nullable = true,
			desc = "Google Cloud project id (default: GOOGLE_CLOUD_PROJECT, then GCLOUD_PROJECT).",
		},
		location = {
			type = "string",
			default = nil,
			nullable = true,
			desc = 'Vertex AI location (default: GOOGLE_CLOUD_LOCATION, then "global").',
		},
		base_url = {
			type = "string",
			default = nil,
			nullable = true,
			desc = "Replaces https://<location host> (a proxy or Private Service Connect endpoint).",
		},
		model_routes = {
			type = "map",
			default = { ["claude-*"] = "anthropic" },
			desc = "Glob over model ids to route (anthropic | google); other models take google.",
		},
	},
	apply = function(ctx, cfg)
		require("provider_vertex.provider")(ctx, cfg)
	end,
}
