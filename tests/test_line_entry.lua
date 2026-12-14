-- A train leaving a station onto a line whose blockade it is not let onto (`LineTraffic:letIn()`), e.g. as a train comes the other way:
-- it comes up to the exit semaphore and waits there, and the rest of its route is set once it is let in.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")
local TrainWays = require("lua.core.TrainWays")

-- Station X with track 1 (st1), the way out to the exit E going through the exit semaphore X_E, onto the blockade B behind the exit.
local routes, letIn, asked, noted, wayTaken
-- Behind the line, station Y on the schematic FAR, entered through its exit W, with track 1 at a platform, clear or not,
-- and the trains already on their way there along the blockade.
local trackClear, onWay, bothWays = true, 0, true
-- The trains on track 1 of Y when it is not clear, and the exit each of them leaves Y through by its plan, if it has one.
local trainsOnY1, farPlans = {}, {}
local trackY1 = {getTrack = function()
	return {isClear = function() return trackClear end, reserved = false, getTimetables = function() return trainsOnY1 end}
end}
-- The track of the exit W of Y, onto the blockade B, and the track of its other exit.
local lineTrack, otherTrack = {id = "lineW"}, {id = "otherE"}
local far = {
	index = {
		hasControllableSemaphores = true,
		stations = {Y = {tracks = {["1"] = trackY1}, platforms = {["1"] = "1"}}},
		getExit = function(_, id) return id == "W" and {warpID = "W"} or nil end,
	},
	doesPathExist = function() return true end,
	dispatcher = {trains = setmetatable({}, {__index = function(_, id)
		local exitTrack = farPlans[id]
		return exitTrack and {steps = {{tile = {trackID = "y1"}}, {tile = {warpID = "X", trackID = exitTrack.id}}}} or nil
	end})},
}
local line = {index = {hasControllableSemaphores = false}}
---@diagnostic disable-next-line: duplicate-set-field
TrainWays.getMapPath = function() return {{schematic = line, exitIn = "A", exitOut = "B"}, {schematic = far, exitIn = "W"}} end
local function tile(trackID)
	return {trackID = trackID, getLocation = function() return trackID end, getTrack = function() return {getTimetable = function() return "R1" end} end, isSceneryEnd = function() return false end}
end
local st1, exitE, semaphoreE = tile("st1"), tile("exitE"), tile("x_e")
exitE.warpID = "E"
exitE.getWarpDestination = function() return {schematic = line, warpID = "A"} end
semaphoreE.semaphoreID = "X_E"
local function itinerary(semaphore, from, to)
	return {semaphore = semaphore, route = from .. "->" .. to, speed = 100, trackList = {to}, tracks = {[to] = true}, canBeDispatched = function() return true end}
end
local schematic = {
	shortcut = "TEST",
	index = {
		stations = {X = {tracks = {["1"] = st1}, platforms = {}}},
		getTrack = function(_, id) return {stationID = id == "st1" and "X" or nil} end,
		semaphoresBeforeEntrance = {},
		getSemaphore = function(_, id) return id == "X_E" and semaphoreE or nil end,
	},
	-- The way out is taken when `wayTaken` is set, e.g. by a train coming the other way along the line.
	pathfind = function(_, from, to, mode, ignoreOccupied)
		if wayTaken and not ignoreOccupied then
			return nil
		end
		return {itinerary("X_1", "st1", "x_e"), itinerary("X_E", "x_e", "exitE")}
	end,
	getPathTarget = function(_, trackID) return trackID end,
	pathfindTiles = function() return {itinerary("X_E", "x_e", "exitE")} end,
	getPathStartTilesForTrain = function() return {{semaphoreID = "X_1"}} end,
	setRoute = function(_, route)
		local itineraries = route.itineraries
		for _, it in ipairs(itineraries) do table.insert(routes, it.route) end
		return true, #itineraries
	end,
	doesPathExist = function() return true end,
}
T.routeSchematic(schematic)
_Obj = {
	trainTracker = T.simpleTrainTracker(),
	isOnRoute = function(_, track) return track.reserved == true end,
	getRunAround = function() return nil end, getTrainShunting = function() return nil end, holdsForTrainShunting = function() return false end, getParking = function() return nil end, getShuntingHold = function() return nil end, setRoutes = require("lua.Dispatcher.SetRoutes")(),
	getSemaphore = function() return nil end,
	getTrack = function(_, id) return ({lineW = lineTrack, otherE = otherTrack})[id] end,
	lineTraffic = {
		letIn = function(_, blockade, direction)
			asked = direction
			return letIn, not letIn and "a train goes the other way on blockade B" or nil
		end,
		noteRequest = function(_, blockade, id, direction, priority, ready) noted = {id, direction, priority, ready} end,
		countTrainsOnWay = function() return onWay end,
		isUsedBothWays = function() return bothWays end,
		getEntryProblem = function() return nil end,
	},
}
_MapIndex = {
	-- The track of the exit is at the forward end of the blockade B.
	getBlockadeEntry = function(_, trackID)
		if trackID ~= "exitE" then
			return nil
		end
		return {id = "B", getEntryTrack = function() return lineTrack end}, 0
	end,
}
_Com = {notify = function() end}
DispatcherTrain.getExitTile = function() return exitE end

---Returns train R1 standing on track 1 of X, its stop there ending at 10:00, about to leave through the exit E.
local function newTrain()
	routes, letIn, asked, noted, wayTaken = {}, false, nil, nil, false
	trackClear, onWay, bothWays = true, 0, true
	trainsOnY1, farPlans = {}, {}
	_CurrentTime = Time.hm(10, 0)
	local entry = {name = "X", track = "1", arrival = Time.hm(9, 55), departure = Time.hm(10, 0)}
	local train = DispatcherTrain(schematic, {id = "R1", hasReversalsToGive = function() return false end, getPriority = function() return 2 end, getMaxSpeed = function() return 120 end,
		stations = {{name = "A", departure = Time.hm(9, 50)}, entry, {name = "Y", track = "1", arrival = Time.hm(10, 40)}}})
	train.steps = {{tile = st1, entry = entry}, {tile = exitE}}
	train.overtakingDecided = true
	return train
end

T.test("a train not let onto the line comes up to the exit semaphore, and the rest is set once it is let in", function()
	local train = newTrain()
	train:dispatch()
	assert(asked == 0, "asked for the forward direction")
	assert(#routes == 1 and routes[1] == "st1->x_e", table.concat(routes, ","))
	assert(train.step == 1 and train.steps[1].resumeSemaphore == "X_E")
	train:dispatch()
	assert(#routes == 1, "still waiting: " .. table.concat(routes, ","))
	letIn = true
	train:dispatch()
	assert(#routes == 2 and routes[2] == "x_e->exitE" and train.step == 2, table.concat(routes, ","))
end)

T.test("a train let onto the line gets its whole route out", function()
	local train = newTrain()
	letIn = true
	train:dispatch()
	assert(#routes == 2 and train.step == 2, table.concat(routes, ","))
end)

T.test("a train goes onto the line only if the station at the other end has a track for it, and does not keep the others waiting before", function()
	local train = newTrain()
	letIn = true
	trackClear = false
	train:dispatch()
	assert(asked == nil and #routes == 1, "no track at the platform of Y: " .. table.concat(routes, ","))
	assert(noted and noted[1] == "R1" and noted[3] == 2 and noted[4] == false, "waiting, but not ready")
	trackClear, onWay = true, 1
	train:dispatch()
	assert(asked == nil and #routes == 1, "the only track is for the train on its way there")
	onWay = 0
	train:dispatch()
	assert(asked == 0 and #routes == 2 and train.step == 2, table.concat(routes, ","))
end)

T.test("a track at the other end with a train which leaves through another exit counts, and one with a train going onto the line does not", function()
	local train = newTrain()
	letIn, trackClear, trainsOnY1 = true, false, {"Z1"}
	-- Z1 goes onto the line, the way this train comes.
	farPlans = {Z1 = lineTrack}
	train:dispatch()
	assert(asked == nil and noted[4] == false, "Z1 waits for the line")
	-- Z1 has no plan, e.g. as it ends its run at Y.
	farPlans = {}
	train:dispatch()
	assert(asked == nil and noted[4] == false, "Z1 ends its run")
	-- Z1 leaves Y the other way.
	farPlans = {Z1 = otherTrack}
	train:dispatch()
	assert(asked == 0 and #routes == 2, table.concat(routes, ","))
end)

T.test("on a track of a double-track line used one way, the train goes without a track at the other end, as no train waits for it there", function()
	local train = newTrain()
	letIn, trackClear, bothWays = true, false, false
	train:dispatch()
	assert(asked == 0 and #routes == 2 and noted[4] == true, table.concat(routes, ","))
end)

T.test("a train whose way out is taken by a train coming the other way along the line waits for the line all the same", function()
	local train = newTrain()
	wayTaken = true
	train:dispatch()
	assert(asked == nil and noted and noted[1] == "R1" and noted[4] == true, "waiting, and ready")
end)

T.finish()
