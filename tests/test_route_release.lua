-- Releasing routes: a train entering the tracks of a route stops its semaphore only while the reservation from the semaphore is continuous.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Speed = require("lua.core.Enums.Speed")
local PathMode = require("lua.core.Enums.PathMode")

_API = setmetatable({
	eventExists = function() return true end,
	trainGetName = function() return "none" end,
}, {__index = function() return function() end end})
-- No blockades behind the exits.
_MapIndex = {getBlockadeEntry = function() return nil end, isEntranceSemaphore = function() return false end}
_Com = T.noop()
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")

-- The semaphore S_A leads through the switch W1 (track TW1) to track T1 straight on, or to track T2 on the side.
--   y=1:                 /T2 ═ T2 ═ T2 ═ T2
--   y=2:  TA  TA  S_A>  W1   TW1  T1  T1  T1  T1
local data = {name = "Station", shortcut = "ST", w = 9, h = 2, tiles = {
	["1,2"] = {id = "track-", trackID = "TA"},
	["2,2"] = {id = "track-", trackID = "TA"},
	["3,2"] = {id = "semaphore3", trackID = "TW1", semaphoreID = "S_A", semaphoreAllowTrain = true, semaphoreAllowShunt = true},
	["4,2"] = {id = "switchL7", trackID = "TW1", switchID = "W1"},
	["5,2"] = {id = "track-", trackID = "TW1"},
	["6,2"] = {id = "track-", trackID = "T1"},
	["7,2"] = {id = "track-", trackID = "T1", trainTarget = true, shuntTarget = true},
	["8,2"] = {id = "track-", trackID = "T1"},
	["9,2"] = {id = "track-", trackID = "T1"},
	["5,1"] = {id = "curve6", trackID = "T2"},
	["6,1"] = {id = "track-", trackID = "T2"},
	["7,1"] = {id = "track-", trackID = "T2", trainTarget = true, shuntTarget = true},
	["8,1"] = {id = "track-", trackID = "T2"},
}}

local schematic, semaphore
local function load()
	_Obj = Objects()
	schematic = _Obj:addSchematic("ST")
	schematic:reload(data)
	semaphore = _Obj:assertGetSemaphore("S_A")
end
local function track(id) return _Obj:assertGetTrack(id) end
---Sets the route from S_A to the given track.
local function route(trackID, mode)
	local route = assert(schematic:pathfind("TA", trackID, mode), "no route to " .. trackID)
	assert(schematic:setRoute(route), "route to " .. trackID .. " not set")
end

T.test("a train going on along an earlier route does not stop the route set from the semaphore since", function()
	load()
	route("T1", PathMode.TRAIN)
	-- The first train passes the semaphore and leaves the switch behind.
	track("TW1"):busy()
	assert(semaphore:isStop())
	track("TW1"):free()
	assert(track("T1").reserved and track("T1").semaphore == semaphore, "the rest of the route still belongs to the semaphore")
	-- The new route goes through TW1 again, which now leads to T2.
	route("T2", PathMode.TRAIN)
	assert(track("TW1").routeNext == track("T2") and track("T2").routePrev == track("TW1"))
	track("T1"):busy()
	assert(not semaphore:isStop(), "the first train entering T1 stopped the route to T2")
	-- The second train passes the semaphore.
	track("TW1"):busy()
	assert(semaphore:isStop())
end)

T.test("a train entering a track of the route stops the semaphore while the reservation up to it is continuous", function()
	load()
	route("T1", PathMode.TRAIN)
	-- E.g. a vehicle rolling onto T1 from its other end.
	track("T1"):busy()
	assert(semaphore:isStop())
end)

T.test("a shunting move leaving an earlier route does not stop the shunting route set since", function()
	load()
	route("T1", PathMode.SHUNT)
	assert(semaphore:getDisplayedSpeed() == Speed.MS2)
	track("TW1"):busy()
	track("T1"):busy()
	track("TW1"):free()
	assert(semaphore:isStop(), "the move has left the first track of its route")
	route("T2", PathMode.SHUNT)
	track("T1"):free()
	assert(semaphore:getDisplayedSpeed() == Speed.MS2, "the first move leaving T1 stopped the route to T2")
	track("TW1"):busy()
	track("TW1"):free()
	assert(semaphore:isStop())
end)

T.finish()
