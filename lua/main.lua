VERSION = "5.0 Edition (2025 Reboot Alpha)"
require("lua.main_enums")
require("lua.main_utils")
_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_Dir = require("lua.core.Utils.DirUtils")
_Log = require("lua.core.Utils.LogUtils")
_API = require("lua.API")
_Com = require("lua.main_communication")

local Time = require("lua.core.Time")
local ProjectMigration = require("lua.core.ProjectMigration")
local Objects = require("lua.Objects")
local MapIndex = require("lua.MapIndex")
local TileDatabase = require("lua.core.TileDatabase")
local Severity = require("lua.core.Utils.LogSeverity")

local MapPathfinder = require("lua.MapPathfinder.MapPathfinder")

_Ticks = 0
_CurrentTime = Time.hm(11, 30)
---@type table<string, function[]>
_Callbacks = {}

_Obj = Objects()
_MapIndex = MapIndex()
_TileDB = TileDatabase()

_Filename = nil

function _TryInit(scenario, filename)
	local success, result = pcall(_Init, scenario, filename)
	if not success then
		_Log.write("INIT FATAL ERROR: " .. tostring(result), Severity.ERROR, 3)
	end
end

function _Init(scenario, filename)
	_Log.write("\n     __                   \n    / /  DISPATCHER SYSTEM\n   / /     __  __  ____   \n  / /     / / / / / __ \\  \n / /___  / / / / / /_/ /_ \n/_____/ |_____/  \\______/ \n               for MaSzyna\n\nBrought to you by jakubg1\n\nVERSION: " .. VERSION, Severity.INFO, 1)

	_Com.init(scenario)
	_Filename = filename

	-- Create schematics and load their data.
	_LoadSchematics()

	_CreateLoopEvent("loop", _TryLoop, 1)
	_API:eventCreate("onstart_lua", 0.1, 0, function() _DoCallback("start") end)
end

---(Re)loads specified schematics or all schematics in the project.
---@param schematicID string? If specified, (re)loads only the specified schematics.
function _LoadSchematics(schematicID)
	-- Reload the file.
	local projFilename = _Filename:sub(1, _Filename:len() - 5) .. ".json"
	local projData = _Utils.loadJson(projFilename)
	if projData then
		ProjectMigration.migrate(projData)
		_Log.write("Project file (re)loaded: " .. projFilename, Severity.SUCCESS, 3)
		if schematicID then
			-- Load a single schematic.
			local schematicData = projData.stations[schematicID]
			_LoadSchematic(schematicData)
			-- Regenerate its blockades.
			-- TODO: Any blockades which include this schematic should be regenerated.
			_Obj:getSchematic(schematicID):generateSemaphoreNextDefaults()
			_Obj:getSchematic(schematicID):generateBlockades()
		else
			-- Load all schematics.
			for shortcut, schematicData in pairs(projData.stations) do
				_LoadSchematic(schematicData)
			end
			-- (Re)assign automatically generated next semaphores.
			for i, name in ipairs(_Obj:getSchematicList()) do
				_Obj:getSchematic(name):generateSemaphoreNextDefaults()
			end
			-- (Re)create blockades.
			-- This is done in a separate pass because we could initialize a blockade without all default semaphores set yet (see multi-schematic blockades).
			for i, name in ipairs(_Obj:getSchematicList()) do
				_Obj:getSchematic(name):generateBlockades()
			end
		end
	else
		_Log.write("Failed to (re)load project file: " .. projFilename, Severity.ERROR, 3)
	end
end

---Loads or reloads a schematic.
---@param data table Schematic data.
function _LoadSchematic(data)
	local schematic = _Obj:getSchematic(data.shortcut) or _Obj:addSchematic(data.shortcut)
	schematic:reload(data)
end

function _TryLoop()
	local success, result = pcall(_Loop)
	if not success then
		_Log.write("LOOP FATAL ERROR: " .. tostring(result), Severity.ERROR, 3)
	end
end

function _Loop()
	_UpdateCurrentTime()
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
	_CurrentTime = time
	timeRead = true
end

function _NextTimeTick()
	_Com.sendBytes({0xFF})
	_Ticks = _Ticks + 1
	if _Ticks % 15 == 0 then
		--_PrintDiagnostics()
	end
end

function _CreateLoopEvent(name, func, delay, randomDelay)
	_API:eventCreate(name, delay, randomDelay or 0, function(event, activator) _API:eventDispatch(name); func() end)
	_API:eventDispatch(name)
end

---Creates a callback. If the specified action is called, the specified function will be called.
---Multiple functions can be bound to the same callback, and they are called in their order of registration.
---@param name string The callback name, `station_X` is the station tick, where `X` is the schematic shortcut. `start` is launched at the start (after all vehicles are placed).
---@param func function The function to be ran whe the specified callback is called.
function _CreateCallback(name, func)
	local list = _Callbacks[name] or {}
	table.insert(list, func)
	_Callbacks[name] = list
end

function _DoCallback(name, ...)
	if _Callbacks[name] then
		for i, func in ipairs(_Callbacks[name]) do
			func(...)
		end
	end
end

function _PrintDiagnostics()
	_Log.write("Semaphore assignments:")
	for i, trackID in ipairs(_Obj:getTrackList()) do
		local track = _Obj:assertGetTrack(trackID)
		if track.semaphore then
			_Log.write(string.format("%s -> %s", trackID, track.semaphore.id))
		end
	end
end

-- TODO: Find a better way to execute unit tests?
_Test()

-- TODO: Extract API to a separate file
return {
	init = function(config) _TryInit(config.scenario, config.filename) end,
	getTrack = function(name) return _Obj:getTrack(name) end,
	setCallback = function(name, func) _CreateCallback(name, func) end
}