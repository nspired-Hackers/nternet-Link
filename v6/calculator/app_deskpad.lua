-- ===========================================================================
-- Deskpad: the calculator's touchpad and keys become a Bluetooth mouse and
-- keyboard for a computer, tablet or phone. Needs firmware cap "hid".
-- Pages: Pad (move, click, type), Keys (shortcuts and media keys), Wi-Fi.
--   device commands:  HID ON / HID OFF     HID M <dx> <dy> <wheel>     HID C <buttons>
--                     HID T <text>         HID K <mods> <usage>        HID CC <usage>
--   device events:    HID UP <host>        HID DOWN
-- ===========================================================================
do
local T = {
  bg = { 226, 230, 234 }, card = { 255, 255, 255 }, card2 = { 196, 208, 222 }, line = { 120, 132, 146 },
  text = { 20, 28, 40 }, muted = { 50, 62, 78 }, faint = { 90, 102, 118 },
  accent = { 0, 102, 220 }, accentText = { 255, 255, 255 }, ok = { 0, 140, 70 }, warn = { 170, 100, 0 }, err = { 200, 30, 40 },
  headBg = { 20, 28, 40 }, headText = { 255, 255, 255 }, headFaint = { 150, 164, 182 }, font = "sansserif",
}
local CTRL, SHIFT, ALT, GUI = 1, 2, 4, 8
local D = { on = false, host = nil, lx = nil, ly = nil, ax = 0, ay = 0, wheel = 0, scrollMode = false, mac = false, kst = { sel = 1, top = 0 },
            gain = 2, lastSend = 0, typed = "" }

local function cmd(text) Kit.send("HID " .. text) end
local function fast(text) if D.on then Kit.post("HID " .. text) end end
local function key(mods, usage) fast("K " .. mods .. " " .. usage) end
local function primary() return D.mac and GUI or CTRL end
local function power(on)
  if not Kit.has("hid") then Kit.toast("This firmware was built without Bluetooth", "err") return end
  Kit.send(on and "HID ON" or "HID OFF", function(kind, data)
    if kind == "error" then Kit.status(tostring(data), "err") return end
    D.on = on; D.host = nil
    Kit.status(on and "Bluetooth on: pair with \"nternet Deskpad\" on your computer" or "Bluetooth off", on and "ok" or "info")
  end)
end

-- ---- pad page ----
local Pad = { id = "pad", name = "Pad" }
local function padRect() return 8, Kit.HEADER + 22, Kit.W - 16, Kit.H - Kit.HEADER - Kit.STATUS_H - 50 end
function Pad.paint(gc)
  local W, H = Kit.W, Kit.H
  local x, y, w, h = padRect()
  Kit.rgb(gc, D.host and T.ok or (D.on and T.warn or T.line)); gc:fillArc(10, Kit.HEADER + 7, 8, 8, 0, 360)
  Kit.text(gc, D.host and ("Controlling " .. D.host) or (D.on and "Waiting: pair with \"nternet Deskpad\"" or "Bluetooth is off"), 24, Kit.HEADER + 4, T.text, 9, "b")
  if D.scrollMode then Kit.textR(gc, "SCROLL", W - 10, Kit.HEADER + 5, T.accent, 8, "b") end
  Kit.rgb(gc, T.line); Kit.rrect(gc, x, y, w, h, 10)
  Kit.rgb(gc, T.card); Kit.rrect(gc, x + 1, y + 1, w - 2, h - 2, 9)
  if not D.on then
    Kit.textC(gc, "enter: turn on Bluetooth", W / 2, y + h / 2 - 14, T.accent, 11, "b")
    Kit.textC(gc, "Then pair your computer with nternet Deskpad.", W / 2, y + h / 2 + 6, T.faint, 8)
  else
    Kit.textC(gc, "touchpad: move     click: click", W / 2, y + h / 2 - 16, T.faint, 8)
    Kit.textC(gc, "keys type on the computer", W / 2, y + h / 2 - 4, T.faint, 8)
    Kit.textC(gc, "esc: right click, shortcuts, scroll mode", W / 2, y + h / 2 + 8, T.faint, 8)
    if D.lx then Kit.rgb(gc, T.accent); gc:fillArc(D.lx - 4, D.ly - 4, 8, 8, 0, 360) end
  end
  local by = y + h + 4
  local labels = { "click", "arrows", "enter", "tab" }
  for i, l in ipairs(labels) do
    local bx = 8 + (i - 1) * ((W - 16) / 4)
    Kit.rgb(gc, T.card); Kit.rrect(gc, bx + 1, by, (W - 16) / 4 - 3, 16, 5)
    Kit.textC(gc, l, bx + (W - 16) / 8, by + 2, T.muted, 8, "b")
  end
end
function Pad.mouseMove(mx, my)
  if D.lx and D.on then D.ax = D.ax + (mx - D.lx); D.ay = D.ay + (my - D.ly) end
  D.lx, D.ly = mx, my
end
function Pad.mouseDown() if D.on then fast("C 1") else power(true) end end
function Pad.enter() if not D.on then power(true) else key(0, 0x28) end end
function Pad.charIn(ch) fast("T " .. ch) end
function Pad.backspace() key(0, 0x2A) end
function Pad.del() key(0, 0x4C) end
function Pad.tab() if D.on then key(0, 0x2B) return true end end
function Pad.up() if D.scrollMode then D.wheel = D.wheel + 1 else key(0, 0x52) end end
function Pad.down() if D.scrollMode then D.wheel = D.wheel - 1 else key(0, 0x51) end end
function Pad.left() key(0, 0x50) end
function Pad.right() key(0, 0x4F) end
function Pad.paste(t) fast("T " .. t:sub(1, 200)) end
function Pad.back()
  if not D.on then return false end
  Kit.pick("Deskpad", {
    { "Right click", "rc" }, { D.scrollMode and "Scroll mode off (arrows = arrows)" or "Scroll mode on (up/down = wheel)", "scroll" },
    { "Esc key", "esc" }, { "Copy", "copy" }, { "Paste", "paste" }, { "Undo", "undo" }, { "Switch window", "alttab" },
    { "Pointer speed: " .. D.gain .. "x", "gain" }, { "Turn Bluetooth off", "off" }, { "Home (all apps)", "home" },
  }, "rc", function(v)
    if v == "rc" then fast("C 2")
    elseif v == "scroll" then D.scrollMode = not D.scrollMode
    elseif v == "esc" then key(0, 0x29)
    elseif v == "copy" then key(primary(), 0x06) elseif v == "paste" then key(primary(), 0x19) elseif v == "undo" then key(primary(), 0x1D)
    elseif v == "alttab" then key(D.mac and GUI or ALT, 0x2B)
    elseif v == "gain" then D.gain = D.gain % 4 + 1; Kit.save("dp_gain", D.gain)
    elseif v == "off" then power(false)
    elseif v == "home" then Kit.goHome() end
  end)
  return true
end

-- ---- keys page ----
local Keys = { id = "keys", name = "Keys" }
local function keyRows()
  local p = primary()
  local rows = { { kind = "head", text = "PRESENTING" },
    { kind = "act", text = "Next slide", k = { 0, 0x4F } }, { kind = "act", text = "Previous slide", k = { 0, 0x50 } },
    { kind = "act", text = "Start slideshow (F5)", k = { 0, 0x3E } }, { kind = "act", text = "End slideshow (Esc)", k = { 0, 0x29 } },
    { kind = "head", text = "MEDIA" },
    { kind = "act", text = "Play / pause", cc = 0xCD }, { kind = "act", text = "Volume up", cc = 0xE9 }, { kind = "act", text = "Volume down", cc = 0xEA },
    { kind = "act", text = "Mute", cc = 0xE2 }, { kind = "act", text = "Next track", cc = 0xB5 }, { kind = "act", text = "Previous track", cc = 0xB6 },
    { kind = "head", text = "SHORTCUTS" },
    { kind = "act", text = "Copy", k = { p, 0x06 } }, { kind = "act", text = "Paste", k = { p, 0x19 } }, { kind = "act", text = "Cut", k = { p, 0x1B } },
    { kind = "act", text = "Undo", k = { p, 0x1D } }, { kind = "act", text = "Select all", k = { p, 0x04 } }, { kind = "act", text = "Save", k = { p, 0x16 } },
    { kind = "act", text = "Switch window", k = { D.mac and GUI or ALT, 0x2B } }, { kind = "act", text = "Close tab", k = { p, 0x1A } },
    { kind = "act", text = "Page up", k = { 0, 0x4B } }, { kind = "act", text = "Page down", k = { 0, 0x4E } },
    { kind = "act", text = "Home", k = { 0, 0x4A } }, { kind = "act", text = "End", k = { 0, 0x4D } },
    { kind = "act", text = D.mac and "Lock screen (Ctrl Cmd Q)" or "Lock screen (Win L)", k = D.mac and { CTRL + GUI, 0x14 } or { GUI, 0x0F } },
    { kind = "head", text = "SETTINGS" },
    { kind = "act", act = "mac", text = "Computer type", right = D.mac and "Mac" or "Windows / Linux", rightColor = T.accent },
    { kind = "act", act = "power", text = D.on and "Turn Bluetooth off" or "Turn Bluetooth on", right = D.host or (D.on and "waiting" or "off"), rightColor = D.host and T.ok or T.faint },
    { kind = "note", text = "Bluetooth uses more of the calculator battery. Turn it off after." },
  }
  return rows
end
function Keys.paint(gc) Kit.list(gc, keyRows(), D.kst) end
function Keys.up() Kit.moveSel(keyRows(), D.kst, -1) end
function Keys.down() Kit.moveSel(keyRows(), D.kst, 1) end
function Keys.enter()
  local r = keyRows()[D.kst.sel]
  if not r then return end
  if r.act == "mac" then D.mac = not D.mac; Kit.save("dp_mac", D.mac and 1 or 0)
  elseif r.act == "power" then power(not D.on)
  elseif not D.on then Kit.toast("Turn Bluetooth on first", "err")
  elseif r.k then key(r.k[1], r.k[2]); Kit.toast(r.text)
  elseif r.cc then fast("CC " .. r.cc); Kit.toast(r.text) end
end

local App = { id = "deskpad", name = "Deskpad", blurb = "BT mouse", theme = T, pages = { Pad, Keys } }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, T.line); Kit.rrect(gc, x, y, w - 4, h, 6)
  Kit.rgb(gc, T.card); Kit.rrect(gc, x + 1, y + 1, w - 6, h - 2, 5)
  Kit.rgb(gc, T.text); gc:fillPolygon({ x + 44, y + 8, x + 44, y + 26, x + 49, y + 21, x + 53, y + 29, x + 56, y + 27, x + 52, y + 20, x + 58, y + 20 })
end
function App.open()
  D.gain = tonumber(Kit.load("dp_gain", 2)) or 2
  D.mac = tonumber(Kit.load("dp_mac", 0)) == 1
end
function App.close() if D.on then power(false) end end
function App.onLink(up) if not up then D.on, D.host = false, nil end end
function App.onEvent(text)
  if text:sub(1, 7) == "HID UP " then D.host = text:sub(8); Kit.status("Connected to " .. D.host, "ok")
  elseif text == "HID DOWN" then D.host = nil; Kit.status("Computer disconnected", "warn") end
end
function App.animating() return D.on and Kit.page().id == "pad" end
function App.tick(t)
  if not D.on then return end
  -- glide: holding the pointer against an edge keeps the mouse moving that way
  if D.lx and Kit.page().id == "pad" then
    local W, H = Kit.W, Kit.H
    if D.lx <= 2 then D.ax = D.ax - 3 elseif D.lx >= W - 3 then D.ax = D.ax + 3 end
    if D.ly <= 2 then D.ay = D.ay - 3 elseif D.ly >= H - 3 then D.ay = D.ay + 3 end
  end
  if (D.ax ~= 0 or D.ay ~= 0 or D.wheel ~= 0) and t - D.lastSend >= 50 then
    local dx, dy = Kit.clamp(D.ax * D.gain, -127, 127), Kit.clamp(D.ay * D.gain, -127, 127)
    fast(string.format("M %d %d %d", dx, dy, D.wheel))
    D.ax, D.ay, D.wheel, D.lastSend = 0, 0, 0, t
  end
end
App.menu = {
  { "Bluetooth on / off", function() power(not D.on) end },
  { "Right click", function() fast("C 2") end },
  { "Scroll mode on / off", function() D.scrollMode = not D.scrollMode; Kit.redraw() end },
}
Kit.register(App)
end
