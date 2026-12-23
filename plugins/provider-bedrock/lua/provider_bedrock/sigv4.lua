-- AWS Signature Version 4 over a prepared request: header-based signing with a full payload
-- hash. Pure functions, HMAC-SHA256 composed from `mare.crypto.sha256` (hex). Structure after
-- oh-my-pi packages/ai/src/providers/aws-sigv4.ts:98-131,145-206.
local M = {}

local ALGORITHM = "AWS4-HMAC-SHA256"

local function unhex(hex)
	return (hex:gsub("%x%x", function(pair)
		return string.char(tonumber(pair, 16))
	end))
end

local function xor_pad(key, byte)
	return (key:gsub(".", function(c)
		return string.char(c:byte() ~ byte)
	end))
end

--- Lowercase hex of raw bytes.
function M.hex(raw)
	return (raw:gsub(".", function(c)
		return ("%02x"):format(c:byte())
	end))
end

--- HMAC-SHA256 (RFC 2104) of `msg` under `key`; raw 32-byte digest.
function M.hmac(key, msg)
	if #key > 64 then
		key = unhex(mare.crypto.sha256(key))
	end
	key = key .. string.rep("\0", 64 - #key)
	local inner = unhex(mare.crypto.sha256(xor_pad(key, 0x36) .. msg))
	return unhex(mare.crypto.sha256(xor_pad(key, 0x5c) .. inner))
end

--- The signing key: HMAC chain kSecret → kDate → kRegion → kService → kSigning (raw bytes).
function M.signing_key(secret, short_date, region, service)
	local k = M.hmac("AWS4" .. secret, short_date)
	k = M.hmac(k, region)
	k = M.hmac(k, service)
	return M.hmac(k, "aws4_request")
end

-- RFC 3986 unreserved characters stay; everything else is %XX (uppercase hex).
local function encode(s)
	return (s:gsub("[^%w%-%._~]", function(c)
		return ("%%%02X"):format(c:byte())
	end))
end

local function decode(s)
	return (s:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

--- The path as sent (`/` when empty). Bedrock's paths carry no characters that SigV4 would
--- encode again, so no further escaping is applied.
function M.canonical_path(path)
	return (path == nil or path == "") and "/" or path
end

--- Query pairs encoded, then sorted by encoded name and value (AWS "create a canonical request").
function M.canonical_query(query)
	local pairs_ = {}
	for part in (query or ""):gmatch("[^&]+") do
		local k, v = part:match("^([^=]*)=?(.*)$")
		pairs_[#pairs_ + 1] = { encode(decode(k)), encode(decode(v)) }
	end
	table.sort(pairs_, function(a, b)
		if a[1] ~= b[1] then
			return a[1] < b[1]
		end
		return a[2] < b[2]
	end)
	for i, p in ipairs(pairs_) do
		pairs_[i] = p[1] .. "=" .. p[2]
	end
	return table.concat(pairs_, "&")
end

--- The `Authorization` header value for a request.
--- `r`: method, path, query, headers (every header to sign, any case; must include host and
--- x-amz-date; values as sent), payload_hash (hex), amz_date (YYYYMMDDTHHMMSSZ), region, service,
--- access_key_id, secret_access_key.
function M.authorization(r)
	local names, values = {}, {}
	for name, value in pairs(r.headers) do
		local lower = string.lower(name)
		names[#names + 1] = lower
		values[lower] = tostring(value)
	end
	table.sort(names)
	local canonical_headers = {}
	for i, name in ipairs(names) do
		canonical_headers[i] = name .. ":" .. values[name] .. "\n"
	end
	local signed_headers = table.concat(names, ";")
	local canonical_request = table.concat({
		string.upper(r.method),
		M.canonical_path(r.path),
		M.canonical_query(r.query),
		table.concat(canonical_headers),
		signed_headers,
		r.payload_hash,
	}, "\n")
	local short_date = r.amz_date:sub(1, 8)
	local scope = ("%s/%s/%s/aws4_request"):format(short_date, r.region, r.service)
	local string_to_sign = table.concat({ ALGORITHM, r.amz_date, scope, mare.crypto.sha256(canonical_request) }, "\n")
	local key = M.signing_key(r.secret_access_key, short_date, r.region, r.service)
	local signature = M.hex(M.hmac(key, string_to_sign))
	return ("%s Credential=%s/%s, SignedHeaders=%s, Signature=%s"):format(
		ALGORITHM,
		r.access_key_id,
		scope,
		signed_headers,
		signature
	)
end

return M
