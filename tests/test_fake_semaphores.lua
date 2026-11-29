-- Mirrors of semaphores ("semaphoreFake", e.g. station entrance semaphores shown on lines) and schematics with nothing to dispatch.
local T = dofile("tests/helper.lua")
require("lua.main_enums")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
_Com = T.noop()
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")

-- Station ST: station track S1, the semaphore S_A (four-phase), the exit E leading to the line.
-- Line LN: the exit W, a mirror of S_A (not four-phase), an automatic block semaphore L_1 and the other exit W2.
local stationData = {name = "Station", shortcut = "ST", w = 4, h = 1, tiles = {
	["1,1"] = {id = "track-", trackID = "S1", stationName = "Station", stationTrack = "1", trainTarget = true},
	["2,1"] = {id = "semaphore3", trackID = "X", semaphoreID = "S_A", semaphoreAllowTrain = true, semaphoreFourPhase = true},
	["3,1"] = {id = "track-", trackID = "X"},
	["4,1"] = {id = "arrow3", trackID = "X", warpID = "E", warp = "LN", warpTargetID = "W"},
}}
local lineData = {name = "Line", shortcut = "LN", w = 6, h = 1, tiles = {
	["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W", warp = "ST", warpTargetID = "E"},
	["2,1"] = {id = "semaphore7", trackID = "L1", semaphoreID = "S_A", semaphoreAllowTrain = true, semaphoreFake = true},
	["3,1"] = {id = "track-", trackID = "L1"},
	["4,1"] = {id = "semaphore3", trackID = "L2", semaphoreID = "L_1"},
	["5,1"] = {id = "track-", trackID = "L2"},
	["6,1"] = {id = "arrow3", trackID = "L2", warpID = "W2"},
}}

---Loads the schematics in the given order, like the server does, and returns them.
local function load(order)
	_Obj = Objects()
	local data = {ST = stationData, LN = lineData}
	for _, shortcut in ipairs(order) do
		_Obj:addSchematic(shortcut):reload(data[shortcut])
	end
	return _Obj:getSchematic("ST"), _Obj:getSchematic("LN")
end

T.test("the data of a semaphore comes from its real tile, whichever schematic is loaded first", function()
	for _, order in ipairs({{"LN", "ST"}, {"ST", "LN"}}) do
		load(order)
		local semaphore = assert(_Obj:getSemaphore("S_A"))
		assert(semaphore.fourPhase == true, "loaded " .. table.concat(order, ", "))
	end
end)

T.test("a mirror is neither registered nor a start or entrance semaphore", function()
	local station, line = load({"ST", "LN"})
	assert(line.index:getSemaphore("S_A") == nil)
	for trackID, info in pairs(line.index.tracks) do
		for _, semaphore in ipairs(info.semaphores) do
			assert(semaphore.id ~= "s_a" and semaphore.id ~= "S_A", "mirror on track " .. trackID)
		end
	end
	for exitID, semaphoreID in pairs(line.index.exitsToEntranceSemaphores) do
		assert(semaphoreID ~= "S_A", "mirror as the entrance semaphore of exit " .. exitID)
	end
	assert(station.index:getSemaphore("S_A") ~= nil, "the real tile is registered")
end)

T.test("a schematic without semaphores to set routes from has an inactive dispatcher", function()
	local station, line = load({"ST", "LN"})
	assert(station.index.hasControllableSemaphores == true and line.index.hasControllableSemaphores == false)
	local scanned = false
	line.dispatcher.trains = {OLD = {}}
	line.dispatcher.getApproachingTrainTimetableForExit = function() scanned = true end
	line.dispatcher:tick()
	assert(not scanned and next(line.dispatcher.trains) == nil, "nothing scanned or kept")
end)

T.test("a reload which removes the last semaphore to set routes from drops the trains of the dispatcher", function()
	local station = load({"ST", "LN"})
	local dispatcher = station.dispatcher
	dispatcher.trains = {OLD = {}}
	-- The only semaphore of the station is turned into a mirror.
	local mirrored = {name = stationData.name, shortcut = stationData.shortcut, w = stationData.w, h = stationData.h, tiles = {}}
	for k, tile in pairs(stationData.tiles) do
		local copy = {}
		for field, value in pairs(tile) do copy[field] = value end
		mirrored.tiles[k] = copy
	end
	mirrored.tiles["2,1"].semaphoreFake = true
	station:reload(mirrored)
	assert(station.dispatcher == dispatcher and dispatcher.trains.OLD, "the dispatcher and its list survive the reload")
	dispatcher:tick()
	assert(next(dispatcher.trains) == nil)
end)

T.finish()
