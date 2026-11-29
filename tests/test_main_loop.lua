-- Main loop: counting simulation days from the time of day given by the simulator.
local T = dofile("tests/helper.lua")
-- `main.lua` runs `_Test()` and sets up the real logger when loaded; keep the test output quiet.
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

T.finish()
