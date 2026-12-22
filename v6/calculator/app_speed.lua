-- ===========================================================================
-- Speed test: measures the link between the calculator and the nternet-Link, and how
-- fast the calculator can draw a picture made of coloured blocks.
--   The bulk test reads a stored app from the nternet-Link, so install one app first.
-- ===========================================================================
do
local T = {
  bg = { 18, 18, 24 }, card = { 34, 36, 48 }, card2 = { 56, 60, 80 }, line = { 80, 86, 110 },
  text = { 255, 255, 255 }, muted = { 205, 210, 225 }, faint = { 145, 152, 175 },
  accent = { 255, 190, 60 }, accentText = { 40, 26, 0 }, ok = { 100, 225, 130 }, warn = { 255, 200, 70 }, err = { 255, 95, 95 }, font = "sansserif",
}
local PINGS, BULK, FRAMES = 10, 24000, 6
local SIZES = { { 40, 30 }, { 80, 60 } }
local S = { run = false, step = "", ping = nil, rate = nil, bytes = 0, draw = {}, pic = nil, note = nil }

local function finish(note) S.run, S.step, S.pic, S.note = false, "", nil, note; Kit.redraw() end
-- 3. drawing: FRAMES pictures of w x h blocks, every block its own rectangle (the worst case)
local function drawTest(i)
  if not SIZES[i] then return finish() end
  S.step = "Drawing " .. SIZES[i][1] .. " x " .. SIZES[i][2] .. " blocks"
  S.pic = { i = i, n = 0, spent = 0, t0 = nil }
  Kit.redraw()
end
local function paintPic(gc)
  local p = S.pic
  local w, h = SIZES[p.i][1], SIZES[p.i][2]
  local b = 240 / w
  local x0, y0 = 39, 26
  local t = Kit.now()
  p.t0 = p.t0 or t
  for y = 0, h - 1 do
    for x = 0, w - 1 do
      gc:setColorRGB((x * 6 + p.n * 40) % 256, (y * 8) % 256, ((x + y) * 5 + p.n * 25) % 256)
      gc:fillRect(x0 + x * b, y0 + y * b * 0.93, b, b)
    end
  end
  p.n = p.n + 1; p.spent = p.spent + Kit.now() - t
end
-- 2. bulk: pieces of a stored app, straight from the nternet-Link's own storage
local function bulkTest()
  S.step = "Reading data from the nternet-Link"
  Kit.send("APPS LIST", function(kind, data)
    local name, size
    for line in ((kind == "result" and data or "") .. "\n"):gmatch("(.-)\n") do
      local n, s = line:match("^([%w_]+)\t(%d+)\t")
      if n and (not size or tonumber(s) > size) then name, size = n, tonumber(s) end
    end
    if not name then S.note = "Install any app from the Store to test bulk speed"; return drawTest(1) end
    local want, t0 = math.min(4096, size), Kit.now()
    S.bytes = 0
    local function piece()
      Kit.send("APPS GET " .. name .. " 0 " .. want, function(k, d)
        if k ~= "result" then return finish("The link failed: " .. tostring(d)) end
        S.bytes = S.bytes + #d
        if S.bytes < BULK then return piece() end
        S.rate = S.bytes / math.max(1, Kit.now() - t0) * 1000
        drawTest(1)
      end)
    end
    piece()
  end)
end
-- 1. round trips: the smallest question and answer
local function start()
  if S.run then return end
  if not Kit.S.ready then S.note = "Plug in your nternet-Link first" return end
  S.run, S.ping, S.rate, S.draw, S.note = true, nil, nil, {}, nil
  S.step = "Timing " .. PINGS .. " round trips"
  local n, t0 = 0, Kit.now()
  local function one()
    Kit.send("PING", function(kind, d)
      if kind == "error" and tostring(d):find("UNPLUGGED", 1, true) then return finish("Unplugged") end
      n = n + 1
      if n < PINGS then return one() end
      S.ping = (Kit.now() - t0) / PINGS
      bulkTest()
    end)
  end
  one()
end

local Main = { id = "main", name = "Test" }
function Main.paint(gc)
  if S.pic then return paintPic(gc) end
  local y = Kit.HEADER + 8
  local function row(name, value, sub)
    Kit.rgb(gc, T.card); Kit.rrect(gc, 6, y, Kit.W - 12, 27, 6)
    Kit.text(gc, name, 14, y + 2, T.text, 9, "b"); Kit.text(gc, sub, 14, y + 15, T.faint, 7)
    Kit.textR(gc, value or "-", Kit.W - 14, y + 5, value and T.accent or T.faint, 12, "b")
    y = y + 31
  end
  row("Round trip", S.ping and string.format("%.0f ms", S.ping), "question and answer, average of " .. PINGS)
  row("Link speed", S.rate and string.format("%.0f bytes/s", S.rate), "data from the nternet-Link to the calculator")
  for i, z in ipairs(SIZES) do
    local d = S.draw[i]
    row(string.format("Picture, %d x %d", z[1], z[2]), d and string.format("%.0f ms", d),
        (d and S.rate) and string.format("to draw. Sending it: %.1f s in 16 colors, %.1f s in 256", z[1] * z[2] / 2 / S.rate, z[1] * z[2] / S.rate) or "time to draw one")
  end
  Kit.textC(gc, S.run and S.step .. "..." or S.note or "enter: start the test", Kit.W / 2, y + 3, S.note and T.warn or T.muted, 9, "b")
end
Main.enter = start

local App = { id = "speed", name = "Speed test", blurb = "Link and drawing speed", theme = T, pages = { Main }, noStatus = true }
function App.onLink(up) if not up and S.run then finish("Unplugged") end end
function App.tick()
  local p = S.pic
  if not p or p.n < FRAMES then return end
  S.draw[p.i] = p.spent / p.n
  drawTest(p.i + 1)
end
function App.animating() return S.pic ~= nil end
function App.icon(gc, x, y, w, h)
  for i, n in ipairs({ 0.35, 0.7, 1 }) do
    Kit.rgb(gc, i == 3 and T.accent or T.line); Kit.rrect(gc, x + 4, y + i * 10 - 8, w * 0.9 * n, 7, 3)
  end
end
Kit.register(App)
end
