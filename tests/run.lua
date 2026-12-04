-- Runs all `tests/test_*.lua` files and the ones of CORE (`lua/core/tests`), each in its own LuaJIT process, see `lua/core/Testing/Runner.lua`.
-- Usage, from the repository root: luajit tests/run.lua
-- The end-to-end test also needs the client: set `CLIENT_PATH` to the client repository, otherwise it is skipped.
local file = io.open("lua/main.lua", "r")
if not file then
	print("Run the tests from the repository root: luajit tests/run.lua")
	os.exit(1)
end
file:close()

package.path = "./?.lua;" .. package.path
require("lua.core.Testing.Runner").run()
