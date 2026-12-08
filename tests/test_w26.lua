-- The W26 sign: a semaphore whose route leads out of the schematic shows whether it leads to suburban or long-distance tracks.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
-- The signs sent to the client.
local sentSigns = {}
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end}
_Com = setmetatable({setSemaphoreSigns = function(id, w24, w26) table.insert(sentSigns, string.format("%s %s %s", id, tostring(w24), tostring(w26))) end}, {__index = function() return function() end end})
local events = {}
_API = setmetatable({
	eventExists = function() return true end,
	eventDispatch = function(_, name) table.insert(events, name) end,
	eventDispatchIfExists = function(_, name) table.insert(events, name) end,
	trainGetName = function() return "none" end,
}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")
local PathMode = require("lua.core.Enums.PathMode")

--  ST:  [W]  S_W>  T1(track 1)  S_E>  TX  [E]  ->  LE:  [W]  L_1>  [E]
---Loads the station and the line behind its exit E, with the given arrows of that link marked as leading to suburban tracks.
local function setup(stationSuburban, lineSuburban)
	_Obj = Objects()
	_Obj:addSchematic("ST"):reload({name = "Station", shortcut = "ST", w = 6, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "SA", warpID = "W"},
		["2,1"] = {id = "semaphore3", trackID = "T1", semaphoreID = "S_W", semaphoreAllowTrain = true},
		["3,1"] = {id = "track-", trackID = "T1", trainTarget = true, stationName = "Station", stationTrack = "1"},
		["4,1"] = {id = "semaphore3", trackID = "TX", semaphoreID = "S_E", semaphoreAllowTrain = true},
		["5,1"] = {id = "track-", trackID = "TX"},
		["6,1"] = {id = "arrow3", trackID = "TX", trainTarget = true, warpID = "E", warp = "LE", warpTargetID = "W", warpSuburban = stationSuburban},
	}})
	_Obj:addSchematic("LE"):reload({name = "Line", shortcut = "LE", w = 3, h = 1, tiles = {
		["1,1"] = {id = "arrow7", trackID = "L1", warpID = "W", warp = "ST", warpTargetID = "E", warpSuburban = lineSuburban},
		["2,1"] = {id = "semaphore3", trackID = "L1", semaphoreID = "L_1"},
		["3,1"] = {id = "arrow3", trackID = "L1", warpID = "E"},
	}})
	return _Obj:assertGetSchematic("ST")
end

---Sets the route between the given tracks of the station and returns the events of the W26 sign of the given semaphore.
local function dispatch(station, from, to, semaphoreID)
	events = {}
	local itineraries = assert(station:pathfind(from, to, PathMode.TRAIN), "no route from " .. from .. " to " .. to)
	assert(station:dispatchItineraries(itineraries))
	local found = {}
	for _, name in ipairs(events) do
		if name:find(semaphoreID:lower() .. "w26_", 1, true) then
			table.insert(found, name)
		end
	end
	return table.concat(found, ",")
end

T.test("a route which does not lead out of the schematic puts the W26 sign off, and one which does shows the tracks it leads to", function()
	local station = setup()
	assert(dispatch(station, "SA", "T1", "S_W") == "s_ww26_off")
	assert(dispatch(station, "T1", "TX", "S_E") == "s_ew26_d", "long-distance tracks, as the exit is not marked")
	events = {}
	_Obj:assertGetSemaphore("S_E"):stop()
	assert(table.concat(events, ","):find("s_ew26_off", 1, true), "the sign goes off when the semaphore stops: " .. table.concat(events, ","))
end)

T.test("the W26 sign shows suburban tracks if either arrow of the link is marked", function()
	assert(dispatch(setup(true, false), "T1", "TX", "S_E") == "s_ew26_p", "the arrow of the station")
	assert(dispatch(setup(false, true), "T1", "TX", "S_E") == "s_ew26_p", "the arrow of the line")
end)

T.test("the signs are sent to the client when they change, and shown in the simulator also when the image stays the same", function()
	local station = setup()
	sentSigns = {}
	dispatch(station, "T1", "TX", "S_E")
	assert(table.concat(sentSigns, ",") == "S_E false false", "W26 of the long-distance tracks: " .. table.concat(sentSigns, ","))
	-- W24 is given to the semaphore showing the same signal: its image is not sent again, but the sign is.
	local semaphore = _Obj:assertGetSemaphore("S_E")
	local image = semaphore.image
	events, sentSigns = {}, {}
	semaphore:setW24(true)
	semaphore:setSpeed(semaphore.speed, semaphore.next)
	assert(semaphore.image == image and table.concat(events, ","):find("s_e_w24", 1, true), table.concat(events, ","))
	assert(not table.concat(events, ","):find("s_e_" .. image, 1, true), "the image is sent again")
	assert(table.concat(sentSigns, ",") == "S_E true false", table.concat(sentSigns, ","))
	-- Nothing has changed: nothing is sent.
	events, sentSigns = {}, {}
	semaphore:setSpeed(semaphore.speed, semaphore.next)
	assert(#sentSigns == 0 and not table.concat(events, ","):find("w24", 1, true), table.concat(events, ","))
end)

T.finish()
