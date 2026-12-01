-- The binary heap of CORE (`Heap.lua`): the smallest item comes out first.
local T = dofile("tests/helper.lua")
local Heap = require("lua.core.Heap")

T.test("an empty heap gives nothing", function()
	local heap = Heap(function(a, b) return a < b end)
	assert(heap:isEmpty() and heap:size() == 0 and heap:peek() == nil and heap:pop() == nil)
end)

T.test("the items come out in the order of sorting, for random numbers with repeats", function()
	math.randomseed(7)
	for round = 1, 20 do
		local heap = Heap(function(a, b) return a < b end)
		local numbers = {}
		for i = 1, math.random(1, 200) do
			local n = math.random(1, 30)
			table.insert(numbers, n)
			heap:push(n)
		end
		assert(heap:size() == #numbers)
		table.sort(numbers)
		for i, n in ipairs(numbers) do
			assert(heap:peek() == n, "peek " .. i)
			assert(heap:pop() == n, "pop " .. i)
		end
		assert(heap:isEmpty())
	end
end)

T.test("items pushed between pops still come out in order", function()
	local heap = Heap(function(a, b) return a < b end)
	for _, n in ipairs({5, 3, 8}) do heap:push(n) end
	assert(heap:pop() == 3)
	heap:push(1); heap:push(9); heap:push(4)
	local out = {}
	while not heap:isEmpty() do table.insert(out, heap:pop()) end
	assert(table.concat(out, ",") == "1,4,5,8,9", table.concat(out, ","))
end)

T.test("equal items come out in a fixed order when the function tells them apart by the order they have been added", function()
	local heap = Heap(function(a, b)
		if a.cost ~= b.cost then
			return a.cost < b.cost
		end
		return a.order < b.order
	end)
	for i = 1, 100 do
		heap:push({cost = i % 3, order = i})
	end
	local last = nil
	while not heap:isEmpty() do
		local item = heap:pop()
		assert(not last or last.cost < item.cost or (last.cost == item.cost and last.order < item.order))
		last = item
	end
end)

T.finish()
