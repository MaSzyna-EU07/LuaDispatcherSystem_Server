local Class = require("lua.core.class")

---Writes to the log file everything the server gets from the simulator and tells it (see `Protocol`), so that a session can be
---replayed outside the simulator with a stand-in for `eu07.events` (see `tools/replays/session.lua`). `API` passes each call
---and its result here.
---
---The answers of the simulator are written only when they differ from the last ones for the same question, to keep the log file small.
---It also tells the code of the server from the code of the scenery: an event created while the code of the server runs is an event
---of the server, and the other ones are the events of the scenery, whose handling is not the work of the server.
---@class SessionRecorder : Class
---@overload fun(): SessionRecorder
local SessionRecorder = Class:derive("SessionRecorder")

---Creates a session recorder.
function SessionRecorder:new()
    ---How many calls into the code of the server are running now, see `:runAsServer()`.
    self.serverDepth = 0
    ---The last timetable name written for each vehicle, `false` for none.
    ---@type table<TDynamicObject*, string|false>
    self.vehicleNames = {}
    ---The name in the scenery written for each vehicle.
    ---@type table<TDynamicObject*, string>
    self.vehicleSceneryNames = {}
    ---The length and the kind of drive written for each vehicle, as one text.
    ---@type table<TDynamicObject*, string>
    self.vehicleData = {}
    ---What has been written to stand at each end of each vehicle, as one text, keyed by the vehicle and the end.
    ---@type table<TDynamicObject*, table<integer, string>>
    self.vehicleCouplers = {}
    ---The cabs written for each vehicle, as one text.
    ---@type table<TDynamicObject*, string>
    self.vehicleCabs = {}
    ---The isolated circuit written past each end of each vehicle, `false` for none.
    ---@type table<TDynamicObject*, table<integer, string|false>>
    self.vehicleNextIsolated = {}
    ---The length written for each isolated circuit, `false` for none.
    ---@type table<string, number|false>
    self.isolatedLengths = {}
    ---The last values written for each memory cell, as one text.
    ---@type table<string, string>
    self.memcellValues = {}
    ---The last answer written for each event name.
    ---@type table<string, boolean>
    self.eventsExisting = {}
end

---Runs the given function as the code of the server, e.g. the start of the server or the handler of an event the server has created.
---@param fn function The function.
---@param ... any Its arguments.
---@return any ...
function SessionRecorder:runAsServer(fn, ...)
    self.serverDepth = self.serverDepth + 1
    -- The error is thrown again below, so the place it has come from is added to it here, while it is still known.
    local results = {xpcall(fn, function(err) return debug and debug.traceback(tostring(err), 2) or err end, ...)}
    self.serverDepth = self.serverDepth - 1
    if not results[1] then
        error(results[2], 0)
    end
    return unpack(results, 2, table.maxn(results))
end

---Runs the given function as the code of the scenery, e.g. the callbacks the scenery has set, which the server calls while it handles an event:
---writes the start of the callback and the end of it, also if the function throws an error, which is then thrown further.
---What the function makes the server do is then not the work of the server, e.g. an event it creates is an event of the scenery.
---@param name string The callback name.
---@param fn function The function.
---@param ... any Its arguments.
---@return any ...
function SessionRecorder:runAsScenery(name, fn, ...)
    local serverDepth = self.serverDepth
    self.serverDepth = 0
    _Com.recordSceneryCallback(name)
    local results = {pcall(fn, ...)}
    _Com.recordSceneryCallbackEnd()
    self.serverDepth = serverDepth
    if not results[1] then
        error(results[2], 0)
    end
    return unpack(results, 2, table.maxn(results))
end

---Returns whether the code of the server is running now, see `:runAsServer()`.
---@return boolean
function SessionRecorder:isServerRunning()
    return self.serverDepth > 0
end

---Returns the handler to be given to the simulator for an event which is being created: it writes each call of the event
---before handling it and the end of handling it, and runs the given handler as the code of the server if the event is created
---by the code of the server. The end is written also if the handler throws an error, which is then thrown further.
---The simulator calls some events while another one is handled (e.g. the events of the tracks when a trainset is spawned),
---so the events written nest.
---@param name string The event name.
---@param handler function The handler.
---@return function
function SessionRecorder:wrapEventHandler(name, handler)
    local fromScenery = not self:isServerRunning()
    return function(event, activator)
        _Com.recordSimEvent(name, activator, fromScenery)
        local results
        if fromScenery then
            results = {pcall(handler, event, activator)}
        else
            results = {pcall(self.runAsServer, self, handler, event, activator)}
        end
        _Com.recordSimEventEnd()
        if not results[1] then
            error(results[2], 0)
        end
        return unpack(results, 2, table.maxn(results))
    end
end

---Writes whether the simulator has an event of the given name, if the answer has changed, and returns it.
---@param name string The event name.
---@param exists any The answer of the simulator.
---@return boolean
function SessionRecorder:onEventExists(name, exists)
    exists = exists and true or false
    if self.eventsExisting[name] ~= exists then
        self.eventsExisting[name] = exists
        _Com.recordSimEventExists(name, exists)
    end
    return exists
end

---Writes the timetable name of the given vehicle, if it has changed, and returns it.
---@param vehicle TDynamicObject* The vehicle.
---@param name string? The answer of the simulator.
---@return string?
function SessionRecorder:onVehicleName(vehicle, name)
    if self.vehicleNames[vehicle] ~= (name or false) then
        self.vehicleNames[vehicle] = name or false
        _Com.recordSimVehicleName(vehicle, name)
    end
    return name
end

---Writes the name in the scenery of the given vehicle, if the simulator has given one and it has changed, and returns it.
---No answer is not written: a simulator without `dynobj_getname` never gives one, and the replay of its session gives none either.
---@param vehicle TDynamicObject* The vehicle.
---@param name string? The answer of the simulator.
---@return string?
function SessionRecorder:onVehicleSceneryName(vehicle, name)
    if name and self.vehicleSceneryNames[vehicle] ~= name then
        self.vehicleSceneryNames[vehicle] = name
        _Com.recordSimVehicleSceneryName(vehicle, name)
    end
    return name
end

---Writes the length and the kind of drive of the given vehicle, if they have changed, and returns them.
---@param vehicle TDynamicObject* The vehicle.
---@param length number? The length, the answer of the simulator.
---@param engineType string? The kind of drive, the answer of the simulator.
---@return number?, string?
function SessionRecorder:onVehicleData(vehicle, length, engineType)
    local text = string.format("%s\0%s", tostring(length), tostring(engineType))
    if self.vehicleData[vehicle] ~= text then
        self.vehicleData[vehicle] = text
        _Com.recordSimVehicleData(vehicle, length, engineType)
    end
    return length, engineType
end

---Writes what stands at the given end of the given vehicle, if it has changed, and returns it.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param other TDynamicObject*? The vehicle touching that end, the answer of the simulator.
---@param otherEnd integer? The end of that vehicle facing it.
---@param couplings integer? What the coupling joins.
---@return TDynamicObject*?, integer?, integer?
function SessionRecorder:onVehicleCoupler(vehicle, vehicleEnd, other, otherEnd, couplings)
    local couplers = self.vehicleCouplers[vehicle] or {}
    self.vehicleCouplers[vehicle] = couplers
    local text = string.format("%s\0%s\0%s", tostring(other), tostring(otherEnd), tostring(couplings))
    if couplers[vehicleEnd] ~= text then
        couplers[vehicleEnd] = text
        _Com.recordSimVehicleCoupler(vehicle, vehicleEnd, other, otherEnd, couplings)
    end
    return other, otherEnd, couplings
end

---Writes the cabs of the given vehicle, if they have changed, and returns them.
---@param vehicle TDynamicObject* The vehicle.
---@param front boolean Whether it has a cab at its front end.
---@param rear boolean Whether it has a cab at its rear end.
---@param occupied integer? The end of the cab its driver sits in.
---@return boolean, boolean, integer?
function SessionRecorder:onVehicleCabs(vehicle, front, rear, occupied)
    local text = string.format("%s\0%s\0%s", tostring(front), tostring(rear), tostring(occupied))
    if self.vehicleCabs[vehicle] ~= text then
        self.vehicleCabs[vehicle] = text
        _Com.recordSimVehicleCabs(vehicle, front, rear, occupied)
    end
    return front, rear, occupied
end

---Writes the isolated circuit past the given end of the given vehicle, if it has changed, and returns it.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end of the vehicle.
---@param name string? The answer of the simulator.
---@return string?
function SessionRecorder:onVehicleNextIsolated(vehicle, vehicleEnd, name)
    local ends = self.vehicleNextIsolated[vehicle] or {}
    self.vehicleNextIsolated[vehicle] = ends
    if ends[vehicleEnd] ~= (name or false) then
        ends[vehicleEnd] = name or false
        _Com.recordSimVehicleNextIsolated(vehicle, vehicleEnd, name)
    end
    return name
end

---Writes the length of the given isolated circuit, if it has changed, and returns it.
---@param name string The name of the isolated circuit.
---@param length number? The answer of the simulator.
---@return number?
function SessionRecorder:onIsolatedLength(name, length)
    if self.isolatedLengths[name] ~= (length or false) then
        self.isolatedLengths[name] = length or false
        _Com.recordSimIsolatedLength(name, length)
    end
    return length
end

---Writes the values of the given memory cell, if they have changed, and returns them.
---@param name string The memory cell name.
---@param values MemcellValues The answer of the simulator.
---@return MemcellValues
function SessionRecorder:onMemcellValue(name, values)
    local text = string.format("%s\0%s\0%s", tostring(values.str), tostring(values.num1), tostring(values.num2))
    if self.memcellValues[name] ~= text then
        self.memcellValues[name] = text
        _Com.recordSimMemcellValue(name, values)
    end
    return values
end

---Writes the project file the server has loaded, as it can be changed during a session, and returns its contents.
---@param path string The path to the project file.
---@param contents string? Its contents, or `nil` if it could not be read.
---@return string?
function SessionRecorder:onProjectFile(path, contents)
    _Com.recordSimProjectFile(path, contents)
    return contents
end

---Writes that the server dispatches an event of the simulator.
---@param name string The event name.
---@param activator TDynamicObject*? The vehicle it is dispatched as, if any.
---@param delay number? The delay.
function SessionRecorder:onEventDispatch(name, activator, delay)
    _Com.recordDispatchSimEvent(name, activator, delay)
end

---Writes that the server sends a command to a vehicle.
---@param vehicle TDynamicObject* The vehicle.
---@param values MemcellValues The command.
function SessionRecorder:onVehicleCommand(vehicle, values)
    _Com.recordSendVehicleCommand(vehicle, values)
end

---Writes that the server gives a vehicle a timetable as text.
---@param vehicle TDynamicObject* The vehicle.
---@param text string The timetable.
---@param speed number The first value of the command `Timetable`.
---@param shift number The second value of the command `Timetable`.
function SessionRecorder:onVehicleTimetable(vehicle, text, speed, shift)
    _Com.recordSendVehicleTimetable(vehicle, text, speed, shift)
end

---Writes that the server puts values into a memory cell.
---@param name string The memory cell name.
---@param values MemcellValues The values.
function SessionRecorder:onMemcellUpdate(name, values)
    _Com.recordUpdateSimMemcell(name, values)
end

---Writes that the server writes a file for the simulator to read.
---@param path string The path to the file.
---@param contents string The contents of the file.
function SessionRecorder:onSimFileWrite(path, contents)
    _Com.recordWriteSimFile(path, contents)
end

---Writes that the server spawns a trainset.
---@param trainset string The trainset entry.
function SessionRecorder:onTrainsetSpawn(trainset)
    _Com.recordSpawnTrainset(trainset)
end

return SessionRecorder
