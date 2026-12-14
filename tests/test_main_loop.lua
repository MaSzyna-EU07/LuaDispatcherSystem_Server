-- Main loop: counting simulation days from the time of day given by the simulator.
local T = dofile("tests/helper.lua")
-- `main.lua` sets up the real logger when loaded; keep the test output quiet.
local realPrint = print
print = function() end
require("lua.main")
print = realPrint
_Log = {write = function() end}
local Time = require("lua.core.Time")

local clock = {h = 0, m = 0}
_API = {getTime = function() return clock.h, clock.m end}
local function at(h, m)
	clock.h, clock.m = h, m
	_UpdateCurrentTime()
	return _CurrentTime
end

T.test("the first reading does not count as a new day, whatever the placeholder time", function()
	local t = at(1, 0)
	assert(_Day == 0 and t.d == 0 and t.h == 1, "got day " .. _Day)
end)

T.test("passing midnight starts a new day", function()
	at(23, 58); at(23, 59)
	local t = at(0, 0)
	assert(_Day == 1 and t.d == 1 and t.h == 0 and t.m == 0, string.format("day %s, %s", _Day, tostring(t)))
	t = at(0, 3)
	assert(t:getInt() - Time.hm(23, 58):getInt() == 5 * 60, "23:58 to 00:03 must be 5 minutes")
end)

T.test("time going a little back (e.g. a time skip by the user) is not a new day", function()
	at(10, 0)
	local day = _Day
	at(9, 30)
	assert(_Day == day)
end)

T.test("the second midnight starts the next day", function()
	at(23, 50)
	at(0, 5)
	assert(_Day == 2 and _CurrentTime.d == 2)
end)

T.test("the client is told about the tracks without an isolated circuit in the scenery, each one once, on its first schematic", function()
	local notified = {}
	local com, objects, mapIndex = _Com, _Obj, _MapIndex
	local NotificationColor = require("lua.core.Enums.NotificationColor")
	_Com = {notify = function(_, message, color) table.insert(notified, tostring(message) .. "|" .. (color == NotificationColor.ORANGE and "orange" or "?")) end}
	local schematics = {A = {shortcut = "A"}, B = {shortcut = "B"}, C = {shortcut = "C"}}
	_Obj = {getSchematicList = function() return {"A", "B", "C"} end, assertGetSchematic = function(_, name) return schematics[name] end}
	local missing = {A = {"A_1", "L1"}, B = {"L1"}, C = {}}
	_MapIndex = {findTracksWithoutSimCircuit = function(_, schematic) return missing[schematic.shortcut] end}
	_CheckSimCircuits()
	assert(#notified == 1 and notified[1]:find("^A: no isolated circuit of the scenery for A_1, L1") and notified[1]:find("|orange$"), table.concat(notified, "\n"))
	-- Only the schematic reloaded.
	notified = {}
	_CheckSimCircuits("B")
	assert(#notified == 1 and notified[1]:find("^B: [^|]* for L1:"), table.concat(notified, "\n"))
	_Com, _Obj, _MapIndex = com, objects, mapIndex
end)

T.test("the client is told about the semaphores which cannot show any signal to go on, each one once, on its first schematic", function()
	local notified = {}
	local com, objects, api = _Com, _Obj, _API
	_Com = {notify = function(_, message) table.insert(notified, tostring(message)) end}
	local Semaphore = require("lua.Devices.Semaphore")
	local SemaphoreType = require("lua.core.Enums.SemaphoreType")
	-- The shunting signal A_1 has Ms1 and Ms2, A_2 only Ms1 (like WWO_Tm29, named WWO_29 in the scenery). The semaphore L2 has S1 and S5,
	-- L1 none at all, its name being wrong.
	local events = {a_1_ms1 = true, a_1_ms2 = true, a_2_ms1 = true, l2_s1 = true, l2_s5 = true}
	_API = {eventExists = function(_, name) return events[name] == true end}
	local semaphores = {}
	for i, id in ipairs({"A_1", "A_2", "L1", "L2"}) do
		local type = id:find("^A") and SemaphoreType.TM or SemaphoreType.SEM
		semaphores[id] = setmetatable({id = id, semaphoreType = type}, {__index = Semaphore})
	end
	local schematics = {
		A = {index = {semaphores = {A_1 = true, A_2 = true, L1 = true}}},
		B = {index = {semaphores = {L1 = true, L2 = true}}},
	}
	_Obj = {
		getSchematicList = function() return {"A", "B"} end,
		assertGetSchematic = function(_, name) return schematics[name] end,
		getSemaphore = function(_, id) return semaphores[id] end,
	}
	_CheckSimSemaphores()
	assert(#notified == 1 and notified[1]:find("^A: semaphores A_2, L1 cannot show any signal to go on"), table.concat(notified, "\n"))
	notified = {}
	_CheckSimSemaphores("B")
	assert(#notified == 1 and notified[1]:find("^B: semaphores L1 cannot"), table.concat(notified, "\n"))
	_Com, _Obj, _API = com, objects, api
end)

T.finish()
