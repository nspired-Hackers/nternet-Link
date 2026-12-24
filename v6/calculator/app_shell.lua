-- ===========================================================================
-- Shell: a terminal on the calculator. SSH (firmware cap "ssh") or plain TCP /
-- telnet (cap "tcp") to a server or a Raspberry Pi. Pages: Terminal, Hosts, Wi-Fi.
--   device commands:  TERM OPEN <ssh|tcp>\t<host>\t<port>\t<user>\t<pass>
--                     TERM W <bytes>      TERM CLOSE
--   device events:    TERM D <bytes>      TERM CLOSED <why>
-- ===========================================================================
do
local T = {
  bg = { 2, 11, 5 }, card = { 8, 34, 16 }, card2 = { 14, 60, 28 }, line = { 30, 120, 60 },
  text = { 61, 255, 133 }, muted = { 50, 210, 110 }, faint = { 36, 150, 80 },
  accent = { 61, 255, 133 }, accentText = { 2, 11, 5 }, ok = { 61, 255, 133 }, warn = { 255, 220, 80 }, err = { 255, 110, 90 },
  headBg = { 2, 11, 5 }, headText = { 61, 255, 133 }, headFaint = { 36, 150, 80 }, font = "sansserif",
}
local ROWS, MAXLINES, LH = 16, 200, 10
local X = { lines = { "" }, col = 0, open = false, host = nil, scroll = 0, hosts = {}, hst = { sel = 1, top = 0 }, esc = nil }

local function saveHosts()
  local out = {}
  for _, h in ipairs(X.hosts) do out[#out + 1] = table.concat({ h.mode, h.host, h.port, h.user }, "|") end
  Kit.save("sh_hosts", table.concat(out, ";"))
end
local function newline()
  X.lines[#X.lines + 1] = ""; X.col = 0
  if #X.lines > MAXLINES then table.remove(X.lines, 1) end
end
local function put(ch)
  local l = X.lines[#X.lines]
  if X.col >= #l then l = l .. string.rep(" ", X.col - #l) .. ch
  else l = l:sub(1, X.col) .. ch .. l:sub(X.col + 2) end
  X.lines[#X.lines] = l; X.col = X.col + 1
  if X.col >= 110 then newline() end
end
-- a small subset of VT100: enough for a shell prompt, ls, and line editing
local function feed(data)
  for i = 1, #data do
    local ch, b = data:sub(i, i), data:byte(i)
    if X.esc then
      X.esc = X.esc .. ch
      local e = X.esc
      if e == "\27[" or e == "\27]" or e == "\27(" then                    -- wait for more
      elseif e:sub(2, 2) == "[" then
        if b >= 64 and b <= 126 then
          local arg = e:sub(3, -2)
          if ch == "K" then X.lines[#X.lines] = X.lines[#X.lines]:sub(1, X.col)
          elseif ch == "J" and (arg == "2" or arg == "3") then X.lines = { "" }; X.col = 0
          elseif ch == "H" and arg == "" then X.lines = { "" }; X.col = 0
          elseif ch == "D" then X.col = math.max(0, X.col - (tonumber(arg) or 1))
          elseif ch == "C" then X.col = X.col + (tonumber(arg) or 1)
          elseif ch == "G" then X.col = math.max(0, (tonumber(arg) or 1) - 1) end
          X.esc = nil
        end
      elseif e:sub(2, 2) == "]" then if b == 7 or (ch == "\\" and e:sub(-2, -2) == "\27") then X.esc = nil end
      elseif e:sub(2, 2) == "(" then if #e >= 3 then X.esc = nil end
      else X.esc = nil end
      if X.esc and #X.esc > 40 then X.esc = nil end
    elseif b == 27 then X.esc = ch
    elseif b == 13 then X.col = 0
    elseif b == 10 then newline()
    elseif b == 8 then X.col = math.max(0, X.col - 1)
    elseif b == 9 then repeat put(" ") until X.col % 8 == 0
    elseif b == 7 then                                                      -- bell
    elseif b >= 32 then put(ch) end
  end
  X.scroll = 0
  Kit.redraw()
end
local function say(text) feed("\r\n" .. text .. "\r\n") end
local function write(bytes)
  if not X.open then return end
  if Kit.has("post") then Kit.post("TERM W " .. bytes) else Kit.send("TERM W " .. bytes) end
end
local function close()
  if X.open then Kit.send("TERM CLOSE") end
  X.open = false
end
local function connect(h, pass)
  X.lines, X.col, X.host = { "" }, 0, h
  say("Connecting to " .. h.host .. " (" .. h.mode .. ")...")
  Kit.goPageId("term")
  Kit.send(table.concat({ "TERM OPEN " .. h.mode, h.host, h.port, h.user, pass or "" }, "\t"), function(kind, data)
    if kind == "status" and data == "TERM OPEN" then X.open = true; Kit.status("Connected to " .. h.host, "ok")
    else X.open = false; say("Could not connect: " .. tostring(data)); Kit.status("Not connected", "err") end
  end)
end
local function dial(h)
  if h.mode == "ssh" then
    if not Kit.has("ssh") then Kit.toast("This firmware was built without SSH", "err") return end
    Kit.prompt("Password for " .. h.user .. "@" .. h.host, "Sent to your nternet-Link only. It is not saved.", "", true, function(pw) connect(h, pw) end)
  else connect(h, "") end
end
local function newHost()
  Kit.pick("Connection type", { { "SSH (secure shell)", "ssh" }, { "TCP / telnet (not encrypted)", "tcp" } }, Kit.has("ssh") and "ssh" or "tcp", function(mode)
    Kit.prompt("Host", "Name or address, for example raspberrypi.local or 192.168.1.20", "", false, function(host)
      host = Kit.trim(host)
      if host == "" then return end
      local port = mode == "ssh" and "22" or "23"
      local function done(user)
        local h = { mode = mode, host = host, port = port, user = Kit.trim(user) }
        X.hosts[#X.hosts + 1] = h; saveHosts(); dial(h)
      end
      Kit.prompt("Port", "Leave as is for the usual port", port, false, function(p)
        port = tostring(tonumber(p) or port)
        if mode == "ssh" then Kit.prompt("User name", "The account to log in as", "pi", false, done) else done("") end
      end)
    end)
  end)
end

-- ---- terminal page ----
local Term = { id = "term", name = "Terminal" }
function Term.paint(gc)
  local W, H = Kit.W, Kit.H
  local top = Kit.HEADER + 3
  if not X.host then
    Kit.textC(gc, "nternet-Link Shell", W / 2, 60, T.text, 14, "b")
    Kit.textC(gc, "enter: connect to a host", W / 2, 88, T.muted, 9)
    Kit.textC(gc, "Log in to a server or a Raspberry Pi from the keypad.", W / 2, 104, T.faint, 8)
    return
  end
  local last = #X.lines - X.scroll
  local first = math.max(1, last - ROWS + 1)
  gc:setFont("sansserif", "r", 7)
  for i = first, last do
    local y = top + (i - first) * LH
    Kit.rgb(gc, T.text)
    gc:drawString(X.lines[i], 4, y, "top")
    if i == #X.lines and X.open and math.floor(Kit.now() / 400) % 2 == 0 then
      local cx = 4 + gc:getStringWidth(X.lines[i]:sub(1, X.col))
      gc:fillRect(cx, y + 1, 5, LH - 2)
    end
  end
  if X.scroll > 0 then Kit.textR(gc, "scrolled back " .. X.scroll .. " lines", W - 4, top, T.warn, 7, "b") end
  if not X.open then Kit.textC(gc, "[ not connected: enter = reconnect, esc = menu ]", W / 2, H - Kit.STATUS_H - 12, T.warn, 7, "b") end
end
function Term.animating() return X.open end
function Term.charIn(ch) write(ch) end
function Term.enter()
  if not X.host then Kit.goPageId("hosts") return end
  if not X.open then dial(X.host) return end
  write("\r")
end
function Term.backspace() write("\127") end
function Term.tab() if X.open then write("\t") return true end end
function Term.up() if X.open then write("\27[A") else X.scroll = math.min(#X.lines - 1, X.scroll + 4) end end
function Term.down() if X.open then write("\27[B") else X.scroll = math.max(0, X.scroll - 4) end end
function Term.left() write("\27[D") end
function Term.right() write("\27[C") end
function Term.paste(t) write(t) end
function Term.back()
  if not X.host then return false end
  Kit.pick("Terminal", {
    { "Type a symbol...", "sym" },
    { "Send Ctrl+C (stop)", "\3" }, { "Send Ctrl+D (log out)", "\4" }, { "Send Esc", "\27" }, { "Send Ctrl+Z", "\26" },
    { "Send Ctrl+L (clear)", "\12" }, { "Scroll back", "scroll" }, { "Disconnect", "close" }, { "Hosts page", "hosts" }, { "Home (all apps)", "home" },
  }, "\3", function(v)
    if v == "sym" then                                    -- the keypad has no keys for these
      local L = {}
      for _, q in ipairs({ { "|", "pipe" }, { "~", "home folder" }, { "_", "underscore" }, { ":", "colon" }, { ";", "semicolon" }, { "'", "quote" }, { "\"", "double quote" }, { "&", "and" }, { "$", "dollar" }, { "#", "hash" }, { "@", "at" }, { "!", "bang" }, { "?", "question mark" }, { "%", "percent" }, { "\\", "backslash" }, { "`", "backtick" }, { "<", "less than" }, { ">", "greater than" }, { "[", "open" }, { "]", "close" }, { "{", "open" }, { "}", "close" } }) do L[#L + 1] = { q[1] .. "   " .. q[2], q[1] } end
      Kit.pick("Symbol", L, "|", write)
    elseif v == "scroll" then X.scroll = math.min(#X.lines - 1, X.scroll + ROWS - 2)
    elseif v == "close" then close(); say("[disconnected]")
    elseif v == "hosts" then Kit.goPageId("hosts")
    elseif v == "home" then if not Kit.goHome() then Kit.goPageId("hosts") end
    else write(v) end
  end)
  return true
end

-- ---- hosts page ----
local Hosts = { id = "hosts", name = "Hosts" }
local function hostRows()
  local rows = { { kind = "head", text = "SAVED HOSTS   (enter = connect, del = remove)" } }
  if #X.hosts == 0 then rows[#rows + 1] = { kind = "note", text = "No hosts yet." } end
  for i, h in ipairs(X.hosts) do
    rows[#rows + 1] = { kind = "item", act = "dial", idx = i, text = (h.user ~= "" and (h.user .. "@") or "") .. h.host,
      sub = h.mode:upper() .. "  port " .. h.port, right = (X.open and X.host == h) and "connected" or "", rightColor = T.ok }
  end
  rows[#rows + 1] = { kind = "head", text = "ACTIONS" }
  rows[#rows + 1] = { kind = "act", act = "new", text = "New connection..." }
  if X.open then rows[#rows + 1] = { kind = "act", act = "close", text = "Disconnect", danger = true } end
  rows[#rows + 1] = { kind = "head", text = "GOOD TO KNOW" }
  rows[#rows + 1] = { kind = "note", text = "Passwords are never saved. Host keys are not checked." }
  rows[#rows + 1] = { kind = "note", text = "In the terminal: esc opens Ctrl keys and disconnect." }
  return rows
end
function Hosts.paint(gc) Kit.list(gc, hostRows(), X.hst) end
function Hosts.up() Kit.moveSel(hostRows(), X.hst, -1) end
function Hosts.down() Kit.moveSel(hostRows(), X.hst, 1) end
function Hosts.enter()
  local r = hostRows()[X.hst.sel]
  if not r then return end
  if r.act == "dial" then close(); dial(X.hosts[r.idx])
  elseif r.act == "new" then newHost()
  elseif r.act == "close" then close(); say("[disconnected]") end
end
function Hosts.del()
  local r = hostRows()[X.hst.sel]
  if r and r.act == "dial" then
    Kit.confirm("Remove host", "Remove " .. X.hosts[r.idx].host .. " from the list?", function() table.remove(X.hosts, r.idx); saveHosts() end)
  end
end

local App = { id = "shell", name = "Shell", blurb = "Terminal", theme = T, pages = { Term, Hosts }, noStatus = true }
function App.icon(gc, x, y, w, h)
  Kit.text(gc, "pi@lab:~ $ ls", x, y, T.text, 7); Kit.text(gc, "blink.py  logs", x, y + 10, T.faint, 7)
  Kit.text(gc, "pi@lab:~ $", x, y + 20, T.text, 7); Kit.rgb(gc, T.text); gc:fillRect(x + 50, y + 22, 5, 8)
end
function App.open()
  if X.loaded then return end
  X.loaded = true
  local saved = Kit.load("sh_hosts", "")
  if type(saved) == "string" and saved ~= "" then
    for _, rec in ipairs(Kit.split(saved, ";")) do
      local f = Kit.split(rec, "|")
      if f[2] and f[2] ~= "" then X.hosts[#X.hosts + 1] = { mode = f[1], host = f[2], port = f[3] or "22", user = f[4] or "" } end
    end
  end
end
function App.animating() return X.open and Kit.page().id == "term" end
function App.onLink(up) if not up and X.open then X.open = false; say("[device unplugged]") end end
function App.onEvent(text)
  if text:sub(1, 7) == "TERM D " then feed(text:sub(8))
  elseif text:sub(1, 11) == "TERM CLOSED" then X.open = false; say("[connection closed" .. (text:sub(12) ~= "" and (":" .. text:sub(12)) or "") .. "]") end
end
App.menu = {
  { "New connection", function() newHost() end },
  { "Send Ctrl+C", function() write("\3") end },
  { "Disconnect", function() close(); say("[disconnected]") end },
  { "Clear screen", function() X.lines = { "" }; X.col = 0; Kit.redraw() end },
}
Kit.register(App)
end
