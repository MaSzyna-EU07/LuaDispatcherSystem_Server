-- Signals a semaphore cannot display: a lower speed or Sz is displayed instead, and the target speed is kept.
local T = dofile("tests/helper.lua")
require("lua.main_enums")
require("lua.main_utils")
local Speed = require("lua.core.Enums.Speed")

-- The events which exist in the scenery, e.g. `a_s2`.
local supported = {}
_API = setmetatable({
	eventExists = function(_, name) return supported[name] == true end,
}, {__index = function() return function() end end})
_Com = T.noop()
_Obj = {getSemaphore = function() return nil end}
local Semaphore = require("lua.Semaphore")

---Creates a semaphore which can display only the given images.
local function semaphore(id, images)
	for _, image in ipairs(images) do
		supported[id:lower() .. "_" .. image] = true
	end
	return Semaphore(id, {})
end

T.test("Sz is displayed if no proceed speed can be, and the signal is displayed once it can be", function()
	local a = semaphore("A", {"s1", "s2", "s5", "sz1"})
	local b = semaphore("B", {"s1", "s2", "s4", "s5", "s12", "s10"})
	b:setSpeed(40, 40)
	a:setSpeed(math.huge, b)
	assert(a.image == "sz1" and a:getDisplayedSpeed() == Speed.SZ and not a:isStop(), a.image)
	assert(a.speed == math.huge, "the target speed is kept")
	-- The next semaphore now allows Vmax, which this one can display.
	b:setSpeed(math.huge, math.huge)
	assert(a.image == "s2" and a:getDisplayedSpeed() == math.huge, a.image)
end)

T.test("a lower speed is displayed if the target speed cannot be", function()
	local c = semaphore("C", {"s1", "s6"})
	c:setSpeed(math.huge, math.huge)
	assert(c.image == "s6" and c:getDisplayedSpeed() == 100 and c.speed == math.huge, c.image)
end)

T.test("a stop signal is never replaced by Sz", function()
	local d = semaphore("D", {"sz1"})
	d:setSpeed(math.huge, math.huge)
	assert(d.image == "sz1")
	d:stop()
	assert(d.image == "uszk" and d:isStop(), d.image)
end)

T.test("a dimmed semaphore which cannot be dimmed displays a stop signal, not Sz", function()
	local e = semaphore("E", {"s1", "s2", "sz1"})
	e:setSpeed(math.huge, math.huge)
	e:dim()
	assert(e.image == "s1" and e:isStop() and e.speed == Speed.DIM, e.image)
end)

T.test("a shunting signal which cannot be displayed falls back to Sz", function()
	local f = semaphore("F", {"s1", "sz1"})
	f:setSpeed(Speed.MS2)
	assert(f.image == "sz1" and f:getDisplayedSpeed() == Speed.SZ, f.image)
end)

T.finish()
