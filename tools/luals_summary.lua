-- Reads what `lua-language-server --check` has printed and prints the problems it has found in a fixed order, one per line,
-- with the number of problems of each kind, so that the problems before and after a change can be compared with `diff`.
-- Usage: luajit tools/luals_summary.lua <luals output> [path prefix to leave out]...
-- e.g. `luajit tools/luals_summary.lua out.txt tests/` leaves out the problems in the tests. `tools/luals_check.sh` runs both.
local path = arg[1]
if not path then
	io.stderr:write("Usage: luajit tools/luals_summary.lua <luals output> [path prefix to leave out]...\n")
	os.exit(1)
end
local file = assert(io.open(path, "rb"))
-- The progress bar is redrawn after carriage returns, so these end lines too.
local text = file:read("*a"):gsub("\27%[[%d;]*m", ""):gsub("\r", "\n")
file:close()

local function isLeftOut(filePath)
	for i = 2, #arg do
		if filePath:sub(1, #arg[i]) == arg[i] then
			return true
		end
	end
	return false
end

-- A problem is a line `<file>:<line>:<column> [<level>] <message>`, the message going on in the next lines until one which ends with
-- `(<code>)`. After it, the source line and a line with carets are printed, which are not part of the message.
local problems = {}
local current
for line in text:gmatch("[^\n]+") do
	local filePath, lineNo, column, level, message = line:match("^(%S+%.lua):(%d+):(%d+) %[(%w+)%] (.*)$")
	if filePath then
		current = {file = filePath, line = tonumber(lineNo), column = tonumber(column), level = level, message = message}
		table.insert(problems, current)
	elseif current and not current.code then
		current.message = current.message .. " " .. line:match("^%s*(.-)%s*$")
	end
	if current and not current.code then
		local message, code = current.message:match("^(.-)%s*%(([%w%-]+)%)$")
		if code then
			current.message, current.code = message, code
		end
	end
end

-- Some runs report the problems of a file twice (e.g. of a file which is required with different names), so repeats are left out.
local shown = {}
local seen = {}
local leftOut = 0
local counts = {}
for i, problem in ipairs(problems) do
	local key = string.format("%s:%d:%d %s", problem.file, problem.line, problem.column, problem.message)
	if not seen[key] then
		seen[key] = true
		if isLeftOut(problem.file) then
			leftOut = leftOut + 1
		else
			table.insert(shown, problem)
			local code = problem.code or "?"
			counts[code] = (counts[code] or 0) + 1
		end
	end
end
table.sort(shown, function(a, b)
	if a.file ~= b.file then return a.file < b.file end
	if a.line ~= b.line then return a.line < b.line end
	if a.column ~= b.column then return a.column < b.column end
	return a.message < b.message
end)

local codes = {}
for code in pairs(counts) do
	table.insert(codes, code)
end
table.sort(codes, function(a, b)
	if counts[a] ~= counts[b] then return counts[a] > counts[b] end
	return a < b
end)
print(string.format("%d problems (%d left out)", #shown, leftOut))
for i, code in ipairs(codes) do
	print(string.format("%5d %s", counts[code], code))
end
print()
for i, problem in ipairs(shown) do
	print(string.format("%s:%d:%d [%s] %s (%s)", problem.file, problem.line, problem.column, problem.code or "?", problem.message, problem.level))
end
