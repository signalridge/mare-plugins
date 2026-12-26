# provider-bedrock

Claude on Amazon Bedrock as the `bedrock` provider. Requests go to Bedrock's Anthropic Messages API (`https://bedrock-runtime.<region>.amazonaws.com/anthropic/v1/messages`) through mare's `anthropic-messages` wire, so streaming, tools, thinking and prompt caching behave as with the `anthropic` provider. Needs mare `>=1.3.0` (the endpoint `sign` hook) and the `provider-anthropic` built-in.

```lua
mare.plugins.add {
  { "signalridge/mare-plugins", only = { "provider-bedrock" } },
}
mare.plugin("provider-bedrock", { region = "us-west-2" })
mare.setup { model = "bedrock/global.anthropic.claude-sonnet-5-5" }
```

## Authentication

The first source that applies wins:

1. `credential_cmd` is set: every request is SigV4-signed with the credentials that command prints.
2. A Bedrock API key (`mare login bedrock`, `mare.provider("bedrock", { api_key = ... })`, or `AWS_BEARER_TOKEN_BEDROCK`): sent as `Authorization: Bearer <key>`, with no SigV4 headers.
3. `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` (and `AWS_SESSION_TOKEN` when set) in mare's own environment: SigV4.
4. Otherwise SigV4 with `aws configure export-credentials --format process`, so profiles (`AWS_PROFILE`), SSO, assume-role and instance or container roles resolve through the AWS CLI v2. On EKS and ECS the CLI still receives `AWS_WEB_IDENTITY_TOKEN_FILE`, `AWS_CONTAINER_AUTHORIZATION_TOKEN` and `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`, which mare otherwise drops from child environments.

mare counts Bedrock as configured when one of the first three sources is present, `AWS_PROFILE` is set, or the plugin config names a `region` or `base_url`. For the AWS CLI's default chain without `AWS_PROFILE`, set `region` in `mare.plugin("provider-bedrock", {...})`; an `AWS_REGION` in the environment alone does not count.

A credential command must print [credential_process](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sourcing-external.html) JSON (`AccessKeyId`, `SecretAccessKey`, optional `SessionToken` and `Expiration`). It runs once per validity window (until 5 minutes before `Expiration`; without one, until mare exits), at most every 5 seconds while it fails, and its output never appears in errors. A `403` from Bedrock drops the exported credentials, so the next request exports them again.

SigV4 signs `host`, `x-amz-date`, `x-amz-content-sha256` and, with a session token, `x-amz-security-token`, over the exact request body mare sends, again on every retry. The signing service is `bedrock-mantle` for `bedrock-mantle.*` hosts and `bedrock` otherwise. If credentials cannot be obtained, the request fails before anything is sent.

## Configuration

```lua
mare.plugin("provider-bedrock", {
  region = nil,          -- default AWS_REGION, then AWS_DEFAULT_REGION; required
  base_url = nil,        -- default https://bedrock-runtime.<region>.amazonaws.com/anthropic
  credential_cmd = nil,  -- e.g. { "aws", "configure", "export-credentials", "--format", "process", "--profile", "work" }
  auth = "bearer",       -- header for an API key: "bearer" or "x-api-key" (Bedrock Mantle)
})
```

If a Bedrock route or a proxy in front of it refuses the `anthropic-beta: fine-grained-tool-streaming-…` header, turn it off with `mare.provider("bedrock", { fine_grained_tool_streaming = false })`, as for the `anthropic` provider.

`base_url` reaches other Bedrock Anthropic endpoints, for example Bedrock Mantle (`https://bedrock-mantle.<region>.api.aws/anthropic`, with `auth = "x-api-key"`), a VPC or FIPS endpoint, or a proxy.

## Models

The seeded models are the global cross-region inference profiles `global.anthropic.claude-opus-5-5`, `global.anthropic.claude-sonnet-5-5` (the default) and `global.anthropic.claude-haiku-5-5`, with adaptive thinking efforts as in `provider-anthropic`. Add regional profiles or newer models with `mare.setup { models = { ["bedrock/us.anthropic.<id>"] = { ... } } }` or `mare.model`.

`mare doctor` shows the region, the endpoint and where credentials come from (never the secret).

## Not covered

Bedrock Converse and InvokeModel (binary event streams), the OpenAI-compatible Mantle routes (use a custom `mare.provider` with `wire_api = "responses"` and `AWS_BEARER_TOKEN_BEDROCK`), and listing models online.
