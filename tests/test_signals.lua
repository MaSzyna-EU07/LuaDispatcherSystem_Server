-- Signals: the default next semaphore of automatic semaphores, the link to the previous semaphore, and the default switch position.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_TileDB = require("lua.core.TileDatabase")()
local Tile = require("lua.core.Tile")
local SchematicIndex = require("lua.core.SchematicIndex")
local TrackFollower = require("lua.core.Pathfinder.TrackFollower")
local TrackFollowerSwitchPolicy = require("lua.core.Pathfinder.TrackFollowerSwitchPolicy")
local Speed = require("lua.core.Enums.Speed")

local logged = {}
_Log = {write = function(text) table.insert(logged, tostring(text)) end}
_Com = T.noop()
_API = setmetatable({eventExists = function() return true end}, {__index = function() return function() end end})
local Switch = require("lua.Devices.Switch")
local TileGrid = require("lua.core.TileGrid")
local Semaphore = require("lua.Devices.Semaphore")
local Schematic = require("lua.Schematic")

local switches, semaphores = {}, {}
_Obj = {
	getSwitch = function(_, id) return switches[id] end,
	getSemaphore = function(_, id) return semaphores[id] end,
	assertGetSemaphore = function(_, id) return assert(semaphores[id], id) end,
}

---Builds a one row schematic from the given tile IDs, with the given semaphore IDs on the semaphore tiles (x -> ID).
local function build(ids, semaphoreIDs, switchID)
	local schematic = setmetatable({shortcut = "TEST", tiles = {}, w = #ids, h = 1}, {__index = TileGrid}) --[[@as Schematic]]
	for x = 1, #ids do
		local t = Tile(schematic, x, 1)
		t.id, t.trackID = ids[x], "T" .. x
		if semaphoreIDs[x] then
			t.semaphoreID = semaphoreIDs[x]
			semaphores[semaphoreIDs[x]] = semaphores[semaphoreIDs[x]] or Semaphore(semaphoreIDs[x], {})
		end
		if t.id:find("^switch") then
			t.switchID = switchID
		end
		schematic.tiles[x] = {t}
	end
	local index = SchematicIndex(schematic)
	index.semaphores = {}
	for x, id in pairs(semaphoreIDs) do index.semaphores[id] = schematic:getTile(x, 1) end
	return schematic, index
end

---Generates the default next semaphore of the automatic semaphore `A` and returns it.
local function nextOfA(ids, semaphoreIDs, switchState, switchFlip)
	semaphores = {}
	logged = {}
	switches.J1 = Switch("J1")
	switches.J1.state = switchState
	local schematic, index = build(ids, semaphoreIDs, "J1")
	for x = 1, #ids do
		if schematic:getTile(x, 1).switchID then schematic:getTile(x, 1).switchFlip = switchFlip == true end
	end
	semaphores.A:setData({})
	-- Only the index of the schematic is used.
	Schematic.generateSemaphoreNextDefaults({index = index} --[[@as Schematic]])
	return semaphores.A.nextDefault
end

-- From right to left: the block semaphore A, a siding switch facing it (straight is "+", the siding goes down-left), the next semaphore B.
--   T  >B  T  [J1]  T  A<
local line = {"track-", "semaphore7", "track-", "switchL3", "track-", "semaphore7"}

T.test("the next semaphore is found through a siding switch in its \"+\" position, whatever its current position", function()
	assert(nextOfA(line, {[2] = "B", [6] = "A"}, true) == "B")
	assert(nextOfA(line, {[2] = "B", [6] = "A"}, false) == "B", "a switch currently in \"-\"")
end)

T.test("a flipped switch has its \"+\" position on the other side", function()
	-- The \"+\" position now leads to the siding, which goes off the schematic: the next semaphore is not known.
	assert(nextOfA(line, {[2] = "B", [6] = "A"}, true, true) == Speed.STOP)
end)

T.test("a buffer means the next speed is stop", function()
	assert(nextOfA({"buffer7", "track-", "track-", "semaphore7"}, {[4] = "A"}, true) == Speed.STOP)
end)

T.test("a dead end on a semaphore of the other direction is not linked, and it is reported", function()
	assert(nextOfA({"semaphore3", "track-", "track-", "semaphore7"}, {[1] = "OTHER", [4] = "A"}, true) == Speed.STOP)
	local reported = false
	for _, text in ipairs(logged) do reported = reported or text:find("No next semaphore found for `A`", 1, true) ~= nil end
	assert(reported)
end)

T.test("the PLUS policy of the track follower", function()
	switches.J1 = Switch("J1")
	switches.J1.state = false
	local schematic = build(line, {}, "J1")
	-- Through the switch from its common side: the "+" way.
	local follower = TrackFollower(schematic:assertGetTile(5, 1), 7)
	follower:setSwitchPolicy(TrackFollowerSwitchPolicy.PLUS)
	follower:step()
	follower:step()
	assert(follower:getTile() == schematic:getTile(3, 1), follower:getTile():getLocation())
	-- The current position is followed by the normal policy instead.
	follower = TrackFollower(schematic:assertGetTile(5, 1), 7)
	follower:step()
	follower:step()
	assert(follower:getTile() ~= schematic:getTile(3, 1))
end)

T.test("the RANDOM policy of the track follower takes the ways from its generator", function()
	switches.J1 = Switch("J1")
	local schematic = build(line, {}, "J1")
	local Random = require("lua.core.Random")
	-- Through the switch from its common side: either straight on to (3, 1), or to the siding, which leaves this one row schematic.
	local function scan(random)
		local follower = TrackFollower(schematic:assertGetTile(5, 1), 7)
		follower:setSwitchPolicy(TrackFollowerSwitchPolicy.RANDOM)
		if random then
			follower:setRandom(random)
		end
		follower:step()
		follower:step()
		return follower:getTile() == schematic:getTile(3, 1)
	end
	local seen = {}
	for seed = 1, 20 do
		local straight = scan(Random(seed))
		assert(scan(Random(seed)) == straight, "the same seed, but another way")
		seen[straight] = true
	end
	assert(seen[true] and seen[false])
	assert(not pcall(scan), "no generator")
end)

T.test("an exit leading to an exit joined with no track is reported once, and again after a reload", function()
	-- Schematic A: a track and the exit E leading to the exit X of schematic B, which stands alone, joined with no track.
	local schematics = {}
	local function exitSchematic(shortcut, ids)
		local schematic = {shortcut = shortcut, tiles = {}, w = #ids, h = 1}
		function schematic:getTile(x, y) return self.tiles[x] and self.tiles[x][y] end
		function schematic:findSchematic(name) return schematics[name] end
		function schematic:getExitTile(id)
			for x = 1, self.w do
				if self.tiles[x][1].warpID == id then return self.tiles[x][1] end
			end
		end
		for x = 1, #ids do
			local t = Tile(schematic, x, 1)
			t.id = ids[x]
			schematic.tiles[x] = {t}
		end
		schematics[shortcut] = schematic
		return schematic
	end
	local function load()
		local a = exitSchematic("A", {"track-", "arrow3"})
		local exit = a:getTile(2, 1)
		exit.warpID, exit.warp, exit.warpTargetID = "E", "B", "X"
		exitSchematic("B", {"arrow7"}):getTile(1, 1).warpID = "X"
		return a
	end
	local function scan(a)
		local follower = TrackFollower(a:getTile(1, 1), 3)
		assert(follower:step() and not follower:step(), "the follower stops at the exit")
		assert(follower:getTile() == a:getTile(2, 1))
	end
	local function count()
		local n = 0
		for _, text in ipairs(logged) do
			if text:find("No direction to go towards", 1, true) then n = n + 1 end
		end
		return n
	end
	logged = {}
	local a = load()
	scan(a)
	scan(a)
	assert(count() == 1, count())
	-- The schematics are reloaded, so their tiles are new.
	a = load()
	scan(a)
	assert(count() == 2, count())
end)

-------------------------------------------------- Previous semaphore
T.test("unlinking does not drop the link of another semaphore, and replacing a live link is reported", function()
	semaphores = {}
	local a, b, z, other = Semaphore("A", {}), Semaphore("B", {}), Semaphore("Z", {}), Semaphore("O", {})
	a:setNext(z)
	logged = {}
	b:setNext(z)
	local reported = false
	for _, text in ipairs(logged) do reported = reported or text:find("replaces A as the previous semaphore of Z", 1, true) ~= nil end
	assert(z.prev == b and reported)
	a:setNext(other)
	assert(z.prev == b, "the link of B must stay")
	-- B still leads to Z, so A taking it over is reported again.
	logged = {}
	a:setNext(z)
	reported = false
	for _, text in ipairs(logged) do reported = reported or text:find("replaces B", 1, true) ~= nil end
	assert(z.prev == a and reported)
	-- Once A leads elsewhere, Z has no previous semaphore, and linking another one is silent.
	a:setNext(Speed.STOP)
	assert(z.prev == nil)
	logged = {}
	other:setNext(z)
	for _, text in ipairs(logged) do assert(not text:find("replaces", 1, true), text) end
	assert(z.prev == other)
end)

-------------------------------------------------- Switches
T.test("switches stand in the \"+\" position until they are set", function()
	assert(Switch("J9").state == true)
end)

T.finish()
