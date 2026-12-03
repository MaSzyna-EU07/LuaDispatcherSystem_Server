-- Shared setup for the server tests.
-- Every test file is run in its own LuaJIT process from the repository root: `luajit tests/run.lua`.
package.path = "./?.lua;" .. package.path

_Utils = require("lua.core.utils")
_Time = require("lua.core.Utils.TimeUtils")
_Dir = require("lua.core.Utils.DirUtils")
_Log = {write = function() end}
-- A fixed seed, so that the tests give the same results each time.
_Random = require("lua.core.Random")(1)
-- The simulator provides this module. The tests replace whatever they use of it.
package.preload["eu07.events"] = function() return {} end

local helper = {count = 0, failures = 0}

---Runs a single test case. A test fails when it throws an error (e.g. a failed `assert`).
---@param name string The test name.
---@param fn function The test body.
function helper.test(name, fn)
	helper.count = helper.count + 1
	local ok, err = pcall(fn)
	if not ok then
		helper.failures = helper.failures + 1
	end
	print((ok and "  PASS " or "  FAIL ") .. name .. (ok and "" or ("\n       " .. tostring(err))))
end

---Prints the summary of this file and exits with a non-zero code if anything failed.
function helper.finish()
	print(string.format("  %d/%d passed", helper.count - helper.failures, helper.count))
	os.exit(helper.failures == 0 and 0 or 1)
end

---Returns an object on which every field is a function doing nothing. Useful as a stand-in for `_Com` and similar.
---@return table
function helper.noop()
	return setmetatable({}, {__index = function() return function() end end})
end

---Returns a stand-in for the train tracker where no front is known and a train takes only the tracks with its vehicles on them,
---as if there were no wagons. Each track it is given must have `:getTimetable()`.
---@return table
function helper.simpleTrainTracker()
	local tracker = {}
	function tracker:getHead() return nil end
	function tracker:getTrainsOnTrack(track)
		local name = track:getTimetable()
		return name and {name} or {}
	end
	function tracker:isOnTrack(timetableID, track)
		return self:getTrainsOnTrack(track)[1] == timetableID
	end
	function tracker:isOnSchematic(timetableID, schematic)
		for trackID, _ in pairs(schematic.index.tracks) do
			local track = _Obj:getTrack(trackID)
			if track and self:isOnTrack(timetableID, track) then
				return true
			end
		end
		return false
	end
	return tracker
end

---Creates a directory, including its parents.
---@param path string The directory path, with `/` as the separator.
function helper.mkdir(path)
	if package.config:sub(1, 1) == "\\" then
		os.execute('mkdir "' .. path:gsub("/", "\\") .. '" 2>nul')
	else
		os.execute("mkdir -p '" .. path .. "'")
	end
end

---Removes a directory with its contents.
---@param path string The directory path, with `/` as the separator.
function helper.rmdir(path)
	if package.config:sub(1, 1) == "\\" then
		os.execute('rmdir /s /q "' .. path:gsub("/", "\\") .. '" 2>nul')
	else
		os.execute("rm -rf '" .. path .. "'")
	end
end

return helper
