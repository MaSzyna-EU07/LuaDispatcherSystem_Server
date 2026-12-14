-- The order of the trains of a station: the trains on it first, the more important first, and a train which is to go on before a faster one
-- decides again while its way is not free, as the faster train comes nearer meanwhile.
---@diagnostic disable: invisible
local T = dofile("tests/helper.lua")
require("lua.main_utils")
_Utils = require("lua.core.utils")
local Time = require("lua.core.Time")
_CurrentTime = Time.hm(10, 20)
_Log = {write = function() end}
local DispatcherTrain = require("lua.Dispatcher.DispatcherTrain")

local schematic = {shortcut = "ST", dispatcher = {trains = {}}, index = {stations = {Station = {}}}}

T.test("the trains on the station come before the ones still coming, the more important first, and then the ones departing earlier", function()
	local Dispatcher = require("lua.Dispatcher.Dispatcher")
	local dispatcher = setmetatable({trains = {}}, {__index = Dispatcher})
	---Adds a train of the given priority, on the station or still coming, departing at the given time.
	local function train(id, priority, entered, departure)
		dispatcher.trains[id] = {entered = entered, timetable = {getPriority = function() return priority end},
			getPriorityTime = function() return departure and departure:getInt() or math.huge end}
	end
	-- The regional train standing ready late, the fast one stopped in front of the exit semaphore, passing through: the fast one goes first.
	train("ROJ1", 2, true, Time.hm(10, 8))
	train("MPE1", 3, true, nil)
	-- Trains still coming, by their times.
	train("R2", 2, false, Time.hm(10, 40))
	train("IC2", 3, false, nil)
	train("R3", 2, false, Time.hm(10, 30))
	assert(table.concat(Dispatcher.getTrainOrder(dispatcher), ",") == "MPE1,ROJ1,R3,R2,IC2", table.concat(Dispatcher.getTrainOrder(dispatcher), ","))
end)

---Returns a train ready to go on from the first step of its plan, which has decided to go on before a faster train, and whose way is not free.
local function goingOn()
	local train = DispatcherTrain(schematic, {id = "R1", stations = {}})
	train.steps = {{tile = {trackID = "T1"}}, {tile = {trackID = "T2", getLocation = function() return "ST(2, 1)" end}}}
	train.overtakingDecided = true
	train.followArrivalOnOtherTrack = function() end
	train.changeCabIfNeeded = function() return true end
	train.isStepReady = function() return true end
	train.giveReversalsBeforeLeaving = function() end
	train.findRoute = function() return nil end
	return train
end

T.test("a train which goes on before a faster one decides again while its way is not free", function()
	local train = goingOn()
	assert(train:dispatchStep() == false)
	assert(train.overtakingDecided == false, "decided again on the next tick")
end)

T.test("the decision holds once the train has got its route, or if it waits to let a faster train pass", function()
	local train = goingOn()
	train.routesSet = true
	train:dispatchStep()
	assert(train.overtakingDecided == true, "it has got its route")
	train = goingOn()
	train.steps[1].hold = {exitOut = "E", by = "IC1", done = {}}
	train.isHeld = function() return false end
	train:dispatchStep()
	assert(train.overtakingDecided == true, "it waits")
end)

T.finish()
