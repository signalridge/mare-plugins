local limits = { yield_time_ms = 600000, max_output_tokens = 1000000 }

local function validate_integer_option(options, key, prefix)
	local value = options[key]
	if value ~= nil then
		assert(
			math.type(value) == "integer" and value >= 0 and value <= limits[key],
			"invalid " .. prefix .. " option: " .. key
		)
	end
end

return { validate_integer_option = validate_integer_option }
