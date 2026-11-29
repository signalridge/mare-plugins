local M = {}

function M.remove_committed_prefix(items, last_id)
	for index, item in ipairs(items) do
		if item.id == last_id then
			for _ = 1, index do
				table.remove(items, 1)
			end
			break
		end
	end
end

return M
