-- Shared setup for the server tests.
-- Every test file is run in its own LuaJIT process from the repository root: `luajit tests/run.lua`.
package.path = "./?.lua;" .. package.path

_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_Dir = require("lua.core.Utils.DirUtils")
_Log = {write = function() end}
_Ticks = 0
-- A fixed seed, so that the tests give the same results each time.
_Random = require("lua.core.Random")(1)
-- The simulator provides this module. The tests replace whatever they use of it.
package.preload["eu07.events"] = function() return {} end

-- The cases and the summary come from CORE; the stand-ins of this repository are added to it.
local helper = require("lua.core.Testing.Test")

---Returns an object on which every field is a function doing nothing. Useful as a stand-in for `_Com` and similar.
---@return table
function helper.noop()
	return setmetatable({}, {__index = function() return function() end end})
end

---Gives the functions of `SchematicIndex` to the given stand-in for an index with its `stations`, whose tracks are indexed.
---What it has itself stays.
---@param index table The stand-in index.
---@return table
function helper.index(index)
	setmetatable(index, {__index = require("lua.core.SchematicIndex")})
	index:indexStationTracks()
	return index
end

---Replaces the stations of the given index, or of a stand-in for it, and indexes their tracks.
---@param index table The index.
---@param stations table<string, table> The stations, by their names.
function helper.setStations(index, stations)
	index.stations = stations
	index:indexStationTracks()
end

---Makes the pathfinding of the given stand-in schematic (`pathfind`, `pathfindTiles`) give routes (see `Route`) made of the lists
---of itineraries its functions give.
---@param schematic table The stand-in schematic.
function helper.routeSchematic(schematic)
	local Route = require("lua.core.Pathfinder.Route")
	for i, name in ipairs({"pathfind", "pathfindTiles"}) do
		local find = schematic[name]
		if find then
			schematic[name] = function(...)
				local itineraries = find(...)
				return itineraries and Route(itineraries) or nil
			end
		end
	end
end

---Returns a stand-in for a train of a dispatcher (see `DispatcherTrain`) which will need the given tracks, for the moves which give way
---to the trains (see `ShuntingJob:findTrainBefore()`).
---@param trackIDs string[] The tracks.
---@param neededIn number? In how many seconds it needs them, 0 by default.
---@param waitsFor string? The timetable ID of the train it waits for, if it does.
---@param busy boolean? Whether it is busy at its stop.
---@return table
function helper.trainOver(trackIDs, neededIn, waitsFor, busy)
	local tracks = {}
	for i, trackID in ipairs(trackIDs) do
		tracks[trackID] = true
	end
	local train = {}
	function train:willGoOver(trackID) return tracks[trackID] == true end
	function train:getTracksAhead() return tracks end
	function train:getNeededIn() return neededIn or 0 end
	function train:isWaitingFor(trainIDs) return waitsFor ~= nil and trainIDs[waitsFor] == true end
	function train:isBusyAtStop() return busy == true end
	function train:isExpectedOn() return false end
	return train
end

---Returns a stand-in for the train tracker where no front is known and a train takes only the tracks with its vehicles on them,
---as if there were no wagons. Each track it is given must have `:getTimetable()`.
---@return table
function helper.simpleTrainTracker()
	local tracker = {}
	function tracker:getHead() return nil end
	function tracker:getChange() return 0 end
	function tracker:hasFrontEnteredSince() return false end
	function tracker:isElectric() return nil end
	function tracker:getConsist() return nil end
	function tracker:getDriverCouplings() return nil end
	function tracker:canReverse() return nil end
	function tracker:canLead() return nil end
	function tracker:getCabChangeLeft() return nil end
	function tracker:hasStood() return true end
	function tracker:getLength() return nil end
	function tracker:getTrainsOnTrack(track)
		local name = track:getTimetable()
		return name and {name} or {}
	end
	function tracker:isOnTrack(timetableID, track)
		return self:getTrainsOnTrack(track)[1] == timetableID
	end
	function tracker:isOnSchematic(timetableID, schematic)
		for trackID, _ in pairs(schematic.index.tracks) do
			local track = _Obj:getTrack(trackID)
			if track and self:isOnTrack(timetableID, track) then
				return true
			end
		end
		return false
	end
	return tracker
end

---Creates a directory, including its parents.
---@param path string The directory path, with `/` as the separator.
function helper.mkdir(path)
	if package.config:sub(1, 1) == "\\" then
		os.execute('mkdir "' .. path:gsub("/", "\\") .. '" 2>nul')
	else
		os.execute("mkdir -p '" .. path .. "'")
	end
end

---Removes a directory with its contents.
---@param path string The directory path, with `/` as the separator.
function helper.rmdir(path)
	if package.config:sub(1, 1) == "\\" then
		os.execute('rmdir /s /q "' .. path:gsub("/", "\\") .. '" 2>nul')
	else
		os.execute("rm -rf '" .. path .. "'")
	end
end

return helper
