-- The replay key of an agent() call: sha256 over a canonical JSON form of its script-level input.
local M = {}

--- JSON with sorted object keys and no whitespace, so equal values always encode the same.
function M.encode(value)
	if type(value) ~= "table" then
		return mare.json.encode_strict(value)
	end
	local parts = {}
	if mare.json.is_array(value) or #value > 0 then
		for i, item in ipairs(value) do
			parts[i] = M.encode(item)
		end
		return "[" .. table.concat(parts, ",") .. "]"
	end
	local keys = {}
	for key in pairs(value) do
		keys[#keys + 1] = key
	end
	table.sort(keys)
	for i, key in ipairs(keys) do
		parts[i] = mare.json.encode_strict(key) .. ":" .. M.encode(value[key])
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function declared_tools(tools)
	if tools == nil then
		return nil
	end
	local seen, out = {}, mare.json.array({})
	for _, name in ipairs(tools) do
		if not seen[name] then
			seen[name] = true
			out[#out + 1] = name
		end
	end
	table.sort(out)
	return out
end

--- Hash what the script asked for. `input` is `{prompt, type, model?, effort?, system?, tools?, cwd?,
--- schema?}`: model, effort and system after the type and phase defaults, tools and cwd as declared.
--- What the calling turn contributes (its tool ceiling, runtime model, resolved cwd) must stay out:
--- another caller resuming the run would then reuse nothing.
function M.input_hash(input)
	return mare.crypto.sha256(M.encode({
		prompt = input.prompt,
		type = input.type,
		model = input.model,
		effort = input.effort,
		system = input.system,
		tools = declared_tools(input.tools),
		cwd = input.cwd,
		schema = input.schema,
	}))
end

return M
