-- A shunting program of the file of the timetables (`ShuntingProgram`): its tasks one after another, each at the earliest at its time,
-- once the locomotive stands on its home track, and paused when a task fails or is stopped, until it is resumed or the task skipped.
local T = dofile("tests/helper.lua")
require("lua.main_utils")
local Time = require("lua.core.Time")
local Message = require("lua.core.Message")
local ShuntingProgram = require("lua.ShuntingProgram")

local notifications, started
-- The locomotive, and the vehicles standing on each track.
local loco = {scenery = "SM42-550", timetable = "SM42-550"}
local vehicles = {}
_API = setmetatable({
	trainGetName = function(_, vehicle) return vehicle.timetable end,
	vehicleGetSceneryName = function(_, vehicle) return vehicle.scenery end,
}, {__index = function() return function() end end})
_Com = setmetatable({notify = function(_, text) table.insert(notifications, tostring(text)) end}, {__index = function() return function() end end})

---A task started by the program, which finishes as the test says.
local function newTask(from, to, passenger)
	return {from = from, to = to, passenger = passenger, timetableID = loco.scenery, done = false, succeeded = false, problem = nil,
		isDone = function(self) return self.done end, stop = function(self) self.done = true end}
end

---Sets up the program of the given tasks, with the locomotive on its home track H, at the given time. Each task started is kept in `started`,
---unless `refuse` says why it is not.
local refuse
local function setUp(tasks, now)
	notifications, started, refuse = {}, {}, nil
	loco.scenery, loco.timetable = "SM42-550", "SM42-550"
	vehicles = {H = {loco}}
	_CurrentTime = now or Time.hm(9, 0)
	_Ticks = 0
	_Obj = {
		shuntingTasks = {},
		getTrack = function(_, id) return {id = id, getVehicles = function() return vehicles[id] or {} end} end,
		createShuntingTask = function(self, track, from, to, passenger, count, couple)
			if refuse then
				return nil, refuse
			end
			assert(track.id == "H", "from the home track: " .. track.id)
			local task = newTask(from, to, passenger)
			task.count, task.couple = count, couple
			table.insert(started, task)
			self.shuntingTasks[loco.scenery] = task
			return task
		end,
		trainTracker = {isOnTrack = function(_, name, track) return name == loco.scenery and track.id == "L" end},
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

T.finish()
