local Class = require("lua.core.class")

---The routes the dispatchers have set for their trains, and are still to be passed: for each semaphore, the train the route set now
---from it is for, the schematic of its dispatcher and the step of its plan the route leads out of (see `DispatcherTrain.steps`).
---A route set from a semaphore in another way, e.g. by hand or for a run-around, is for no train known.
---Only the train a route is for is told when the route is cut or taken by another train, or when its substitute signal goes out
---(see `DispatcherTrain:onRouteCut()`, `DispatcherTrain:onSemaphorePassed()`, `DispatcherTrain:onSubstituteSignalGone()`).
---@class SetRoutes : Class
---@overload fun(): SetRoutes
local SetRoutes = Class:derive("SetRoutes")

---A route set by a dispatcher for its train: the timetable ID of the train, the schematic of the dispatcher, and the step of the plan
---of the train the route leads out of.
---@alias SetRoute {timetableID: string, schematic: Schematic, step: integer}

---Creates the register, with no route set.
function SetRoutes:new()
    ---The route set now from each semaphore for a train, keyed by the semaphore ID.
    ---@type table<string, SetRoute>
    self.routes = {}
end

---Notes that the route from the given semaphore has been set by the dispatcher of the given schematic for the given train,
---out of the given step of its plan.
---@param semaphoreID string The ID of the semaphore.
---@param timetableID string The timetable ID of the train.
---@param schematic Schematic The schematic of the dispatcher.
---@param step integer The step of the plan of the train the route leads out of.
function SetRoutes:note(semaphoreID, timetableID, schematic, step)
    self.routes[semaphoreID] = {timetableID = timetableID, schematic = schematic, step = step}
end

---Forgets the route set from the given semaphore for a train, e.g. as a new route has been set from it, or the train has passed it.
---@param semaphoreID string The ID of the semaphore.
function SetRoutes:forget(semaphoreID)
    self.routes[semaphoreID] = nil
end

---Returns the step of the plan of the given train out of which the route set now from the given semaphore has been set for it
---by the dispatcher of the given schematic, or `nil` if that route is not for that train.
---@param semaphoreID string The ID of the semaphore.
---@param timetableID string The timetable ID of the train.
---@param schematic Schematic The schematic of the dispatcher.
---@return integer?
function SetRoutes:getStep(semaphoreID, timetableID, schematic)
    local route = self.routes[semaphoreID]
    if not route or route.timetableID ~= timetableID or route.schematic ~= schematic then
        return nil
    end
    return route.step
end

---Returns the train the route set now from the given semaphore is for, as its dispatcher has it, or `nil` if that route is for no train known,
---or its train is no longer dispatched there.
---@param semaphoreID string The ID of the semaphore.
---@return DispatcherTrain?
function SetRoutes:getTrain(semaphoreID)
    local route = self.routes[semaphoreID]
    return route and route.schematic.dispatcher.trains[route.timetableID] or nil
end

---Returns the semaphores of the routes set for the given train by the dispatcher of the given schematic, in alphabetical order.
---@param timetableID string The timetable ID of the train.
---@param schematic Schematic The schematic of the dispatcher.
---@return string[]
function SetRoutes:getSemaphoresOf(timetableID, schematic)
    local semaphores = {}
    for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.routes)) do
        local route = self.routes[semaphoreID]
        if route.timetableID == timetableID and route.schematic == schematic then
            table.insert(semaphores, semaphoreID)
        end
    end
    return semaphores
end

---Forgets the routes set for the given train by the dispatcher of the given schematic, or for all its trains if none is given,
---as the dispatcher no longer leads the train: the routes stay set, but a new plan does not take them for its own.
---@param schematic Schematic The schematic of the dispatcher.
---@param timetableID string? The timetable ID of the train, or `nil` for all trains.
function SetRoutes:forgetTrain(schematic, timetableID)
    for i, semaphoreID in ipairs(_Utils.tableGetSortedKeys(self.routes)) do
        local route = self.routes[semaphoreID]
        if route.schematic == schematic and (not timetableID or route.timetableID == timetableID) then
            self.routes[semaphoreID] = nil
        end
    end
end

return SetRoutes
