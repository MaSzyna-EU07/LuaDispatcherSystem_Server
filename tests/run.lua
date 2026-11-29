-- Runs all `tests/test_*.lua` files, each in its own LuaJIT process, so that the stand-ins for the simulator do not leak between files.
-- Usage, from the repository root: luajit tests/run.lua
-- The end-to-end test also needs the client: set `CLIENT_PATH` to the client repository, otherwise it is skipped.
local file = io.open("lua/main.lua", "r")
if not file then
	print("Run the tests from the repository root: luajit tests/run.lua")
	os.exit(1)
end
file:close()

local windows = package.config:sub(1, 1) == "\\"
local interpreter = arg[-1] or "luajit"
local list = io.popen(windows and 'dir /b "tests\\test_*.lua"' or "ls tests/test_*.lua")
local names = {}
for line in list:lines() do
	table.insert(names, line:match("([^/\\]+)$"))
end
list:close()
table.sort(names)

local failed = {}
for i, name in ipairs(names) do
	print(name)
	-- Flush, so that the name appears before the output of the child process.
	io.stdout:flush()
	local result = os.execute(string.format('"%s" "tests/%s"', interpreter, name))
	if not (result == 0 or result == true) then
		table.insert(failed, name)
	end
end
print(string.rep("-", 40))
if #failed == 0 then
	print(string.format("All %d test files passed.", #names))
else
	print(string.format("%d of %d test files failed: %s", #failed, #names, table.concat(failed, ", ")))
end
os.exit(#failed == 0 and 0 or 1)
