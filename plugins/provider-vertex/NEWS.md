# provider-vertex news

## 1.1.4

- New plugin: the `vertex` provider runs Claude (Anthropic Messages over `:streamRawPredict`) and Gemini (`v1beta1` `:streamGenerateContent`) on Google Vertex AI. By default it gets a token from gcloud Application Default Credentials, caches it, and refreshes it on a 401. A configured `api_key` replaces that default (`signalridge/mare#1171`).
