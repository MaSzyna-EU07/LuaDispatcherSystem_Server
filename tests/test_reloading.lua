-- Reloading schematics: blockades and automatic next semaphores which go through several schematics, and tiles without tracks.
local T = dofile("tests/helper.lua")
local json = require("lua.core.json")
-- `main.lua` sets up the real logger when loaded; keep the test output quiet.
local realPrint = print
print = function() end
require("lua.main")
print = realPrint
local Severity = require("lua.core.Utils.LogSeverity")
-- The errors and the failures written to the log.
local errors, failures = {}, {}
_Log = {write = function(text, severity)
	if severity == Severity.ERROR then
		table.insert(errors, text)
	elseif severity == Severity.FAIL then
		table.insert(failures, text)
	end
end}
_Com = T.noop()
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")

-- Station ST1 with the generator of the blockade B, the line LN with the block semaphore L_1,
-- and station ST2 with the entrance semaphore S2_A, which ends the blockade:
-- ST1: S1 | gen A1 | exit E  ->  LN: A1 A1 L_1 L2 L2 exit W2  ->  ST2: exit E (L2) | S2_A X2 | S2
local function stationOne(generator)
	return {name = "One", shortcut = "ST1", w = 3, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "S1", stationName = "One", stationTrack = "1", trainTarget = true},
		["2,1"] = generator and {id = "blockade3", trackID = "A1", blockadeID = "B"} or {id = "track-", trackID = "A1"},
		["3,1"] = {id = "arrow3", trackID = "A1", warpID = "E", warp = "LN", warpTargetID = "W"},
	}}
end
---@param sections integer The number of block sections after the first one, each starting with a block semaphore.
local function line(sections)
	local tiles = {
		["1,1"] = {id = "arrow7", trackID = "A1", warpID = "W", warp = "ST1", warpTargetID = "E"},
		["2,1"] = {id = "track-", trackID = "A1"},
	}
	for i = 1, sections do
		tiles[(i * 2 + 1) .. ",1"] = {id = "semaphore3", trackID = "L" .. (i + 1), semaphoreID = "L_" .. i}
		tiles[(i * 2 + 2) .. ",1"] = {id = "track-", trackID = "L" .. (i + 1)}
	end
	local w = sections * 2 + 3
	tiles[w .. ",1"] = {id = "arrow3", trackID = "L" .. (sections + 1), warpID = "W2", warp = "ST2", warpTargetID = "E"}
	return {name = "Line", shortcut = "LN", w = w, h = 1, tiles = tiles}
end
local function stationTwo(entranceID)
	return {name = "Two", shortcut = "ST2", w = 3, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "L2", warpID = "E", warp = "LN", warpTargetID = "W2"},
		["2,1"] = {id = "semaphore3", trackID = "X2", semaphoreID = entranceID, semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "S2", stationName = "Two", stationTrack = "1", trainTarget = true},
	}}
end

local project
_Filename = "test.lua"
-- The project file is read as text and decoded, so that its text can be written to the log file of the session.
_Utils.loadFile = function() return json.encode(project) end
---Loads all schematics of a new project.
local function load()
	_Obj = Objects()
	_MapIndex = MapIndex()
	project = {version = 6, stations = {ST1 = stationOne(true), LN = line(1), ST2 = stationTwo("S2_A")}}
	_LoadSchematics()
end

T.test("reloading a schematic which a blockade goes through generates that blockade again", function()
	load()
	local old = assert(_Obj:getBlockade("B"))
	assert(#old.blocks == 2, "blocks: " .. #old.blocks)
	project.stations.LN = line(2)
	_LoadSchematics("LN")
	local new = assert(_Obj:getBlockade("B"))
	assert(new ~= old and #new.blocks == 3, "blocks: " .. #new.blocks)
end)

T.test("reloading a schematic scans the next semaphores leading into it again", function()
	load()
	assert(_Obj:getSemaphore("L_1").nextDefault == "S2_A")
	project.stations.ST2 = stationTwo("S2_B")
	_LoadSchematics("ST2")
	assert(_Obj:getSemaphore("L_1").nextDefault == "S2_B", tostring(_Obj:getSemaphore("L_1").nextDefault))
end)

T.test("a next semaphore set in the editor is not replaced by the scan", function()
	load()
	project.stations.LN.tiles["3,1"].semaphoreNext = "S9"
	_LoadSchematics("LN")
	assert(_Obj:getSemaphore("L_1").nextDefault == "S9")
end)

T.test("a blockade whose generator has been removed is removed too", function()
	load()
	local old = assert(_Obj:getBlockade("B"))
	project.stations.ST1 = stationOne(false)
	_LoadSchematics("ST1")
	assert(_Obj:getBlockade("B") == nil)
	-- It no longer controls its semaphores.
	local occupied = false
	old.occupyBlock = function() occupied = true end
	_Obj:getTrack("L2"):call("busy")
	assert(not occupied)
end)

T.test("reloading a schematic which is not in the project file is reported", function()
	load()
	errors = {}
	_LoadSchematics("XX")
	assert(#errors == 1 and errors[1]:find("XX"), table.concat(errors, "\n"))
end)

T.test("a station track or an exit without a track ID is reported, and the station track is left out", function()
	load()
	local data = stationOne(true)
	data.tiles["1,1"].trackID = nil
	data.tiles["3,1"].trackID = nil
	-- The schematic needs a semaphore to set routes from, so that its exits matter.
	data.tiles["2,1"] = {id = "semaphore3", trackID = "A1", semaphoreID = "S1_A", semaphoreAllowTrain = true}
	project.stations.ST1 = data
	errors = {}
	_LoadSchematics("ST1")
	local index = _Obj:getSchematic("ST1").index
	assert(index.stations.One and index.stations.One.tracks["1"] == nil, "the track without an ID is not registered")
	local text = table.concat(errors, "\n")
	assert(text:find("Track 1 of station One") and text:find("Exit E"), text)
end)

T.test("an exit whose arrow does not continue the track it is on is reported once", function()
	load()
	local data = stationOne(true)
	-- The exit E is moved below the end of the track, which turns down to it: its horizontal arrow does not continue the track.
	local exit = data.tiles["3,1"]
	data.tiles["3,1"] = {id = "curve2", trackID = exit.trackID}
	data.h = 2
	data.tiles["3,2"] = exit
	project.stations.ST1 = data
	errors = {}
	_LoadSchematics("ST1")
	local text = table.concat(errors, "\n")
	assert(select(2, text:gsub("does not continue the track", "")) == 1 and text:find("Exit E at ST1(3, 2)", 1, true), text)
	-- The arrow at the end of a straight track is not reported.
	errors = {}
	project.stations.ST1 = stationOne(true)
	_LoadSchematics("ST1")
	assert(not table.concat(errors, "\n"):find("does not continue the track", 1, true), table.concat(errors, "\n"))
end)

T.test("a blockade whose semaphores do not match its block sections is reported and not created", function()
	load()
	-- The second block section is split into two tracks, so the blockade has three tracks, but only one block semaphore.
	project.stations.LN.tiles["4,1"].trackID = "L3"
	failures = {}
	_LoadSchematics("LN")
	assert(_Obj:getBlockade("B") == nil)
	local text = table.concat(failures, "\n")
	assert(text:find("Blockade `B` invalid: Number of semaphores %(1%) does not match number of tracks %(3%) minus 1!"), text)
end)

T.test("a blockade whose semaphores of the other direction do not match its block sections is reported and not created", function()
	load()
	-- Two block sections after the first one, but a semaphore of the other direction only in one of them.
	project.stations.LN = line(2)
	project.stations.LN.tiles["4,1"] = {id = "semaphore7", trackID = "L2", semaphoreID = "N1"}
	failures = {}
	_LoadSchematics("LN")
	assert(_Obj:getBlockade("B") == nil)
	local text = table.concat(failures, "\n")
	assert(text:find("Blockade `B` invalid: Number of semaphores%-N %(1%) does neither equal 0 nor match number of tracks %(3%) minus 1!"), text)
end)

T.finish()
