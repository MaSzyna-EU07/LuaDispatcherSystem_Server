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
local TimetableFile = require("lua.core.TimetableFile")

local converter = {}

---Returns the commands of the given text, see `TimetableFile.readCommands()`.
converter.readCommands = TimetableFile.readCommands

---Returns the data of the file of the timetables made of the given commands, see `TimetableFile.fromCommands()`.
converter.convert = TimetableFile.fromCommands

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
