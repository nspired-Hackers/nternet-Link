-- Run from v4 with lua test/test_demo.lua. Exercise the assembled TI script.
local function read(path)
  local f = assert(io.open(path))
  local text = f:read("*a")
  f:close()
  return text
end

platform = {window = {
  invalidate = function() end, width = function() return 320 end,
  height = function() return 240 end,
}}
on = {}
timer = {start = function() end}
assert(load(read("calculator/demo_app.lua") .. read("calculator/nlink.lua")))()

-- Keep the library's command formatting. Replace only the physical transport.
local handlers, sent, busy = nil, {}, false
function NLink:start() handlers = self.handlers end
function NLink:command(text)
  if busy then handlers.onError("BUSY"); return false end
  sent[#sent + 1] = text
  return true
end
local function screen()
  local rows = {}
  local gc = setmetatable({
    drawString = function(_, text) rows[#rows + 1] = text end,
  }, {__index = function() return function() end end})
  on.paint(gc)
  return table.concat(rows, "\n")
end

on.construction()
on.charIn("W")
assert(sent[1] == "SCAN")
handlers.onStatus("NETWORKS Home(-42dB)|Lab (Guest)(-67dB)")
on.arrowDown()
assert(screen():find("> Lab (Guest)", 1, true))
on.enterKey()
on.charIn("test-pass")
assert(not screen():find("test-pass", 1, true))
on.enterKey()
assert(sent[2] == "WIFI Lab (Guest)\ttest-pass")
handlers.onStatus("WIFI FAIL")
on.charIn("W")
handlers.onStatus("NETWORKS Open(-52dB)")
on.enterKey()
on.enterKey()
assert(sent[4] == "WIFI Open\t")
handlers.onStatus("WIFI OK 192.0.2.1")

on.charIn("K")
on.charIn("discard")
on.escapeKey()
assert(#sent == 4)
on.charIn("K")
on.charIn("test-key")
assert(not screen():find("test-key", 1, true))
on.enterKey()
assert(sent[5] == "CFG SET llm.key test-key")
on.charIn("b")
on.charIn("https://example.invalid/v1")
on.enterKey()
assert(sent[6] == "CFG SET llm.base https://example.invalid/v1")

on.charIn("w")
on.escapeKey()
handlers.onStatus("NETWORKS Old(-50dB)")
on.charIn("w")
handlers.onStatus("NETWORKS none")
on.charIn("t")
on.charIn("What is 2+2?")
busy = true
on.enterKey()
assert(screen():find("What is 2+2?", 1, true))
busy = false
on.enterKey()
assert(sent[9] == "ASK What is 2+2?")
handlers.onResult("The answer is four.")
assert(screen():find("The answer is four.", 1, true))
on.charIn("n")
handlers.onStatus("CLEARED")
assert(not screen():find("The answer is four.", 1, true))
print("Calculator demo first-run, failure/retry, cancel and chat checks passed.")
