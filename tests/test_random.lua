-- The random generator of CORE: the same numbers for the same seed, the ranges, and generators derived for decisions.
local T = dofile("tests/helper.lua")
local Random = require("lua.core.Random")

---Returns the first numbers of the given generator.
local function numbers(random, n)
	local list = {}
	for i = 1, n do
		list[i] = random:float()
	end
	return table.concat(list, " ")
end

T.test("the same seed gives the same numbers, another seed other ones", function()
	assert(numbers(Random(42), 20) == numbers(Random(42), 20))
	assert(numbers(Random(42), 20) ~= numbers(Random(43), 20))
	assert(Random(42):getSeed() == 42)
	-- Seeds out of the range of the generator, also 0 and negative ones, work too.
	for _, seed in ipairs({0, -5, 2147483647, 1e12}) do
		local x = Random(seed):float()
		assert(x >= 0 and x < 1, tostring(seed))
	end
end)

T.test("the numbers are in their ranges and spread evenly", function()
	local random = Random(7)
	local counts = {0, 0, 0, 0, 0, 0}
	local sum = 0
	for i = 1, 6000 do
		local x = random:float()
		assert(x >= 0 and x < 1)
		sum = sum + x
		local n = random:int(1, 6)
		assert(n >= 1 and n <= 6 and n == math.floor(n))
		counts[n] = counts[n] + 1
	end
	assert(math.abs(sum / 6000 - 0.5) < 0.02, sum / 6000)
	for n = 1, 6 do
		assert(counts[n] > 850 and counts[n] < 1150, n .. ": " .. counts[n])
	end
	assert(random:int(3, 3) == 3)
	assert(not pcall(random.int, random, 3, 2), "an empty range")
end)

T.test("pick, shuffle and weighted", function()
	local random = Random(9)
	assert(random:pick({}) == nil and random:pick({"a"}) == "a")
	local list = {1, 2, 3, 4, 5, 6, 7, 8}
	local shuffled = random:shuffle({1, 2, 3, 4, 5, 6, 7, 8})
	table.sort(shuffled)
	assert(table.concat(shuffled, ",") == table.concat(list, ","), "a shuffle keeps the elements")
	local orders = {}
	for i = 1, 200 do
		orders[table.concat(random:shuffle({1, 2, 3}), "")] = true
	end
	for _, order in ipairs({"123", "132", "213", "231", "312", "321"}) do
		assert(orders[order], order)
	end
	local counts = {0, 0, 0, 0}
	for i = 1, 6000 do
		local n = random:weighted({1, 2, 3, 0})
		counts[n] = counts[n] + 1
	end
	assert(counts[4] == 0)
	assert(math.abs(counts[1] / 6000 - 1 / 6) < 0.02 and math.abs(counts[3] / 6000 - 1 / 2) < 0.02, table.concat(counts, ","))
	assert(not pcall(random.weighted, random, {0, 0}), "no positive weight")
end)

T.test("a derived generator depends only on the seed and the keys", function()
	local parent = Random(5)
	local before = numbers(parent:derive("overtaking", "TMS1", "Sul", "EIC1"), 10)
	-- The numbers drawn from the parent and other derived generators do not change it.
	numbers(parent, 100)
	numbers(parent:derive("alternative_track", "TMS1", "Sul"), 100)
	assert(numbers(parent:derive("overtaking", "TMS1", "Sul", "EIC1"), 10) == before)
	assert(numbers(Random(5):derive("overtaking", "TMS1", "Sul", "EIC1"), 10) == before)
	-- Other keys, other seeds, and keys split differently give other numbers.
	assert(numbers(parent:derive("overtaking", "TMS1", "Sul", "EIC2"), 10) ~= before)
	assert(numbers(Random(6):derive("overtaking", "TMS1", "Sul", "EIC1"), 10) ~= before)
	assert(numbers(parent:derive("ab", "c"), 10) ~= numbers(parent:derive("a", "bc"), 10))
	-- Close keys do not give close first numbers.
	local first = {}
	for i = 1, 100 do
		first[i] = parent:derive("track", i):float()
	end
	table.sort(first)
	assert(first[1] < 0.1 and first[100] > 0.9, first[1] .. " " .. first[100])
end)

T.finish()
