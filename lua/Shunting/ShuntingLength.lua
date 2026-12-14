---The lengths the shunting goes by (see `ShuntingTask`): of the vehicles, as the simulator tells them (see `API:vehicleGetData()`), and of the tracks
---(see `MapIndex:getTrackLength()`), less the vehicles standing on them and a margin. A length which is not known is `nil`, and whatever it is
---needed for is taken to fit, as for the trains (see `DispatcherTrain:fitsOn()`).
local ShuntingLength = {}

---How many meters of a track are left free by the vehicles standing on it, as for the trains.
ShuntingLength.MARGIN = 10

---Returns the length of the given vehicle in meters, or `nil` if it is not known.
---@param vehicle TDynamicObject* The vehicle.
---@return number?
function ShuntingLength.ofVehicle(vehicle)
	local length = _API:vehicleGetData(vehicle)
	return length
end

---Returns the length of the given vehicles together in meters, or `nil` if the length of any of them is not known.
---@param vehicles TDynamicObject*[] The vehicles.
---@return number?
function ShuntingLength.sum(vehicles)
	local total = 0
	for i, vehicle in ipairs(vehicles) do
		local length = ShuntingLength.ofVehicle(vehicle)
		if not length then
			return nil
		end
		total = total + length
	end
	return total
end

---Returns the length of the given vehicles which are the longest of the given ones, together in meters, or `nil` if the length of any of them
---is not known: as much as the given number of the cars may take, when it is not known which ones they are.
---@param vehicles TDynamicObject*[] The vehicles.
---@param count integer How many.
---@return number?
function ShuntingLength.sumLongest(vehicles, count)
	local lengths = {}
	for i, vehicle in ipairs(vehicles) do
		local length = ShuntingLength.ofVehicle(vehicle)
		if not length then
			return nil
		end
		table.insert(lengths, length)
	end
	table.sort(lengths, function(a, b) return a > b end)
	local total = 0
	for i = 1, math.min(count, #lengths) do
		total = total + lengths[i]
	end
	return total
end

---Returns the length of the shortest of the given vehicles in meters, or `nil` if it is not known or there are none.
---@param vehicles TDynamicObject*[] The vehicles.
---@return number?
function ShuntingLength.shortest(vehicles)
	local shortest = nil
	for i, vehicle in ipairs(vehicles) do
		local length = ShuntingLength.ofVehicle(vehicle)
		if not length then
			return nil
		end
		shortest = math.min(shortest or length, length)
	end
	return shortest
end

---Returns how many meters of the given track are free: its length less the vehicles standing on it, unless it is taken to be empty, and
---`MARGIN`; or `nil` if that is not known.
---@param trackID string The track.
---@param empty boolean? Whether it is taken to be empty, e.g. the track the shunting locomotive stands on, which it leaves.
---@return number?
function ShuntingLength.getSpace(trackID, empty)
	local length = _MapIndex:getTrackLength(trackID)
	if not length then
		return nil
	end
	local track = _Obj:getTrack(trackID)
	---@type number?
	local used = 0
	if track and not empty then
		used = ShuntingLength.sum(track:getVehicles())
	end
	if not used then
		return nil
	end
	return length - used - ShuntingLength.MARGIN
end

---Returns how many of the given cars, from the first one on, fit together with a locomotive of the given length in the given space, at most
---the given number: all of them if a length is not known.
---@param cars TDynamicObject*[] The cars, the one nearest to the locomotive first.
---@param max integer At most how many.
---@param locomotive number? The length of the locomotive.
---@param space number? The space, in meters.
---@return integer
function ShuntingLength.countFitting(cars, max, locomotive, space)
	if not locomotive or not space then
		return max
	end
	local length = locomotive
	for i = 1, max do
		local car = ShuntingLength.ofVehicle(cars[i])
		if not car then
			return max
		end
		length = length + car
		if length > space then
			return i - 1
		end
	end
	return max
end

---Returns how the given number of the given cars is split into pieces, each fitting with a locomotive of the given length in the given space,
---taken one after another from the first car on: the most cars each time, and the fewest pieces with numbers of the cars differing by one
---at most, the bigger ones first, if they fit too (with the cars of different lengths, they may not), or `nil`. One piece of them all if a length
---is not known. Returns `nil` if not even one car fits.
---@param cars TDynamicObject*[] The cars, the one nearest to the locomotive first.
---@param total integer How many of them, at least one.
---@param locomotive number? The length of the locomotive.
---@param space number? The space, in meters.
---@return integer[]?, integer[]?
function ShuntingLength.split(cars, total, locomotive, space)
	if not locomotive or not space then
		return {total}, nil
	end
	local most, current, length = {}, 0, locomotive
	local lengths = {}
	for i = 1, total do
		local car = ShuntingLength.ofVehicle(cars[i])
		if not car then
			return {total}, nil
		elseif locomotive + car > space then
			return nil, nil
		end
		lengths[i] = car
		if current > 0 and length + car > space then
			table.insert(most, current)
			current, length = 0, locomotive
		end
		current, length = current + 1, length + car
	end
	table.insert(most, current)
	if #most < 2 then
		return most, nil
	end
	local pieces = #most
	local base, extra = math.floor(total / pieces), total % pieces
	local equal, first = {}, 1
	for k = 1, pieces do
		local count = base + (k <= extra and 1 or 0)
		local pieceLength = locomotive
		for i = first, first + count - 1 do
			pieceLength = pieceLength + lengths[i]
		end
		if pieceLength > space then
			return most, nil
		end
		table.insert(equal, count)
		first = first + count
	end
	return most, equal
end

---Returns the given number of meters rounded to whole ones, as the client is told them.
---@param meters number The meters.
---@return integer
function ShuntingLength.round(meters)
	return math.floor(meters + 0.5)
end

return ShuntingLength
