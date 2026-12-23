-- provider-bedrock: SigV4 against published vectors, and the provider on a real llm + anthropic
-- wire host against a loopback server (no AWS account, no live calls).
local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local t = mare.test
local describe, it, expect, after_each = t.describe, t.it, t.expect, t.after_each

support.preload_modules("provider-bedrock", {
	"provider_bedrock.sigv4",
	"provider_bedrock.creds",
	"provider_bedrock.provider",
})
local def = support.load_lua("plugins/provider-bedrock/init.lua")
local sigv4 = require("provider_bedrock.sigv4")

local AK, SK = "AKIDEXAMPLE", "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
local DATE = "20150830T123600Z"
local EMPTY_SHA = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

local function auth(method, path, query, headers, body, region, service)
	return sigv4.authorization({
		method = method,
		path = path,
		query = query,
		headers = headers,
		payload_hash = mare.crypto.sha256(body),
		amz_date = DATE,
		region = region or "us-east-1",
		service = service or "service",
		access_key_id = AK,
		secret_access_key = SK,
	})
end

local function sig(authorization)
	return authorization:match("Signature=(%x+)$")
end

describe("provider-bedrock sigv4", function()
	-- AWS docs signing-key example (docs.aws.amazon.com/IAM/latest/UserGuide/signature-v4-examples.html),
	-- ported from oh-my-pi packages/ai/test/aws-sigv4.test.ts:18-23.
	it("derives the documented signing key", function()
		expect.eq(
			sigv4.hex(sigv4.signing_key(SK, "20150830", "us-east-1", "iam")),
			"c4afb1cc5771d871763a393e44b703571b55cc28424d1a5e86da6ed3c154a4b9"
		)
	end)

	-- AWS Signature Version 4 test suite (aws-sig-v4-test-suite, 2015-08-30 vectors:
	-- get-vanilla, post-vanilla, get-vanilla-query-order-key-case, post-x-www-form-urlencoded;
	-- docs.aws.amazon.com/general/latest/gr/signature-v4-test-suite.html).
	it("matches the AWS SigV4 test suite", function()
		local host = { host = "example.amazonaws.com", ["x-amz-date"] = DATE }
		expect.eq(
			sig(auth("GET", "/", "", host, "")),
			"5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31",
			"get-vanilla"
		)
		expect.eq(
			sig(auth("POST", "/", "", host, "")),
			"5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b",
			"post-vanilla"
		)
		expect.eq(
			sig(auth("GET", "/", "Param2=value2&Param1=value1", host, "")),
			"b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500",
			"get-vanilla-query-order-key-case"
		)
		local form = {
			["Content-Type"] = "application/x-www-form-urlencoded",
			host = "example.amazonaws.com",
			["X-Amz-Date"] = DATE,
		}
		expect.eq(
			auth("POST", "/", "", form, "Param1=value1"),
			"AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, "
				.. "SignedHeaders=content-type;host;x-amz-date, "
				.. "Signature=ff11897932ad3f4e8b18135d722051e5ac45fc38421b1da7b9d196a0fe09473a",
			"post-x-www-form-urlencoded"
		)
	end)

	-- AWS's published IAM ListUsers example, ported from Codex
	-- codex-rs/network-proxy/src/aws_sigv4_tests.rs:62-89.
	it("matches the AWS IAM ListUsers example", function()
		expect.eq(
			sig(auth("GET", "/", "Action=ListUsers&Version=2010-05-08", {
				["content-type"] = "application/x-www-form-urlencoded; charset=utf-8",
				host = "iam.amazonaws.com",
				["x-amz-date"] = DATE,
			}, "", "us-east-1", "iam")),
			"5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
		)
	end)

	-- Encoded names sort by character code, then duplicate values: oh-my-pi
	-- packages/ai/test/aws-sigv4.test.ts:26-34.
	it("canonicalizes the query", function()
		expect.eq(sigv4.canonical_query("x=1&%7B=2"), "%7B=2&x=1")
		expect.eq(sigv4.canonical_query("bar=2&Foo=1"), "Foo=1&bar=2")
		expect.eq(sigv4.canonical_query("a=2&a=1"), "a=1&a=2")
		expect.eq(sigv4.canonical_query(nil), "")
	end)

	-- With x-amz-content-sha256 signed, as Bedrock requires; cross-verified against
	-- @smithy/signature-v4 in oh-my-pi packages/ai/test/aws-sigv4.test.ts:46-71.
	it("signs the payload hash like the AWS SDK", function()
		local get = { host = "example.amazonaws.com", ["x-amz-date"] = DATE, ["x-amz-content-sha256"] = EMPTY_SHA }
		expect.eq(
			sig(auth("GET", "/", "", get, "")),
			"726c5c4879a6b4ccbbd3b24edbd6b8826d34f87450fbbf4e85546fc7ba9c1642"
		)
		local body = '{"hello":"world"}'
		local post = {
			["content-type"] = "application/json",
			host = "example.amazonaws.com",
			["x-amz-date"] = DATE,
			["x-amz-content-sha256"] = mare.crypto.sha256(body),
		}
		expect.eq(
			auth("POST", "/", "", post, body),
			"AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, "
				.. "SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date, "
				.. "Signature=e9744044f72be2a6e5082cdcebb673e0a1daf890c82cc130d46abd3769ca15e0"
		)
	end)
end)

-- Anthropic Messages SSE for one text reply.
local function reply_events(text)
	local events = {
		{
			"message_start",
			{
				type = "message_start",
				message = {
					id = "msg_1",
					type = "message",
					role = "assistant",
					content = {},
					model = "m",
					usage = { input_tokens = 1, output_tokens = 0 },
				},
			},
		},
		{
			"content_block_start",
			{ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } },
		},
		{
			"content_block_delta",
			{ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = text } },
		},
		{ "content_block_stop", { type = "content_block_stop", index = 0 } },
		{
			"message_delta",
			{ type = "message_delta", delta = { stop_reason = "end_turn" }, usage = { output_tokens = 1 } },
		},
		{ "message_stop", { type = "message_stop" } },
	}
	local i = 0
	return function()
		i = i + 1
		local e = events[i]
		return e and { event = e[1], data = mare.json.encode(e[2]) } or nil
	end
end

--- A loopback Bedrock: records each request (raw body included) and answers with `plan[n]`
--- (`{ status, body }`), or a text reply once the plan runs out.
local function bedrock_server(plan)
	local seen = {}
	local server = assert(mare.http.serve({
		token = false,
		handler = function(req)
			seen[#seen + 1] = { method = req.method, path = req.path, headers = req.headers, body = req:body() }
			local step = plan[#seen]
			if step then
				return { status = step.status, headers = { ["content-type"] = "application/json" }, body = step.body }
			end
			return {
				status = 200,
				headers = { ["content-type"] = "text/event-stream" },
				body = reply_events("signed ok"),
			}
		end,
	}))
	return server, seen
end

-- run counters of the credential commands, removed after each case (as sibling specs do)
local scratch = mare.paths.state .. "/bedrock-spec-" .. mare.crypto.random_hex(8)

--- A credential_process command that counts its runs in a file.
local function credential_cmd(json, code)
	mare.fs.mkdir(scratch)
	local counter = scratch .. "/runs-" .. mare.crypto.random_hex(6)
	local script = ("echo run >> '%s'; printf '%%s' '%s'; exit %d"):format(counter, json, code or 0)
	return { "sh", "-c", script }, function()
		local text = mare.fs.read(counter)
		return text and select(2, text:gsub("run", "")) or 0
	end
end

local CREDS_JSON = mare.json.encode({
	Version = 1,
	AccessKeyId = "AKIDBEDROCKSPEC",
	SecretAccessKey = "spec-secret-access-key",
	SessionToken = "spec-session-token",
	Expiration = "2099-01-01T00:00:00Z",
})

local hosts = {}
after_each(function()
	for _, h in ipairs(hosts) do
		h:dispose()
	end
	hosts = {}
	if mare.fs.exists(scratch) then
		mare.fs.remove(scratch, true)
	end
end)

local function bedrock(server, opts)
	local host = t.host({ builtins = { "llm", "provider-anthropic" } })
	hosts[#hosts + 1] = host
	local cfg = { region = "us-west-2", base_url = ("http://127.0.0.1:%d/anthropic"):format(server:port()) }
	for k, v in pairs(opts or {}) do
		cfg[k] = v
	end
	host:load(def, cfg)
	expect.settled(host)
	local llm = assert(host:get("llm"))
	return function()
		return llm:stream({
			model = assert(llm:resolve("bedrock/global.anthropic.claude-sonnet-5-5")),
			no_fallback = true,
			messages = { { role = "user", content = { { type = "text", text = "hi" } } } },
		}, function() end)
	end
end

local function text_of(msg)
	local out = {}
	for _, block in ipairs(msg.content or {}) do
		if block.type == "text" then
			out[#out + 1] = block.text
		end
	end
	return table.concat(out)
end

--- Re-derive a received request's signature from what arrived on the wire.
local function expected_authorization(r, creds)
	local h = r.headers
	return sigv4.authorization({
		method = r.method,
		path = r.path,
		query = "",
		headers = {
			host = h.host,
			["x-amz-date"] = h["x-amz-date"],
			["x-amz-content-sha256"] = h["x-amz-content-sha256"],
			["x-amz-security-token"] = h["x-amz-security-token"],
		},
		payload_hash = h["x-amz-content-sha256"],
		amz_date = h["x-amz-date"],
		region = "us-west-2",
		service = "bedrock",
		access_key_id = creds.AccessKeyId,
		secret_access_key = creds.SecretAccessKey,
	})
end

describe("provider-bedrock requests", function()
	-- The signature covers the bytes on the wire, again on the re-send after a 500: Codex
	-- codex-rs/codex-api/tests/clients.rs:666-688 (authorization runs again on each attempt) and
	-- codex-rs/model-provider/src/amazon_bedrock/auth.rs:319-341 (SigV4 over the final body bytes).
	it("SigV4-signs exactly what is sent, on every dispatch", function()
		local server, seen = bedrock_server({ { status = 500, body = '{"message":"try again"}' } })
		local cmd, runs = credential_cmd(CREDS_JSON)
		local msg = bedrock(server, { credential_cmd = cmd })()
		server:close()
		expect.eq(text_of(msg), "signed ok", tostring(msg.error))
		expect.eq(#seen, 2)
		local creds = mare.json.decode(CREDS_JSON)
		for i, r in ipairs(seen) do
			local h = r.headers
			expect.eq(r.path, "/anthropic/v1/messages", "request " .. i)
			expect.eq(h["x-amz-content-sha256"], mare.crypto.sha256(r.body), "request " .. i .. " body hash")
			expect.eq(h["x-amz-security-token"], "spec-session-token", "request " .. i)
			expect.match(h.authorization, "^AWS4%-HMAC%-SHA256 Credential=AKIDBEDROCKSPEC/%d+/us%-west%-2/bedrock/")
			expect.eq(h.authorization, expected_authorization(r, creds), "request " .. i .. " signature")
			expect.falsy(h["x-api-key"], "request " .. i)
		end
		expect.eq(runs(), 1, "the exported credentials are reused while valid")
	end)

	-- A credential failure fails the request before anything is sent, and the message never
	-- quotes the command's output: Codex codex-rs/model-provider/src/amazon_bedrock/credential_export.rs:72-79
	-- and codex-rs/codex-api/tests/clients.rs:691-724 (a terminal auth error sends nothing).
	it("sends nothing when the credential command fails, without echoing its output", function()
		local server, seen = bedrock_server({})
		for _, case in ipairs({ { "AKIA-LEAKED-STDOUT", 1 }, { "not json AKIA-LEAKED-STDOUT", 0 } }) do
			local cmd = credential_cmd(case[1], case[2])
			local msg = bedrock(server, { credential_cmd = cmd })()
			expect.eq(msg.stop_reason, "error")
			expect.match(tostring(msg.error), "credential command sh")
			expect.falsy(tostring(msg.error):find("LEAKED", 1, true), tostring(msg.error))
		end
		server:close()
		expect.eq(#seen, 0, "an unsigned request went out")
	end)

	-- A 403 (rejected signature, revoked session) drops the exported credentials so the next
	-- request exports again: oh-my-pi packages/ai/src/providers/aws-fetch.ts:80.
	it("exports credentials again after a 403", function()
		local server, seen = bedrock_server({ { status = 403, body = '{"message":"signature mismatch"}' } })
		local cmd, runs = credential_cmd(CREDS_JSON)
		local send = bedrock(server, { credential_cmd = cmd })
		local first = send()
		expect.eq(first.stop_reason, "error")
		expect.eq(runs(), 1)
		expect.eq(text_of(send()), "signed ok")
		server:close()
		expect.eq(#seen, 2)
		expect.eq(runs(), 2, "credentials were not exported again after the 403")
	end)
end)
