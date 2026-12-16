-- A shunting program of the file of the timetables (`ShuntingProgram`): its tasks one after another, each at the earliest at its time,
-- once the locomotive stands on its home track, and paused when a task fails or is stopped, until it is resumed or the task skipped.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local ShuntingProgram = require("lua.Shunting.ShuntingProgram")
local ShuntingProgramState = require("lua.core.Enums.ShuntingProgramState")
local ShuntingWaitReason = require("lua.core.Enums.ShuntingWaitReason")

local notifications, started
-- What the client has been told: the states of the program, and its tasks, `false` once it has been removed.
local statuses, sentTasks = {}, {}
-- The locomotive, and the vehicles standing on each track.
local loco = {scenery = "SM42-550", timetable = "SM42-550"}
local vehicles = {}
_API = setmetatable({
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle.scenery end,
	vehicleGetData = function(_, vehicle) return 10, vehicle.engine or "None" end,
}, {__index = function() return function() end end})
-- All the tracks have shunting targets on one schematic, at the station S, but the one off it, and the home track H, a siding.
local offSchematic = nil
_MapIndex = {
	getShuntingSchematicForTrack = function(_, trackID) return trackID ~= offSchematic and "SCH" or nil end,
	getStationForTrack = function(_, trackID) return trackID ~= "H" and "S" or nil end,
} --[[@as MapIndex]]
_Com = setmetatable({
	notify = function(_, text) table.insert(notifications, tostring(text)) end,
	setShuntingProgram = function(_, id, locomotive, status) table.insert(statuses, status) end,
	setShuntingTasks = function(_, id, json) table.insert(sentTasks, json or false) end,
}, {__index = function() return function() end end})

---A task started by the program, which finishes as the test says.
local function newTask(from, to, passenger)
	return {from = from, to = to, passenger = passenger, timetableID = loco.scenery, done = false, succeeded = false, problem = nil,
		isDone = function(self) return self.done end, stop = function(self) self.done = true end}
end

-- The train R1: from A through S, where it stops from 09:10 to 10:00, to B; where it is, its front and its consist, and whether it moves.
local train, head, consist, moving

---Makes the train arrive at S, on the track T, with its locomotive and two cars.
local function arrive()
	train.currentStation = 2
	train.stations[2].arrivalAct = _CurrentTime
	head = {track = "T", from = "X"}
	local locomotive = {scenery = "EU07-001", timetable = "R1", engine = "ElectricSeriesMotor"}
	consist = {{vehicle = locomotive}, {vehicle = {}}, {vehicle = {}}}
	vehicles.T = {locomotive, {scenery = "car1"}, {scenery = "car2"}}
end

---Sets up the program of the given tasks, with the locomotive on its home track H, at the given time. Each task started is kept in `started`,
---unless `refuse` says why it is not.
local refuse, held
local function setUp(tasks, now)
	notifications, started, refuse, held = {}, {}, nil, nil
	statuses, sentTasks = {}, {}
	train = {id = "R1", currentStation = 1, stations = {
		{name = "A", departure = Time.hm(8, 0)},
		{name = "S", arrival = Time.hm(9, 10), departure = Time.hm(10, 0)},
		{name = "B", arrival = Time.hm(11, 0)},
	}}
	head, consist, moving = nil, nil, false
	loco.scenery, loco.timetable = "SM42-550", "SM42-550"
	vehicles = {H = {loco}}
	_CurrentTime = now or Time.hm(9, 0)
	_Ticks = 0
	_Obj = {
		shuntingTasks = {},
		getTrack = function(_, id) return {id = id, occupied = #(vehicles[id] or {}) > 0, getVehicles = function() return vehicles[id] or {} end} end,
		getTimetable = function(_, id) return id == "R1" and train or nil end,
		createShuntingTask = function(self, track, from, to, passenger, count, couple, trainID, options)
			if held then
				return nil, Message("shunting.trackHeld", {track = held.track, holder = "?"}), held
			elseif refuse then
				return nil, refuse
			end
			assert(track.id == "H", "from the home track: " .. track.id)
			local task = newTask(from, to, passenger)
			task.state, task.current = "moving", {target = to}
			task.count, task.couple, task.train, task.options = count, couple, trainID, options
			table.insert(started, task)
			self.shuntingTasks[loco.scenery] = task
			return task
		end,
		trainTracker = {
			isOnTrack = function(_, name, track) return name == loco.scenery and track.id == "L" end,
			getHead = function(_, id) return id == "R1" and head or nil end,
			getConsist = function(_, id) return id == "R1" and consist or nil end,
			hasStood = function(_, id) return not (id == "R1" and moving) end,
		},
	}
	return ShuntingProgram({id = "P1", locomotive = "SM42-550", home = "H", tasks = tasks})
end

---Waits the given number of seconds, updating the program every second, the time going on with them.
local function wait(program, seconds)
	for _ = 1, seconds do
		_Ticks = _Ticks + 1
		_CurrentTime = _CurrentTime + Time({s = 1})
		program:update()
	end
end

---Finishes the task started last: with success, or failing for the given reason, or stopped without one.
local function finish(success, problem)
	local task = started[#started]
	task.done, task.succeeded, task.problem = true, success, problem
end

local function last() return notifications[#notifications] or "" end

T.test("the tasks start one after another, each at the earliest at its time, a late one at once, and the program finishes after the last one", function()
	local program = setUp({{start = "09:30", from = "A", to = "B"}, {start = "09:31", from = "B", to = "C", cars = "o"}, {start = "11:00", from = "C", to = "A"}})
	wait(program, 29 * 60)
	assert(#started == 0, "not before its time")
	wait(program, 61)
	assert(#started == 1 and started[1].from == "A" and started[1].to == "B" and not started[1].passenger)
	assert(notifications[1]:find("SM42-550", 1, true) and notifications[1]:find("H", 1, true), "the locomotive found: " .. notifications[1])
	-- The first task takes longer than until the start of the second one, which starts once it has finished.
	wait(program, 5 * 60)
	assert(#started == 1, "one task at a time")
	finish(true)
	wait(program, 1)
	wait(program, 1)
	assert(#started == 2 and started[2].from == "B" and started[2].passenger, "late, so at once")
	finish(true)
	wait(program, 2)
	assert(#started == 2 and program.state == "ready", "the third one at 11:00")
	_CurrentTime = Time.hm(11, 0)
	wait(program, 1)
	assert(#started == 3)
	finish(true)
	wait(program, 1)
	assert(program.state == "done" and (last():find("all tasks done", 1, true) or last():find("wszystkie zadania", 1, true)), last())
	wait(program, 60)
	assert(#started == 3)
end)

T.test("a task takes the number of the cars given, and couples them on the target track unless it says not to", function()
	local program = setUp({{start = "09:00", from = "A", to = "B", count = 2, couple = false}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 1)
	assert(started[1].count == 2 and started[1].couple == false)
	finish(true)
	wait(program, 2)
	assert(started[2].count == nil and started[2].couple == true)
end)

T.test("a task takes as many cars as fit on the target track, and in pieces, if it says so", function()
	local program = setUp({{start = "09:00", from = "A", to = "B", count = "fill", pieces = true}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 1)
	assert(started[1].count == nil and started[1].options.fill and started[1].options.pieces)
	finish(true)
	wait(program, 2)
	assert(not started[2].options.fill and not started[2].options.pieces)
end)

T.test("a session starting after the time of the first task starts it at once", function()
	local program = setUp({{start = "09:30", from = "A", to = "B"}}, Time.hm(10, 15))
	wait(program, 1)
	assert(#started == 1)
end)

T.test("a task waits for the locomotive on its home track, and the client is told once if it does not come", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}})
	vehicles.H = {}
	wait(program, 120)
	assert(#started == 0 and #notifications == 0)
	wait(program, 1)
	assert(#notifications == 1 and notifications[1]:find("SM42-550", 1, true), notifications[1])
	wait(program, 300)
	assert(#notifications == 1, "once")
	-- Another locomotive on the home track does not count.
	vehicles.H = {{scenery = "SM42-001", timetable = "x"}}
	wait(program, 1)
	assert(#started == 0)
	vehicles.H = {loco}
	wait(program, 1)
	assert(#started == 1)
end)

T.test("the locomotive is found by its name without regard to the case of the letters, as the simulator gives it in lower case", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}})
	loco.scenery, loco.timetable = "sm42-550", "sm42-550"
	wait(program, 1)
	assert(#started == 1 and program.foundName == "sm42-550")
	assert(program:hasTrack(assert(_Obj:getTrack("L"))), "the tracker knows it by the name of the simulator")
	program:stop()
	assert(_Obj.shuntingTasks["sm42-550"] == nil and started[1].done)
end)

T.test("a failed task pauses the program, which is resumed from it, or goes on with the next one once it is skipped", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 1)
	finish(false, Message("shunting.sameTrack"))
	wait(program, 1)
	assert(program.state == "paused" and program.index == 1, program.state)
	assert(last():find("task 1", 1, true) or last():find("zadaniu 1", 1, true), last())
	wait(program, 60)
	assert(#started == 1, "paused")
	assert(program:resume() and not program:resume(), "resumed once")
	wait(program, 1)
	assert(#started == 2 and started[2].from == "A", "the same task again")
	-- Stopped by the player (`mnx`): paused too.
	finish(false, nil)
	wait(program, 1)
	assert(program.state == "paused" and (last():find("stopped", 1, true) or last():find("przerwane", 1, true)), last())
	assert(program:skip())
	wait(program, 1)
	assert(#started == 3 and started[3].from == "B" and program.index == 2, "the next task")
end)

T.test("a task which cannot start pauses the program", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}})
	refuse = Message("shunting.sameTrack")
	wait(program, 1)
	assert(program.state == "paused" and #started == 0, program.state)
	refuse = nil
	assert(program:resume())
	wait(program, 1)
	assert(#started == 1 and program.state == "running")
end)

T.test("a stopped program stops its task and starts no more", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 1)
	local function has(id) return program:hasTrack(assert(_Obj:getTrack(id))) end
	assert(has("H") and has("B") and has("L"))
	assert(not has("C"), "not of the current task")
	program:stop()
	assert(started[1].done and _Obj.shuntingTasks["SM42-550"] == nil and program.state == "stopped")
	wait(program, 60)
	assert(#started == 1 and not program:resume())
end)

T.test("a task after the arrival of a train starts the given minutes after it, taking all its vehicles but its locomotive from its track", function()
	local program = setUp({{train = "R1", at = "arrival", minutes = 10, to = "B"}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 600)
	assert(#started == 0, "not arrived")
	arrive()
	wait(program, 599)
	assert(#started == 0, "10 minutes after the arrival")
	wait(program, 1)
	local task = started[1]
	assert(task and task.from == "T" and task.to == "B" and task.count == 2 and task.train == "R1", task and tostring(task.count))
	assert(program:holdsTrain("R1") and program:hasTrack({id = "T"}), "the train does not leave meanwhile")
	finish(true)
	wait(program, 2)
	assert(not program:holdsTrain("R1") and #started == 2 and started[2].train == nil, "the next task at once, as it is late")
end)

T.test("several tasks take the cars of one train: from it while its locomotive stays, then the ones left on its track once it has gone", function()
	local task = {train = "R1", at = "arrival", to = "B", count = 1}
	local program = setUp({task, {train = "R1", at = "arrival", to = "C", count = 1}, {train = "R1", at = "arrival", to = "D"}, {train = "R1", at = "arrival", to = "E"}})
	arrive()
	wait(program, 1)
	assert(#started == 1 and started[1].from == "T" and started[1].count == 1 and started[1].train == "R1")
	finish(true)
	consist[3] = nil
	wait(program, 2)
	assert(#started == 2 and started[2].from == "T" and started[2].to == "C" and started[2].count == 1 and started[2].train == "R1", "the train still there")
	finish(true)
	-- The locomotive of the train leaves the last car on T.
	head, consist = nil, nil
	vehicles.T = {{scenery = "car1"}}
	wait(program, 2)
	assert(#started == 3 and started[3].from == "T" and started[3].to == "D" and started[3].count == nil and started[3].train == nil, "the cars left")
	finish(true)
	vehicles.T = {}
	wait(program, 2)
	assert(program.state == "paused" and #started == 3, "no cars left: " .. program.state)
end)

T.test("the arrival of the train of a task is noted while an earlier task goes on, so that its cars are found after its locomotive has left", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {train = "R1", at = "arrival", to = "B", trainLocomotive = "leaves"}})
	wait(program, 1)
	assert(#started == 1)
	arrive()
	wait(program, 1)
	-- The locomotive leaves for good, under its own name, before the first task has finished.
	head = nil
	table.remove(vehicles.T, 1)
	finish(true)
	wait(program, 2)
	assert(#started == 2 and started[2].from == "T" and started[2].to == "B", tostring(#started))
end)

T.test("the cars of a train are looked for on the track it stops on, not on a track of the station it has arrived on going through it", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {train = "R1", at = "arrival", to = "B", trainLocomotive = "leaves"}})
	wait(program, 1)
	-- Its front enters T2 first, counted as its arrival, and goes on to T.
	arrive()
	vehicles.T2, vehicles.T, head, moving = vehicles.T, nil, {track = "T2", from = "X"}, true
	wait(program, 3)
	vehicles.T, vehicles.T2, head = vehicles.T2, nil, {track = "T", from = "T2"}
	wait(program, 2)
	moving = false
	wait(program, 1)
	-- Its locomotive leaves the cars there.
	head = nil
	table.remove(vehicles.T, 1)
	finish(true)
	wait(program, 2)
	assert(#started == 2 and started[2].from == "T", tostring(started[2] and started[2].from))
end)

T.test("a task after the arrival of a late train waits until the train stands on its track, not taking the track it goes through", function()
	local program = setUp({{train = "R1", at = "arrival", to = "B", trainLocomotive = "leaves"}})
	-- Long after its time: its front enters T2, counted as its arrival, and it goes on to T.
	_CurrentTime = Time.hm(11, 0)
	arrive()
	vehicles.T2, vehicles.T, head, moving = vehicles.T, nil, {track = "T2", from = "X"}, true
	wait(program, 3)
	assert(#started == 0 and program.state ~= "paused", "not while it goes through T2: " .. program.state)
	vehicles.T, vehicles.T2, head = vehicles.T2, nil, {track = "T", from = "T2"}
	wait(program, 2)
	moving = false
	wait(program, 1)
	head = nil
	table.remove(vehicles.T, 1)
	wait(program, 2)
	assert(#started == 1 and started[1].from == "T" and started[1].to == "B", tostring(started[1] and started[1].from))
end)

T.test("a task tied to a train pauses the program if no station of the program is known", function()
	local program = setUp({{train = "R1", at = "arrival"}})
	wait(program, 1)
	assert(program.state == "paused" and (last():find("station", 1, true) or last():find("stacji", 1, true)), last())
end)

T.test("a task after the arrival of a train whose locomotive leaves starts once no driver is on its track, and takes all the cars", function()
	local program = setUp({{train = "R1", at = "arrival", to = "B", trainLocomotive = "leaves"}})
	arrive()
	wait(program, 5)
	assert(#started == 0, "the locomotive is there")
	-- The next timetable of its circulation, under another name, on the same track.
	vehicles.T[1].timetable, head = "R2", nil
	wait(program, 5)
	assert(#started == 0, "another driver is there")
	table.remove(vehicles.T, 1)
	wait(program, 1)
	assert(#started == 1 and started[1].from == "T" and started[1].count == nil and started[1].train == nil)
end)

T.test("a task before the departure of a train starts the given minutes before it, once the train stands there, and the train waits for it", function()
	local program = setUp({{train = "R1", at = "departure", minutes = 20, from = "A", cars = "o", couple = false}})
	_CurrentTime = Time.hm(9, 5)
	arrive()
	wait(program, 30 * 60)
	assert(#started == 0 and not program:holdsTrain("R1"), "not before 09:40")
	wait(program, 5 * 60)
	local task = started[1]
	assert(task and task.from == "A" and task.to == "T" and task.couple == true and task.passenger and task.train == "R1", "coupled to the train")
	assert(program:holdsTrain("R1"))
	-- Failed: the program is paused, and the train goes.
	finish(false, Message("shunting.sameTrack"))
	wait(program, 1)
	assert(program.state == "paused" and not program:holdsTrain("R1"))
	assert(program:resume())
	assert(program:holdsTrain("R1"), "held again, past 09:40")
	wait(program, 1)
	finish(true)
	wait(program, 1)
	assert(program.state == "done" and not program:holdsTrain("R1"))
end)

T.test("the train is held only at the station of the program, from the minutes before its departure, also while an earlier task goes on", function()
	local program = setUp({{start = "09:30", from = "A", to = "B"}, {train = "R1", at = "departure", minutes = 20, from = "B"}})
	wait(program, 50 * 60)
	assert(#started == 1 and not program:holdsTrain("R1"), "not there yet")
	arrive()
	assert(program:holdsTrain("R1"), "past 09:40")
	head, offSchematic = {track = "Q", from = "X"}, "Q"
	assert(not program:holdsTrain("R1"), "not on a track of the schematic")
	offSchematic = nil
end)

T.test("the client is told once if the train does not come, and the program is paused if the train has left without the task", function()
	local program = setUp({{train = "R1", at = "departure", minutes = 20, from = "A"}})
	-- 30 minutes after 09:40.
	wait(program, 69 * 60 + 59)
	assert(#notifications == 0, notifications[1])
	wait(program, 1)
	assert(#notifications == 1 and notifications[1]:find("R1", 1, true), notifications[1])
	wait(program, 60)
	assert(#notifications == 1, "once")
	-- It has passed S.
	train.currentStation = 3
	train.stations[2].departureAct = _CurrentTime
	wait(program, 1)
	assert(program.state == "paused" and #started == 0, program.state)
	assert(last():find("R1", 1, true), last())
end)

---Returns the state the client has been told last.
local function status() return assert(statuses[#statuses]) end

T.test("the client is told the state of the program when it changes: what the task waits for, what it does, and why it has been paused", function()
	local program = setUp({{start = "09:30", from = "A", to = "B"}, {train = "R1", at = "arrival", minutes = 5, to = "C"}})
	wait(program, 1)
	assert(#statuses == 1 and status().state == ShuntingProgramState.READY and status().reason == ShuntingWaitReason.TIME)
	assert(status().time == Time.hm(9, 30):getInt() and status().index == 1 and status().count == 2)
	local since = status().since
	wait(program, 60)
	assert(#statuses == 1, "told only when it changes")
	vehicles.H = {}
	_CurrentTime = Time.hm(9, 30)
	wait(program, 1)
	assert(status().reason == ShuntingWaitReason.LOCOMOTIVE and status().by == "H" and status().since > since)
	vehicles.H = {loco}
	wait(program, 1)
	assert(status().state == ShuntingProgramState.RUNNING and status().reason == ShuntingWaitReason.MOVE and status().by == "B")
	started[1].waitingFor = "R7"
	wait(program, 1)
	assert(status().reason == ShuntingWaitReason.ROUTE and status().by == "R7")
	started[1].waitingFor, started[1].state = nil, "coupling"
	wait(program, 1)
	assert(status().reason == ShuntingWaitReason.COUPLING and status().by == nil)
	finish(true)
	wait(program, 1)
	assert(status().state == ShuntingProgramState.RUNNING, "not told before the next task has been checked")
	wait(program, 1)
	assert(status().index == 2 and status().reason == ShuntingWaitReason.TRAIN and status().by == "R1" and status().time == Time.hm(9, 15):getInt())
	arrive()
	wait(program, 1)
	assert(status().reason == ShuntingWaitReason.TRAIN_TIME and status().by == "R1")
	refuse = Message("shunting.program.taskStopped")
	wait(program, 5 * 60)
	assert(status().state == ShuntingProgramState.PAUSED and status().reason == ShuntingWaitReason.PROBLEM and status().by ~= "", status().by)
	program:stop()
	wait(program, 1)
	assert(status().state == ShuntingProgramState.STOPPED and status().reason == nil)
end)

T.test("the program is started from any task: the task going on is stopped, and the given one waits for its time", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:30", from = "B", to = "C"}, {start = "09:40", from = "C", to = "A"}})
	wait(program, 1)
	assert(#started == 1 and program.state == "running")
	assert(not program:startFrom(4) and not program:startFrom(0))
	assert(program:startFrom(3))
	assert(started[1].done and program.state == "ready" and program.index == 3 and _Obj.shuntingTasks[loco.scenery] == nil)
	wait(program, 60)
	assert(#started == 1, "at 09:40")
	_CurrentTime = Time.hm(9, 40)
	wait(program, 1)
	assert(#started == 2 and started[2].from == "C")
	finish(true)
	wait(program, 2)
	assert(program.state == "done" and program:startFrom(1) and program.state == "ready")
	wait(program, 1)
	assert(#started == 3 and started[3].from == "A", "late, so at once")
end)

T.test("a changed program loaded again takes its new tasks at once, or after the task going on, from the next one; an unchanged one goes on", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}})
	assert(#sentTasks == 0, "told by the register of the programs")
	program:reload({id = "P1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}}})
	assert(#sentTasks == 0 and #notifications == 0, "unchanged")
	wait(program, 1)
	assert(#started == 1)
	program:reload({id = "P1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "D"}, {start = "09:00", from = "D", to = "A"}}})
	assert(program.tasks[2].to == "C" and #sentTasks == 0, "after the task going on")
	wait(program, 1)
	assert(status().pending and not status().removing and status().state == ShuntingProgramState.RUNNING, "the client is told the new version waits")
	finish(true)
	wait(program, 1)
	assert(program.tasks[2].to == "D" and #program.tasks == 3 and #sentTasks == 1 and sentTasks[1]:find('"D"', 1, true), sentTasks[1])
	wait(program, 1)
	assert(#started == 2 and started[2].to == "D" and program.index == 2)
	assert(not status().pending, "the new version taken")
	finish(true)
	wait(program, 2)
	assert(#started == 3)
	-- Fewer tasks than the current one: it finishes once that one has.
	program:reload({id = "P1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}}})
	finish(true)
	wait(program, 1)
	assert(program.state == "done" and #program.tasks == 1)
	-- More tasks for a finished program: the first new one starts.
	program:reload({id = "P1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "E", to = "F"}}})
	assert(program.state == "ready" and program.index == 2)
	wait(program, 1)
	assert(#started == 4 and started[4].from == "E")
	-- A ready one takes the changed task at once, at its time found from the same start of the session.
	finish(true)
	wait(program, 1)
	program:reload({id = "P1", locomotive = "SM42-550", home = "H", tasks = {{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "E", to = "F"}, {start = "23:00", from = "F", to = "E"}}})
	assert(program.state == "ready" and program.index == 3 and program.times[3]:getInt() == Time.hm(23, 0):getInt(), tostring(program.times[3]))
end)

T.test("a program removed from the file is stopped at once, or once its task going on has finished, and the client is told it is gone", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}, {start = "09:00", from = "B", to = "C"}})
	wait(program, 1)
	assert(program:remove() and program.removing and not program.removed)
	assert(not started[1].done, "the task goes on")
	wait(program, 1)
	assert(status().removing and not status().pending, "the client is told it stops after the task")
	finish(true)
	wait(program, 1)
	assert(program.removed and program.state == "stopped" and #started == 1 and sentTasks[#sentTasks] == false)
	assert(statuses[#statuses].state == ShuntingProgramState.RUNNING, "no state after it is gone")
	program = setUp({{start = "10:00", from = "A", to = "B"}})
	wait(program, 1)
	assert(not program:remove() and program.removed and sentTasks[#sentTasks] == false)
end)

T.test("a task whose track is held for another move waits for it, telling the client once, and starts once it is free", function()
	local program = setUp({{start = "09:00", from = "A", to = "B"}})
	held = {track = "B", hold = {holder = require("lua.core.Enums.TrackHoldHolder").SHUNTING, id = "ST44-1201", reason = 0}}
	wait(program, 1)
	assert(program.state == "ready" and #started == 0, program.state)
	local status = assert(statuses[#statuses])
	assert(status.reason == ShuntingWaitReason.TRACK_HELD and status.by == "B (manewry ST44-1201)", tostring(status.by))
	local told = #notifications
	wait(program, 10 * 60 - 1)
	assert(#notifications == told, "the task told once, nothing more yet: " .. last())
	wait(program, 1)
	assert(#notifications == told + 1 and last():find("B", 1, true) and last():find("ST44-1201", 1, true), last())
	held = nil
	wait(program, 1)
	assert(#started == 1 and program.state == "running" and #notifications == told + 1, "started without telling the task again: " .. last())
end)

T.finish()
