local Class = require("lua.core.class")
local api = require("eu07.events")

---@alias TEvent* userdata
---@alias TDynamicObject* userdata
---@alias MemcellValues {str: string, num1: number, num2: number}

-- Serves as an interface between all of the other Lua files and the simulator.
-- This is the ONLY file that should require the `eu07.events` module!
-- Each call and its result are passed to `_Recorder` (see `SessionRecorder`), so that the session can be replayed.
---@class API : Class
---@overload fun(): API
local API = Class:derive("API")

function API:new()
	-- The API has no state.
end

---The speed in km/h below which a vehicle is taken to stand (see `API:vehicleIsStanding()`).
API.STANDING_SPEED = 0.1

---Prints a message to the log.
---@param message string The message to be printed to the log.
function API:log(message)
	api.writelog(message)
end

---Prints a message to the error log. The message still appears in the main log file.
---@param message string The message to be printed to the error log.
function API:errorLog(message)
	api.writeerrorlog(message)
end

---Creates a new event.
---@param name string The event name.
---@param delay number The delay before this event is executed.
---@param randomDelay number Additional delay before this event is executed, randomly chosen from 0 to this value.
---@param handler function The function which will be called when this event is executed.
function API:eventCreate(name, delay, randomDelay, handler)
	api.event_create(name, delay, randomDelay, _Recorder:wrapEventHandler(name, handler))
end

---Returns whether the specified event exists by name.
---@param event string The event to check the existence of.
---@return boolean
function API:eventExists(event)
	return _Recorder:onEventExists(event, api.event_exists(event))
end

---Dispatches an event.
---@param event string The event name.
---@param activator TDynamicObject*? The vehicle to dispatch this event as, if any.
---@param delay number? The delay between calling this function and dispatching the event.
function API:eventDispatch(event, activator, delay)
	if not self:eventExists(event) then
		_Log.writeError("Failed to find event: " .. tostring(event))
		return
	end
	_Recorder:onEventDispatch(event, activator, delay)
	api.event_dispatch_n(event, activator, delay or 0)
end

---Dispatches an event if it exists.
---@param event string The event name.
---@param activator TDynamicObject*? The vehicle to dispatch this event as, if any.
---@param delay number? The delay between calling this function and dispatching the event.
function API:eventDispatchIfExists(event, activator, delay)
	if self:eventExists(event) then
		_Recorder:onEventDispatch(event, activator, delay)
		api.event_dispatch_n(event, activator, delay or 0)
	end
end

---Returns the timetable name of the specified vehicle.
---Only a vehicle with a driver has it: for the other vehicles of a train, e.g. wagons, `nil` is returned.
---@param vehicle TDynamicObject* The vehicle to get the timetable from.
---@return string?
function API:trainGetName(vehicle)
	return _Recorder:onVehicleName(vehicle, api.train_getname(vehicle))
end

---Returns the name of the specified vehicle in the scenery, e.g. `"754_028-9'17"`, or `nil` if the simulator does not give it:
---only a simulator with `dynobj_getname` does (MaSzyna `staging` since 2026-12).
---@param vehicle TDynamicObject* The vehicle.
---@return string?
function API:vehicleGetSceneryName(vehicle)
	local name = api.dynobj_getname and api.dynobj_getname(vehicle) or nil
	return _Recorder:onVehicleSceneryName(vehicle, name)
end

---Sends a command to the specified vehicle.
---@param vehicle TDynamicObject* The vehicle to send the command to.
---@param values MemcellValues The command details to be sent to the vehicle.
function API:dynobjCommand(vehicle, values)
	_Recorder:onVehicleCommand(vehicle, values)
	api.dynobj_putvalues(vehicle, values)
end

---Returns whether the simulator takes a timetable as text (`dynobj_settimetable`, MaSzyna `staging` since 2026-12), see `:vehicleSetTimetable()`.
---Otherwise a timetable is given as a file and the command `Timetable`.
---@return boolean
function API:canSetTimetableText()
	return api.dynobj_settimetable ~= nil
end

---Gives the driver of the specified vehicle a timetable read from the given text, in the format of the timetable files of the simulator,
---as the command `Timetable` gives one from a file. Only a simulator which can (see `:canSetTimetableText()`) is asked.
---Returns whether the timetable has been given, and the reason if not.
---@param vehicle TDynamicObject* The vehicle.
---@param text string The timetable.
---@param speed number The first value of the command `Timetable`.
---@param shift number The second value of the command `Timetable`: the shift of the times, in minutes.
---@return boolean, string?
function API:vehicleSetTimetable(vehicle, text, speed, shift)
	_Recorder:onVehicleTimetable(vehicle, text, speed, shift)
	local given, reason = api.dynobj_settimetable(vehicle, text, speed, shift)
	return given == true, reason
end

---Returns whether the simulator tells the couplers, the lengths and the kinds of drive of the vehicles (`dynobj_getcoupler`,
---`dynobj_getlength`, `dynobj_getenginetype`, MaSzyna `staging` since 2026-12), so that the consists of the trains are known
---(see `TrainTracker:getConsist()`). Otherwise the consists are guessed from the occupied tracks.
---@return boolean
function API:canReadConsists()
	return api.dynobj_getcoupler ~= nil
end

---Returns the length of the specified vehicle in meters, over the buffers, and its kind of drive as its `.fiz` names it,
---e.g. `"ElectricSeriesMotor"`, `"DieselEngine"`, `"None"` for a vehicle without one.
---Only a simulator which can (see `:canReadConsists()`) is asked.
---@param vehicle TDynamicObject* The vehicle.
---@return number?, string?
function API:vehicleGetData(vehicle)
	return _Recorder:onVehicleData(vehicle, api.dynobj_getlength(vehicle), api.dynobj_getenginetype(vehicle))
end

---Returns what stands at the given end of the specified vehicle: the vehicle touching it, the end of that vehicle facing it, and what the coupling
---joins, as the bits of the couplings of the scenery (`1` the coupler, `2` the brake pipe... see `TrainTracker`), `0` for vehicles which only touch.
---Returns `nil` if nothing touches that end. Only a simulator which can (see `:canReadConsists()`) is asked.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end: `0` the front, `1` the rear.
---@return TDynamicObject*?, integer?, integer?
function API:vehicleGetCoupler(vehicle, vehicleEnd)
	local other, otherEnd, couplings = api.dynobj_getcoupler(vehicle, vehicleEnd)
	return _Recorder:onVehicleCoupler(vehicle, vehicleEnd, other, otherEnd, couplings)
end

---Returns whether the simulator tells the driver's cabs of the vehicles (`dynobj_getcabs`, MaSzyna `staging` since 2026-12),
---so that a train changes its direction only where a cab leads it (see `TrainTracker:canReverse()`).
---@return boolean
function API:canReadCabs()
	return api.dynobj_getcabs ~= nil
end

---Returns whether the specified vehicle has a driver's cab at its front end and at its rear end, and the end of the cab its driver sits in
---(`0` the front, `1` the rear), `nil` for a vehicle without a driver. Only a simulator which can (see `:canReadCabs()`) is asked.
---@param vehicle TDynamicObject* The vehicle.
---@return boolean, boolean, integer?
function API:vehicleGetCabs(vehicle)
	local front, rear, occupied = api.dynobj_getcabs(vehicle)
	return _Recorder:onVehicleCabs(vehicle, front == true, rear == true, occupied)
end

---Returns whether the simulator tells the speeds of the vehicles (`dynobj_getvelocity`, MaSzyna `staging` since 2026-12), so that a driver
---is told to change the cab or to uncouple the locomotive only once the train stands (see `TrainTracker:hasStood()`).
---@return boolean
function API:canReadVelocity()
	return api.dynobj_getvelocity ~= nil
end

---Returns whether the specified vehicle stands: its speed is below `API.STANDING_SPEED`, or the simulator gives none. Only a simulator
---which can (see `:canReadVelocity()`) is asked.
---@param vehicle TDynamicObject* The vehicle.
---@return boolean
function API:vehicleIsStanding(vehicle)
	local speed = api.dynobj_getvelocity(vehicle)
	return _Recorder:onVehicleStanding(vehicle, speed == nil or speed < API.STANDING_SPEED)
end

---Returns whether the simulator tells the isolated circuit past each end of a vehicle (`dynobj_getnextisolated`, MaSzyna `staging`
---since 2026-12), so that the direction of a train standing within one circuit is known (see `TrainTracker:inferDirection()`).
---@return boolean
function API:canReadIsolated()
	return api.dynobj_getnextisolated ~= nil
end

---Returns the name of the first isolated circuit past the given end of the specified vehicle, which the track under the axle at that end
---is not in, going along the tracks as the switches are set, or `nil` if the simulator finds none (at the end of the tracks, on a loop,
---or past 1000 pieces of track). Only a simulator which can (see `:canReadIsolated()`) is asked.
---@param vehicle TDynamicObject* The vehicle.
---@param vehicleEnd integer The end: `0` the front, `1` the rear.
---@return string?
function API:vehicleGetNextIsolated(vehicle, vehicleEnd)
	return _Recorder:onVehicleNextIsolated(vehicle, vehicleEnd, api.dynobj_getnextisolated(vehicle, vehicleEnd))
end

---Returns whether the simulator tells the length of an isolated circuit (`isolated_getlength`, MaSzyna `staging` since 2026-12),
---so that the length of a track whose usable length is not given in the editor is known (see `MapIndex:getTrackLength()`).
---@return boolean
function API:canReadTrackLength()
	return api.isolated_getlength ~= nil
end

---Returns the length of the isolated circuit of the given name in meters, the sum of the lengths of the pieces of track in it,
---or `nil` if no track is in it. Only a simulator which can (see `:canReadTrackLength()`) is asked.
---@param name string The name of the isolated circuit in lowercase, as the simulator keeps it: the track ID in lowercase.
---@return number?
function API:isolatedGetLength(name)
	return _Recorder:onIsolatedLength(name, api.isolated_getlength(name))
end

---Returns whether the simulator can put a texture on a model of the scenery, as a texture event does (`model_settexture_n`, the simulator
---builds of the server since 2026-12-14, not in MaSzyna yet).
---@return boolean
function API:canSetModelTexture()
	return api.model_settexture_n ~= nil
end

---Puts the given texture in place of a replaceable skin of the model of the given name, as a texture event of the scenery does.
---Only a simulator which can (see `:canSetModelTexture()`) is asked.
---@param model string The name of the model in the scenery.
---@param index integer The number of the replaceable skin, 1 to 4.
---@param texture string The texture, as the scenery names it.
function API:modelSetTexture(model, index, texture)
	_Recorder:onModelTexture(model, index, texture)
	api.model_settexture_n(model, index, texture)
end

---Spawns a new trainset. Returns whether the simulator has placed it already: an older simulator places it in this call, and its vehicles
---enter their tracks right away, while `spawn_trainset` of MaSzyna `staging` (since 2026-11) places it at the start of its next update.
---A trainset placed on no track of the server is taken for one not placed yet.
---@param trainset string The trainset entry to be parsed and spawned.
---@return boolean
function API:spawnTrainset(trainset)
	_Recorder:onTrainsetSpawn(trainset)
	local change = _Obj.trainTracker:getChange()
	api.spawn_trainset(trainset)
	return _Obj.trainTracker:getChange() ~= change
end

---Retrieves values from the specified memcell.
---@param name string The memcell name.
---@return MemcellValues
function API:memcellRead(name)
	return _Recorder:onMemcellValue(name, api.memcell_read_n(name))
end

---Puts values into the specified memcell.
---@param name string The memcell name.
---@param values MemcellValues The values to be put into the memcell.
function API:memcellUpdate(name, values)
	_Recorder:onMemcellUpdate(name, values)
	api.memcell_update_n(name, values)
end

---Writes a file for the simulator to read, e.g. a timetable.
---@param path string The path to the file, starting from the root folder of the simulator.
---@param contents string The contents of the file.
function API:writeSimFile(path, contents)
	_Recorder:onSimFileWrite(path, contents)
	_Utils.saveFile(path, contents)
end

---Returns the current simulation time: hours, minutes.
---TODO: Replace with a proper call once time can be obtained directly from EXE.
---@return integer, integer
function API:getTime()
	local vals = self:memcellRead("__simulation.time")
	return vals.num1, vals.num2
end

return API