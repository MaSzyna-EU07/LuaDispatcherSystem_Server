local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local SemaphoreType = require("lua.core.Enums.SemaphoreType")
local Speed = require("lua.core.Enums.Speed")
local SpeedUtils = require("lua.core.Utils.SpeedUtils")

---@class Semaphore
local Semaphore = Class:derive("Semaphore")

---Creates a semaphore.
---@param id string The full name of the semaphore, e.g. `"sta1_C"`.
---@param data table The data of the semaphore, read from the project file.
function Semaphore:new(id, data)
	_Com:initSemaphore(id, data.type or SemaphoreType.SEM)

	self.id = id
	---@type table<string, true>
	self.createdEvents = {} -- Names of the events created by `:createEvent()`, so that `:init()` does not create them again.
	self:setData(data)

	---@type Semaphore?
	self.prev = nil
	---@type Semaphore|integer
	self.next = Speed.STOP
	self.speed = self:getStopSpeed() -- Target speed on this semaphore. May not represent what is actually displayed.
	---The speed actually displayed: the target speed, unless the semaphore cannot display it, or the short speed lowers it. See `:refreshImage()`.
	---@type integer
	self.displayedSpeed = self:getStopSpeed()
	self.image = self:getSupportedImage(self:getStopSpeed())
	---The displayed speed and next speed last sent to the client.
	---@type integer?
	self.sentSpeed = nil
	---@type integer?
	self.sentNextSpeed = nil
	---The signs besides the image last sent to the client and the simulator, see `:refreshSigns()`.
	self.sentW24 = false
	---@type boolean?
	self.sentW26 = nil
	---@type boolean
	self.w24 = false
	---The tracks the route from this semaphore leads to out of the schematic, shown by the W26 sign, see `Itinerary.w26`.
	---@type boolean?
	self.w26 = nil

	---@type table<Track, true>
	self.reservedTracks = {} -- A list of tracks this Semaphore has reserved for itself.
end

---Sets different data for this Semaphore. Use when reloading the schematic.
---@param data table Data for this Semaphore.
function Semaphore:setData(data)
	---@type SemaphoreType
	self.semaphoreType = data.type or SemaphoreType.SEM
	self.shape = data.shape or false
	self.fourPhase = data.fourPhase or false
	-- An empty table means no short speeds. Keep it `nil` then, so that the displayed speed does not have to walk the whole chain of next semaphores.
	---@type table<integer, integer>?
	self.shortSpeed = data.shortSpeed and not _Utils.tableIsEmpty(data.shortSpeed) and data.shortSpeed or nil
	---The next semaphore or speed set in the editor, if any. Without it, `nextDefault` is filled in from the layout of the schematics.
	---@type string|integer?
	self.nextFromData = data.next
	---Whether this semaphore can show only the substitute signal to go on, found the first time it is asked, see `:showsOnlySubstitute()`.
	---@type boolean?
	self.onlySubstitute = nil
	---Whether the scenery has an event for a signal of this semaphore to go on, found the first time it is asked, see `:canShowProceed()`.
	---@type boolean?
	self.showsProceed = nil
	---@type string|integer
	self.nextDefault = data.next or math.huge
	---IDs of the repeaters showing this semaphore's signal, set in the editor for sceneries which do not link them on their own.
	---@type string[]?
	self.repeaters = data.repeaters

	self:init()
end

---Sets the next default semaphore if `:setSpeed()` is called without the `next` parameter.
---This value gets overridden by `:setData()`.
---@param nextDefault string|integer Next semaphore ID or speed.
function Semaphore:setNextDefault(nextDefault)
	self.nextDefault = nextDefault
end

---Initializes callbacks which listen for the changes in the simulator.
function Semaphore:init()
	_Log.write("Creating semaphore: " .. self.id, Severity.INFO)
	_Log.write("- Creating event callbacks...", Severity.INFO)
	if self.semaphoreType == SemaphoreType.SEM then
		self:createEvent(_Utils.deviceKey(self.id) .. (self.shape and "_sr1" or "_s1"), function() self:stop() end)
		self:createEvent(_Utils.deviceKey(self.id) .. (self.shape and "_sygsz_wyg90" or "_wyg_sz"), function()
			-- Shape signals don't explicitly set themselves to Sr1 when the Sz signal expires.
			if self.shape then
				self:stop()
			end
			-- The move it has been lit for may not have passed it yet: then it is lit again, see `SubstituteWays:onSignalGone()`.
			_Obj:onSubstituteSignalGone(self.id)
		end)
	end
	if self.semaphoreType == SemaphoreType.TM then
		self:createEvent(_Utils.deviceKey(self.id) .. "_ms1", function() self:stop() end)
	end
	self:createEvent(_Utils.deviceKey(self.id) .. "_uszk", function() self:dim() end)

	_Log.write("Created semaphore: " .. self.id, Severity.SUCCESS)
end

---Creates an event handler, unless this semaphore has already created one with this name.
---`:init()` is called again whenever the schematic is reloaded, and creating the same event again would add another handler.
---The handlers call this semaphore's methods, so the ones created earlier stay valid.
---@private
---@param name string The event name.
---@param handler function The function to be called when the event is executed.
function Semaphore:createEvent(name, handler)
	if self.createdEvents[name] then
		return
	end
	self.createdEvents[name] = true
	_API:eventCreate(name, 0, 0, handler)
end

function Semaphore:__tostring()
	return string.format("S[%s : image=%s]", self.id, self.image)
end

---Sends an information about this semaphore to the log.
---@param text string The message.
---@param severity LogSeverity Severity.
function Semaphore:say(text, severity)
	_Log.write(tostring(self.id) .. ": " .. text, severity)
end

---Returns whether this semaphore can physically display the specified image.
---@private
---@param image string Image of this semaphore.
---@return boolean
function Semaphore:canSetImage(image)
	return _API:eventExists(_Utils.deviceKey(self.id) .. "_" .. image)
end

---Returns whether the scenery has an event for any image of this semaphore which lets a train go past it (see `SpeedUtils.getProceedImages()`):
---without any, e.g. as the semaphore is drawn with a wrong ID, it cannot show a signal to go on in the simulator, and the trains stop
---in front of it, though their routes are set.
---The events of the scenery do not change, so the simulator is asked only the first time, until the schematic is loaded again.
---@return boolean
function Semaphore:canShowProceed()
	if self.showsProceed == nil then
		self.showsProceed = false
		for i, image in ipairs(SpeedUtils.getProceedImages(self.semaphoreType == SemaphoreType.TM, self.shape)) do
			if self:canSetImage(image) then
				self.showsProceed = true
				break
			end
		end
	end
	return self.showsProceed
end

---Returns whether the only signal this semaphore can show for a train to go on is the substitute signal (Sz), e.g. as the scenery
---has no other events for it: it can show Sz, and shows it for a train going at any speed, when the next semaphore shows a signal
---to go on, or when there is no next semaphore. It may still show another signal when the next semaphore shows a signal to stop,
---e.g. s5, but the next semaphore of a route lets the train on, and so does the line behind the last semaphore of a schematic,
---e.g. a line without block signals: such a semaphore shows Sz nearly always.
---The events of the scenery do not change, so the simulator is asked only the first time, until the schematic is loaded again.
---@return boolean
function Semaphore:showsOnlySubstitute()
	if self.onlySubstitute == nil then
		local onlySubstitute = false
		if self.semaphoreType == SemaphoreType.SEM and self:getSupportedImage(Speed.SZ) then
			local _, goingOn = self:findImage(math.huge, math.huge)
			onlySubstitute = goingOn == Speed.SZ
		end
		self.onlySubstitute = onlySubstitute
	end
	return self.onlySubstitute
end

---Returns the first supported image which can be set on this semaphore for the specified speeds, or `nil` if no matching image can be set.
---@private
---@param speed integer Speed on this semaphore.
---@param nextSpeed integer? Speed on the next semaphore.
---@return string?
function Semaphore:getSupportedImage(speed, nextSpeed)
	local images = SpeedUtils.getSignalImage(speed, nextSpeed, self.shape)
	if type(images) == "string" then
		return self:canSetImage(images) and images or nil
	elseif type(images) == "table" then
		for i, image in ipairs(images) do
			if self:canSetImage(image) then
				return image
			end
		end
	end
end

---Sets the target speed on this semaphore and refreshes the semaphores which depend on it.
---If the semaphore cannot display the signal (an event is missing), it displays a substitute, see `:findImage()`.
---The target speed is kept, so that the signal is displayed once it can be, e.g. after the next semaphore has changed.
---@param speed integer Speed on this semaphore.
---@param next Semaphore|integer? Speed on the next semaphore, or the semaphore to be specified as the next semaphore. Defaults to `nextDefault`, the next semaphore or speed set in the editor or found by the scan, or to a stop signal if that semaphore does not exist yet.
function Semaphore:setSpeed(speed, next)
	-- Resolve the default next parameter.
	next = next or _ResolveSemaphore(self.nextDefault) or Speed.STOP -- The last one can occur when loading the scenario. If the semaphore doesn't exist (yet), assume it is displaying S1, since that's what the semaphores are initialized to anyway.
	self:say("Setting speed " .. tostring(speed) .. ", next: " .. tostring(next), Severity.INFO)
	-- Set the semaphore state and see if we can get away with that.
	self.speed = speed
	self:setNext(next)
	self:refreshImage()
end

---Refreshes this Semaphore's image, and tells that it has (see `Objects:onSignalRefreshed()`).
---If the image has changed, forwards it to the simulator and refreshes the previous semaphore to make sure everything is in sync.
---@private
function Semaphore:refreshImage()
	self:refreshDisplay()
	if _Obj.onSignalRefreshed then
		_Obj:onSignalRefreshed(self)
	end
end

---Refreshes this Semaphore's image, see `:refreshImage()`.
---@private
function Semaphore:refreshDisplay()
	local speed = self:getRequestedSpeed()
	local nextSpeed = self:getDisplayedNextSpeed()
	local image
	image, self.displayedSpeed = self:findImage(speed, nextSpeed)
	-- Avoid changing an image to the same image. Especially important for shape signals, which would play a sound while the signal doesn't change.
	if self.image == image then
		-- The displayed speeds can change without changing the image (e.g. a dimmed shape signal showing a stop signal).
		-- The client is told about them, and the previous semaphore may depend on them, but nothing is sent to the simulator.
		if self:getDisplayedSpeed() ~= self.sentSpeed or self:getDisplayedNextSpeed() ~= self.sentNextSpeed then
			self:sendToClient()
			self:refreshPrev()
		end
		-- The signs can change without changing the image, e.g. W24 given to a route from a semaphore showing the same signal.
		self:refreshSigns()
		return
	end
	self.image = image
	self:say(string.format("Refreshing image. Speeds: this=%s, next=%s, result: %s (displayed speed: %s)", speed, nextSpeed, image, self.displayedSpeed), Severity.INFO)
	self:refreshSim()
	self:refreshPrev()
end

---Returns the speed this semaphore would display for the given target speed, with the next semaphore as it is now: e.g. `Speed.SZ`
---if it cannot display that speed.
---@param speed integer The target speed.
---@return integer
function Semaphore:findDisplayedSpeed(speed)
	local _, displayed = self:findImage(self:getRequestedSpeed(speed), self:getDisplayedNextSpeed())
	return displayed
end

---Returns the image to display for the given speeds, and the speed it displays.
---If the semaphore cannot display the speed, a lower one is displayed instead. If it cannot display any proceed speed, it displays Sz.
---A stop signal or a dimmed semaphore is never replaced by Sz, as Sz allows the train to go: if it cannot be displayed, the stop signal is,
---and if even that one cannot, the semaphore is dimmed (`uszk`) and treated as displaying a stop signal.
---@private
---@param speed integer The speed on this semaphore.
---@param nextSpeed integer? The speed on the next semaphore.
---@return string, integer
function Semaphore:findImage(speed, nextSpeed)
	local image = self:getSupportedImage(speed, nextSpeed)
	if image then
		return image, speed
	end
	if self:isStopSpeed(speed) then
		local stopSpeed = self:getStopSpeed()
		return self:getSupportedImage(stopSpeed) or "uszk", stopSpeed
	end
	-- A lower speed is always allowed instead.
	local lower = SpeedUtils.stepDown(speed)
	while lower > 0 do
		image = self:getSupportedImage(lower, nextSpeed)
		if image then
			return image, lower
		end
		lower = SpeedUtils.stepDown(lower)
	end
	if speed ~= Speed.SZ then
		image = self:getSupportedImage(Speed.SZ)
		if image then
			return image, Speed.SZ
		end
	end
	local stopSpeed = self:getStopSpeed()
	return self:getSupportedImage(stopSpeed) or "uszk", stopSpeed
end

---Refreshes the previous semaphore, if it still leads to this one, as its signal may depend on this one.
---@private
function Semaphore:refreshPrev()
	if self.prev and self.prev.next == self then
		self.prev:refreshImage()
	end
end

---Sets the next semaphore, if any. Affects that semaphore's `prev` field.
---@private
---@param next Semaphore|Speed The next semaphore or speed to be linked with.
function Semaphore:setNext(next)
	if self.next == next then
		return
	end
	if self.next and type(self.next) == "table" then
		self:say("no longer linked to " .. self.next.id, Severity.INFO)
		-- Another semaphore may have been linked to it since.
		if self.next.prev == self then
			self.next.prev = nil
		end
	end
	if next and type(next) == "table" then
		self:say("now linked to " .. next.id, Severity.INFO)
		-- Only one semaphore at a time should lead to a semaphore, as all ways to it go through the track in front of it.
		-- If another one still does, it will not be refreshed when that semaphore changes its signal.
		if next.prev and next.prev ~= self and next.prev.next == next then
			self:say(string.format("replaces %s as the previous semaphore of %s, which will not refresh %s anymore", next.prev.id, next.id, next.prev.id), Severity.ERROR)
		end
		next.prev = self
	end
	self.next = next
end

---Displays a stop signal: S1, Ms1 or Sr1. The signs W24 and W26 go off.
function Semaphore:stop()
	if self.speed == self:getStopSpeed() then
		return
	end
	self.w24 = false
	self.w26 = nil
	self:setSpeed(self:getStopSpeed())
end

---Dims the semaphore so that no signal is displayed on it at all.
function Semaphore:dim()
	self.w24 = false
	self.w26 = nil
	self:setSpeed(Speed.DIM)
end

---Sets whether the next call of `:setSpeed()` shows the W24 sign. The sign goes off on `:stop()`.
---@param w24 boolean Whether the W24 sign is to be shown.
function Semaphore:setW24(w24)
	self.w24 = w24
end

---Sets the tracks the route from this semaphore leads to out of the schematic, shown by the W26 sign on the next call of `:setSpeed()`,
---if the semaphore has one: `<semaphore>w26_p` for suburban tracks, `<semaphore>w26_d` for long-distance ones, `<semaphore>w26_off` when the route does not lead
---out of the schematic. The sign goes off on `:stop()`.
---@param w26 boolean? `true` for suburban tracks, `false` for long-distance ones, `nil` if the route does not lead out of the schematic.
function Semaphore:setW26(w26)
	self.w26 = w26
end

---Returns the stop speed, `Ms1` if this is a shunting semaphore, or `S1` otherwise.
---@private
---@return Speed
function Semaphore:getStopSpeed()
	return self.semaphoreType == SemaphoreType.TM and Speed.MS1 or Speed.STOP
end

---Returns whether the given speed means that the train must not go: a stop signal, or a dimmed semaphore.
---@param speed integer The speed.
---@return boolean
function Semaphore:isStopSpeed(speed)
	return speed == Speed.STOP or speed == Speed.S1A or speed == Speed.MS1 or speed == Speed.DIM
end

---Returns whether this semaphore is currently displaying a stop signal.
---@return boolean
function Semaphore:isStop()
	return self.displayedSpeed == Speed.STOP or self.displayedSpeed == Speed.S1A or self.displayedSpeed == Speed.MS1
end

---Returns the speed to be displayed on this semaphore: the given target speed or the one set, lowered by the short speed if needed.
---@private
---@param speed integer? The target speed, or the semaphore's current speed if not given.
---@return integer
function Semaphore:getRequestedSpeed(speed)
	return math.min(speed or self.speed, self.shortSpeed and SpeedUtils.getFutureValue(self.shortSpeed, self:getNextSpeed()) or math.huge)
end

---Returns the speed actually displayed on this semaphore, e.g. `Speed.SZ` if the semaphore cannot display the target speed.
---@return integer
function Semaphore:getDisplayedSpeed()
	return self.displayedSpeed
end

---Returns the speed displayed on the next semaphore, or the speed set as the next one.
---@return integer
function Semaphore:getNextSpeed()
	local next = self.next
	if type(next) == "number" then
		return next
	end
	return next:getDisplayedSpeed()
end

---Returns the displayed speed on the next semaphore instead of the actual one.
---An example on how this could happen is an S3 signal on a 4-phase SBL.
---@return integer
function Semaphore:getDisplayedNextSpeed()
	local nextSpeed = self:getNextSpeed()
	local nextNextSpeed = self:getNextNextSpeed()
	if self.fourPhase and nextSpeed == math.huge and nextNextSpeed < 100 and nextNextSpeed ~= Speed.DIM then
		return 100
	end
	return nextSpeed
end

---Returns the speed 2 semaphores ahead.
---@private
---@return integer
function Semaphore:getNextNextSpeed()
	local next = self.next
	if type(next) == "number" then
		return next
	end
	return next:getNextSpeed()
end

---Reserves a track for this Semaphore. This list is used to easily cancel a dynamic itinerary.
---@param track Track The track to be reserved.
function Semaphore:reserveTrack(track)
	self.reservedTracks[track] = true
end

---Unreserves a track for this Semaphore.
---@param track Track The track to be unreserved.
function Semaphore:unreserveTrack(track)
	self.reservedTracks[track] = nil
end

---Returns the tracks this Semaphore has reserved, in the order of their IDs, so that they are gone through the same way each time:
---the order of the keys of `reservedTracks`, which are the tracks themselves, differs between the simulator and a replay.
---@return Track[]
function Semaphore:getReservedTracks()
	local tracks = {}
	for track, _ in pairs(self.reservedTracks) do
		table.insert(tracks, track)
	end
	table.sort(tracks, function(a, b) return a.id < b.id end)
	return tracks
end

---Unreserves all tracks for this Semaphore and removes the reservation from Tracks themselves.
function Semaphore:unreserveAllTracks()
	for i, track in ipairs(self:getReservedTracks()) do
		track:unreserve()
	end
end

---Shows the image of this semaphore in the simulator, with its signs and on its repeaters, and tells the client about it.
function Semaphore:refreshSim()
	local speed = self:getDisplayedSpeed()
	_API:eventDispatch(_Utils.deviceKey(self.id) .. "_" .. self.image)
	self:dispatchSigns()
	-- W21
	if not SpeedUtils.isSignalCode(speed) and speed ~= 40 and speed ~= 60 and speed ~= 100 and speed ~= math.huge then
		_API:eventDispatchIfExists(_Utils.deviceKey(self.id) .. "_w21_" .. math.floor(speed / 10))
	else
		_API:eventDispatchIfExists(_Utils.deviceKey(self.id) .. "_w21_off")
	end
	-- refresh repeaters too
	if self.repeaters then
		for i, repeaterN in ipairs(self.repeaters) do
			_API:eventDispatch(_Utils.deviceKey(repeaterN) .. "_" .. SpeedUtils.getRepeaterImage(speed))
		end
	end
	self:sendToClient()
	self:sendSignsToClient()
end

---Shows the signs W24 and W26 in the simulator, as the semaphore shows them now, if the scenery has them.
---@private
function Semaphore:dispatchSigns()
	-- W24
	_API:eventDispatchIfExists(_Utils.deviceKey(self.id) .. (self.w24 and "_w24" or "_w24off"))
	-- W26
	_API:eventDispatchIfExists(_Utils.deviceKey(self.id) .. (self.w26 == nil and "w26_off" or self.w26 and "w26_p" or "w26_d"))
end

---Shows the signs W24 and W26 in the simulator and tells the client about them, if they have changed since they have been last sent,
---while the image stays the same: the image is not sent again, as a shape signal would play a sound.
---@private
function Semaphore:refreshSigns()
	if self.w24 == self.sentW24 and self.w26 == self.sentW26 then
		return
	end
	self:dispatchSigns()
	self:sendSignsToClient()
end

---Sends the displayed speeds and the image of this semaphore to the client, and remembers the sent speeds.
---@private
function Semaphore:sendToClient()
	self.sentSpeed = self:getDisplayedSpeed()
	self.sentNextSpeed = self:getDisplayedNextSpeed()
	_Com:setSemaphore(self.id, self.sentSpeed, self.sentNextSpeed, self.image)
end

---Sends the signs W24 and W26 of this semaphore to the client if they have changed since they have been last sent, and remembers them.
---@private
function Semaphore:sendSignsToClient()
	if self.w24 == self.sentW24 and self.w26 == self.sentW26 then
		return
	end
	self.sentW24, self.sentW26 = self.w24, self.w26
	_Com:setSemaphoreSigns(self.id, self.w24, self.w26)
end

return Semaphore