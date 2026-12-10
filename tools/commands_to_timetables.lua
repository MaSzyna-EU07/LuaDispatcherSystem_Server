-- Turns a block of commands pasted into the client at the start of a session (`st`, `ttd`, `spe`) into the skeleton of the file of the timetables
-- of the project (see `Circulations`): each `ttd` and `spe` gives a timetable and a circulation of it alone, starting on its track or at its end of
-- the scenery, with the trainset given right before `ttd`, or right after `spe`, as the blocks are written so. The trainsets
-- given to no timetable, e.g. of a shunting locomotive, go to `trainsets`, which the server puts on the tracks when the session starts too.
-- The chains of the circulations are then written by hand, and the other commands, e.g. `bc`, are left out.
-- Usage, from the root of the repository:
--   luajit tools/commands_to_timetables.lua <commands.txt> [lk2dev_timetables.json]
-- Without the second file, the result is printed. As in the client, the lines between `trainset` and `endtrainset` make one trainset, and empty
-- lines and the ones starting with `#` are skipped.
package.path = "./?.lua;" .. package.path
_Utils = require("lua.core.utils")
local json = require("lua.core.json")

local converter = {}

---Returns the commands of the given text: each line a command, a trainset on several lines joined into one `st` command.
---@param text string The text.
---@return string[]
function converter.readCommands(text)
	local commands, trainset = {}, nil
	for line in (text:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
		line = _Utils.strTrim(line)
		if line:find("^trainset") then
			trainset = line
		elseif line == "endtrainset" and trainset then
			table.insert(commands, "st " .. trainset .. " endtrainset")
			trainset = nil
		elseif line ~= "" and not line:find("^#") then
			if trainset then
				trainset = trainset .. " " .. line
			else
				table.insert(commands, line)
			end
		end
	end
	return commands
end

---Returns the data of the file of the timetables made of the given commands, see the description of this file.
---@param commands string[] The commands.
---@return table
function converter.convert(commands)
	local data = {version = 1, timetables = {}, circulations = {}, trainsets = {}}
	-- The trainsets not taken yet, in their order, and the circulation started by `spe` last, which takes the trainset right after it.
	local trainsets, pendingEntry, previous = {}, nil, nil
	for i, command in ipairs(commands) do
		local name, rest = command:match("^(%S+)%s*(.*)$")
		local trainsetBefore = previous == "st" and not pendingEntry and #trainsets > 0
		if name == "st" then
			if pendingEntry then
				pendingEntry.start.trainset = rest
				pendingEntry = nil
			else
				table.insert(trainsets, rest)
			end
		elseif name == "ttd" then
			local track, number, time, timetable = rest:match("^(%S+)%s+(%S+)%s+(%S+)%s+(.+)$")
			if track then
				local timetableData = json.decode(timetable)
				timetableData.start = time
				data.timetables[number] = timetableData
				table.insert(data.circulations, {id = number, start = {track = track, trainset = trainsetBefore and table.remove(trainsets) or nil}, timetables = {number}})
			end
			pendingEntry = nil
		elseif name == "spe" then
			local schematic, exitID, number, time, timetable = rest:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(.+)$")
			if schematic then
				local timetableData = json.decode(timetable)
				timetableData.start = time
				data.timetables[number] = timetableData
				pendingEntry = {id = number, start = {sceneryEnd = schematic .. " " .. exitID}, timetables = {number}}
				table.insert(data.circulations, pendingEntry)
			end
		else
			pendingEntry = nil
		end
		previous = name
	end
	for i, trainset in ipairs(trainsets) do
		table.insert(data.trainsets, trainset)
	end
	if #data.trainsets == 0 then
		data.trainsets = nil
	end
	return data
end

-- Run as the tool, not loaded by its test.
if arg and arg[0] and arg[0]:find("tools/commands_to_timetables%.lua$") then
	local input, output = arg[1], arg[2]
	assert(input, "Usage: luajit tools/commands_to_timetables.lua <commands.txt> [lk2dev_timetables.json]")
	local text = assert(_Utils.loadFile(input), "Cannot read " .. input)
	local result = _Utils.jsonBeautify(json.encode(converter.convert(converter.readCommands(text))))
	if output then
		_Utils.saveFile(output, result)
		print("Written: " .. output)
	else
		print(result)
	end
end

return converter
