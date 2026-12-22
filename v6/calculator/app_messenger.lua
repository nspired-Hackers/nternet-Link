-- ===========================================================================
-- Messenger: chat rooms between calculators (needs kit.lua; firmware cap "bus")
--   Rooms are shared channels on the message bus. Anyone who types the same room
--   name is in the same room. Pages: Chat, Rooms, Wi-Fi.
--   wire (inside a bus message):  M<nick>\031<text>   J<nick>   L<nick>   H<nick>   W
-- ===========================================================================
do
local T = {
  bg = { 243, 239, 255 }, card = { 255, 255, 255 }, card2 = { 222, 212, 255 }, line = { 150, 132, 220 },
  text = { 34, 26, 72 }, muted = { 70, 60, 120 }, faint = { 110, 100, 160 },
  accent = { 106, 75, 232 }, accentText = { 255, 255, 255 }, ok = { 0, 130, 70 }, warn = { 170, 90, 0 }, err = { 200, 30, 60 },
  headBg = { 106, 75, 232 }, headText = { 255, 255, 255 }, headFaint = { 212, 202, 255 }, font = "sansserif",
}
local NAME_COLORS = { { 200, 40, 100 }, { 0, 130, 90 }, { 190, 100, 0 }, { 30, 110, 200 }, { 150, 50, 190 }, { 0, 140, 150 } }
local SEP = "\031"
local M = { nick = "", id = "", rooms = {}, cur = 1, input = "", scroll = 0, stick = true, rsel = 1, rst = { sel = 1, top = 0 },
            lastBeat = 0, joined = false }

local function chan(room) return "m." .. room end
local function cleanRoom(s) return (s:lower():gsub("[^%w%-_]", "")):sub(1, 20) end
local function room() return M.rooms[M.cur] end
local function findRoom(name) for i, r in ipairs(M.rooms) do if r.name == name then return r, i end end end
local function saveRooms()
  local names = {}
  for _, r in ipairs(M.rooms) do names[#names + 1] = r.name end
  Kit.save("msg_rooms", table.concat(names, ","))
  Kit.save("msg_nick", M.nick)
end
local function add(r, kind, who, text, id)
  r.msgs[#r.msgs + 1] = { kind = kind, who = who, text = text, id = id }
  if #r.msgs > 80 then table.remove(r.msgs, 1) end
  if r ~= room() or Kit.page().id ~= "chat" then r.unread = r.unread + 1 end
  if r == room() and M.stick then M.scroll = 0 end
  Kit.redraw()
end
local function say(r, payload) Kit.send("BUS SEND " .. chan(r.name) .. "\t" .. payload) end
local function online(r)
  local n, t = 1, Kit.now()
  for _, p in pairs(r.peers) do if t - p.seen < 70000 then n = n + 1 end end
  return n
end
local function joinBus(r)
  Kit.send("BUS JOIN " .. chan(r.name), function(kind, data)
    if kind == "error" then Kit.status("Room " .. r.name .. ": " .. tostring(data), "err"); r.live = false return end
    r.live = true
    say(r, "J" .. M.nick); say(r, "W")
    Kit.status("In room " .. r.name, "ok")
  end)
end
local function joinRoom(name)
  name = cleanRoom(name)
  if name == "" then return end
  local r, i = findRoom(name)
  if not r then
    if #M.rooms >= 4 then Kit.toast("4 rooms at most: leave one first", "err") return end
    r = { name = name, msgs = {}, unread = 0, peers = {}, live = false }
    M.rooms[#M.rooms + 1] = r; i = #M.rooms
    add(r, "sys", nil, "You joined #" .. name .. ". Share the room name so friends can join.")
    r.unread = 0
    saveRooms()
    if Kit.S.ready then joinBus(r) end
  end
  M.cur = i; M.scroll = 0; M.stick = true; r.unread = 0
  Kit.goPageId("chat")
end
local function leaveRoom(i)
  local r = M.rooms[i]
  if not r then return end
  say(r, "L" .. M.nick)
  Kit.send("BUS LEAVE " .. chan(r.name))
  table.remove(M.rooms, i)
  M.cur = Kit.clamp(M.cur, 1, math.max(1, #M.rooms))
  saveRooms()
end
local function askNick(after)
  Kit.prompt("Your name", "Shown to everyone in the room (up to 12 letters)", M.nick, false, function(t)
    t = Kit.trim(t):gsub("[%c]", ""):sub(1, 12)
    if t == "" then return end
    local old = M.nick
    M.nick = t; saveRooms()
    if old ~= "" and old ~= t then for _, r in ipairs(M.rooms) do if r.live then say(r, "M" .. t .. SEP .. "(was " .. old .. ")") end end end
    if after then after() end
  end)
end
local function askRoom()
  Kit.prompt("Join or create a room", "Type a room name, for example physics-p3", "", false, function(t)
    if M.nick == "" then askNick(function() joinRoom(t) end) else joinRoom(t) end
  end)
end
local function sendInput()
  local text = Kit.trim(M.input)
  local r = room()
  if text == "" then return end
  if not r then askRoom() return end
  if #text > 220 then text = text:sub(1, 220) end
  M.input = ""
  add(r, "me", M.nick, text); r.unread = 0
  M.stick = true; M.scroll = 0
  Kit.send("BUS SEND " .. chan(r.name) .. "\tM" .. M.nick .. SEP .. text, function(kind, data)
    if kind == "error" then add(r, "sys", nil, "Not sent (" .. tostring(data) .. ")") end
  end)
end

-- ---- chat page ----
local Chat = { id = "chat", name = "Chat" }
local function layout(gc, r, maxW)
  local items, y = {}, 0
  gc:setFont("sansserif", "r", 9)
  for _, m in ipairs(r.msgs) do
    if not m.lines or m.w ~= maxW then m.lines = Kit.wrap(gc, m.text, maxW - 14); m.w = maxW end
    local h = #m.lines * 12 + (m.kind == "them" and 15 or 6)
    if m.kind == "sys" then h = #m.lines * 11 + 2 end
    items[#items + 1] = { m = m, y = y, h = h }
    y = y + h + 3
  end
  return items, y
end
function Chat.open() local r = room(); if r then r.unread = 0 end end
function Chat.paint(gc)
  local W, H = Kit.W, Kit.H
  local r = room()
  local top, bottom = Kit.HEADER + 2, H - Kit.STATUS_H - 26
  if not r then
    Kit.textC(gc, "No room yet", W / 2, 60, T.text, 12, "b")
    Kit.textC(gc, "Press enter to join or create a room.", W / 2, 82, T.muted, 9)
    Kit.textC(gc, "Friends who type the same room name see your messages.", W / 2, 98, T.faint, 8)
  else
    Kit.text(gc, "#" .. r.name, Kit.M, top, T.accent, 8, "b")
    Kit.textR(gc, online(r) .. " online" .. (r.live and "" or "  (offline)"), W - Kit.M, top, r.live and T.ok or T.warn, 8, "b")
    top = top + 13
    local maxW = math.floor(W * 0.74)
    local items, total = layout(gc, r, maxW)
    local viewH = bottom - top
    local maxScroll = math.max(0, total - viewH)
    M.scroll = Kit.clamp(M.scroll, 0, maxScroll)
    local off = math.max(0, total - viewH) - M.scroll
    gc:clipRect("set", 0, top, W, viewH)
    for _, it in ipairs(items) do
      local y = top + it.y - off + math.max(0, viewH - total)
      if y + it.h > top and y < bottom then
        local m = it.m
        gc:setFont("sansserif", "r", 9)
        local bw = 0
        for _, l in ipairs(m.lines) do bw = math.max(bw, gc:getStringWidth(l)) end
        if m.kind == "sys" then
          for i, l in ipairs(m.lines) do Kit.textC(gc, l, W / 2, y + (i - 1) * 11, T.faint, 8, "i") end
        elseif m.kind == "me" then
          local w = bw + 14
          Kit.rgb(gc, T.accent); Kit.rrect(gc, W - Kit.M - w, y, w, it.h, 7)
          for i, l in ipairs(m.lines) do Kit.text(gc, l, W - Kit.M - w + 7, y + 3 + (i - 1) * 12, T.accentText, 9) end
        else
          gc:setFont("sansserif", "b", 7)
          local w = math.max(bw, gc:getStringWidth(m.who or "")) + 14
          Kit.rgb(gc, T.line); Kit.rrect(gc, Kit.M, y, w, it.h, 7)
          Kit.rgb(gc, T.card); Kit.rrect(gc, Kit.M + 1, y + 1, w - 2, it.h - 2, 6)
          local c = NAME_COLORS[(#(m.id or "") > 0 and (m.id:byte(1) + m.id:byte(#m.id)) or 0) % #NAME_COLORS + 1]
          Kit.text(gc, m.who or "?", Kit.M + 7, y + 2, c, 7, "b")
          for i, l in ipairs(m.lines) do Kit.text(gc, l, Kit.M + 7, y + 12 + (i - 1) * 12, T.text, 9) end
        end
      end
    end
    gc:clipRect("reset")
    if M.scroll > 0 then Kit.textC(gc, "v newer messages v", W / 2, bottom - 11, T.accent, 7, "b") end
  end
  Kit.field(gc, Kit.M, H - Kit.STATUS_H - 23, W - 2 * Kit.M, 20, M.input, r and ("Message #" .. r.name) or "enter: join a room", true)
end
function Chat.charIn(ch) if #M.input < 220 then M.input = M.input .. ch end end
function Chat.backspace() M.input = M.input:sub(1, -2) end
function Chat.clear() M.input = "" end
function Chat.paste(t) M.input = (M.input .. t:gsub("%c", " ")):sub(1, 220) end
function Chat.enter() if M.input == "" and not room() then askRoom() else sendInput() end end
function Chat.up() M.scroll = M.scroll + 36; M.stick = false end
function Chat.down() M.scroll = math.max(0, M.scroll - 36); M.stick = (M.scroll == 0) end
function Chat.left() if #M.rooms > 1 then M.cur = (M.cur - 2) % #M.rooms + 1; M.scroll = 0; room().unread = 0 end end
function Chat.right() if #M.rooms > 1 then M.cur = M.cur % #M.rooms + 1; M.scroll = 0; room().unread = 0 end end

-- ---- rooms page ----
local Rooms = { id = "rooms", name = "Rooms" }
local function roomRows()
  local rows = { { kind = "head", text = "YOUR ROOMS   (enter = open, del = leave)" } }
  if #M.rooms == 0 then rows[#rows + 1] = { kind = "note", text = "You are not in a room yet." } end
  for i, r in ipairs(M.rooms) do
    rows[#rows + 1] = { kind = "item", act = "open", idx = i, text = "#" .. r.name,
      sub = online(r) .. " online" .. (r.live and "" or " (not connected)"),
      right = r.unread > 0 and (r.unread .. " new") or (i == M.cur and "open" or ""), rightColor = r.unread > 0 and T.err or T.faint }
  end
  rows[#rows + 1] = { kind = "head", text = "ACTIONS" }
  rows[#rows + 1] = { kind = "act", act = "join", text = "Join or create a room..." }
  rows[#rows + 1] = { kind = "act", act = "nick", text = "Your name", right = M.nick ~= "" and M.nick or "not set", rightColor = T.accent }
  if room() then
    rows[#rows + 1] = { kind = "head", text = "IN #" .. room().name:upper() }
    local any = false
    for _, p in pairs(room().peers) do
      if Kit.now() - p.seen < 70000 then rows[#rows + 1] = { kind = "note", text = p.nick .. " is here" }; any = true end
    end
    if not any then rows[#rows + 1] = { kind = "note", text = "Nobody else yet. Share the room name." } end
  end
  rows[#rows + 1] = { kind = "head", text = "GOOD TO KNOW" }
  rows[#rows + 1] = { kind = "note", text = "Rooms are not private: anyone with the name can read them." }
  return rows
end
function Rooms.paint(gc) Kit.list(gc, roomRows(), M.rst) end
function Rooms.up() Kit.moveSel(roomRows(), M.rst, -1) end
function Rooms.down() Kit.moveSel(roomRows(), M.rst, 1) end
function Rooms.enter()
  local r = roomRows()[M.rst.sel]
  if not r then return end
  if r.act == "open" then M.cur = r.idx; M.scroll = 0; M.rooms[r.idx].unread = 0; Kit.goPageId("chat")
  elseif r.act == "join" then askRoom()
  elseif r.act == "nick" then askNick() end
end
function Rooms.del()
  local r = roomRows()[M.rst.sel]
  if r and r.act == "open" then
    Kit.confirm("Leave room", "Leave #" .. M.rooms[r.idx].name .. "?", function() leaveRoom(r.idx) end)
  end
end

-- ---- app ----
local App = { id = "messenger", name = "Messenger", blurb = "Chat rooms", theme = T, pages = { Chat, Rooms } }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, T.card); Kit.rrect(gc, x, y + 2, 46, 14, 6)
  Kit.rgb(gc, T.accent); Kit.rrect(gc, x + 34, y + 19, 44, 14, 6)
end
function App.open()
  if M.loaded then return end
  M.loaded = true
  M.nick = Kit.load("msg_nick", "")
  local saved = Kit.load("msg_rooms", "")
  if type(saved) == "string" and saved ~= "" then
    for _, name in ipairs(Kit.split(saved, ",")) do
      if name ~= "" and not findRoom(name) and #M.rooms < 4 then
        M.rooms[#M.rooms + 1] = { name = name, msgs = {}, unread = 0, peers = {}, live = false }
      end
    end
  end
end
function App.onLink(up)
  if not up then for _, r in ipairs(M.rooms) do r.live = false end return end
  if not Kit.has("bus") then Kit.status("This firmware has no message bus: update nternet-Link", "err") return end
  Kit.send("BUS ID", function(kind, data) if kind == "status" then M.id = (data:match("^BUS ID (%S+)") or "") end end)
  for _, r in ipairs(M.rooms) do joinBus(r) end
end
function App.onWifi(up) if up then for _, r in ipairs(M.rooms) do if not r.live then joinBus(r) end end end end
function App.onEvent(text)
  if text == "BUS DOWN" then for _, r in ipairs(M.rooms) do r.live = false end; Kit.status("Lost the message server: retrying...", "warn") return end
  if text == "BUS UP" then for _, r in ipairs(M.rooms) do r.live = true; say(r, "J" .. M.nick) end; Kit.status("Back online", "ok") return end
  local ch, from, body = text:match("^BUS ([^\t]*)\t([^\t]*)\t(.*)$")
  if not ch or ch:sub(1, 2) ~= "m." then return end
  local r = findRoom(ch:sub(3))
  if not r then return end
  local kind, rest = body:sub(1, 1), body:sub(2)
  local p = r.peers[from]
  if kind == "M" then
    local nick, msg = rest:match("^(.-)" .. SEP .. "(.*)$")
    if not nick then return end
    r.peers[from] = { nick = nick, seen = Kit.now() }
    add(r, "them", nick, msg, from)
  elseif kind == "J" then
    if not p or Kit.now() - p.seen > 70000 then add(r, "sys", nil, rest .. " joined") end
    r.peers[from] = { nick = rest, seen = Kit.now() }
  elseif kind == "H" then r.peers[from] = { nick = rest, seen = Kit.now() }
  elseif kind == "L" then
    if p then add(r, "sys", nil, p.nick .. " left"); r.peers[from] = nil end
  elseif kind == "W" then say(r, "H" .. M.nick) end
  Kit.redraw()
end
function App.tick(t)
  if t - M.lastBeat > 30000 and Kit.S.ready then
    M.lastBeat = t
    for _, r in ipairs(M.rooms) do if r.live then say(r, "H" .. M.nick) end end
  end
end
App.menu = {
  { "Join or create a room", function() askRoom() end },
  { "Change your name", function() askNick() end },
  { "Leave this room", function() if room() then leaveRoom(M.cur) end end },
}
Kit.register(App)
end
