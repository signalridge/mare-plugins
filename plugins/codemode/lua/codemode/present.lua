local function contains_text(blocks, needle)
	for _, block in ipairs(blocks) do
		if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
			if block.text:find(needle, 1, true) then
				return true
			end
		end
	end
	return false
end

local CONTENT_TRUNCATION_SUFFIX = "\n[script output truncated to this call's budget]"
local ERROR_TRUNCATION_SUFFIX = "\n[error truncated to this call's budget]"

local function clean_error(err)
	local lib = require("mare_lib")
	local text = type(lib.clean_error) == "function" and lib.clean_error(err)
		or (type(err) == "string" and err or tostring(err or ""))
	while true do
		local prev = text
		while text:sub(1, 15) == "runtime error: " do
			text = text:sub(16)
		end
		text = text:gsub("\r?\nstack traceback:.*$", "")
		text = text:gsub("^%s*stack traceback:.*$", "")
		local stripped = text:gsub('^%s*%[string "[^"]*"%]:%d+:%s*', "")
		if stripped == text then
			stripped = text:gsub("^%s*sandbox:%d*:?%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?%a:[^:\r\n]-%.lua:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?[^:\r\n]-%.lua:%d+:%s*", "")
		end
		if stripped == text then
			stripped = text:gsub("^%s*@?[^:\r\n]-plugins/[^:\r\n]-:%d+:%s*", "")
		end
		if type(lib.clean_error) == "function" then
			stripped = lib.clean_error(stripped)
		end
		text = stripped:match("^%s*(.-)%s*$") or ""
		if text == prev or text == "" then
			break
		end
	end
	return text
end

local function cut_bytes(text, limit)
	if limit <= 0 or text == "" then
		return ""
	end
	if mare and mare.text and type(mare.text.cut) == "function" then
		return mare.text.cut(text, limit, { unit = "bytes" })
	end
	if #text <= limit then
		return text
	end
	return text:sub(1, limit)
end

local function bound_error(err, error_cap)
	if error_cap <= 0 then
		return ""
	end
	if #err <= error_cap then
		return err
	end
	if error_cap <= #ERROR_TRUNCATION_SUFFIX then
		if error_cap >= 8 then
			local prefix = cut_bytes(err, error_cap - 3)
			if prefix ~= "" then
				return prefix .. "..."
			end
		end
		return cut_bytes(err, error_cap)
	end
	return cut_bytes(err, error_cap - #ERROR_TRUNCATION_SUFFIX) .. ERROR_TRUNCATION_SUFFIX
end

local function truncate_content(blocks, budget)
	local kept = {}
	local remaining = budget
	local truncated = false
	for _, block in ipairs(blocks) do
		if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
			if not truncated then
				if #block.text <= remaining then
					kept[#kept + 1] = block
					remaining = remaining - #block.text
				elseif remaining > #CONTENT_TRUNCATION_SUFFIX then
					kept[#kept + 1] = {
						type = "text",
						text = cut_bytes(block.text, remaining - #CONTENT_TRUNCATION_SUFFIX)
							.. CONTENT_TRUNCATION_SUFFIX,
					}
					remaining = 0
					truncated = true
				else
					kept[#kept + 1] = {
						type = "text",
						text = remaining > 0 and cut_bytes(block.text, remaining) or "",
					}
					remaining = 0
					truncated = true
				end
			end
		else
			kept[#kept + 1] = block
		end
	end
	return kept
end

local function is_raw_error_block(block, index, total, raw_err, cleaned_err)
	if type(block) ~= "table" or block.type ~= "text" or type(block.text) ~= "string" then
		return false
	end
	local txt = block.text
	if txt == raw_err then
		return true
	end
	if txt ~= "" and (#txt >= 16 or index == total) and raw_err:sub(1, #txt) == txt then
		return true
	end
	if
		type(cleaned_err) == "string"
		and cleaned_err ~= ""
		and txt ~= cleaned_err
		and clean_error(txt) == cleaned_err
	then
		return true
	end
	return false
end

return function(cell, max_output_tokens)
	local label = cell.status == "running" and ("Script running with cell ID " .. tostring(cell.cell_id or ""))
		or cell.status == "completed" and "Script completed"
		or cell.status == "cancelled" and "Script terminated"
		or "Script failed"
	local max_bytes = type(max_output_tokens) == "number" and math.max(0, math.floor(max_output_tokens * 4)) or 40000
	local raw_err = type(cell.error) == "string" and cell.error ~= "" and cell.error or nil
	local cleaned_err = type(cell.error) == "string" and clean_error(cell.error) or nil
	local has_error = type(cleaned_err) == "string" and cleaned_err ~= ""
	local stop_unconfirmed = cell.stop_unconfirmed == true
	local unconfirmed_msg = stop_unconfirmed and (has_error and cleaned_err or "Script stop is unconfirmed") or nil

	-- When an error is present under a tiny budget, never let the generic status label starve the error.
	if has_error and max_bytes < #label + math.min(#cleaned_err, 8) then
		label = ""
	elseif #label > max_bytes then
		label = cut_bytes(label, max_bytes)
	end
	local remaining = math.max(0, max_bytes - #label)

	-- Reserve the error budget first so bounded errors are never dropped or pushed past total budget.
	local bounded_err = nil
	if stop_unconfirmed then
		bounded_err = unconfirmed_msg
		remaining = math.max(0, remaining - #bounded_err)
	elseif has_error then
		local error_cap = math.min(512, math.max(64, math.floor(max_bytes / 2)))
		if error_cap > remaining then
			error_cap = remaining
		end
		bounded_err = bound_error(cleaned_err, error_cap)
		remaining = math.max(0, remaining - #bounded_err)
	end

	local raw_blocks = type(cell.content) == "table" and cell.content or {}
	local body_blocks = {}
	local details_blocks = {}
	local content_changed = false
	for i, block in ipairs(raw_blocks) do
		if raw_err and is_raw_error_block(block, i, #raw_blocks, raw_err, cleaned_err) then
			content_changed = true
			if has_error then
				details_blocks[#details_blocks + 1] = { type = "text", text = cleaned_err }
			end
		else
			body_blocks[#body_blocks + 1] = block
			details_blocks[#details_blocks + 1] = block
		end
	end

	local kept_blocks = truncate_content(body_blocks, remaining)
	local content = {}
	if label ~= "" then
		content[#content + 1] = { type = "text", text = label }
	end
	for _, block in ipairs(kept_blocks) do
		content[#content + 1] = block
	end
	if
		bounded_err
		and bounded_err ~= ""
		and not contains_text(kept_blocks, cleaned_err)
		and not contains_text(kept_blocks, bounded_err)
	then
		content[#content + 1] = { type = "text", text = bounded_err }
	end
	local is_error = cell.is_error
	if is_error == nil then
		is_error = cell.status == "failed" or cell.status == "cancelled" or has_error
	end
	local details = cell
	if cleaned_err ~= cell.error or content_changed then
		details = {}
		for k, v in pairs(cell) do
			details[k] = v
		end
		details.error = (cleaned_err and cleaned_err ~= "") and cleaned_err or nil
		if content_changed then
			details.content = details_blocks
		end
	end
	return { content = content, is_error = is_error, details = details }
end
