-- Switch states: "+" is `true` everywhere, from the tile data through the server to the simulator events, and old projects keep their behavior.
local T = dofile("tests/helper.lua")
_TileDB = require("lua.core.TileDatabase")()
local Tile = require("lua.core.Tile")
local ProjectMigration = require("lua.core.ProjectMigration")

local dispatched, handlers, sent = {}, {}, {}
_API = {
	eventCreate = function(_, name, _, _, handler) handlers[name] = handler end,
	eventDispatch = function(_, name) table.insert(dispatched, name) end,
}
_Com = {initSwitch = function() end, setSwitch = function(_, id, state, forced) table.insert(sent, {id, state, forced}) end}
local Switch = require("lua.Devices.Switch")

---Creates a tile from the given saved data, as a project of the given version.
local function loadTile(version, data)
	local project = {version = version, stations = {S = {tiles = {["1,1"] = data}}}}
	ProjectMigration.migrate(project)
	local tile = Tile({}, 1, 1)
	tile:deserialize(project.stations.S.tiles["1,1"])
	return tile, project
end

-------------------------------------------------- Server switch and the simulator
T.test("setting a switch dispatches the event with the same sign", function()
	local switch = Switch("J1")
	dispatched, sent = {}, {}
	switch:setState(true)
	switch:setState(false)
	assert(dispatched[1] == "j1+" and dispatched[2] == "j1-", table.concat(dispatched, ","))
	assert(sent[1][2] == true and sent[2][2] == false)
end)

T.test("a forced switch takes the state from the event sign and is not set by the server", function()
	local switch = Switch("J2")
	dispatched = {}
	handlers["j2:forced+"]()
	assert(switch.state == true and switch.forced)
	handlers["j2:forced-"]()
	assert(switch.state == false and switch.forced)
	switch:setState(true)
	assert(#dispatched == 0, "a forced switch must not be set")
end)

-------------------------------------------------- Tile data
T.test("an unflipped single switch is straight in \"+\"", function()
	-- switchL1: the common track is in direction 1, the straight one in 5 and the diverging one in 4.
	local tile = loadTile(6, {id = "switchL1", switchID = "J1"})
	assert(tile:getSwitchStatesForDirections(1, 5)[""] == true)
	assert(tile:getSwitchStatesForDirections(1, 4)[""] == false)
	local flipped = loadTile(6, {id = "switchL1", switchID = "J1", switchFlip = true})
	assert(flipped:getSwitchStatesForDirections(1, 5)[""] == false)
end)

T.test("a double switch is straight when both its switches are in the same position", function()
	-- switchD1: straight 1-5 and 2-6, curves 1-6 and 2-5.
	local tile = loadTile(6, {id = "switchD1", switchID = "J3", maxSpeedMinus = 40})
	local straight, curve = tile:getSwitchStatesForDirections(1, 5), tile:getSwitchStatesForDirections(1, 6)
	assert(straight.ab == straight.cd and curve.ab ~= curve.cd)
	assert(tile:getSpeedForDirections(1, 5) == math.huge and tile:getSpeedForDirections(1, 6) == 40)
end)

-------------------------------------------------- Old projects
T.test("version 5 projects are migrated: the same events and speed limits as before", function()
	-- Before version 6, an unflipped tile was straight in "-", and the server dispatched the opposite sign.
	local tile, project = loadTile(5, {id = "switchL1", switchID = "J1", maxSpeedPlus = 40, maxSpeedMinus = 100})
	assert(project.version == 6)
	assert(tile:getSpeedForDirections(1, 5) == 100, "straight speed")
	assert(tile:getSpeedForDirections(1, 4) == 40, "diverging speed")
	local switch = Switch("J1")
	dispatched = {}
	switch:setState(tile:getSwitchStatesForDirections(1, 5)[""])
	assert(dispatched[1] == "j1+", "the straight route must still dispatch j1+")
	local flipped = loadTile(5, {id = "switchL1", switchID = "J1", switchFlip = true, maxSpeedPlus = 40})
	assert(flipped:getSpeedForDirections(1, 5) == 40 and flipped:getSpeedForDirections(1, 4) == math.huge)
	local double = loadTile(5, {id = "switchD1", switchID = "J3", maxSpeedPlus = 40})
	assert(double:getSpeedForDirections(1, 6) == 40 and double:getSpeedForDirections(1, 5) == math.huge)
end)

T.test("current projects are not migrated, old list projects keep their version", function()
	local tile = loadTile(6, {id = "switchL1", maxSpeedPlus = 40})
	assert(tile.maxSpeedPlus == 40 and tile.maxSpeedMinus == math.huge)
	local list = {stations = {{tiles = {["1,1"] = {maxSpeedPlus = 40}}}}}
	ProjectMigration.migrate(list)
	assert(list.version == nil and list.stations[1].tiles["1,1"].maxSpeedMinus == 40)
end)

T.finish()
