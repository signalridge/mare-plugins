-- What an agent is doing, as display lines: a bounded ring its driver feeds and the live card reads.
local MAX_LINES = 200
local LIVE_LINES = 20
local FLUSH_MS = 100

---@class external_agents.Activity
---@field lines {id?: string, text: string}[] oldest first
---@field dirty boolean whether a change is waiting for `follow`
---@field changed mare.Sender
---@field changes mare.Receiver
local Activity = {}
Activity.__index = Activity

local M = {}

---@return external_agents.Activity
function M.new()
	local tx, rx = mare.task.channel()
	return setmetatable({ lines = {}, dirty = false, changed = tx, changes = rx }, Activity)
end

local function last_line(lines, id)
	for i = #lines, 1, -1 do
		if lines[i].id == id then
			return lines[i]
		end
	end
end

local function touch(self)
	if not self.dirty then
		self.dirty = true
		self.changed:send(true)
	end
end

---@param text string
---@param id? string the item this line belongs to
function Activity:push(text, id)
	local line = { id = id, text = text }
	self.lines[#self.lines + 1] = line
	if #self.lines > MAX_LINES then
		table.remove(self.lines, 1)
	end
	touch(self)
	return line
end

--- Show `text` as the one line of item `id`, in place when it already has one.
---@param id string
---@param text string
function Activity:set(id, text)
	local line = last_line(self.lines, id)
	if line then
		line.text = text
		touch(self)
	else
		self:push(text, id)
	end
end

--- Add streamed text to item `id`; its first piece continues the item's last line.
---@param id string
---@param delta string
function Activity:stream(id, delta)
	local line = last_line(self.lines, id)
	local continues = true
	for piece in (delta .. "\n"):gmatch("(.-)\n") do
		if line and (continues or line.text == "") then
			line.text = line.text .. piece
		else
			line = self:push(piece, id)
		end
		continues = false
	end
	touch(self)
end

--- The last `count` lines that are not blank.
---@param count integer
---@return string
function Activity:tail(count)
	local shown = {}
	for i = #self.lines, 1, -1 do
		if #shown == count then
			break
		elseif self.lines[i].text:find("%S") then
			table.insert(shown, 1, self.lines[i].text)
		end
	end
	return table.concat(shown, "\n")
end

--- Report the latest lines as they change, one report per interval. Runs until it is aborted.
---@async
---@param update fun(partial: {output: string})
function Activity:follow(update)
	while self.changes:recv() do
		self.dirty = false
		update({ output = self:tail(LIVE_LINES) })
		mare.task.sleep(FLUSH_MS)
	end
end

return M
