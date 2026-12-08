local M = {}

local compiled_cache = setmetatable({}, { __mode = "k" })

local function is_plain_table(t)
	return type(t) == "table" and not mare.json.is_array(t)
end

local function is_array_table(t)
	if type(t) ~= "table" then
		return false
	end
	if mare.json.is_array(t) then
		return true
	end
	-- An unmarked empty table `{}` is a JSON object, never an empty JSON array `[]`.
	if next(t) == nil then
		return false
	end
	local count = 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false
		end
		count = count + 1
	end
	return count == #t
end

function M.compile(schema)
	if type(schema) == "userdata" then
		local ok, compiled = pcall(mare.schema.compile_output, schema)
		if not ok then
			error("schema must be a JSON Schema object", 0)
		end
		return compiled
	end
	if not is_plain_table(schema) then
		error("schema must be a JSON Schema object", 0)
	end
	if schema.type ~= "object" then
		error("schema root must have type = 'object'", 0)
	end
	local cached = compiled_cache[schema]
	if cached ~= nil then
		return cached
	end
	local ok, compiled = pcall(mare.schema.compile_output, schema)
	if not ok then
		error(require("mare_lib").clean_error(compiled), 0)
	end
	compiled_cache[schema] = compiled
	return compiled
end

function M.validate_schema(schema)
	M.compile(schema)
	return true
end

function M.validate_value(schema, value)
	local compiled = M.compile(schema)
	local ok, err = pcall(compiled.validate, compiled, value)
	if ok then
		return true
	end
	return false, require("mare_lib").clean_error(err)
end

local function is_kebab(s)
	return type(s) == "string"
		and s ~= ""
		and #s <= 64
		and s:match("^[a-z][a-z0-9-]*$") ~= nil
		and not s:find("--", 1, true)
		and s:sub(-1) ~= "-"
end

function M.validate_meta(meta)
	if not is_plain_table(meta) then
		return false, "meta must be an object"
	end
	for k in pairs(meta) do
		if k ~= "name" and k ~= "description" and k ~= "when_to_use" and k ~= "phases" then
			return false, "unknown meta field: " .. tostring(k)
		end
	end
	if not is_kebab(meta.name) then
		return false, "meta.name must be a short kebab-case identifier (^[a-z][a-z0-9-]*$)"
	end
	if type(meta.description) ~= "string" or not meta.description:find("%S") then
		return false, "meta.description must be a non-empty string"
	end
	if meta.when_to_use ~= nil and type(meta.when_to_use) ~= "string" then
		return false, "meta.when_to_use must be a string"
	end
	if meta.phases ~= nil then
		if not is_array_table(meta.phases) then
			return false, "meta.phases must be an array"
		end
		for i, p in ipairs(meta.phases) do
			if not is_plain_table(p) then
				return false, ("meta.phases[%d] must be an object"):format(i - 1)
			end
			for pk in pairs(p) do
				if pk ~= "title" and pk ~= "detail" and pk ~= "model" then
					return false, ("meta.phases[%d] unknown field: %s"):format(i - 1, tostring(pk))
				end
			end
			if type(p.title) ~= "string" or not p.title:find("%S") then
				return false, ("meta.phases[%d].title must be a non-empty string"):format(i - 1)
			end
			for _, opt_k in ipairs({ "detail", "model" }) do
				if p[opt_k] ~= nil and type(p[opt_k]) ~= "string" then
					return false, ("meta.phases[%d].%s must be a string"):format(i - 1, opt_k)
				end
			end
		end
	end
	return true
end

return M
