-- Schematic Index: data about the tracks drawn on a schematic.
local T = dofile("tests/helper.lua")
require("lua.main_enums")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
_Com = T.noop()
_API = setmetatable({trainGetName = function() return "none" end}, {__index = function() return function() end end})
function _CreateLoopEvent() end
function _CreateCallback() end
local Objects = require("lua.Objects")

-- Three station tracks: S1 in row 1 (x 1-4), S2 in row 2 (x 1-2) and S3 in row 4 (x 4-5).
local data = {name = "Station", shortcut = "ST", w = 5, h = 4, tiles = {}}
local function track(x, y, trackID)
	data.tiles[x .. "," .. y] = {id = "track-", trackID = trackID}
end
for x = 1, 4 do track(x, 1, "S1") end
for x = 1, 2 do track(x, 2, "S2") end
for x = 4, 5 do track(x, 4, "S3") end

T.test("the distance between two tracks is the shortest one between their tiles", function()
	_Obj = Objects()
	local schematic = _Obj:addSchematic("ST")
	schematic:reload(data)
	local index = schematic.index
	assert(index:getTrackDistance("S1", "S2") == 1)
	assert(index:getTrackDistance("S2", "S1") == 1)
	assert(index:getTrackDistance("S1", "S3") == 3)
	assert(math.abs(index:getTrackDistance("S2", "S3") - math.sqrt(2 ^ 2 + 2 ^ 2)) < 1e-9)
	assert(index:getTrackDistance("S1", "S1") == 0)
	assert(index:getTrackDistance("S1", "nope") == math.huge)
end)

T.finish()
