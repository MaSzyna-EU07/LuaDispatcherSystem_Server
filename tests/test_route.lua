-- Route: the itineraries of a route found by the pathfinder, with the parts of it and what can be told about it.
local T = dofile("tests/helper.lua")
local Route = require("lua.core.Pathfinder.Route")

---Returns a stand-in itinerary from the given semaphore over the given tracks, at the given speed, with the given problems.
local function itinerary(semaphore, trackList, speed, problems)
	local tracks = {}
	for i, trackID in ipairs(trackList) do
		tracks[trackID] = true
	end
	return {semaphore = semaphore, trackList = trackList, tracks = tracks, speed = speed,
		getProblems = function() return problems or {} end}
end
-- A -> B -> C: from S_A over T1 and T2 at 100 km/h, from S_B over T3 at 40 km/h, from S_C over T4 at 160 km/h.
local function route()
	return Route({itinerary("S_A", {"T1", "T2"}, 100), itinerary("S_B", {"T3"}, 40, {{text = "track T3 is occupied", tiles = {}}}),
		itinerary("S_C", {"T4"}, 160, {{text = "track T3 is occupied", tiles = {}}, {text = "track T4 is reserved", tiles = {}}})})
end

T.test("the start, the tracks and the speed of a route are told", function()
	local r = route()
	assert(r:count() == 3 and r:getStartSemaphore() == "S_A" and r:getFirstTrack() == "T1")
	assert(r:getLastTrackOf(1) == "T2" and r:getLastTrackOf(3) == "T4" and r:getLastTrackOf(4) == nil)
	assert(table.concat(r:getTrackList(), ",") == "T1,T2,T3,T4")
	local tracks = r:getTracks()
	assert(tracks.T1 and tracks.T2 and tracks.T3 and tracks.T4)
	assert(r:getSpeed() == 40, "the lowest speed")
	local empty = Route({})
	assert(empty:getStartSemaphore() == nil and empty:getFirstTrack() == nil and empty:getSpeed() == math.huge)
end)

T.test("the parts of a route keep the semaphore where the rest starts", function()
	local r = route()
	local part = r:upTo(2)
	assert(part:count() == 1 and part:getStartSemaphore() == "S_A" and part.rest == "S_B")
	local rest = r:from(2)
	assert(rest:count() == 2 and rest:getStartSemaphore() == "S_B" and rest.rest == nil)
	local withoutLast = assert(r:withoutLast())
	assert(withoutLast:count() == 2 and withoutLast.rest == "S_C")
	assert(r:upTo(1):count() == 0 and r:upTo(1).rest == "S_A", "nothing before the first semaphore")
	assert(Route({itinerary("S_A", {"T1"}, 100)}):withoutLast() == nil, "only one itinerary")
end)

T.test("the problems of a route are gathered in its order, each one once", function()
	local problems = route():getProblems()
	assert(#problems == 2 and problems[1].text == "track T3 is occupied" and problems[2].text == "track T4 is reserved")
end)

T.finish()
