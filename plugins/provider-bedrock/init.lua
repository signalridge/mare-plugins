-- provider-bedrock: Claude on Amazon Bedrock as the `bedrock` provider, over Bedrock's Anthropic
-- Messages API and mare's `anthropic-messages` wire. A Bedrock API key is sent as a bearer
-- token; otherwise requests are SigV4-signed with credentials from `credential_cmd`, the AWS_*
-- environment variables or the AWS CLI.
--
--   mare.plugin("provider-bedrock", { region = "us-west-2" })
--   mare.setup { model = "bedrock/global.anthropic.claude-sonnet-5-5" }
return {
	name = "provider-bedrock",
	inject = { "llm" },
	tags = { "provider" },
	providers = { "bedrock" },
	config_schema = {
		region = {
			type = "string",
			nullable = true,
			default = nil,
			desc = "AWS region; defaults to AWS_REGION, then AWS_DEFAULT_REGION.",
		},
		base_url = {
			type = "string",
			nullable = true,
			default = nil,
			desc = "Anthropic Messages root; defaults to https://bedrock-runtime.<region>.amazonaws.com/anthropic.",
		},
		credential_cmd = {
			type = "list",
			items = { type = "string" },
			nullable = true,
			default = nil,
			desc = "Command printing credential_process JSON; when set, requests are always SigV4-signed.",
		},
		auth = {
			type = "enum",
			choices = { "bearer", "x-api-key" },
			default = "bearer",
			desc = "Header carrying a Bedrock API key (Bedrock Mantle takes x-api-key).",
		},
	},
	apply = function(ctx, cfg)
		require("provider_bedrock.provider")(ctx, cfg)
	end,
}
