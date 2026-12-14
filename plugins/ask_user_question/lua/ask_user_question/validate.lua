local M = {}
local function nonblank(field, value)
	assert(
		type(value) == "string" and value:match("%S") and utf8.len(value),
		("%s must be a non-empty valid UTF-8 string"):format(field)
	)
end
function M.validate(qs)
	assert(type(qs) == "table", "questions must be an array")
	local ids = {}
	for _, q in ipairs(qs) do
		nonblank("id", q.id)
		nonblank("header", q.header)
		nonblank("question", q.question)
		assert(not ids[q.id], "duplicate question id")
		ids[q.id] = true
		local labels, recommendations = {}, 0
		for _, o in ipairs(q.options) do
			nonblank("option.label", o.label)
			local trimmed_label = o.label:match("^%s*(.-)%s*$")
			assert(trimmed_label:lower() ~= "other", "Other is supplied by the UI; use distinct option labels")
			nonblank("option.description", o.description)
			assert(not labels[trimmed_label], "duplicate option label")
			labels[trimmed_label] = true
			if o.preview ~= nil then
				nonblank("option.preview", o.preview)
			end
			if o.recommended then
				recommendations = recommendations + 1
			end
		end
		assert(recommendations <= 1, "at most one recommended option")
	end
end
return M
