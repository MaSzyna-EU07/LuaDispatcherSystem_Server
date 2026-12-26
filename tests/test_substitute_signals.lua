-- Signals a semaphore cannot display: a lower speed or Sz is displayed instead, and the target speed is kept.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Speed = require("lua.core.Enums.Speed")

-- The events which exist in the scenery, e.g. `a_s2`.
local supported = {}
_API = setmetatable({
	eventExists = function(_, name) return supported[name] == true end,
}, {__index = function() return function() end end})
_Com = T.noop()
_Obj = {getSemaphore = function() return nil end}
local Semaphore = require("lua.Devices.Semaphore")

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

---Returns the register of the ways past Sz, which notes the semaphores whose routes it takes instead of holding their tracks,
---and tells them to show Sz, and the objects which tell it the signals refreshed (see `Objects:onSignalRefreshed()`).
local function substituteWays(taken)
	local ways = require("lua.Dispatcher.SubstituteWays")()
	ways.take = function(_, s)
		table.insert(taken, s.id)
		s.reservedTracks = {}
		s:setSpeed(Speed.SZ, s.next)
	end
	_Obj.onSignalRefreshed = function(_, s) ways:onSignalRefreshed(s) end
	return ways
end

T.test("a route whose semaphore comes to show Sz becomes a way past it, which keeps Sz until a stop signal, even once another signal could be shown", function()
	local taken = {}
	_Obj.substituteWays = substituteWays(taken)
	local j = semaphore("J", {"s1", "s2", "s5", "sz1"})
	local k = semaphore("K", {"s1", "s2", "s4", "s5", "s12", "s10"})
	j:reserveTrack({id = "T"})
	j:setSpeed(math.huge, k)
	assert(j.image == "s5" and #taken == 0, "no Sz yet")
	-- The route goes on from the next semaphore at 40 km/h, which this one cannot show the way to.
	k:setSpeed(40, 40)
	assert(j.image == "sz1" and table.concat(taken, ",") == "J" and j.speed == Speed.SZ, j.image)
	k:setSpeed(math.huge, math.huge)
	assert(j.image == "sz1", "no route protects the other signal: " .. j.image)
	j:stop()
	assert(j.image == "s1")
	_Obj.substituteWays, _Obj.onSignalRefreshed = nil, nil
end)

T.test("a semaphore which shows Sz only while the route through it is being set keeps its route", function()
	local taken = {}
	local ways = substituteWays(taken)
	_Obj.substituteWays = ways
	local l = semaphore("L", {"s1", "s2", "s5", "sz1"})
	local m = semaphore("M", {"s1", "s2", "s4", "s5", "s12", "s10"})
	l:reserveTrack({id = "T"})
	ways:defer()
	l:setSpeed(math.huge, m)
	m:setSpeed(40, 40)
	assert(l.image == "sz1", l.image)
	m:setSpeed(math.huge, math.huge)
	ways:resume()
	assert(l.image == "s2" and #taken == 0, l.image)
	-- Still showing Sz once the route has been set: it is taken then.
	ways:defer()
	m:setSpeed(40, 40)
	ways:resume()
	assert(l.image == "sz1" and table.concat(taken, ",") == "L" and l.speed == Speed.SZ, table.concat(taken, ","))
	_Obj.substituteWays, _Obj.onSignalRefreshed = nil, nil
end)

T.test("a way past Sz becomes a route again once another signal can be shown, unless it has been entered", function()
	local Track = require("lua.Devices.Track")
	local tracks = {}
	local objects = _Obj
	_Obj = {getSemaphore = function() return nil end, trackHolds = require("lua.Dispatcher.TrackHolds")(), substituteWays = require("lua.Dispatcher.SubstituteWays")(),
		getTrack = function(_, id) return tracks[id] end, assertGetTrack = function(_, id) return assert(tracks[id]) end,
		getTrackHold = function(self, id) return self.trackHolds:get(id) end,
		onSignalRefreshed = function(self, s) self.substituteWays:onSignalRefreshed(s) end,
		trainTracker = {getTrainsOnTrack = function() return {"R1"} end},
		onTrackBusy = function(self, track) self.substituteWays:onTrackBusy(track.id) end,
		onTrackFree = function(self, track) self.substituteWays:onTrackFree(track.id) end, onTrackAvailable = function() end}
	tracks.U1, tracks.U2 = Track("U1"), Track("U2")
	local n = semaphore("N", {"s1", "s2", "s5", "sz1"})
	local o = semaphore("O", {"s1", "s2", "s4", "s5", "s12", "s10"})
	o:setSpeed(40, 40)
	_Obj.substituteWays:onRouteSet({semaphore = "N", holder = "0:R1", trackList = {"U1", "U2"}, switches = {}, switchesToTracks = {}})
	tracks.U1:reserve(n)
	tracks.U2:reserve(n, tracks.U1)
	-- The route leads out of the schematic to long-distance tracks: Sz shows no W26 sign, the route again does.
	n:setW26(false)
	n:setSpeed(math.huge, o)
	assert(n.image == "sz1" and not tracks.U1.reserved and _Obj:getTrackHold("U2").id == "R1" and n.w26 == nil, n.image)
	o:setSpeed(math.huge, math.huge)
	assert(n.image == "s2" and n.speed == math.huge and n.w26 == false and tracks.U1.reserved and tracks.U2.routePrev == tracks.U1 and not _Obj:getTrackHold("U1"), n.image)
	assert(not _Obj.substituteWays:get("N"), "the way is kept")
	-- Entered: it stays a way past Sz.
	o:setSpeed(40, 40)
	assert(n.image == "sz1" and _Obj:getTrackHold("U1"))
	tracks.U1:busy()
	o:setSpeed(math.huge, math.huge)
	assert(n.image == "sz1" and n.speed == Speed.SZ and _Obj:getTrackHold("U2"), n.image)
	_Obj = objects
end)

T.finish()
