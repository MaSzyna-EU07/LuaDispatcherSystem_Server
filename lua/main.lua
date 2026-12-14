VERSION = "5.0 Edition (2025 Reboot Alpha)"
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_Dir = require("lua.core.Utils.DirUtils")
_Log = require("lua.core.Utils.LogUtils")

local Time = require("lua.core.Time")
local ProjectMigration = require("lua.core.ProjectMigration")
local Communication = require("lua.Communication.Communication")
local Objects = require("lua.Objects")
local MapIndex = require("lua.core.MapIndex")
local TileDatabase = require("lua.core.TileDatabase")
local Severity = require("lua.core.Utils.LogSeverity")
local SessionRecorder = require("lua.SessionRecorder")
local API = require("lua.API")
local Random = require("lua.core.Random")
local Message = require("lua.core.Message")
local NotificationColor = require("lua.core.Enums.NotificationColor")

_Ticks = 0
---Whether the simulator has started, having read the whole scenery, see `_CheckSimCircuits()`.
_SimStarted = false
_CurrentTime = Time.hm(11, 30)
---The callbacks the server has set, see `_CreateCallback()`.
---@type table<string, function[]>
_Callbacks = {}
---The callbacks the code of the scenery has set, see `_CreateCallback()`.
---@type table<string, function[]>
_SceneryCallbacks = {}

---Writes the log file of the session for the client and reads its commands, see `Communication`.
_Com = Communication()
_Obj = Objects()
_MapIndex = MapIndex()
_TileDB = TileDatabase()
---Writes to the log file what the server gets from the simulator and tells it, see `SessionRecorder`.
_Recorder = SessionRecorder()
_API = API()
---The source of the random decisions of the session: each decision takes a generator derived from it (see `Random:derive()`).
---Its seed is written to the logs when the session starts, and the `seed` command changes it, so that a session can be repeated.
_Random = Random(os.time())

---@type string?
_Filename = nil

function _TryInit(scenario, filename)
	local success, result = pcall(_Recorder.runAsServer, _Recorder, _Init, scenario, filename)
	if not success then
		_Log.write("INIT FATAL ERROR: " .. tostring(result), Severity.ERROR)
	end
	-- The code of the scenery goes on from here, e.g. spawning wagons, which is not the work of the server.
	_Com:recordSceneryScriptResumed()
end

function _Init(scenario, filename)
	_Log.write("\n     __                   \n    / /  DISPATCHER SYSTEM\n   / /     __  __  ____   \n  / /     / / / / / __ \\  \n / /___  / / / / / /_/ /_ \n/_____/ |_____/  \\______/ \n               for MaSzyna\n\nBrought to you by jakubg1\n\nVERSION: " .. VERSION, Severity.INFO)

	_Com:init(scenario)
	_Filename = filename
	_SetRandomSeed(_Random:getSeed())

	-- Create schematics and load their data.
	_LoadSchematics()
	-- The timetables and the circulations known ahead, once, as their trains are put on the tracks when the session starts.
	_Obj.circulations:load(filename)

	_CreateLoopEvent("loop", _TryLoop, 1)
	_API:eventCreate("onstart_lua", 0.1, 0, function()
		-- Once the simulator has read the whole scenery.
		_SimStarted = true
		_CheckSimCircuits()
		_CheckSimSemaphores()
		_DoCallback("start")
	end)
end

---Tells the client about the tracks of the given schematic, or of all of them, which have no isolated circuit in the scenery
---(see `MapIndex:findTracksWithoutSimCircuit()`), e.g. drawn with a wrong ID, as nothing works on them as it should. A track on more
---than one schematic is told on the first one only, when all of them are checked.
---@param schematicID string? The shortcut of the schematic, if only that one is checked.
function _CheckSimCircuits(schematicID)
	local told = {}
	for i, name in ipairs(schematicID and {schematicID} or _Obj:getSchematicList()) do
		local tracks = {}
		for j, trackID in ipairs(_MapIndex:findTracksWithoutSimCircuit(_Obj:assertGetSchematic(name))) do
			if not told[trackID] then
				told[trackID] = true
				table.insert(tracks, trackID)
			end
		end
		if #tracks > 0 then
			local message = Message("schematic.noCircuits", {schematic = name, tracks = Message.list(tracks)})
			_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
		end
	end
end

---Tells the client about the semaphores of the given schematic, or of all of them, which cannot show any signal to go on, as the scenery
---has no events for it (see `Semaphore:canShowProceed()`), e.g. drawn with a wrong ID: the trains stop in front of them. A semaphore of more
---than one schematic is told on the first one only, when all of them are checked.
---@param schematicID string? The shortcut of the schematic, if only that one is checked.
function _CheckSimSemaphores(schematicID)
	local told = {}
	for i, name in ipairs(schematicID and {schematicID} or _Obj:getSchematicList()) do
		local semaphores = {}
		for j, semaphoreID in ipairs(_Utils.tableGetSortedKeys(_Obj:assertGetSchematic(name).index.semaphores)) do
			local semaphore = _Obj:getSemaphore(semaphoreID)
			if semaphore and not told[semaphoreID] and not semaphore:canShowProceed() then
				told[semaphoreID] = true
				table.insert(semaphores, semaphoreID)
			end
		end
		if #semaphores > 0 then
			local message = Message("schematic.noProceedEvents", {schematic = name, semaphores = Message.list(semaphores)})
			_Com:notify(message, NotificationColor.ORANGE, Severity.ERROR)
		end
	end
end

---Sets the seed of the random decisions of the session (see `_Random`) and writes it to the logs.
---@param seed integer The seed.
function _SetRandomSeed(seed)
	_Random = Random(seed)
	_Log.write("[RANDOM] Session seed: " .. seed, Severity.INFO)
	_Com:setRandomSeed(seed)
end

---(Re)loads specified schematics or all schematics in the project.
---@param schematicID string? If specified, (re)loads only the specified schematics.
function _LoadSchematics(schematicID)
	-- Reload the file.
	local projFilename = assert(_Filename, "The server has not been started")
	local projText = _Recorder:onProjectFile(projFilename, _Utils.loadFile(projFilename))
	local projData = projText and _Utils.decodeJson(projText, projFilename)
	if projData then
		ProjectMigration.migrate(projData)
		_Log.write("Project file (re)loaded: " .. projFilename, Severity.SUCCESS)
		if schematicID then
			-- Load a single schematic.
			local schematicData = projData.stations[schematicID]
			if not schematicData then
				_Log.write(string.format("Schematic %s not found in the project file", schematicID), Severity.ERROR)
				return
			end
			_LoadSchematic(schematicData)
		else
			-- Load all schematics, in the order of their shortcuts, so that the objects are registered in the same order each time.
			for i, shortcut in ipairs(_Utils.tableGetSortedKeys(projData.stations)) do
				_LoadSchematic(projData.stations[shortcut])
			end
		end
		-- The map index refers to the tiles of the schematics, so it is generated again after any of them has been reloaded.
		_MapIndex:generate(_Obj:getSchematics())
		-- Blockades and the scans for the next semaphores can go through several schematics,
		-- so they are generated again on all of them, also when only one schematic has been reloaded.
		_GenerateSchematicLinks()
		-- Before the start, the simulator may not have read the whole scenery yet: checked then once it has.
		if _SimStarted then
			_CheckSimCircuits(schematicID)
			_CheckSimSemaphores(schematicID)
		end
	else
		_Log.write("Failed to (re)load project file: " .. projFilename, Severity.ERROR)
	end
end

---Generates the automatic next semaphores and the blockades of all schematics, and indexes the ends of the blockades (see `MapIndex:generateBlockadeEntries()`).
---Blockades which are no longer generated (e.g. their generator tile has been removed) are removed.
function _GenerateSchematicLinks()
	-- (Re)assign automatically generated next semaphores.
	for i, schematic in ipairs(_Obj:getSchematics()) do
		schematic:generateSemaphoreNextDefaults()
	end
	-- (Re)create blockades.
	-- This is done in a separate pass because we could initialize a blockade without all default semaphores set yet (see multi-schematic blockades).
	local oldBlockades = {}
	for i, id in ipairs(_Obj:getBlockadeList()) do
		oldBlockades[id] = _Obj:getBlockade(id)
	end
	for i, schematic in ipairs(_Obj:getSchematics()) do
		schematic:generateBlockades()
	end
	for i, id in ipairs(_Utils.tableGetSortedKeys(oldBlockades)) do
		local blockade = oldBlockades[id]
		if _Obj:getBlockade(id) == blockade then
			_Obj:removeBlockade(id)
		end
	end
	_MapIndex:generateBlockadeEntries()
end

---Loads or reloads a schematic.
---@param data table Schematic data.
function _LoadSchematic(data)
	local schematic = _Obj:getSchematic(data.shortcut) or _Obj:addSchematic(data.shortcut)
	schematic:reload(data)
end

function _TryLoop()
	local success, result = xpcall(_Loop, SessionRecorder.addTraceback)
	if not success then
		_Log.write("LOOP FATAL ERROR: " .. tostring(result), Severity.ERROR)
	end
end

function _Loop()
	_UpdateCurrentTime()
	_Obj:update()
	_NextTimeTick()
end

---The current simulation day, starting from 0. Incremented when the simulation time goes past midnight.
_Day = 0
---Whether `_CurrentTime` has been read from the simulator at least once. Before that, it holds a placeholder.
local timeRead = false

function _UpdateCurrentTime()
	local h, m = _API:getTime()
	local time = Time.dhms(_Day, h, m, 0)
	-- The simulator only gives the time of day. If it suddenly jumps back by more than 12 hours, midnight has passed.
	if timeRead and time:getInt() < _CurrentTime:getInt() - 12 * 3600 then
		_Day = _Day + 1
		time = Time.dhms(_Day, h, m, 0)
	end
	if not timeRead or time:getInt() ~= _CurrentTime:getInt() then
		_Com:setSimTime(time)
	end
	_CurrentTime = time
	timeRead = true
end

function _NextTimeTick()
	_Com:nextTick()
	_Ticks = _Ticks + 1
end

function _CreateLoopEvent(name, func, delay, randomDelay)
	_API:eventCreate(name, delay, randomDelay or 0, function(event, activator) _API:eventDispatch(name); func() end)
	_API:eventDispatch(name)
end

---Creates a callback. If the specified action is called, the specified function will be called.
---Multiple functions can be bound to the same callback, and they are called in their order of registration.
---The callbacks of the code of the scenery are called after the ones of the server, as the code of the scenery (see `_RunSceneryCallbacks()`).
---@param name string The callback name, `station_X` is the station tick, where `X` is the schematic shortcut. `start` is launched at the start (after all vehicles are placed).
---@param func function The function to be ran whe the specified callback is called.
---@param fromScenery boolean? Whether the callback is set by the code of the scenery, not of the server.
function _CreateCallback(name, func, fromScenery)
	local callbacks = fromScenery and _SceneryCallbacks or _Callbacks
	local list = callbacks[name] or {}
	table.insert(list, func)
	callbacks[name] = list
end

---Calls the callbacks of the given name.
---Server-issued callbacks are executed first, then the ones from the scenery code.
---@param name string The callback name.
---@param ... any The arguments for the callbacks.
function _DoCallback(name, ...)
	if _Callbacks[name] then
		for i, func in ipairs(_Callbacks[name]) do
			func(...)
		end
	end
	_RunSceneryCallbacks(name, ...)
end

---Calls the callbacks of the given name which the code of the scenery has set, as the code of the scenery (see `SessionRecorder:runAsScenery()`):
---what they do is not the work of the server, so a replay of the session does not run them, but goes through what they have done.
---@param name string The callback name.
---@param ... any The arguments for the callbacks.
function _RunSceneryCallbacks(name, ...)
	local list = _SceneryCallbacks[name]
	if not list or #list == 0 then
		return
	end
	_Recorder:runAsScenery(name, function(...)
		for i, func in ipairs(list) do
			func(...)
		end
	end, ...)
end

-- TODO: Extract API to a separate file
return {
	init = function(config) _TryInit(config.scenario, config.filename) end,
	getTrack = function(name) return _Obj:getTrack(name) end,
	setCallback = function(name, func) _CreateCallback(name, func, true) end
}