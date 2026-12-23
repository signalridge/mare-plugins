# provider-vertex

Registers the `vertex` model provider for Google Cloud Vertex AI. Claude models (`claude-*`) go through Vertex's Anthropic publisher (`:streamRawPredict`) on the core `anthropic-messages` wire; every other model goes through the Google publisher (`:streamGenerateContent`) on the core `google-generate` wire. Both send a Google OAuth access token as `Authorization: Bearer`.

## Setup

```lua
mare.plugins.add {
  { "signalridge/mare-plugins", only = { "provider-vertex" },
    opts = { ["provider-vertex"] = { project = "my-project", location = "us-east5" } } },
}
mare.setup { model = "vertex/claude-sonnet-5-5" }
```

Run `gcloud auth application-default login` once. Requests then use `gcloud auth application-default print-access-token`, run at most once at a time and cached in memory for 50 minutes. A `401` runs it again and resends the request once.

To use another token source, set `api_key` on the provider. It takes a literal, an environment variable name, or a `{ cmd = … }` helper, and it replaces the gcloud default:

```lua
mare.provider("vertex", { api_key = { cmd = { "gcloud", "auth", "print-access-token" }, refresh_interval_ms = 3000000 } })
```

If the token command fails, the request is not sent. The error gives the exit status, never the command's output. `mare doctor` shows the project, location, host and token source, never the token.

## Configuration

- `project` (`string | nil`): Google Cloud project id. Default: `GOOGLE_CLOUD_PROJECT`, then `GCLOUD_PROJECT`. Without a project, requests fail before anything is sent. Once a project resolves, from this option or from those variables, the provider counts as configured, so with no other provider configured `vertex/gemini-4-argon` can become the fallback default model.
- `location` (`string | nil`): Vertex AI location. Default: `GOOGLE_CLOUD_LOCATION`, then `"global"`. `global` uses `aiplatform.googleapis.com`, `us` and `eu` use `aiplatform.<l>.rep.googleapis.com`, and any other location uses `<l>-aiplatform.googleapis.com`. Project and location may contain only ASCII letters, digits and hyphens.
- `base_url` (`string | nil`): replaces `https://<host>`, for example with a proxy or a Private Service Connect endpoint. The `/v1…/projects/<p>/locations/<l>/publishers/…` path is still added.
- `model_routes` (`map`, default `{ ["claude-*"] = "anthropic" }`): globs over model ids that pick the `anthropic` route. Every other model takes `google`. `mare.model { provider = "vertex", id = "…", route = "anthropic" }` routes a single model.

Claude uses the `v1` API and Gemini uses `v1beta1`, which the global endpoint requires. The Claude request body leaves out `model` and adds `anthropic_version = "vertex-2023-10-16"`.

## Models

The built-in models are `gemini-4-argon` (the default), `gemini-4-carbon`, `claude-opus-5-5` and `claude-sonnet-5-5`. Add others with `mare.setup { models = { ["vertex/<id>"] = { … } } }`. Effort levels follow the wire of each model's route, the same way they do for `provider-google` and `provider-anthropic`.

## Requirements

Injects `llm`. Requires the core `provider-anthropic` and `provider-google` plugins, which register the two wires. If one of them is disabled, its route reports `plugin … is disabled`. The default token source needs the `gcloud` CLI.
