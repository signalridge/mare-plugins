-- Shared 512 KiB RPC/panel payload sizing and UTF-8 field clipping for schedule responses.
local M = {
	MAX_BYTES = 512 * 1024,
}

function M.encoded_size(val, max_bytes)
	local limit = max_bytes or M.MAX_BYTES
	local ok_enc, encoded = pcall(mare.json.encode_strict, val)
	if ok_enc and type(encoded) == "string" then
		return #encoded
	end
	return limit + 1
end

function M.clip_str(s, max_bytes)
	if type(s) ~= "string" then
		return s, false
	end
	return require("mare_lib").truncate_utf8(s, { max_bytes = max_bytes, keep = "head" })
end

return M
