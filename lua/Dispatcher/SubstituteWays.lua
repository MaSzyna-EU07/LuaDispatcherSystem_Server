local Class = require("lua.core.class")
local Severity = require("lua.core.Utils.LogSeverity")
local NotificationColor = require("lua.core.Enums.NotificationColor")
local Message = require("lua.core.Message")
local Speed = require("lua.core.Enums.Speed")
local TrackHold = require("lua.core.TrackHold")
local TrackHoldHolder = require("lua.core.Enums.TrackHoldHolder")
local TrackHoldReason = require("lua.core.Enums.TrackHoldReason")
local TrackHolds = require("lua.Dispatcher.TrackHolds")

---The ways past the semaphores showing the substitute signal (Sz), which sets no route: the tracks of the way are held for the move
---(see `TrackHolds`, `TrackHoldReason.SUBSTITUTE`) instead of reserved, as Sz goes out by itself after a while, and the way must stay
---taken until the move has gone over it. Only the move it is held for enters the way (see `:isOwnerOn()`): another one which runs onto it
---neither releases its tracks nor keeps it from becoming a route again. A route is set as any other one, and becomes a way once its semaphore still shows Sz after
---it has been set (see `:onSignalRefreshed()`): the semaphore is then told to show Sz (`Speed.SZ`), and keeps showing it even once
---it could show another signal, as no route protects that one, unless the way can become a route again (see `:restore()`).
---The semaphore itself knows nothing of the way, as no route is set in its interlocking. Each track is released once the move has left it, and the last one, where the move may stop,
---once it has entered it, as it is then occupied anyway. The switches of the way cannot be thrown meanwhile, neither by a route
---(see `Itinerary:getProblems()`) nor by hand (see `:getSwitchLock()`).
---If Sz goes out before anything has entered the way, it is lit again after a while (see `:onSignalGone()`, `RELIGHT_DELAY`), unless the way
---has been set by hand: then it is released, and the dispatcher lights Sz again if needed.
---@class SubstituteWays : Class
---@overload fun(): SubstituteWays
local SubstituteWays = Class:derive("SubstituteWays")

---The least and the most seconds after which Sz which has gone out before the way past it has been entered is lit again, drawn for each time:
---in reality the dispatcher and the driver talk over the radio first.
SubstituteWays.RELIGHT_DELAY = {10, 40}

---A way past a semaphore showing Sz: the semaphore, who it is held for, its tracks in the order of the path which are still held,
---the tracks entered, the last track, the switches of the way with their tracks, the signal the route has been set with (see `:restore()`,
---`:update()`), and when Sz is to be lit again, as the seconds of `_CurrentTime`, if it has gone out.
---@class SubstituteWay
---@field semaphore string
---@field holder TrackHoldHolder
---@field id string
---@field tracks string[]
---@field order string[] All the tracks taken from the route, in the order of the path.
---@field entered table<string, true>
---@field last string?
---@field switchTracks table<string, string|false>
---@field signal {speed: integer, next: Semaphore|integer, w24: boolean, w26: boolean?}
---@field relightAt integer?

function SubstituteWays:new()
	---The ways, in the order they have been set.
	---@type SubstituteWay[]
	self.ways = {}
	---How many routes are being set now, see `:defer()`.
	self.deferring = 0
	---The semaphores which have come to show Sz while a route has been set, by their IDs, see `:onShown()`.
	---@type table<string, Semaphore>
	self.shown = {}
	---The route last set from each semaphore, by the semaphore IDs, see `:onRouteSet()`.
	---@type table<string, Itinerary>
	self.routes = {}
end

---Notes the route which has just been set (see `Schematic:setRoute()`): if its semaphore comes to show Sz, its tracks are held for
---the one it has been set for (see `:take()`).
---@param itinerary Itinerary The route.
function SubstituteWays:onRouteSet(itinerary)
	self.routes[itinerary.semaphore] = itinerary
end

---Executed whenever the given semaphore has refreshed its signal (see `Objects:onSignalRefreshed()`): the route from it becomes a way
---past it if it shows Sz (see `:onShown()`), and the way past it a route again if it could show another signal now (see `:restore()`).
---@param semaphore Semaphore The semaphore.
function SubstituteWays:onSignalRefreshed(semaphore)
	if semaphore:getDisplayedSpeed() == Speed.SZ and next(semaphore.reservedTracks) then
		self:onShown(semaphore)
	end
	local way = self:get(semaphore.id)
	if way and semaphore.speed == Speed.SZ and not SubstituteWays.isEntered(way) then
		local speed = semaphore:findDisplayedSpeed(way.signal.speed)
		if speed ~= Speed.SZ and not semaphore:isStopSpeed(speed) then
			self:restore(semaphore)
		end
	end
end

---Defers taking the routes whose semaphores come to show Sz while a route is being set (see `Schematic:setRoute()`), until `:resume()`:
---a semaphore of the route may show Sz only for a while, until the semaphores after it have been set.
function SubstituteWays:defer()
	self.deferring = self.deferring + 1
end

---Takes the routes whose semaphores have come to show Sz since `:defer()`, if they still show it, once no route is being set anymore.
function SubstituteWays:resume()
	self.deferring = self.deferring - 1
	if self.deferring > 0 then
		return
	end
	local shown = self.shown
	self.shown = {}
	for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(shown)) do
		self:onShown(shown[semaphoreID])
	end
end

---Executed when the given semaphore shows Sz: the route set from it is taken as a way past it (see `:take()`) if it reserves tracks,
---or once the routes being set have been (see `:defer()`).
---@param semaphore Semaphore The semaphore.
function SubstituteWays:onShown(semaphore)
	if self.deferring > 0 then
		self.shown[semaphore.id] = semaphore
	elseif semaphore:getDisplayedSpeed() == Speed.SZ and next(semaphore.reservedTracks) then
		self:take(semaphore, self.routes[semaphore.id])
	end
end

---Takes the route from the given semaphore, which has just come to show Sz, as a way past it: its reserved tracks are unreserved,
---and held for the one the route has been set for (see `Itinerary.holder`), or for the dispatcher if it has been set by hand.
---A track held for someone else already stays held for them, and one held for the same one for another reason keeps that reason,
---as it is held for longer. The semaphore is told to show Sz from now on, until it shows a stop signal, without the W26 sign.
---@param semaphore Semaphore The semaphore.
---@param itinerary Itinerary? The route set from it, see `:onRouteSet()`.
function SubstituteWays:take(semaphore, itinerary)
	self.routes[semaphore.id] = nil
	local holder, id = TrackHoldHolder.DISPATCHER, TrackHolds.DISPATCHER_ID
	if itinerary and itinerary.holder then
		holder, id = TrackHold.parseKey(itinerary.holder)
	end
	-- The reserved tracks, in the order of the path if the route is known.
	local reserved = {}
	for i, track in ipairs(semaphore:getReservedTracks()) do
		reserved[track.id] = track
	end
	local order = {}
	if itinerary then
		for i, trackID in ipairs(itinerary.trackList) do
			if reserved[trackID] then
				table.insert(order, trackID)
				reserved[trackID] = nil
			end
		end
	end
	for i, trackID in ipairs(_Utils.tableGetSortedKeys(reserved)) do
		table.insert(order, trackID)
	end
	---@type SubstituteWay
	local way = {
		semaphore = semaphore.id, holder = holder, id = id, tracks = {}, order = order, entered = {}, last = order[#order], switchTracks = {},
		signal = {speed = semaphore.speed, next = semaphore.next, w24 = semaphore.w24, w26 = semaphore.w26}, relightAt = nil
	}
	for switchID, _ in pairs(itinerary and itinerary.switches or {}) do
		way.switchTracks[switchID] = itinerary and itinerary.switchesToTracks[switchID] or false
	end
	for i, trackID in ipairs(order) do
		local track = _Obj:assertGetTrack(trackID)
		track:unreserve()
		local hold = _Obj.trackHolds:get(trackID)
		if not hold then
			_Obj.trackHolds:hold(trackID, holder, id, TrackHoldReason.SUBSTITUTE)
			table.insert(way.tracks, trackID)
		elseif hold.reason == TrackHoldReason.SUBSTITUTE and not TrackHold.isOthers(hold, TrackHold.getKey(holder, id)) then
			-- Still held for an earlier way of the same one past this semaphore, which goes on to hold it.
			table.insert(way.tracks, trackID)
			self:dropTrack(trackID, way)
		else
			_Log.write(string.format("Track %s of the way past the substitute signal of %s stays held for %s", trackID, semaphore.id, tostring(TrackHold.describe(hold))), Severity.INFO)
		end
	end
	_Log.write(string.format("Way past the substitute signal of %s held for %s: %s", semaphore.id, TrackHold.getKey(holder, id), table.concat(way.tracks, ", ")), Severity.INFO)
	table.insert(self.ways, way)
	-- Sz shows no W26 sign: the tracks it leads to are not told, as no route is set.
	semaphore:setW26(nil)
	semaphore:setSpeed(Speed.SZ, semaphore.next)
end

---Makes the last way past the given semaphore a route again, as the semaphore could show another signal than Sz now, e.g. once the route
---from the next semaphore has been set: its tracks are reserved again, in the order of the path, and released, and the semaphore shows
---the signal of the route. Returns whether it has been: only a way which has not been entered, all of whose tracks are still held for it,
---and none is occupied.
---@private
---@param semaphore Semaphore The semaphore.
---@return boolean
function SubstituteWays:restore(semaphore)
	local way = self:get(semaphore.id)
	if not way or SubstituteWays.isEntered(way) or #way.tracks ~= #way.order then
		return false
	end
	for i, trackID in ipairs(way.order) do
		local track = _Obj:getTrack(trackID)
		local hold = _Obj.trackHolds:get(trackID)
		if not track or track.occupied or track.reserved or not hold or hold.reason ~= TrackHoldReason.SUBSTITUTE then
			return false
		end
	end
	_Utils.iTableRemoveFirstValue(self.ways, way)
	local prev = nil
	for i, trackID in ipairs(way.order) do
		_Obj.trackHolds:release(trackID, way.holder, way.id)
		local track = _Obj:assertGetTrack(trackID)
		track:reserve(semaphore, prev)
		prev = track
	end
	_Log.write(string.format("Way past the substitute signal of %s set as a route again", semaphore.id), Severity.INFO)
	semaphore:setW26(way.signal.w26)
	semaphore:setSpeed(way.signal.speed, way.signal.next)
	return true
end

---Removes the given track from all the ways but the given one, which holds it now.
---@private
---@param trackID string The track.
---@param keep SubstituteWay The way which holds it.
function SubstituteWays:dropTrack(trackID, keep)
	for i, way in ipairs(self.ways) do
		if way ~= keep then
			_Utils.iTableRemoveFirstValue(way.tracks, trackID)
		end
	end
end

---Returns the last way set past the given semaphore, if any track of it is still held.
---@param semaphoreID string The semaphore.
---@return SubstituteWay?
function SubstituteWays:get(semaphoreID)
	for i = #self.ways, 1, -1 do
		if self.ways[i].semaphore == semaphoreID then
			return self.ways[i]
		end
	end
	return nil
end

---Notes that the given track has been entered: if by the move it is held for (see `:isOwnerOn()`), the way has been entered,
---and its last track is released.
---The tracks of the way before it which have not been entered have been passed without being seen, e.g. a track with no track circuit,
---and are released too, unless they are occupied. So is the last track, if it has not been entered while all the others have been, once
---the train it is held for has its front on a track which is not on the way (see `:hasLeft()`), e.g. the line track behind the exit
---of the station, which the simulator may not see either.
---@param trackID string The track.
function SubstituteWays:onTrackBusy(trackID)
	for i, way in ipairs(self.ways) do
		local index = _Utils.iTableGetValueIndex(way.tracks, trackID)
		if index and not self:isOwnerOn(way, trackID) then
			_Log.write(string.format("Track %s of the way past the substitute signal of %s entered by another move than %s", trackID, way.semaphore, TrackHold.getKey(way.holder, way.id)), Severity.WARNING)
		elseif index then
			way.entered[trackID] = true
			self:releaseSkipped(way, index - 1)
			if trackID == way.last then
				self:release(way, trackID)
			end
		elseif self:hasLeft(way, trackID) then
			self:releaseLastPassed(way)
		end
	end
	self:removeEmpty()
end

---Returns whether the move the given way is held for is on the given track: a vehicle of its train is (see `TrainTracker:getTrainsOnTrack()`).
---A way set by hand, held for the dispatcher, is for no move known: any one is taken for it. The train of a parking, whose timetable
---has finished, may have no name on its vehicles, nor the one of its next timetable yet: a track with no train known is taken as its.
---@private
---@param way SubstituteWay The way.
---@param trackID string The track.
---@return boolean
function SubstituteWays:isOwnerOn(way, trackID)
	local track = _Obj:getTrack(trackID)
	if way.holder == TrackHoldHolder.DISPATCHER or not track then
		return true
	end
	local trains = _Obj.trainTracker:getTrainsOnTrack(track)
	local owners = {[way.id] = true}
	if way.holder == TrackHoldHolder.PARKING then
		if #trains == 0 then
			return true
		end
		local parking = _Obj:getParking(way.id)
		if parking then
			owners[parking:getTrainID()] = true
		end
	end
	for i, name in ipairs(trains) do
		if owners[name] then
			return true
		end
	end
	return false
end

---Returns whether the given track of the given way has been passed: it, or a track after it on the way, has been entered.
---@private
---@param way SubstituteWay The way.
---@param trackID string The track.
---@return boolean
function SubstituteWays:isPassed(way, trackID)
	local index = _Utils.iTableGetValueIndex(way.order, trackID) or #way.order
	for i = index, #way.order do
		if way.entered[way.order[i]] then
			return true
		end
	end
	return false
end

---Returns whether the train the given way is held for has its front on the given track, which is not on the way: it has gone past the way.
---Only a train is followed so (see `TrainTracker:getHead()`).
---@private
---@param way SubstituteWay The way.
---@param trackID string The track.
---@return boolean
function SubstituteWays:hasLeft(way, trackID)
	if way.holder ~= TrackHoldHolder.TRAIN then
		return false
	end
	local head = _Obj.trainTracker:getHead(way.id)
	return head ~= nil and head.track == trackID
end

---Releases the last track of the given way if it has not been entered, and is not occupied, while all the other tracks still held
---have been entered: the move has passed it without it being seen (see `:onTrackBusy()`).
---@private
---@param way SubstituteWay The way.
function SubstituteWays:releaseLastPassed(way)
	for i, trackID in ipairs(way.tracks) do
		if trackID ~= way.last and not way.entered[trackID] then
			return
		end
	end
	if way.last and _Utils.iTableGetValueIndex(way.tracks, way.last) ~= nil then
		self:releaseSkipped(way, #way.tracks)
	end
end

---Releases the first given number of the tracks still held for the given way which have not been entered, and are not occupied,
---as they have been passed without being seen (see `:onTrackBusy()`).
---@private
---@param way SubstituteWay The way.
---@param count integer How many of its tracks.
function SubstituteWays:releaseSkipped(way, count)
	local skipped = {}
	for i = 1, count do
		local trackID = way.tracks[i]
		local track = _Obj:getTrack(trackID)
		if not way.entered[trackID] and not (track and track.occupied) then
			table.insert(skipped, trackID)
		end
	end
	for i, trackID in ipairs(skipped) do
		_Log.write(string.format("Track %s of the way past the substitute signal of %s passed unseen", trackID, way.semaphore), Severity.INFO)
		self:release(way, trackID)
	end
end

---Releases the given track once it has been left, if it has been passed (see `:isPassed()`): also a track which another move has stood on
---while the move it is held for has gone over it, as it has not been entered then.
---@param trackID string The track.
function SubstituteWays:onTrackFree(trackID)
	for i, way in ipairs(self.ways) do
		if _Utils.iTableGetValueIndex(way.tracks, trackID) ~= nil and self:isPassed(way, trackID) then
			self:release(way, trackID)
		end
	end
	self:removeEmpty()
end

---Releases the given track of the given way, if it is still held for it.
---@private
---@param way SubstituteWay The way.
---@param trackID string The track.
function SubstituteWays:release(way, trackID)
	_Utils.iTableRemoveFirstValue(way.tracks, trackID)
	local hold = _Obj.trackHolds:get(trackID)
	if hold and hold.reason == TrackHoldReason.SUBSTITUTE then
		_Obj.trackHolds:release(trackID, way.holder, way.id)
	end
end

---Forgets the ways with no track held anymore.
---@private
function SubstituteWays:removeEmpty()
	for i = #self.ways, 1, -1 do
		if #self.ways[i].tracks == 0 then
			_Log.write(string.format("Way past the substitute signal of %s released", self.ways[i].semaphore), Severity.INFO)
			table.remove(self.ways, i)
		end
	end
end

---Returns whether anything has entered the given way.
---@param way SubstituteWay The way.
---@return boolean
function SubstituteWays.isEntered(way)
	return next(way.entered) ~= nil
end

---Executed when the substitute signal of the given semaphore has gone out. If anything has entered the last way past it, the move has passed it,
---and `true` is returned: for a move which is not a train, which is not followed (see `:hasLeft()`), the last track is released then
---if it has not been entered while all the others have been, as the simulator may not see it (see `:releaseLastPassed()`). Otherwise, a way set by hand is released, and any other one is lit again after a while drawn from `RELIGHT_DELAY` (see `:update()`):
---the client is told.
---@param semaphoreID string The semaphore.
---@return boolean
function SubstituteWays:onSignalGone(semaphoreID)
	local way = self:get(semaphoreID)
	if not way then
		return false
	end
	if SubstituteWays.isEntered(way) then
		if way.holder ~= TrackHoldHolder.TRAIN then
			self:releaseLastPassed(way)
			self:removeEmpty()
		end
		return true
	end
	if way.holder == TrackHoldHolder.DISPATCHER then
		self:cancel(semaphoreID)
		return false
	end
	local now = _CurrentTime:getInt()
	local delay = _Random:derive("substitute_relight", semaphoreID, now):int(SubstituteWays.RELIGHT_DELAY[1], SubstituteWays.RELIGHT_DELAY[2])
	way.relightAt = now + delay
	local holder = TrackHold.describe({holder = way.holder, id = way.id, reason = TrackHoldReason.SUBSTITUTE})
	_Com:notify(Message("route.substituteRelit", {semaphore = semaphoreID, holder = holder, seconds = delay}), NotificationColor.ORANGE)
	return false
end

---Lights again the substitute signals which have gone out before their ways have been entered, once their time has come (see `:onSignalGone()`), with the W24 sign
---of the route, but no W26 sign (see `:take()`). A semaphore which still takes itself for showing Sz, as its stop signal has not been told yet, is stopped first,
---so that Sz is sent to the simulator again. A semaphore which shows another signal meanwhile, e.g. set by hand, is left as it is.
function SubstituteWays:update()
	for i, way in ipairs(self.ways) do
		if way.relightAt and _CurrentTime:getInt() >= way.relightAt then
			way.relightAt = nil
			local semaphore = _Obj:getSemaphore(way.semaphore)
			if semaphore and not SubstituteWays.isEntered(way) and (semaphore:isStop() or semaphore.speed == Speed.SZ) then
				_Log.write(string.format("Lighting the substitute signal of %s again", way.semaphore), Severity.INFO)
				semaphore:stop()
				semaphore:setW24(way.signal.w24)
				semaphore:setW26(nil)
				semaphore:setSpeed(Speed.SZ, way.signal.next)
			end
		end
	end
end

---Releases the tracks of the ways past the given semaphore which have not been entered, e.g. as the dispatcher has stopped the semaphore
---(`su`). The tracks entered are released as the move leaves them.
---@param semaphoreID string The semaphore.
function SubstituteWays:cancel(semaphoreID)
	self.routes[semaphoreID] = nil
	for i, way in ipairs(self.ways) do
		if way.semaphore == semaphoreID then
			way.relightAt = nil
			for j, trackID in ipairs(_Utils.copyTable(way.tracks)) do
				if not way.entered[trackID] then
					self:release(way, trackID)
				end
			end
		end
	end
	self:removeEmpty()
end

---Returns the semaphore of the way the given switch is on, if it cannot be thrown: while its track is held for the way,
---or, for a switch with no track, while the way is held at all.
---@param switchID string The switch.
---@return string?
function SubstituteWays:getSwitchLock(switchID)
	for i, way in ipairs(self.ways) do
		local trackID = way.switchTracks[switchID]
		if trackID == false or (trackID and _Utils.iTableGetValueIndex(way.tracks, trackID) ~= nil) then
			return way.semaphore
		end
	end
	return nil
end

return SubstituteWays
