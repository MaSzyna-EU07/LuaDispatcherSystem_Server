local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")

---@class Switch
local Switch = Class:derive("Switch")

---Creates a switch.
---@param id string Full switch name, e.g. `"sta1_3"`.
function Switch:new(id)
	_Com.initSwitch(id)

	self.id = id
	-- Switches stand in the "+" (normal) position until they are set.
	self.state = true
	self.forced = false

	self:init()
end

---Initializes callbacks which listen for the changes in the simulator.
function Switch:init()
	_Log.write("Creating switch: " .. self.id, Severity.INFO, 3)
	_Log.write("- Creating event callbacks...", Severity.INFO, 3)
	_API:eventCreate(string.lower(self.id) .. ":forced+", 0, 0, function() self:forceState(true) end)
	_API:eventCreate(string.lower(self.id) .. ":forced-", 0, 0, function() self:forceState(false) end)
	_Log.write("Created switch: " .. self.id, Severity.SUCCESS, 2)
end

function Switch:__tostring()
	return string.format("J[%s : state=%s forced=%s]", self.id, self.state, self.forced)
end

---Sends an information about this switch to the log.
---@param text string The message.
---@param severity LogSeverity? Severity.
---@param weight integer? Weight.
function Switch:say(text, severity, weight)
	_Log.write(tostring(self.id) .. ": " .. text, severity, weight)
end

---Sets the Switch state.
---The state is named like the switch events in the simulator: `true` dispatches the `<id>+` event and `false` dispatches `<id>-`.
---A forced switch ("rozprucie") cannot be set until it is unforced: it stays in the position it has been forced into.
---Returns `false` if the switch is forced and its state has not been changed.
---@param state boolean `true` for `+`, `false` for `-`.
---@return boolean
function Switch:setState(state)
	if self.forced then
		self:say("cannot be set to " .. (state and "+" or "-") .. ", the switch is forced", Severity.ERROR, 3)
		return false
	end
	self.state = state
	self:say("state=>"..tostring(state), Severity.INFO, 3)
	self:refreshSim()
	return true
end

function Switch:setForced(forced)
	self.forced = forced
	self:say("forced=>"..tostring(forced), Severity.INFO, 3)
	self:refreshSim()
end

---Marks the Switch as forced ("rozprucie") into the given state.
---@param state boolean `true` for `+`, `false` for `-`.
function Switch:forceState(state)
	self.state = state
	self:setForced(true)
end

function Switch:refreshSim()
	if not self.forced then
		_API:eventDispatch(string.lower(self.id) .. (self.state and "+" or "-"))
	end
	_Com.setSwitch(self.id, self.state, self.forced)
end

return Switch