-- Runs the server outside the simulator, for the tools: stand-ins for the simulator, loading a project, and building a situation on it,
-- e.g. one taken from the log of a session (see "Tools" in README.md). Run the tools from the root of the repository.
package.path = "./?.lua;" .. package.path
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_Dir = require("lua.core.Utils.DirUtils")
_TileDB = require("lua.core.TileDatabase")()
local Time = require("lua.core.Time")
local json = require("lua.core.json")
local ProjectMigration = require("lua.core.ProjectMigration")
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")

local world = {}

---The lines written to the log, in order.
---@type {text: string, severity: LogSeverity?}[]
world.log = {}

_CurrentTime = Time.hm(10, 0)
_Ticks = 0
-- A fixed seed, so that the tools give the same results each time. To replay the random decisions of a session,
-- set `_Random = Random(<seed>)` with the seed from `log.txt` (`[RANDOM] Session seed: <seed>`).
_Random = require("lua.core.Random")(1)
_Log = {write = function(text, severity)
	table.insert(world.log, {text = tostring(text), severity = severity})
end}
-- A vehicle is a table: `{timetable = "ROJ1"}` for a vehicle with a driver, `{}` for a wagon, which does not tell its train,
-- as in the simulator (see `API:trainGetName()`). The other calls to the simulator do nothing.
_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function(_, vehicle) return vehicle.timetable end,
}, {__index = function() return function() end end})
_Com = setmetatable({}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end

---Creates empty objects and an empty map index. Called when this module is loaded, and can be called again to start over.
---A tool can wrap the methods of `_Obj` after this, e.g. to see the order in which the objects are added.
function world.reset()
	_Obj = Objects()
	_MapIndex = MapIndex()
	world.log = {}
end

---Loads all schematics of the given project file, in the order of their shortcuts, as `main.lua` does, and generates the map index.
---@param path string The path to the project file (`.json`).
---@param generateLinks boolean? Whether to generate the next default semaphores and the blockades too, as when the simulator loads the project.
function world.loadProject(path, generateLinks)
	local projData = assert(_Utils.loadJson(path), "Could not load the project file " .. tostring(path))
	ProjectMigration.migrate(projData)
	for i, shortcut in ipairs(_Utils.tableGetSortedKeys(projData.stations)) do
		local data = projData.stations[shortcut]
		local schematic = _Obj:getSchematic(data.shortcut) or _Obj:addSchematic(data.shortcut)
		schematic:reload(data)
	end
	_MapIndex:generate(_Obj:getSchematics())
	if generateLinks then
		for i, name in ipairs(_Obj:getSchematicList()) do
			_Obj:getSchematic(name):generateSemaphoreNextDefaults()
		end
		for i, name in ipairs(_Obj:getSchematicList()) do
			_Obj:getSchematic(name):generateBlockades()
		end
	end
end

---Sets the simulation time.
---@param h integer The hour.
---@param m integer The minute.
function world.setTime(h, m)
	_CurrentTime = Time.hm(h, m)
end

---Gives a train a timetable, as the `ttd` command does. The data is the JSON text of that command in the log of a session.
---@param id string The timetable ID (train number), e.g. `"ROJ11899"`.
---@param startTime string The starting time, e.g. `"10:05"`.
---@param data string|table The timetable data, as JSON text or a table.
---@return Timetable
function world.addTimetable(id, startTime, data)
	if type(data) == "string" then
		data = json.decode(data)
	end
	return _Obj:addTimetable(id, data, startTime)
end

---Puts a vehicle on a track, without marking the track as occupied, as when the simulator has not reported it yet:
---a vehicle of the given train with a driver, or a wagon if no train is given.
---@param trackID string The track ID.
---@param timetableID string? The timetable ID of the train.
function world.addVehicle(trackID, timetableID)
	_Obj:assertGetTrack(trackID).vehicles[{timetable = timetableID}] = 1
end

---Puts a vehicle on a track, as `world.addVehicle()` does, and marks the track as occupied.
---@param trackID string The track ID.
---@param timetableID string? The timetable ID of the train.
function world.occupy(trackID, timetableID)
	world.addVehicle(trackID, timetableID)
	_Obj:assertGetTrack(trackID).occupied = true
end

---Removes all vehicles from a track and marks it as free.
---@param trackID string The track ID.
function world.free(trackID)
	local track = _Obj:assertGetTrack(trackID)
	track.vehicles = {}
	track.occupied = false
end

---Puts the front of a train on a track, having come from another one, as the train tracker would have seen it (`[TRAIN TRACKER]` in the log).
---Without `from`, the direction of the train is not known.
---@param timetableID string The timetable ID of the train.
---@param trackID string The track the front is on.
---@param fromID string? The track the front has come from.
function world.place(timetableID, trackID, fromID)
	_Obj.trainTracker.heads[timetableID] = {track = trackID, from = fromID}
end

---Returns the lines of the log which contain the given text (a plain text, not a pattern).
---@param text string The text.
---@return string[]
function world.findInLog(text)
	local lines = {}
	for i, line in ipairs(world.log) do
		if line.text:find(text, 1, true) then
			table.insert(lines, line.text)
		end
	end
	return lines
end

world.reset()

return world
