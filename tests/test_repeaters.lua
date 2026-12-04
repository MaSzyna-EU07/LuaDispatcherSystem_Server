-- Repeaters set on a semaphore tile in the editor: they reach the semaphore, which shows its signal on them too.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
_Com = T.noop()
local events = {}
_API = setmetatable({
	eventExists = function() return true end,
	eventDispatch = function(_, name) table.insert(events, name) end,
	trainGetName = function() return "none" end,
}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")

T.test("repeaters set on a tile show the signal of the semaphore", function()
	_Obj = Objects()
	local data = {name = "Station", shortcut = "ST", w = 2, h = 1, tiles = {
		["1,1"] = {id = "track-", trackID = "T1"},
		["2,1"] = {id = "semaphore3", trackID = "T2", semaphoreID = "S_A", semaphoreAllowTrain = true, semaphoreRepeaters = {"ST_ispa", "ST_iispa"}},
	}}
	_Obj:addSchematic("ST"):reload(data)
	local semaphore = assert(_Obj:getSemaphore("S_A"))
	assert(semaphore.repeaters and #semaphore.repeaters == 2)
	events = {}
	semaphore:setSpeed(math.huge, math.huge)
	local shown = {}
	for _, name in ipairs(events) do shown[name] = true end
	assert(shown["st_ispa_sp2"] and shown["st_iispa_sp2"], table.concat(events, ","))
end)

T.test("the repeaters are saved with the tile", function()
	local Tile = require("lua.core.Tile")
	local tile = Tile({}, 1, 1)
	tile:deserialize({id = "semaphore3", semaphoreRepeaters = {"R1", "R2"}})
	local saved = assert(tile:serialize())
	local repeaters = assert(saved.semaphoreRepeaters)
	assert(repeaters[1] == "R1" and repeaters[2] == "R2")
	tile:deserialize({id = "semaphore3"})
	assert(tile:serialize().semaphoreRepeaters == nil, "no repeaters are not saved")
end)

T.finish()
