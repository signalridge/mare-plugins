local support = assert(load(mare.fs.read("tests/specs/support.lua"), "@tests/specs/support.lua"))()

local describe = mare.test.describe
local it = mare.test.it
local expect = mare.test.expect

support.preload_modules("provider-vertex", { "provider_vertex.site" })
local site = require("provider_vertex.site")

local function env_of(vars)
	return function(name)
		return vars[name]
	end
end

local function resolve(opts, vars)
	return site.resolve(opts, env_of(vars or {}))
end

local function message(fn)
	local ok, err = pcall(fn)
	expect.falsy(ok, "expected an error")
	return type(err) == "table" and err.message or tostring(err)
end

describe("provider-vertex site", function()
	-- goose crates/goose/src/providers/gcpvertexai.rs:981-1025: Claude streams through v1
	-- rawPredict, Gemini through v1beta1 (the google wire adds /models/<id>:streamGenerateContent)
	it("builds each publisher's URL on the location's regional host", function()
		local s = resolve({ project = "test-project", location = "us-east5" })
		expect.eq(
			site.anthropic_url(s, "claude-sonnet-4@20250514"),
			"https://us-east5-aiplatform.googleapis.com/v1/projects/test-project/locations/us-east5/publishers/anthropic/models/claude-sonnet-4@20250514:streamRawPredict"
		)
		s = resolve({ project = "test-project", location = "us-central1" })
		expect.eq(
			site.google_base(s),
			"https://us-central1-aiplatform.googleapis.com/v1beta1/projects/test-project/locations/us-central1/publishers/google"
		)
	end)

	-- vercel packages/google-vertex/src/anthropic/google-vertex-anthropic-provider.ts:245-253 (host
	-- per location); Codex model-provider/src/gcp/gcp_tests.rs:13-24 (location defaults to global)
	it("maps global and the us/eu multi-regions to their hosts", function()
		expect.eq(resolve({ project = "p" }).origin, "https://aiplatform.googleapis.com")
		expect.eq(resolve({ project = "p", location = "us" }).origin, "https://aiplatform.us.rep.googleapis.com")
		expect.eq(resolve({ project = "p", location = "eu" }).origin, "https://aiplatform.eu.rep.googleapis.com")
	end)

	-- vercel packages/google-vertex/src/google-vertex-location-validation.test.ts:14-41; Codex
	-- model-provider/src/gcp/gcp_tests.rs:54-67: a value spliced into the host or the path never
	-- escapes it, so the token is only ever sent to the Vertex host. (vercel's "region\n" case is
	-- left out: values are trimmed first, as Codex does, gcp/mod.rs:208-232.)
	it("rejects a location or project that would leave its URL segment", function()
		for _, location in ipairs({
			"evil.example.com/#",
			"user@internal:8080/#",
			"us-east-1/../..",
			"us east 1",
			"",
		}) do
			expect.match(
				message(function()
					resolve({ project = "p", location = location })
				end),
				"location must be non%-empty and contain only ASCII letters, digits, and hyphens",
				("location %q"):format(location)
			)
		end
		expect.match(
			message(function()
				resolve({}, { GOOGLE_CLOUD_PROJECT = "example-project/other" })
			end),
			"GOOGLE_CLOUD_PROJECT must be non%-empty"
		)
		for _, location in ipairs({ "global", "eu", "us", "us-central1", "us-east5" }) do
			expect.eq(resolve({ project = "p", location = location }).location, location)
		end
	end)

	-- Codex model-provider/src/gcp/gcp_tests.rs:39-52: a missing project says how to set it
	it("explains a missing project", function()
		expect.match(
			message(function()
				resolve({ location = "global" })
			end),
			"GOOGLE_CLOUD_PROJECT"
		)
	end)

	-- Codex model-provider/src/gcp/gcp_tests.rs:69-114: each option outranks its environment
	-- variable on its own, and an empty option does not fall back to the environment
	it("takes each option over its environment variable independently", function()
		local vars = { GOOGLE_CLOUD_PROJECT = "environment-project", GOOGLE_CLOUD_LOCATION = "us-central1" }
		local s = resolve({ project = "configured-project" }, vars)
		expect.eq({ s.project, s.location }, { "configured-project", "us-central1" })
		s = resolve({ location = "us-east4" }, vars)
		expect.eq({ s.project, s.location }, { "environment-project", "us-east4" })
		expect.match(
			message(function()
				resolve({ project = "" }, vars)
			end),
			"project must be non%-empty"
		)
	end)
end)
