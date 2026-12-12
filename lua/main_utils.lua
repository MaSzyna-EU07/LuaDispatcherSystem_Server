local utf8 = require "lua.core.utf8"

---Resolves a potential string semaphore ID to an actual semaphore.
---@param semaphore string|Speed? The semaphore ID or a speed or `nil`.
---@return Semaphore|Speed?
function _ResolveSemaphore(semaphore)
	if type(semaphore) == "string" then
		return _Obj:getSemaphore(semaphore)
	end
	return semaphore
end

---Returns the given list as a string, with its items converted by the given function and separated by commas.
---If the list is empty, returns `"none"`.
---@generic T
---@param list T[] The list.
---@param toStr fun(item: T): string The function which converts an item.
---@return string
local function strList(list, toStr)
	local strs = {}
	for i, item in ipairs(list) do
		strs[i] = toStr(item)
	end
	return #strs > 0 and table.concat(strs, ", ") or "none"
end

---Returns how the given vehicle is written in the log: its name in the scenery and its ID, e.g. `754_028-9'17 (userdata: 0x7f...)`,
---or only its ID if the simulator does not give the name (see `API:vehicleGetSceneryName()`).
---@param vehicle TDynamicObject* The vehicle.
---@return string
function _VehicleLabel(vehicle)
	local name = _API:vehicleGetSceneryName(vehicle)
	return name and string.format("%s (%s)", name, tostring(vehicle)) or tostring(vehicle)
end

---Returns a string list of tile locations from the given tile list.
---If no tiles are in the list, returns `"none"`.
---@param tiles Tile[] The list of tiles to fetch the locations from.
---@return string
function _StrTileList(tiles)
	return strList(tiles, function(tile) return tile:getLocation() end)
end

local asciiInput = "ąćęłńóśźżĄĆĘŁŃÓŚŹŻ"
local asciiOutput = "acelnoszzACELNOSZZ"
local asciiTable = {}
for i = 1, utf8.len(asciiInput) do
	local c = asciiInput:sub(assert(utf8.offset(asciiInput, i)), (utf8.offset(asciiInput, i + 1) or #asciiInput + 1) - 1)
	asciiTable[c] = asciiOutput:sub(i, i)
end

---Sanitizes the provided string so that no Polish characters are present.
---@param str string The string to be sanitized.
---@return string
function _SanitizeASCII(str)
	local sanitized = ""
	for i = 1, utf8.len(str) do
		local c = str:sub(assert(utf8.offset(str, i)), (utf8.offset(str, i + 1) or #str + 1) - 1)
		sanitized = sanitized .. (asciiTable[c] or c)
	end
	return sanitized
end

---Timetable names (lowercase) which the simulator uses for trains without a timetable.
local noTimetableNames = {[""] = true, none = true, rozklad = true}

---Returns `true` if the given timetable name, as returned by the simulator, means that the train has no timetable.
---The check is case-insensitive.
---@param name string? The timetable name.
---@return boolean
function _IsNoTimetableName(name)
	return name == nil or noTimetableNames[name:lower()] == true
end

---Returns `true` if both tiles are the same tile or belong to the same track.
---@param tile1 Tile The first tile.
---@param tile2 Tile The second tile.
---@return boolean
function _IsSameTrack(tile1, tile2)
	return tile1 == tile2 or (tile1.trackID ~= nil and tile1.trackID == tile2.trackID)
end