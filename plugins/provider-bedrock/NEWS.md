# provider-bedrock news

## 1.1.4

- Initial release of `provider-bedrock`: Claude on Amazon Bedrock through its Anthropic Messages API as the `bedrock` provider, authenticated with a Bedrock API key (bearer) or AWS SigV4 signing (credentials from `credential_cmd`, the `AWS_*` environment variables or `aws configure export-credentials`). Needs mare `>=1.3.0` for the endpoint `sign` hook (`signalridge/mare#1171`).
