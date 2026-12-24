platform.apilevel = "2.7"
-- nternet-Link apps: all apps in one script (home screen). Built by build_apps.py

-- nlink.lua  V5  client library for the nlink wire protocol v1
-- Runs on TI-Nspire (Lua, ASI API, no Ndless). Talks to the nternet-Link V5
-- nternet-Link module over the calculator's USB port.
--
-- V5 changes vs V4 (all proven on hardware with usbtest rev 3):
--   * scan immediately AND from the ASI state listener AND on a 5 s retry
--   * setBaudRate(115200), write listener, read callback is (port, err)
--   * the read is ALWAYS re-armed, and never issued right after a write
--   * read watchdog re-arms a stalled read; HELLO retried until answered
--   * "waiting for result" timeout so a lost reply never hangs the app
--
--   local link = NLink.new{ onReady=, onStatus=, onProgress=, onResult=,
--                           onError=, onLog=, onConn= }
--   link:start()            -- call once (on.construction)
--   link:tick()             -- call from on.timer (every 100 to 250 ms)
--   link:ask("what is 2+2") / link:command("CFG LIST")   (commands queue up)
--   handlers: onResult(body, cmd) onStatus(text, cmd, progress) onError(text, cmd)
--             onEvent(text)  ("WIFI OK ssid ip rssi" / "WIFI DOWN ...")

NLink = {}
NLink.__index = NLink

local PROTO_VER = "1"
local CLIENT_VER = "5.0.0"

-- ---------------------------------------------------------------------------
-- CRC16-CCITT (poly 0x1021, init 0xFFFF) - must match firmware
-- ---------------------------------------------------------------------------
local band, bxor, blshift
if bit32 then
  band, bxor, blshift = bit32.band, bit32.bxor, bit32.lshift
else
  -- Fallback arithmetic implementations (Nspire Lua has bit32 on 3.2+)
  band = function(a, b)
    local r, p = 0, 1
    while a > 0 and b > 0 do
      if a % 2 == 1 and b % 2 == 1 then r = r + p end
      a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
    end
    return r
  end
  bxor = function(a, b)
    local r, p = 0, 1
    while a > 0 or b > 0 do
      if (a % 2) ~= (b % 2) then r = r + p end
      a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
    end
    return r
  end
  blshift = function(a, n) return a * (2 ^ n) end
end

local function crc16(s)
  local crc = 0xFFFF
  for i = 1, #s do
    crc = bxor(crc, blshift(s:byte(i), 8)) % 0x10000
    for _ = 1, 8 do
      if band(crc, 0x8000) ~= 0 then
        crc = bxor((crc * 2) % 0x10000, 0x1021)
      else
        crc = (crc * 2) % 0x10000
      end
    end
  end
  return crc
end

-- ---------------------------------------------------------------------------
-- Base64 - must match firmware
-- ---------------------------------------------------------------------------
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64INV = {}
for i = 1, #B64 do B64INV[B64:sub(i, i)] = i - 1 end

local function b64encode(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local c1 = math.floor(n / 262144) % 64
    local c2 = math.floor(n / 4096) % 64
    local c3 = math.floor(n / 64) % 64
    local c4 = n % 64
    out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
        .. (b and B64:sub(c3 + 1, c3 + 1) or "=")
        .. (c and B64:sub(c4 + 1, c4 + 1) or "=")
  end
  return table.concat(out)
end

local function b64decode(s)
  local out, buf, bits = {}, 0, 0
  for i = 1, #s do
    local v = B64INV[s:sub(i, i)]
    if v then
      buf = buf * 64 + v
      bits = bits + 6
      if bits >= 8 then
        bits = bits - 8
        local byte = math.floor(buf / (2 ^ bits)) % 256
        out[#out + 1] = string.char(byte)
        buf = buf % (2 ^ bits)  -- keep buf small: exact float math on Nspire
      end
    end
  end
  return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- Construction
-- ---------------------------------------------------------------------------
local function now() return timer.getMilliSecCounter() end

function NLink.new(handlers)
  local self = setmetatable({}, NLink)
  self.handlers = handlers or {}
  self.port = nil
  self.connected = false
  self.ready = false          -- HELLO answered
  self.fw = nil
  self.rxLine = ""
  self.txSeq = 0
  self.body = nil             -- accumulating D chunks
  self.pendingCmd = nil       -- {text=, sentAt=, tries=}  (waiting for A/S/D/X)
  self.waitUntil = nil        -- after A: deadline for the S/D/E/X result
  self.ackTimeoutMs = 6000      -- must be well above the ASI read timeout below
  self.resultTimeoutMs = 70000
  self.maxTries = 3
  self.lastScan, self.lastReadCb, self.lastHello = 0, 0, 0
  self.hasAsi = false
  self.queue = {}             -- commands waiting their turn
  self.current = nil          -- text of the command in flight
  return self
end

function NLink:emit(name, ...)
  local fn = self.handlers[name]
  if fn then fn(...) end
end

function NLink:busy() return self.pendingCmd ~= nil or self.waitUntil ~= nil end

-- one command at a time on the wire; the rest wait in the queue
function NLink:_pump()
  if self:busy() or not self.connected or #self.queue == 0 then return end
  local text = table.remove(self.queue, 1)
  self.current = text
  self.resent = false
  self.body = nil
  self.pendingCmd = { text = text, sentAt = now(), tries = 1 }
  self:_sendFrame("C", text)
  self.pendingCmd.seq = self.lastSeq
end

-- command finished (result, error, final status or timeout): free the wire
function NLink:_finish()
  local c = self.current
  self.pendingCmd, self.waitUntil, self.current, self.body = nil, nil, nil, nil
  return c
end

-- ---------------------------------------------------------------------------
-- ASI plumbing
-- ---------------------------------------------------------------------------
function NLink:_scan(why)
  self.lastScan = now()
  local ok, err = pcall(function()
    asi.startScanning(function(port) self:_onPortFound(port) end)
  end)
  if not ok then self:emit("onLog", "scan " .. why .. " failed: " .. tostring(err)) end
end

function NLink:start()
  self.hasAsi = pcall(function() require "asi" end)
  if not self.hasAsi then
    self:emit("onError", "ASI not available on this OS (needs OS 4.5 or newer)")
    return false
  end
  asi.addStateListener(function(state)
    if state == asi.ON and not self.port then self:_scan("listener") end
  end)
  self:_scan("startup")
  return true
end

function NLink:_armRead(p)
  local err
  local ok = pcall(function() err = p:read() end)
  if not ok or err then self:emit("onLog", "read() " .. tostring(err or "threw")) end
end

function NLink:_dropPort(reason)
  self.port, self.connected, self.ready, self.fw = nil, false, false, nil
  self.rxLine, self.body, self.pendingCmd, self.waitUntil = "", nil, nil, nil
  self.queue, self.current = {}, nil
  self:emit("onConn", false, reason)
end

function NLink:_onPortFound(port)
  if self.port then return end
  self.port = port
  port:connect(function(p, event, err)
    if event == asi.CONNECTED then
      pcall(function() asi.stopScanning() end)
      self.connected = true
      pcall(function() p:setBaudRate(115200) end)
      p:setReadListener(function(pp, rerr) self:_onData(pp, rerr) end)
      pcall(function() p:setWriteListener(function(_, werr)
        if werr then self:emit("onLog", "write cb: " .. tostring(werr)) end
      end) end)
      -- Short read timeout: a pending read hands over whatever arrived within
      -- 250 ms, so small replies (ACKs) are not held back for 3 s. (A 3 s timeout
      -- made ACKs late, the command was resent, and the AI answered twice.)
      pcall(function() p:setReadTimeout(250) end)
      self.lastReadCb = now()
      self:_armRead(p)
      self:emit("onConn", true)
      self:_hello()
    elseif event == asi.DISCONNECTED then
      self:_dropPort("unplugged")
    else
      self:_dropPort("port error " .. tostring(err))
    end
  end)
end

function NLink:_hello()
  self.lastHello = now()
  self:_sendFrame("H", "NLINK," .. CLIENT_VER)
end

function NLink:reconnect()
  if self.port then pcall(function() self.port:disconnect() end) end
  self:_dropPort("reconnect")
  pcall(function() asi.stopScanning() end)
  self:_scan("reconnect")
end

-- ---------------------------------------------------------------------------
-- Frame TX  (write only: never read right after a write)
-- ---------------------------------------------------------------------------
function NLink:_sendFrame(ftype, payload, reuseSeq)
  if not (self.port and self.connected) then return false end
  local seq = reuseSeq
  if not seq then
    seq = self.txSeq
    self.txSeq = (self.txSeq + 1) % 256
  end
  self.lastSeq = seq
  local body = ftype .. string.format("%02X", seq) .. "|" .. b64encode(payload or "")
  local frame = "~1" .. body .. "|" .. string.format("%04X", crc16(body)) .. "\n"
  local err
  local ok = pcall(function() err = self.port:write(frame) end)
  if not ok or err then
    self:emit("onLog", "write() " .. tostring(err or "threw"))
    return false
  end
  return true
end

-- Public: queue a command. Returns false only if no device is connected.
-- Handlers get the command text as their last argument so apps can route
-- replies: onResult(body, cmd), onStatus(text, cmd, progress), onError(text, cmd).
function NLink:command(text)
  if not self.connected then self:emit("onError", "NOT CONNECTED (plug in the device)", text) return false end
  if #self.queue >= 12 then self:emit("onError", "TOO MANY COMMANDS QUEUED", text) return false end
  table.insert(self.queue, text)
  self:_pump()
  return true
end

-- Call from on.timer(): scan retries, read watchdog, HELLO and command retries.
function NLink:tick()
  if not self.hasAsi then return end
  local t = now()
  if not self.port then
    local scanning = false
    pcall(function() scanning = asi.isScanning() end)
    if not scanning and t - self.lastScan > 5000 then self:_scan("retry") end
    return
  end
  if not self.connected then return end
  if t - self.lastReadCb > 6000 then
    self.lastReadCb = t
    self:_armRead(self.port)
  end
  if not self.ready and t - self.lastHello > 3000 then self:_hello() end

  local p = self.pendingCmd
  if p and t - p.sentAt > self.ackTimeoutMs then
    if p.tries >= self.maxTries then
      local c = self:_finish()
      self:emit("onError", "NO RESPONSE (device unplugged or rebooting?)", c)
    else
      p.tries = p.tries + 1
      p.sentAt = t
      self:_sendFrame("C", p.text, p.seq)   -- same seq: device ignores it if the first copy arrived
    end
  end
  if self.waitUntil and t > self.waitUntil then
    local c = self:_finish()
    self:emit("onError", "TIMED OUT waiting for the reply", c)
  end
  self:_pump()
end

-- ---------------------------------------------------------------------------
-- Frame RX
-- ---------------------------------------------------------------------------
function NLink:_onData(port, err)
  self.lastReadCb = now()
  if err then self:emit("onLog", "read cb: " .. tostring(err)) end
  local data = ""
  pcall(function() data = port:getValue() or "" end)
  -- split on line ends in chunks (char by char concat is slow on the calc)
  local pos = 1
  while pos <= #data do
    local e = data:find("[\r\n]", pos)
    if not e then
      self.rxLine = self.rxLine .. data:sub(pos)
      if #self.rxLine > 1500 then self.rxLine = "" end
      break
    end
    local line = self.rxLine .. data:sub(pos, e - 1)
    self.rxLine = ""
    if #line > 0 then self:_processLine(line) end
    pos = e + 1
  end
  self:_armRead(port)                -- always re-arm
end

function NLink:_processLine(line)
  local start = line:find("~1", 1, true)
  if not start then return end
  local f = line:sub(start + 2)

  local lastBar
  for i = #f, 1, -1 do
    if f:sub(i, i) == "|" then lastBar = i break end
  end
  if not lastBar or #f - lastBar ~= 4 or lastBar < 5 then return end

  local body = f:sub(1, lastBar - 1)
  local wantCrc = tonumber(f:sub(lastBar + 1), 16)
  if not wantCrc or crc16(body) ~= wantCrc then
    self:_sendFrame("N", body:sub(2, 3))
    return
  end

  local ftype = body:sub(1, 1)
  local bar = body:find("|", 1, true)
  local payload = bar and b64decode(body:sub(bar + 1)) or ""

  self:_handleFrame(ftype, payload)
end

function NLink:_handleFrame(ftype, payload)
  if ftype == "h" then
    local ver, caps = payload:match("^NLINK,([^,]+),?(.*)$")
    self.fw, self.caps = ver, caps
    if not self.ready then
      self.ready = true
      self:emit("onReady", ver or "?", caps or "")
    end

  elseif ftype == "A" then
    -- Accepted: stop retrying, now wait (long) for the result.
    self.pendingCmd = nil
    self.waitUntil = now() + self.resultTimeoutMs

  elseif ftype == "S" then
    -- "EVT ..." = unsolicited event (Wi-Fi up/down): never touches the command in flight
    if payload:sub(1, 4) == "EVT " then
      self:emit("onEvent", payload:sub(5))
      return
    end
    -- progress notes keep the wait alive; anything else is a final answer
    if payload == "THINKING" or payload == "WAITING FOR WIFI" or payload == "SCANNING"
        or payload == "WAKING WIFI" or payload:sub(1, 10) == "CONNECTING"
        or payload:sub(1, 8) == "UPDATING" or payload:sub(1, 8) == "FALLBACK" then
      self.pendingCmd = nil
      self.waitUntil = now() + self.resultTimeoutMs
      self:emit("onStatus", payload, self.current, true)
    else
      local c = self:_finish()
      self:emit("onStatus", payload, c, false)
      self:_pump()
    end

  elseif ftype == "D" then
    self.pendingCmd = nil
    self.waitUntil = now() + self.resultTimeoutMs
    self.body = (self.body or "") .. payload
    self:emit("onProgress", #self.body, self.current, self.body)   -- body so far: apps can stream it

  elseif ftype == "E" then
    local lenStr, crcStr = payload:match("^(%d+),(%x+)$")
    local total = tonumber(lenStr or "")
    local bodyCrc = tonumber(crcStr or "", 16)
    local body = self.body or ""
    if total and #body == total and (not bodyCrc or crc16(body) == bodyCrc) then
      local c = self:_finish()
      self:emit("onResult", body, c)
    elseif not self.resent then
      -- garbled somewhere: ask the device for its saved copy of this answer, once
      self.resent = true
      self.body = nil
      self.pendingCmd = { text = "RESEND", sentAt = now(), tries = 1 }
      self.waitUntil = nil
      self:_sendFrame("C", "RESEND")
      self.pendingCmd.seq = self.lastSeq
      self:emit("onStatus", "REPAIRING", self.current, true)
      return
    else
      local c = self:_finish()
      self:emit("onError", "BODY_CORRUPT (" .. #body .. "/" .. tostring(total) .. ") - try again", c)
    end
    self:_pump()

  elseif ftype == "X" then
    local c = self:_finish()
    self:emit("onError", payload, c)
    self:_pump()

  elseif ftype == "N" then
    -- Device saw one of our frames corrupted; resend pending command once.
    if self.pendingCmd then self:_sendFrame("C", self.pendingCmd.text, self.pendingCmd.seq) end
  end
end

-- ---------------------------------------------------------------------------
-- Convenience wrappers
-- ---------------------------------------------------------------------------
function NLink:ping()               return self:command("PING") end
function NLink:ask(text)            return self:command("ASK " .. text) end
function NLink:newChat()            return self:command("NEWCHAT") end
function NLink:scanWifi()           return self:command("SCAN") end
function NLink:joinWifi(ssid, pass) return self:command("WIFI " .. ssid .. "\t" .. (pass or "")) end
function NLink:info()               return self:command("INFO") end
function NLink:cfgSet(key, value)   return self:command("CFG SET " .. key .. " " .. value) end
function NLink:cfgGet(key)          return self:command("CFG GET " .. key) end

-- ===========================================================================
-- kit.lua : shared runtime for nternet-Link apps (needs nlink.lua above it)
--   header + page tabs, lists, text entry, confirm, toast, the Wi-Fi page with
--   the phone setup QR code, link plumbing with per command callbacks, and a
--   home screen when more than one app is in the script.
--   tab / shift+tab: next / previous page     esc: back (home from an app)
-- ===========================================================================
Kit = { apps = {}, VERSION = "6.0.1" }
do
local W, H = 318, 212
local HEADER, STATUS_H, M = 20, 12, 6
Kit.W, Kit.H, Kit.HEADER, Kit.STATUS_H, Kit.M = W, H, HEADER, STATUS_H, M

local HOME_THEME = {
  bg = { 16, 18, 20 }, card = { 40, 44, 48 }, card2 = { 64, 70, 76 }, line = { 96, 104, 112 },
  text = { 255, 255, 255 }, muted = { 200, 206, 212 }, faint = { 150, 158, 166 },
  accent = { 255, 150, 30 }, accentText = { 30, 17, 0 }, ok = { 90, 220, 90 }, warn = { 255, 200, 40 }, err = { 255, 90, 80 },
  headBg = { 16, 18, 20 }, headText = { 255, 255, 255 }, font = "sansserif",
}
local S = {
  app = nil, page = 1, status = "", statusKind = "info", statusT = 0,
  ready = false, conn = false, fw = nil, caps = "",
  wifi = { up = false, ssid = "", ip = "", rssi = "" },
  saved = {}, nearby = {}, scanning = false, scanned = false,
  wsel = 1, wtop = 0, phone = nil, qrShow = false,
  modal = nil, confirm = nil, pick = nil, toast = nil,
  homeSel = 1, dirty = true, lastPaint = 0,
}
Kit.S = S
local T = HOME_THEME            -- active theme
local link
local pending = {}              -- command text -> { callbacks in order }

local function now() return timer.getMilliSecCounter() end
Kit.now = now
-- A page that is slow to paint (a photo) can set quiet = function() return true end: then only keys, the
-- app's own Kit.redraw(true) and overlays repaint it, not every message from the nternet-Link.
local function quiet()
  if not S.app or S.modal or S.confirm or S.pick or S.toast or S.qrShow then return false end
  local p = S.app.pages[S.page]
  return p and p.quiet and p.quiet() or false
end
function Kit.redraw(force)
  if S.background and force ~= true and quiet() then return end
  S.dirty = true; platform.window:invalidate()
end
local redraw = Kit.redraw
function Kit.theme() return T end
function Kit.rgb(gc, c) gc:setColorRGB(c[1], c[2], c[3]) end
local rgb = Kit.rgb
function Kit.status(text, kind) S.status = text or ""; S.statusKind = kind or "info"; S.statusT = now(); redraw() end
function Kit.toast(text, kind) S.toast = { text = text, kind = kind or "info", t0 = now() }; redraw() end
function Kit.trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
function Kit.split(s, sep)
  local out, pos = {}, 1
  while true do
    local a, b = s:find(sep, pos, true)
    if not a then out[#out + 1] = s:sub(pos); break end
    out[#out + 1] = s:sub(pos, a - 1); pos = b + 1
  end
  return out
end
function Kit.has(cap) return ("," .. (S.caps or "") .. ","):find("," .. cap .. ",", 1, true) ~= nil end
function Kit.save(key, value) pcall(function() var.store("nl_" .. key, value) end) end
function Kit.load(key, default)
  local v
  pcall(function() v = var.recall("nl_" .. key) end)
  if v == nil then return default end
  return v
end
function Kit.clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end

-- ---------------------------------------------------------------------------
-- drawing helpers
-- ---------------------------------------------------------------------------
function Kit.rrect(gc, x, y, w, h, r)
  r = math.min(r or 4, math.floor(h / 2), math.floor(w / 2))
  if r < 1 then gc:fillRect(x, y, w, h) return end
  gc:fillRect(x + r, y, w - 2 * r, h); gc:fillRect(x, y + r, w, h - 2 * r)
  gc:fillArc(x, y, 2 * r, 2 * r, 0, 360); gc:fillArc(x + w - 2 * r, y, 2 * r, 2 * r, 0, 360)
  gc:fillArc(x, y + h - 2 * r, 2 * r, 2 * r, 0, 360); gc:fillArc(x + w - 2 * r, y + h - 2 * r, 2 * r, 2 * r, 0, 360)
end
function Kit.rframe(gc, x, y, w, h, r)
  r = math.min(r or 4, math.floor(h / 2), math.floor(w / 2))
  gc:drawLine(x + r, y, x + w - r, y); gc:drawLine(x + r, y + h, x + w - r, y + h)
  gc:drawLine(x, y + r, x, y + h - r); gc:drawLine(x + w, y + r, x + w, y + h - r)
  gc:drawArc(x, y, 2 * r, 2 * r, 90, 90); gc:drawArc(x + w - 2 * r, y, 2 * r, 2 * r, 0, 90)
  gc:drawArc(x, y + h - 2 * r, 2 * r, 2 * r, 180, 90); gc:drawArc(x + w - 2 * r, y + h - 2 * r, 2 * r, 2 * r, 270, 90)
end
function Kit.fit(gc, s, maxW)
  if gc:getStringWidth(s) <= maxW then return s end
  while #s > 1 and gc:getStringWidth(s .. "..") > maxW do s = s:sub(1, -2) end
  return s .. ".."
end
function Kit.wrap(gc, text, maxW)
  local lines = {}
  for para in (text .. "\n"):gmatch("(.-)\n") do
    local line = ""
    for word in para:gmatch("%S+") do
      local try = (line == "") and word or (line .. " " .. word)
      if gc:getStringWidth(try) <= maxW then line = try
      else
        if line ~= "" then lines[#lines + 1] = line end
        while gc:getStringWidth(word) > maxW and #word > 1 do      -- a word longer than the line: cut it
          local n = #word
          while n > 1 and gc:getStringWidth(word:sub(1, n)) > maxW do n = n - 1 end
          lines[#lines + 1] = word:sub(1, n); word = word:sub(n + 1)
        end
        line = word
      end
    end
    lines[#lines + 1] = line
  end
  return lines
end
function Kit.text(gc, s, x, y, c, size, style, family)
  gc:setFont(family or T.font or "sansserif", style or "r", size or 9)
  if c then rgb(gc, c) end
  gc:drawString(s, x, y, "top")
end
function Kit.textR(gc, s, xRight, y, c, size, style, family)
  gc:setFont(family or T.font or "sansserif", style or "r", size or 9)
  if c then rgb(gc, c) end
  gc:drawString(s, xRight - gc:getStringWidth(s), y, "top")
end
function Kit.textC(gc, s, xMid, y, c, size, style, family)
  gc:setFont(family or T.font or "sansserif", style or "r", size or 9)
  if c then rgb(gc, c) end
  gc:drawString(s, xMid - gc:getStringWidth(s) / 2, y, "top")
end
function Kit.bars(gc, x, y, n, on, off)      -- 4 signal bars, n lit
  for i = 1, 4 do
    rgb(gc, i <= n and on or off)
    gc:fillRect(x + (i - 1) * 4, y + 8 - i * 2, 3, i * 2)
  end
end

-- one line text field (the caller owns the text)
function Kit.field(gc, x, y, w, h, text, placeholder, focused)
  rgb(gc, T.card); Kit.rrect(gc, x, y, w, h, 5)
  rgb(gc, focused and T.accent or T.line); Kit.rframe(gc, x, y, w, h, 5)
  gc:setFont(T.font or "sansserif", "r", 9)
  local shown = text
  if shown == "" then rgb(gc, T.faint); shown = placeholder or ""
  else
    rgb(gc, T.text)
    while #shown > 1 and gc:getStringWidth(shown .. "_") > w - 12 do shown = shown:sub(2) end   -- keep the end visible
    if focused and (math.floor(now() / 500) % 2 == 0) then shown = shown .. "_" end
  end
  gc:drawString(shown, x + 6, y + math.floor((h - 13) / 2), "top")
end

-- ---------------------------------------------------------------------------
-- rows list: { kind = "head"|"note"|"item"|"act", text, sub, right, rightColor, bars, danger, ... }
--   st = { sel =, top = } is kept by the caller
-- ---------------------------------------------------------------------------
local function selectable(r) return r.kind ~= "head" and r.kind ~= "note" end
local function rowH(r) return r.kind == "head" and 14 or (r.sub and 26 or 17) end
Kit.selectable = selectable
function Kit.fixSel(rows, st, dir)
  if #rows == 0 then st.sel = 1 return end
  st.sel = Kit.clamp(st.sel or 1, 1, #rows)
  local i, n = st.sel, 0
  while not selectable(rows[i]) and n <= #rows do
    i = i + (dir or 1); n = n + 1
    if i > #rows then i = 1 elseif i < 1 then i = #rows end
  end
  st.sel = i
end
function Kit.moveSel(rows, st, dir)
  if #rows == 0 then return end
  local i = st.sel or 1
  for _ = 1, #rows do
    i = i + dir
    if i > #rows then i = 1 elseif i < 1 then i = #rows end
    if selectable(rows[i]) then st.sel = i break end
  end
  redraw()
end
function Kit.list(gc, rows, st, top, bottom)
  top = top or (HEADER + 2); bottom = bottom or (H - STATUS_H - 2)
  Kit.fixSel(rows, st, 1)
  local ys, y = {}, 0
  for i, r in ipairs(rows) do ys[i] = y; y = y + rowH(r) end
  local total, viewH = y, bottom - top
  st.top = st.top or 0
  if rows[st.sel] then
    local sy, sh = ys[st.sel], rowH(rows[st.sel])
    if sy - 16 < st.top then st.top = math.max(0, sy - 16) end
    if sy + sh > st.top + viewH then st.top = sy + sh - viewH end
  end
  st.top = Kit.clamp(st.top, 0, math.max(0, total - viewH))
  gc:clipRect("set", 0, top, W, viewH)
  for i, r in ipairs(rows) do
    local ry, rh = top + ys[i] - st.top, rowH(r)
    if ry + rh > top and ry < bottom then
      if r.kind == "head" then
        Kit.text(gc, r.text, M, ry + 2, T.faint, 7, "b")
      else
        local sel = (i == st.sel) and selectable(r)
        if sel then
          rgb(gc, T.card2); Kit.rrect(gc, M - 2, ry, W - 2 * M + 2, rh - 1, 4)
          rgb(gc, T.accent); gc:fillRect(M - 2, ry + 2, 2, rh - 5)
        end
        local tx = M + 6
        if r.bars then Kit.bars(gc, tx, ry + 4, r.bars, T.text, T.line); tx = tx + 20 end
        local rightW = 0
        if r.right then
          gc:setFont(T.font or "sansserif", "r", 8)
          rightW = gc:getStringWidth(r.right) + 8
          rgb(gc, r.rightColor or T.faint); gc:drawString(r.right, W - M - rightW + 2, ry + 3, "top")
        end
        gc:setFont(T.font or "sansserif", r.kind == "note" and "i" or (r.kind == "act" and "r" or "b"), 9)
        rgb(gc, r.danger and T.err or (r.kind == "note" and T.faint or T.text))
        gc:drawString(Kit.fit(gc, r.text, W - M - tx - rightW - 2), tx, ry + 1, "top")
        if r.sub then Kit.text(gc, Kit.fit(gc, r.sub, W - M - tx - 4), tx, ry + 13, T.faint, 7) end
      end
    end
  end
  gc:clipRect("reset")
  if total > viewH then
    local bh = math.max(12, math.floor(viewH * viewH / total))
    local by = top + math.floor((viewH - bh) * st.top / (total - viewH))
    rgb(gc, T.line); gc:fillRect(W - 3, by, 2, bh)
  end
end

-- ---------------------------------------------------------------------------
-- overlays: text entry, confirm, picker
-- ---------------------------------------------------------------------------
function Kit.prompt(title, prompt, text, masked, done)
  S.modal = { title = title, prompt = prompt, text = text or "", masked = masked, show = false, done = done }; redraw()
end
function Kit.confirm(title, msg, yes) S.confirm = { title = title, msg = msg, yes = yes }; redraw() end
function Kit.pick(title, opts, cur, done)      -- opts = { { "label", value }, ... }
  local sel = 1
  for i, o in ipairs(opts) do if o[2] == cur then sel = i end end
  S.pick = { title = title, opts = opts, sel = sel, done = done }; redraw()
end
function Kit.overlay() return S.modal or S.confirm or S.pick or S.qrShow end

local function card(gc, x, y, w, h, frame)
  rgb(gc, T.bg); Kit.rrect(gc, x - 2, y - 2, w + 4, h + 4, 9)
  rgb(gc, T.card); Kit.rrect(gc, x, y, w, h, 8)
  rgb(gc, frame or T.accent); Kit.rframe(gc, x, y, w, h, 8)
end
local function drawModal(gc, md)
  local x, y, w, h = 14, 44, W - 28, 84
  card(gc, x, y, w, h)
  Kit.text(gc, Kit.fit(gc, md.title, w - 20), x + 10, y + 6, T.text, 11, "b")
  Kit.text(gc, Kit.fit(gc, md.prompt or "", w - 20), x + 10, y + 24, T.muted, 8)
  local shown = md.text
  if md.masked and not md.show then shown = string.rep("*", #shown) end
  Kit.field(gc, x + 8, y + 40, w - 16, 20, shown, "", true)
  Kit.text(gc, "enter: OK   esc: cancel" .. (md.masked and "   up: show/hide" or "") .. "   " .. #md.text .. " chars",
           x + 10, y + 66, T.faint, 7)
end
local function drawConfirm(gc, cf)
  local x, y, w = 20, 54, W - 40
  gc:setFont(T.font or "sansserif", "r", 9)
  local lines = Kit.wrap(gc, cf.msg, w - 20)
  local h = 44 + #lines * 12
  card(gc, x, y, w, h, T.err)
  Kit.text(gc, cf.title, x + 10, y + 6, T.text, 11, "b")
  for i, l in ipairs(lines) do Kit.text(gc, l, x + 10, y + 12 + i * 12, T.muted, 9) end
  Kit.text(gc, "enter: yes      esc: no", x + 10, y + h - 16, T.err, 8, "b")
end
local function drawPick(gc, pk)
  local n = #pk.opts
  local rows = math.min(n, 8)
  local x, w, h = 30, W - 60, 28 + rows * 16
  local y = math.max(HEADER + 2, math.floor((H - h) / 2))
  card(gc, x, y, w, h)
  Kit.text(gc, pk.title, x + 10, y + 5, T.text, 10, "b")
  local first = Kit.clamp(pk.sel - 4, 1, math.max(1, n - rows + 1))
  for i = first, math.min(n, first + rows - 1) do
    local ry = y + 24 + (i - first) * 16
    if i == pk.sel then rgb(gc, T.card2); Kit.rrect(gc, x + 6, ry, w - 12, 15, 4); rgb(gc, T.accent); gc:fillRect(x + 6, ry + 2, 2, 11) end
    Kit.text(gc, Kit.fit(gc, pk.opts[i][1], w - 30), x + 14, ry + 1, T.text, 9, i == pk.sel and "b" or "r")
  end
end
local QR_WHITE, QR_BLACK = { 255, 255, 255 }, { 0, 0, 0 }
local function drawQr(gc, ph)
  local qr = ph.qr
  local mod, quiet = (qr.n <= 33) and 3 or 2, 4
  local side = (qr.n + 2 * quiet) * mod
  local x, w, h = M + 4, W - 2 * M - 8, side + 16
  local y = HEADER + 6
  if y + h > H - 4 then y = H - 4 - h end
  card(gc, x, y, w, h)
  local qx, qy = x + 8, y + 8
  rgb(gc, QR_WHITE); gc:fillRect(qx, qy, side, side)
  rgb(gc, QR_BLACK)
  for r = 0, qr.n - 1 do                       -- one rectangle per run of dark modules
    local c, base = 0, r * qr.n
    while c < qr.n do
      if qr.bits[base + c + 1] then
        local s0 = c
        while c < qr.n and qr.bits[base + c + 1] do c = c + 1 end
        gc:fillRect(qx + (quiet + s0) * mod, qy + (quiet + r) * mod, (c - s0) * mod, mod)
      else c = c + 1 end
    end
  end
  local tx = qx + side + 10
  local tw = x + w - tx - 8
  Kit.text(gc, Kit.fit(gc, "Scan with your phone", tw), tx, y + 8, T.text, 10, "b")
  gc:setFont("sansserif", "r", 8)
  local ty = y + 26
  local function para(text, col)
    rgb(gc, col)
    for _, l in ipairs(Kit.wrap(gc, text, tw)) do gc:drawString(l, tx, ty, "top"); ty = ty + 11 end
    ty = ty + 5
  end
  para("Point the camera at the code and tap Join. The setup page opens by itself (or open " .. ph.ip .. ").", T.muted)
  para("No camera? Join " .. ph.name .. ", password " .. ph.pass .. ".", T.muted)
  Kit.text(gc, "esc: hide this code", tx, y + h - 16, T.faint, 7)
end

-- ---------------------------------------------------------------------------
-- link plumbing
-- ---------------------------------------------------------------------------
-- Kit.send(cmd, cb): cb(kind, data) once, kind = "result" | "status" | "error"
function Kit.send(cmd, cb)
  if not link or not link.connected then
    if cb then cb("error", "NOT CONNECTED") end
    return false
  end
  pending[cmd] = pending[cmd] or {}
  table.insert(pending[cmd], cb or false)
  if not link:command(cmd) then table.remove(pending[cmd]) return false end
  return true
end
-- fire and forget (no reply expected): needs firmware with the "post" capability
function Kit.post(text)
  if not link or not link.connected then return false end
  if Kit.has("post") then return link:_sendFrame("P", text) end
  return Kit.send(text)
end
local function settle(cmd, kind, data)
  local q = cmd and pending[cmd]
  if q and #q > 0 then
    local cb = table.remove(q, 1)
    if cb then cb(kind, data) return true end
  end
  return false
end
function Kit.busy() return link and link:busy() end

-- ---- helpers for the general firmware services (each needs that capability: Kit.has("http") ...) ----
-- Kit.http{ method = "POST", url = , paths = "a.b,c.*" or nil, headers = { "Authorization: Bearer x" },
--           body = "text" or nil, done = function(status, text) end }    status is nil on a network error
function Kit.http(o)
  local body = o.body or ""
  if #body > 6000 then if o.done then o.done(nil, "BODY TOO LONG") end return false end
  if body ~= "" then
    Kit.send("HTTP BODY")
    for i = 1, #body, 700 do Kit.send("HTTP BODY " .. body:sub(i, i + 699)) end
  end
  local parts = { "HTTP " .. (o.method or "GET"), o.url, o.paths or "" }
  for _, h in ipairs(o.headers or {}) do parts[#parts + 1] = h end
  return Kit.send(table.concat(parts, "\t"), function(kind, data)
    if not o.done then return end
    if kind ~= "result" then o.done(nil, tostring(data)) return end
    local code, rest = data:match("^(%d+)\n?(.*)$")
    o.done(tonumber(code), rest or "")
  end)
end
-- Kit.time(function(unixSeconds, zoneMinutes) end)   (nil if the time is not available)
function Kit.time(cb)
  return Kit.send("TIME", function(kind, data)
    local t, z = tostring(data):match("^TIME (%d+) (-?%d+)$")
    cb(kind == "status" and tonumber(t) or nil, tonumber(z) or 0)
  end)
end
function Kit.clock(unix, zoneMinutes)            -- "14:05" from unix seconds
  local s = (unix + (zoneMinutes or 0) * 60) % 86400
  return string.format("%02d:%02d", math.floor(s / 3600), math.floor((s % 3600) / 60))
end
-- values kept on the nternet-Link itself (they follow the device, not the calculator document)
function Kit.kvSet(key, value) return Kit.send("KV SET " .. key .. " " .. tostring(value)) end
function Kit.kvGet(key, cb)
  return Kit.send("KV GET " .. key, function(kind, data)
    cb(kind == "status" and (tostring(data):match("^KV [^=]*=(.*)$")) or nil)
  end)
end

local function parseWifiLine(text)
  if text:sub(1, 8) == "WIFI OK " then
    local rest = text:sub(9)
    local ssid, ip, rssi = rest:match("^(.*) (%S+) (%S+)$")
    S.wifi = { up = true, ssid = ssid or rest, ip = ip or "", rssi = rssi or "" }
  elseif text:sub(1, 10) == "WIFI SLEEP" then S.wifi = { up = false, sleep = true, ssid = "", ip = "", rssi = "" }
  elseif text:sub(1, 9) == "WIFI DOWN" then S.wifi = { up = false, ssid = "", ip = "", rssi = "" }
  else return false end
  for _, n in ipairs(S.saved) do n.cur = S.wifi.up and (n.ssid == S.wifi.ssid) end
  return true
end
local function refreshWifi(scan)
  Kit.send("NETS")
  if scan then S.scanning = true; Kit.send("SCANT") end
end
Kit.refreshWifi = refreshWifi
local function parseQr(rest)       -- "29 FE0B..." -> { n =, bits = { [1] = true, ... } }
  local n, hex = rest:match("^(%d+) (%x+)$")
  n = tonumber(n)
  if not n or n < 21 or n > 177 or #hex * 4 < n * n then return nil end
  local bits, i = {}, 0
  for k = 1, #hex do
    local v = tonumber(hex:sub(k, k), 16)
    for b = 3, 0, -1 do
      i = i + 1
      if i > n * n then break end
      bits[i] = math.floor(v / 2 ^ b) % 2 == 1
    end
  end
  return { n = n, bits = bits }
end
local function phoneOn(rest)
  local name, pw, ip = rest:match("^([^\t]*)\t([^\t]*)\t(.*)$")
  local qr = S.phone and S.phone.qr
  S.phone = { name = name or "nternet-Setup", pass = pw or "", ip = ip or "192.168.4.1", qr = qr }
  S.wsel, S.wtop = 1, 0
  Kit.status("Phone setup is on", "ok")
end
local function appCall(name, ...)
  local a = S.app
  if a and a[name] then return a[name](...) end
end

local handlers = {}
function handlers.onConn(up, reason)
  S.conn = up
  if not up then
    S.ready, S.scanning = false, false
    local waiting = pending                        -- tell everyone still waiting for a reply, or they wait forever
    pending = {}
    for _, q in pairs(waiting) do for _, cb in ipairs(q) do if cb then cb("error", "UNPLUGGED") end end end
    Kit.status("Device unplugged: looking for it...", "warn"); appCall("onLink", false)
  else Kit.status("Device found, saying hello...", "info") end
end
function handlers.onReady(fw, caps)
  S.ready, S.fw, S.caps = true, fw, caps or ""
  Kit.status("Connected to nternet-Link " .. tostring(fw), "ok")
  refreshWifi(false)
  appCall("onLink", true)
end
function handlers.onEvent(text)
  if parseWifiLine(text) then
    Kit.status(S.wifi.up and ("Wi-Fi connected: " .. S.wifi.ssid) or (S.wifi.sleep and "Wi-Fi asleep" or "Wi-Fi not connected"), S.wifi.up and "ok" or "warn")
    appCall("onWifi", S.wifi.up)
  elseif text:sub(1, 9) == "PHONE ON " then phoneOn(text:sub(10))
  elseif text:sub(1, 9) == "PHONE QR " then
    local qr = parseQr(text:sub(10))
    if qr then S.phone = S.phone or { name = "nternet-Setup", pass = "", ip = "192.168.4.1" }; S.phone.qr = qr; S.qrShow = true end
  elseif text == "PHONE SAVED" then Kit.status("Saved from your phone", "ok"); refreshWifi(false)
  elseif text:sub(1, 9) == "PHONE OFF" then S.phone = nil; S.qrShow = false; Kit.status("Phone setup closed", "info")
  else appCall("onEvent", text) end
  redraw()
end
function handlers.onStatus(text, cmd, progress)
  cmd = cmd or ""
  if progress then
    if text == "SCANNING" then S.scanning = true; Kit.status("Scanning for Wi-Fi...", "info")
    elseif text:sub(1, 10) == "CONNECTING" then Kit.status("Connecting" .. text:sub(11) .. "...", "info")
    elseif text == "WAKING WIFI" or text == "WAITING FOR WIFI" then Kit.status("Waiting for Wi-Fi...", "warn")
    else Kit.status(text:sub(1, 1) .. text:sub(2):lower() .. "...", "info") end
    S.progNote = true
    appCall("onProgress", text, cmd)
    return
  end
  if S.progNote then S.progNote = false; S.status = "" end
  if parseWifiLine(text) then
    Kit.status(S.wifi.up and ("Wi-Fi connected: " .. S.wifi.ssid) or "Wi-Fi not connected", S.wifi.up and "ok" or "warn")
    refreshWifi(false); appCall("onWifi", S.wifi.up)
  elseif text:sub(1, 9) == "WIFI FAIL" then Kit.status("Could not connect: wrong password or out of range", "err"); refreshWifi(false)
  elseif text:sub(1, 7) == "FORGOT " then Kit.status("Forgot " .. text:sub(8), "ok"); refreshWifi(false)
  elseif text:sub(1, 13) == "WIFI RESTORED" then Kit.status("All saved networks erased", "ok"); refreshWifi(false)
  elseif text:sub(1, 9) == "PHONE ON " then phoneOn(text:sub(10))
  elseif text == "PHONE OFF" then S.phone = nil; S.qrShow = false; Kit.status("Phone setup closed", "info")
  end
  if not settle(cmd, "status", text) then appCall("onStatus", text, cmd) end
  redraw()
end
function handlers.onResult(body, cmd)
  cmd = cmd or ""
  if S.progNote then S.progNote = false; S.status = "" end
  if cmd == "NETS" then
    S.saved = {}
    for line in (body .. "\n"):gmatch("(.-)\n") do
      local cur, ssid = line:match("^(%d)\t(.+)$")
      if ssid then S.saved[#S.saved + 1] = { ssid = ssid, cur = cur == "1" } end
    end
  elseif cmd == "SCANT" then
    S.nearby, S.scanning, S.scanned = {}, false, true
    for line in (body .. "\n"):gmatch("(.-)\n") do
      local rssi, sec, sav, ssid = line:match("^(-?%d+)\t(%d)\t(%d)\t(.+)$")
      if ssid then S.nearby[#S.nearby + 1] = { ssid = ssid, rssi = tonumber(rssi), secure = sec == "1", saved = sav == "1" } end
    end
    Kit.status("Found " .. #S.nearby .. " networks", "ok")
  end
  if not settle(cmd, "result", body) then appCall("onResult", body, cmd) end
  redraw()
end
function handlers.onError(text, cmd)
  cmd = cmd or ""
  if S.progNote then S.progNote = false; S.status = "" end
  if cmd == "SCANT" then S.scanning = false end
  if not settle(cmd, "error", text) then
    if not appCall("onError", text, cmd) then Kit.status(text, "err") end
  end
  redraw()
end

for name, fn in pairs(handlers) do               -- messages from the nternet-Link are background work (see quiet)
  handlers[name] = function(...) S.background = true; fn(...); S.background = false end
end

-- ---------------------------------------------------------------------------
-- the Wi-Fi page (shared by every app)
-- ---------------------------------------------------------------------------
local function wifiRows()
  local rows = {}
  local function head(t) rows[#rows + 1] = { kind = "head", text = t } end
  if S.phone then
    head("PHONE SETUP IS ON")
    rows[#rows + 1] = { kind = "note", text = "1. On your phone join Wi-Fi  " .. S.phone.name }
    rows[#rows + 1] = { kind = "note", text = "2. Password  " .. S.phone.pass }
    rows[#rows + 1] = { kind = "note", text = "3. Open " .. S.phone.ip .. " (it often opens itself)" }
  end
  head("QUICK SETUP")
  if S.phone then
    if S.phone.qr then rows[#rows + 1] = { kind = "act", act = "phoneqr", text = "Show the phone QR code" } end
    rows[#rows + 1] = { kind = "act", act = "phonestop", text = "Stop phone setup" }
  else
    rows[#rows + 1] = { kind = "act", act = "phone", text = "Set up from your phone (QR code)..." }
  end
  if #S.saved > 0 then
    head("SAVED NETWORKS   (del = forget)")
    for _, n in ipairs(S.saved) do
      rows[#rows + 1] = { kind = "item", act = "saved", text = n.ssid, ssid = n.ssid,
        right = n.cur and "connected" or "saved", rightColor = n.cur and T.ok or T.faint }
    end
  end
  head(S.scanning and "NEARBY   (scanning...)" or "NEARBY")
  if #S.nearby == 0 then
    rows[#rows + 1] = { kind = "note", text = S.scanning and "Looking for networks..." or (S.scanned and "No networks found." or "Choose Scan below.") }
  end
  for _, n in ipairs(S.nearby) do
    local bars = n.rssi > -60 and 4 or n.rssi > -70 and 3 or n.rssi > -80 and 2 or 1
    rows[#rows + 1] = { kind = "item", act = "near", text = n.ssid, ssid = n.ssid, secure = n.secure, saved = n.saved,
      bars = bars, right = (n.saved and "saved  " or "") .. (n.secure and "locked" or "open") }
  end
  head("ACTIONS")
  if S.wifi.sleep then rows[#rows + 1] = { kind = "act", act = "wake", text = "Wake Wi-Fi now" } end
  rows[#rows + 1] = { kind = "act", act = "scan", text = "Scan for networks" }
  rows[#rows + 1] = { kind = "act", act = "hidden", text = "Join a hidden network..." }
  rows[#rows + 1] = { kind = "act", act = "restore", text = "Wi-Fi restore: forget ALL networks", danger = true }
  return rows
end
local function joinNetwork(ssid, secure, saved)
  if saved then Kit.send("NET JOIN " .. ssid) return end
  if not secure then Kit.send("WIFI " .. ssid .. "\t") return end
  Kit.prompt("Join " .. ssid, "Type the Wi-Fi password", "", true, function(pw) Kit.send("WIFI " .. ssid .. "\t" .. pw) end)
end
local wst = S          -- list state lives in S.wsel / S.wtop
local WifiPage = { id = "wifi", name = "Wi-Fi" }
Kit.WifiPage = WifiPage
function WifiPage.open() if S.ready and not S.scanned then refreshWifi(true) end end
function WifiPage.paint(gc)
  local st = { sel = S.wsel, top = S.wtop }
  local banner = S.wifi.up and ("Connected: " .. S.wifi.ssid .. "  " .. S.wifi.rssi) or
                 (S.wifi.sleep and "Asleep to save battery (wakes when needed)" or "Not connected to Wi-Fi")
  rgb(gc, T.card); Kit.rrect(gc, M - 2, HEADER + 3, W - 2 * M + 4, 17, 5)
  rgb(gc, S.wifi.up and T.ok or T.warn); gc:fillArc(M + 3, HEADER + 8, 7, 7, 0, 360)
  Kit.text(gc, Kit.fit(gc, banner, W - 40), M + 16, HEADER + 4, T.text, 9, "b")
  Kit.list(gc, wifiRows(), st, HEADER + 23)
  S.wsel, S.wtop = st.sel, st.top
end
function WifiPage.up() local st = { sel = S.wsel, top = S.wtop }; Kit.moveSel(wifiRows(), st, -1); S.wsel = st.sel end
function WifiPage.down() local st = { sel = S.wsel, top = S.wtop }; Kit.moveSel(wifiRows(), st, 1); S.wsel = st.sel end
function WifiPage.enter()
  local r = wifiRows()[S.wsel]
  if not r then return end
  if r.act == "phone" then Kit.status("Starting phone setup...", "info"); Kit.send("PHONE")
  elseif r.act == "phoneqr" then S.qrShow = true
  elseif r.act == "phonestop" then Kit.send("PHONE STOP")
  elseif r.act == "saved" then joinNetwork(r.ssid, true, true)
  elseif r.act == "near" then joinNetwork(r.ssid, r.secure, r.saved)
  elseif r.act == "wake" then Kit.send("WAKE")
  elseif r.act == "scan" then refreshWifi(true)
  elseif r.act == "hidden" then
    Kit.prompt("Hidden network", "Type the network name", "", false, function(ssid)
      if ssid ~= "" then joinNetwork(ssid, true, false) end
    end)
  elseif r.act == "restore" then
    Kit.confirm("Wi-Fi restore", "Forget ALL saved networks and passwords on the device?", function() Kit.send("NET CLEAR") end)
  end
  redraw()
end
function WifiPage.del()
  local r = wifiRows()[S.wsel]
  if r and r.act == "saved" then
    Kit.confirm("Forget network", "Forget " .. r.ssid .. " and its password?", function() Kit.send("NET FORGET " .. r.ssid) end)
  end
end

-- ---------------------------------------------------------------------------
-- apps, pages, home
-- ---------------------------------------------------------------------------
function Kit.register(app)
  Kit.apps[#Kit.apps + 1] = app
  app.pages[#app.pages + 1] = WifiPage          -- every app gets the Wi-Fi page
end
local function curPage() return S.app and S.app.pages[S.page] end
Kit.page = curPage
function Kit.goPage(i)
  if not S.app then return end
  local p = curPage()
  if p and p.close then p.close() end
  S.page = ((i - 1) % #S.app.pages) + 1
  p = curPage()
  if p.open then p.open() end
  redraw()
end
function Kit.goPageId(id)
  for i, p in ipairs(S.app.pages) do if p.id == id then Kit.goPage(i) return end end
end
function Kit.openApp(app)
  S.app, S.page = app, 1
  T = app.theme or HOME_THEME
  for k, v in pairs(HOME_THEME) do if T[k] == nil then T[k] = v end end
  Kit.status(S.ready and "" or "Looking for the device...", "info")
  if app.open then app.open() end
  if S.ready and app.onLink then app.onLink(true) end
  local p = curPage()
  if p and p.open then p.open() end
  redraw()
end
function Kit.goHome()
  if Kit.homeApp then                              -- a launcher is the home screen
    if S.app == Kit.homeApp then return false end
    local p0 = curPage()
    if p0 and p0.close then p0.close() end
    if S.app and S.app.close then S.app.close() end
    Kit.openApp(Kit.homeApp)
    return true
  end
  if #Kit.apps < 2 then return false end
  local p = curPage()
  if p and p.close then p.close() end
  if S.app and S.app.close then S.app.close() end
  S.app = nil; T = HOME_THEME
  Kit.status(S.ready and ("Connected to nternet-Link " .. tostring(S.fw)) or "Looking for the device...", S.ready and "ok" or "info")
  redraw()
  return true
end

local function drawHeader(gc)
  rgb(gc, T.headBg or T.bg); gc:fillRect(0, 0, W, HEADER)
  rgb(gc, T.line); gc:fillRect(0, HEADER - 1, W, 1)
  local name = S.app and S.app.name or "nternet-Link"
  Kit.text(gc, name, M, 2, T.headText or T.text, 11, "b")
  local x = M + gc:getStringWidth(name) + 10
  -- right: Wi-Fi state
  local label = S.wifi.up and "" or (not S.conn and "no device" or (S.wifi.sleep and "asleep" or "no wifi"))
  gc:setFont(T.font or "sansserif", "r", 7)
  local lw = label ~= "" and (gc:getStringWidth(label) + 4) or 0
  local bx = W - M - 16
  local n = 0
  if S.wifi.up then
    local r = tonumber((S.wifi.rssi or ""):match("-?%d+")) or -65
    n = r > -60 and 4 or r > -70 and 3 or r > -80 and 2 or 1
  end
  Kit.bars(gc, bx, 5, n, S.wifi.up and (T.headText or T.text) or T.warn, T.line)
  if label ~= "" then rgb(gc, T.warn); gc:drawString(label, bx - lw, 5, "top") end
  -- tabs
  if S.app then
    local maxX = bx - lw - 6
    for i, p in ipairs(S.app.pages) do
      gc:setFont(T.font or "sansserif", i == S.page and "b" or "r", 9)
      local tw = gc:getStringWidth(p.name)
      if x + tw > maxX then break end
      rgb(gc, i == S.page and (T.headText or T.text) or (T.headFaint or T.faint))
      gc:drawString(p.name, x, 4, "top")
      if i == S.page then rgb(gc, T.accent); gc:fillRect(x, HEADER - 3, tw, 2) end
      x = x + tw + 9
    end
  end
end
local function drawStatus(gc)
  local a = S.app
  if a and a.noStatus and not Kit.overlay() and curPage() ~= WifiPage then return end
  if S.status == "" then return end
  local c = S.statusKind == "ok" and T.ok or S.statusKind == "warn" and T.warn or S.statusKind == "err" and T.err or T.faint
  Kit.text(gc, Kit.fit(gc, S.status, W - 2 * M), M, H - STATUS_H, c, 7)
end
local function drawToast(gc)
  local t = S.toast
  if not t then return end
  if now() - t.t0 > 2200 then S.toast = nil return end
  gc:setFont(T.font or "sansserif", "b", 9)
  local w = math.min(W - 20, gc:getStringWidth(t.text) + 20)
  local x, y = math.floor((W - w) / 2), H - 44
  rgb(gc, t.kind == "err" and T.err or T.accent); Kit.rrect(gc, x, y, w, 20, 8)
  rgb(gc, t.kind == "err" and { 255, 255, 255 } or (T.accentText or { 0, 0, 0 }))
  gc:drawString(Kit.fit(gc, t.text, w - 16), x + 10, y + 3, "top")
end

local function drawHome(gc)
  local cols, tw, th = 3, 98, 76
  Kit.text(gc, #Kit.apps > 2 * cols and "Pick an app (arrow down for more)" or "Pick an app", M, HEADER + 5, T.muted, 9)
  local first = math.max(0, math.floor((S.homeSel - 1) / cols) - 1)      -- two rows fit: scroll to the selected one
  for i, a in ipairs(Kit.apps) do
    local cx = M + ((i - 1) % cols) * (tw + 6)
    local row = math.floor((i - 1) / cols) - first
    local cy = HEADER + 22 + row * (th + 6)
    if row == 0 or row == 1 then
    local th_ = a.theme or HOME_THEME
    rgb(gc, th_.bg); Kit.rrect(gc, cx, cy, tw, th, 8)
    rgb(gc, i == S.homeSel and HOME_THEME.accent or HOME_THEME.line); Kit.rframe(gc, cx, cy, tw, th, 8)
    if i == S.homeSel then Kit.rframe(gc, cx + 1, cy + 1, tw - 2, th - 2, 7) end
    if a.icon then a.icon(gc, cx + 8, cy + 8, 82, 34) end
    Kit.text(gc, a.name, cx + 8, cy + 46, th_.text, 10, "b", th_.font)
    Kit.text(gc, Kit.fit(gc, a.blurb or "", tw - 14), cx + 8, cy + 60, th_.faint or th_.muted, 7, "r", "sansserif")
    end
  end
end

function on.paint(gc)
  S.dirty = false; S.lastPaint = now()
  W, H = platform.window:width(), platform.window:height()
  Kit.W, Kit.H = W, H
  rgb(gc, T.bg); gc:fillRect(0, 0, W, H)
  local p = curPage()
  if not S.app then drawHome(gc)
  elseif p and p.paint then p.paint(gc) end
  if not (p and p.full) then drawHeader(gc) end    -- full = true: the page paints the whole screen
  drawStatus(gc)
  drawToast(gc)
  if S.qrShow and S.phone and S.phone.qr then drawQr(gc, S.phone)
  elseif S.pick then drawPick(gc, S.pick)
  elseif S.confirm then drawConfirm(gc, S.confirm)
  elseif S.modal then drawModal(gc, S.modal) end
end

-- ---------------------------------------------------------------------------
-- keys: overlays first, then the page
-- ---------------------------------------------------------------------------
local function pageCall(name, ...)
  local p = curPage()
  if p and p[name] then p[name](...) redraw() return true end
  return false
end
local function homeMove(d)
  S.homeSel = Kit.clamp(S.homeSel + d, 1, #Kit.apps); redraw()
end
-- The CX keypad has no / or * keys: it has the divide and multiply keys, and a (-) key. Whatever symbol they
-- send becomes the plain character, so paths, addresses and passwords come out right.
local PLAIN = { ["\195\183"] = "/", ["\195\151"] = "*", ["\194\183"] = "*", ["\226\136\151"] = "*", ["\226\136\146"] = "-", ["\226\128\147"] = "-",
  ["\239\128\128"] = "E", ["\226\128\178"] = "'", ["\226\128\179"] = "\"", ["\226\128\152"] = "'", ["\226\128\153"] = "'", ["\226\128\156"] = "\"", ["\226\128\157"] = "\"" }
function on.charIn(ch)
  ch = PLAIN[ch] or ch
  if S.qrShow then S.qrShow = false redraw() return end
  if S.confirm or S.pick then return end
  if S.modal then S.modal.text = S.modal.text .. ch redraw() return end
  if not S.app then
    local n = tonumber(ch)
    if n and Kit.apps[n] then Kit.openApp(Kit.apps[n]) end
    return
  end
  pageCall("charIn", ch)
end
function on.backspaceKey()
  if S.modal then S.modal.text = S.modal.text:sub(1, -2) redraw() return end
  if Kit.overlay() then return end
  if not pageCall("backspace") then pageCall("del") end
end
function on.deleteKey() if not Kit.overlay() then pageCall("del") end end
function on.clearKey()
  if S.modal then S.modal.text = "" redraw() return end
  if not Kit.overlay() then pageCall("clear") end
end
local function enter()
  if S.qrShow then S.qrShow = false redraw() return end
  if S.pick then local pk = S.pick; S.pick = nil; pk.done(pk.opts[pk.sel][2]) redraw() return end
  if S.confirm then local cf = S.confirm; S.confirm = nil; cf.yes() redraw() return end
  if S.modal then local md = S.modal; S.modal = nil; md.done(md.text) redraw() return end
  if not S.app then if Kit.apps[S.homeSel] then Kit.openApp(Kit.apps[S.homeSel]) end return end
  pageCall("enter")
end
function on.enterKey() enter() end
function on.returnKey() enter() end
function on.escapeKey()
  if S.qrShow then S.qrShow = false redraw() return end
  if S.pick then S.pick = nil redraw() return end
  if S.confirm then S.confirm = nil redraw() return end
  if S.modal then S.modal = nil redraw() return end
  if not S.app then return end
  local p = curPage()
  if p and p.back and p.back() then redraw() return end
  if S.page ~= 1 then Kit.goPage(1) return end
  Kit.goHome()
end
local function arrow(name, d)
  if S.qrShow then return end
  if S.pick then
    if name == "up" or name == "down" then S.pick.sel = Kit.clamp(S.pick.sel + d, 1, #S.pick.opts) redraw() end
    return
  end
  if S.modal then if name == "up" and S.modal.masked then S.modal.show = not S.modal.show redraw() end return end
  if S.confirm then return end
  if not S.app then homeMove((name == "up" or name == "down") and d * 3 or d) return end
  pageCall(name)
end
function on.arrowUp() arrow("up", -1) end
function on.arrowDown() arrow("down", 1) end
function on.arrowLeft() arrow("left", -1) end
function on.arrowRight() arrow("right", 1) end
function on.tabKey()
  if Kit.overlay() or not S.app then return end
  local p = curPage()
  if p and p.tab and p.tab() then redraw() return end
  Kit.goPage(S.page + 1)
end
function on.backtabKey() if not Kit.overlay() and S.app then Kit.goPage(S.page - 1) end end
function on.mouseDown(x, y) if not Kit.overlay() then pageCall("mouseDown", x, y) end end
function on.mouseUp(x, y) if not Kit.overlay() then pageCall("mouseUp", x, y) end end
function on.mouseMove(x, y)
  if Kit.overlay() then return end
  local p = curPage()
  if p and p.mouseMove then p.mouseMove(x, y) end
end
function on.paste()
  local t
  pcall(function() t = clipboard.getText() end)
  if not t or t == "" then return end
  if S.modal then S.modal.text = S.modal.text .. t redraw() return end
  pageCall("paste", t)
end
function on.resize() redraw() end

-- ---------------------------------------------------------------------------
-- life cycle
-- ---------------------------------------------------------------------------
local started = false
function Kit.start()
  if started then return end
  started = true
  link = NLink.new(handlers)
  Kit.link = link
  if Kit.homeApp then Kit.openApp(Kit.homeApp) elseif #Kit.apps == 1 then Kit.openApp(Kit.apps[1]) end
  Kit.buildMenu()
  Kit.status("Looking for the device...", "info")
  if not link:start() then Kit.status("ASI not available on this OS (needs OS 4.5 or newer)", "err") end
  timer.start(0.06)
end
function Kit.buildMenu()                           -- (again after a launcher loads another app)
  pcall(function()
    local menu = { { "Go to" } }
    if #Kit.apps > 1 or Kit.homeApp then table.insert(menu[1], { "Home (all apps)", function() Kit.goHome() end }) end
    table.insert(menu[1], { "Wi-Fi page", function() if S.app then Kit.goPageId("wifi") end end })
    table.insert(menu[1], { "Phone setup QR", function() if S.app then Kit.goPageId("wifi") end; Kit.send("PHONE") end })
    table.insert(menu[1], { "Reconnect device", function() link:reconnect(); Kit.status("Searching...", "info") end })
    for _, a in ipairs(Kit.apps) do
      if a.menu then
        local m = { a.name }
        for _, it in ipairs(a.menu) do m[#m + 1] = { it[1], function() if S.app == a then it[2]() end end } end
        menu[#menu + 1] = m
      end
    end
    toolpalette.register(menu)
  end)
end
function on.timer()
  S.background = true
  if link then link:tick() end
  local a = S.app
  if a and a.tick then a.tick(now()) end
  S.background = false
  if S.dirty or (a and a.animating and a.animating()) or S.toast or S.modal or (now() - S.lastPaint > 1000 and not quiet()) then
    platform.window:invalidate()
  end
end
function on.construction() Kit.start() end
function on.activate() Kit.start() end
end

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

-- ===========================================================================
-- Arcade: Pong, Tic Tac Toe, Connect 4 and Battleship. Play the calculator, or a
-- friend over Wi-Fi with a 4 letter match code (needs firmware cap "bus").
--   wire (bus channel g.<code>):  j = guest is here   s<game> = host starts
--   m<data> = a move   q = left the match   r = rematch
-- ===========================================================================
do
local T = {
  bg = { 7, 5, 26 }, card = { 24, 20, 60 }, card2 = { 44, 36, 100 }, line = { 80, 70, 150 },
  text = { 255, 255, 255 }, muted = { 200, 200, 255 }, faint = { 150, 150, 210 },
  accent = { 255, 61, 203 }, accentText = { 255, 255, 255 }, ok = { 60, 240, 140 }, warn = { 255, 233, 74 }, err = { 255, 90, 90 },
  headBg = { 7, 5, 26 }, headText = { 255, 61, 203 }, headFaint = { 150, 150, 210 }, font = "sansserif",
}
local CYAN, YEL, WHITE = { 35, 230, 255 }, { 255, 233, 74 }, { 255, 255, 255 }
local A = { game = nil, mode = nil, me = 1, code = nil, state = "lobby", lst = { sel = 1, top = 0 }, lastJ = 0, msg = "", wins = 0, losses = 0 }
local GAMES, ORDER = {}, { "pong", "ttt", "c4", "ship" }
local rnd = math.random

local function chan() return "g." .. A.code end
local function tell(data, fast)
  if A.mode ~= "net" then return end
  local text = "BUS SEND " .. chan() .. "\t" .. data
  if fast then Kit.post(text) else Kit.send(text) end
end
local function finish(won, draw)
  if A.over then return end
  A.over = true
  if draw then A.msg = "Draw!"
  elseif won then A.msg = "You win!"; A.wins = A.wins + 1
  else A.msg = "You lose"; A.losses = A.losses + 1 end
  Kit.save("arc_w", A.wins); Kit.save("arc_l", A.losses)
end
local function startGame(id, mode, me)
  A.game, A.mode, A.me, A.state, A.over, A.msg = GAMES[id], mode, me, "play", false, ""
  A.t0 = Kit.now()
  A.game.start()
  Kit.redraw()
end
local function leave(silent)
  if A.mode == "net" or A.state == "host" or A.state == "join" then
    if not silent and A.code then tell("q"); if A.mode ~= "net" then Kit.send("BUS SEND " .. chan() .. "\tq") end end
    if A.code then Kit.send("BUS LEAVE " .. chan()) end
  end
  A.game, A.mode, A.code, A.state, A.over = nil, nil, nil, "lobby", false
  Kit.redraw()
end

-- ---------------------------------------------------------------------------
-- Pong: each side decides its own paddle hits, so lag never makes you miss
-- ---------------------------------------------------------------------------
do
  local P = { name = "Pong", fast = true }
  local FW, FH, PH, PW = 300, 150, 30, 5
  local b, pad, score, lastSend, lastY
  local function serve(dir)
    local a = (rnd() - 0.5) * 1.0
    b = { x = FW / 2, y = FH / 2, vx = dir * 150 * math.cos(a), vy = 150 * math.sin(a), wait = 700 }
  end
  local function ballMsg() return string.format("mb%d,%d,%d,%d,%d,%d", b.x, b.y, b.vx, b.vy, score[1], score[2]) end
  function P.start() pad = { FH / 2, FH / 2 }; score = { 0, 0 }; lastSend, lastY = 0, -1; serve(A.me == 1 and 1 or -1); if A.mode == "net" and A.me == 1 then tell(ballMsg()) end end
  local function movePad(d) pad[A.me] = Kit.clamp(pad[A.me] + d, PH / 2, FH - PH / 2) end
  function P.up() movePad(-14) end
  function P.down() movePad(14) end
  function P.mouseMove(x, y) pad[A.me] = Kit.clamp((y - 44) * FH / 150, PH / 2, FH - PH / 2); Kit.redraw() end
  function P.tick(dt)
    if A.over then return end
    local me, op = A.me, 3 - A.me
    if A.mode == "cpu" then                                   -- the calculator plays the other paddle
      local target = (b.vx > 0) == (op == 2) and b.y or FH / 2
      local d = Kit.clamp(target - pad[op], -95 * dt, 95 * dt)
      pad[op] = Kit.clamp(pad[op] + d, PH / 2, FH - PH / 2)
    end
    if b.wait > 0 then b.wait = b.wait - dt * 1000 return end
    b.x, b.y = b.x + b.vx * dt, b.y + b.vy * dt
    if b.y < 3 then b.y = 3; b.vy = math.abs(b.vy) elseif b.y > FH - 3 then b.y = FH - 3; b.vy = -math.abs(b.vy) end
    for side = 1, 2 do
      local mine = (side == me) or A.mode == "cpu"
      local edge = side == 1 and (12 + PW) or (FW - 12 - PW)
      local toward = (side == 1 and b.vx < 0) or (side == 2 and b.vx > 0)
      if toward and ((side == 1 and b.x <= edge) or (side == 2 and b.x >= edge)) then
        if not mine then b.x = edge; b.frozen = true          -- wait for the other calculator to say what happened
        elseif math.abs(b.y - pad[side]) <= PH / 2 + 4 then
          local sp = math.min(330, math.sqrt(b.vx * b.vx + b.vy * b.vy) * 1.06)
          local ang = (b.y - pad[side]) / (PH / 2) * 0.9
          b.vx = (side == 1 and 1 or -1) * sp * math.cos(ang); b.vy = sp * math.sin(ang); b.x = edge
          tell(ballMsg())
        elseif (side == 1 and b.x < -6) or (side == 2 and b.x > FW + 6) then
          score[3 - side] = score[3 - side] + 1
          if score[3 - side] >= 7 then finish(3 - side == me) end
          serve(side == 1 and -1 or 1)
          tell(ballMsg())
        end
      end
    end
    if A.mode == "net" and Kit.now() - lastSend > 150 and math.abs(pad[me] - lastY) > 1 then
      lastSend, lastY = Kit.now(), pad[me]; tell(string.format("mp%d", pad[me]), true)
    end
  end
  function P.onMsg(d)
    if d:sub(1, 1) == "p" then pad[3 - A.me] = tonumber(d:sub(2)) or pad[3 - A.me]
    elseif d:sub(1, 1) == "b" then
      local x, y, vx, vy, s1, s2 = d:match("^b(-?%d+),(-?%d+),(-?%d+),(-?%d+),(%d+),(%d+)$")
      if x then
        b = { x = tonumber(x), y = tonumber(y), vx = tonumber(vx), vy = tonumber(vy), wait = 0 }
        if tonumber(s1) + tonumber(s2) > score[1] + score[2] then b.wait = 600 end
        score = { tonumber(s1), tonumber(s2) }
        if score[1] >= 7 or score[2] >= 7 then finish(score[A.me] >= 7) end
      end
    end
  end
  function P.paint(gc, x0, y0)
    local sx = 1
    Kit.rgb(gc, CYAN); gc:drawRect(x0, y0, FW, FH)
    for y = 0, FH - 6, 12 do gc:fillRect(x0 + FW / 2 - 1, y0 + y + 2, 2, 6) end
    Kit.textC(gc, tostring(score[1]), x0 + FW * 0.3, y0 + 6, YEL, 24, "b")
    Kit.textC(gc, tostring(score[2]), x0 + FW * 0.7, y0 + 6, YEL, 24, "b")
    Kit.rgb(gc, WHITE)
    gc:fillRect(x0 + 12, y0 + pad[1] - PH / 2, PW, PH); gc:fillRect(x0 + FW - 12 - PW, y0 + pad[2] - PH / 2, PW, PH)
    if b.wait <= 0 or math.floor(Kit.now() / 150) % 2 == 0 then gc:fillRect(x0 + b.x - 3, y0 + b.y - 3, 6, 6) end
    Kit.text(gc, A.me == 1 and "YOU" or "THEM", x0 + 4, y0 + FH + 2, CYAN, 7, "b")
    Kit.textR(gc, A.me == 2 and "YOU" or (A.mode == "cpu" and "CALCULATOR" or "THEM"), x0 + FW - 4, y0 + FH + 2, CYAN, 7, "b")
    Kit.textC(gc, "up / down or touchpad   first to 7", x0 + FW / 2, y0 + FH + 2, T.faint, 7)
  end
  GAMES.pong = P
end

-- ---------------------------------------------------------------------------
-- shared for the turn based games
-- ---------------------------------------------------------------------------
local turn, cur
local function myTurn() return turn == A.me and not A.over end
local function turnLine(gc, y)
  local s = A.over and "" or (turn == A.me and "Your turn" or (A.mode == "cpu" and "Calculator is thinking..." or "Waiting for the other player..."))
  Kit.textC(gc, s, Kit.W / 2, y, turn == A.me and YEL or T.faint, 9, "b")
end

-- Tic Tac Toe
do
  local G = { name = "Tic Tac Toe" }
  local bd, cpuAt
  local LINES = { { 1, 2, 3 }, { 4, 5, 6 }, { 7, 8, 9 }, { 1, 4, 7 }, { 2, 5, 8 }, { 3, 6, 9 }, { 1, 5, 9 }, { 3, 5, 7 } }
  local function winner()
    for _, l in ipairs(LINES) do if bd[l[1]] ~= 0 and bd[l[1]] == bd[l[2]] and bd[l[2]] == bd[l[3]] then return bd[l[1]], l end end
    for i = 1, 9 do if bd[i] == 0 then return nil end end
    return 0
  end
  local function place(i, who)
    bd[i] = who; turn = 3 - who
    local w = winner()
    if w then finish(w == A.me, w == 0) end
  end
  local function cpuMove()
    local me = 3 - A.me
    for _, who in ipairs({ me, A.me }) do                     -- win, else block
      for _, l in ipairs(LINES) do
        local n, empty = 0, nil
        for _, i in ipairs(l) do if bd[i] == who then n = n + 1 elseif bd[i] == 0 then empty = i end end
        if n == 2 and empty then return empty end
      end
    end
    if bd[5] == 0 then return 5 end
    local free = {}
    for i = 1, 9 do if bd[i] == 0 then free[#free + 1] = i end end
    return free[rnd(#free)]
  end
  function G.start() bd = { 0, 0, 0, 0, 0, 0, 0, 0, 0 }; turn, cur, cpuAt = 1, 5, nil end
  function G.left() if cur % 3 ~= 1 then cur = cur - 1 end end
  function G.right() if cur % 3 ~= 0 then cur = cur + 1 end end
  function G.up() if cur > 3 then cur = cur - 3 end end
  function G.down() if cur < 7 then cur = cur + 3 end end
  function G.enter() if myTurn() and bd[cur] == 0 then place(cur, A.me); tell("m" .. cur) end end
  function G.onMsg(d) local i = tonumber(d); if i and bd[i] == 0 and turn ~= A.me then place(i, 3 - A.me) end end
  function G.tick()
    if A.mode == "cpu" and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 600)
      if Kit.now() > cpuAt then cpuAt = nil; place(cpuMove(), 3 - A.me) end
    end
  end
  function G.paint(gc, x0, y0)
    local s, ox, oy = 44, Kit.W / 2 - 66, y0 + 2
    local _, wl = winner()
    for i = 1, 9 do
      local cx, cy = ox + ((i - 1) % 3) * s, oy + math.floor((i - 1) / 3) * s
      Kit.rgb(gc, T.card); Kit.rrect(gc, cx + 1, cy + 1, s - 3, s - 3, 5)
      if i == cur and not A.over then Kit.rgb(gc, YEL); Kit.rframe(gc, cx + 1, cy + 1, s - 3, s - 3, 5) end
      local hot = wl and (wl[1] == i or wl[2] == i or wl[3] == i)
      if bd[i] == 1 then
        Kit.rgb(gc, hot and YEL or T.accent); gc:setPen("medium", "smooth")
        gc:drawLine(cx + 10, cy + 10, cx + s - 12, cy + s - 12); gc:drawLine(cx + s - 12, cy + 10, cx + 10, cy + s - 12); gc:setPen("thin", "smooth")
      elseif bd[i] == 2 then
        Kit.rgb(gc, hot and YEL or CYAN); gc:setPen("medium", "smooth"); gc:drawArc(cx + 9, cy + 9, s - 20, s - 20, 0, 360); gc:setPen("thin", "smooth")
      end
    end
    Kit.text(gc, "You are " .. (A.me == 1 and "X" or "O"), 8, oy + 4, A.me == 1 and T.accent or CYAN, 9, "b")
    turnLine(gc, oy + 3 * s + 3)
  end
  GAMES.ttt = G
end

-- Connect 4
do
  local G = { name = "Connect 4" }
  local bd, cpuAt, win
  local function at(c, r) return (c < 1 or c > 7 or r < 1 or r > 6) and -1 or bd[(r - 1) * 7 + c] end
  local function drop(c, who, test)
    for r = 6, 1, -1 do
      if at(c, r) == 0 then if not test then bd[(r - 1) * 7 + c] = who end return r end
    end
  end
  local function wins(c, r, who)
    for _, d in ipairs({ { 1, 0 }, { 0, 1 }, { 1, 1 }, { 1, -1 } }) do
      local n, cells = 1, { { c, r } }
      for sgn = -1, 1, 2 do
        local x, y = c + d[1] * sgn, r + d[2] * sgn
        while at(x, y) == who do n = n + 1; cells[#cells + 1] = { x, y }; x, y = x + d[1] * sgn, y + d[2] * sgn end
      end
      if n >= 4 then return cells end
    end
  end
  local function play(c, who)
    local r = drop(c, who)
    if not r then return false end
    turn = 3 - who
    win = wins(c, r, who)
    if win then finish(who == A.me)
    else
      local full = true
      for i = 1, 7 do if at(i, 1) == 0 then full = false end end
      if full then finish(false, true) end
    end
    return true
  end
  local function cpuMove()
    local me = 3 - A.me
    for _, who in ipairs({ me, A.me }) do
      for c = 1, 7 do
        local r = drop(c, who, true)
        if r then bd[(r - 1) * 7 + c] = who; local w = wins(c, r, who); bd[(r - 1) * 7 + c] = 0; if w then return c end end
      end
    end
    local pref = { 4, 3, 5, 2, 6, 1, 7 }
    local ok = {}
    for _, c in ipairs(pref) do if drop(c, me, true) then ok[#ok + 1] = c end end
    return ok[math.min(#ok, rnd(3))]
  end
  function G.start() bd = {}; for i = 1, 42 do bd[i] = 0 end; turn, cur, cpuAt, win = 1, 4, nil, nil end
  function G.left() cur = math.max(1, cur - 1) end
  function G.right() cur = math.min(7, cur + 1) end
  function G.enter() if myTurn() and play(cur, A.me) then tell("m" .. cur) end end
  function G.down() G.enter() end
  function G.onMsg(d) local c = tonumber(d); if c and turn ~= A.me then play(c, 3 - A.me) end end
  function G.tick()
    if A.mode == "cpu" and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 600)
      if Kit.now() > cpuAt then cpuAt = nil; play(cpuMove(), 3 - A.me) end
    end
  end
  function G.paint(gc, x0, y0)
    local s, ox, oy = 21, Kit.W / 2 - 74, y0 + 14
    if myTurn() then Kit.rgb(gc, A.me == 1 and T.accent or YEL); gc:fillArc(ox + (cur - 1) * s + 3, oy - 14, s - 7, s - 7, 0, 360) end
    Kit.rgb(gc, { 30, 60, 200 }); Kit.rrect(gc, ox - 3, oy - 1, 7 * s + 5, 6 * s + 3, 6)
    for r = 1, 6 do for c = 1, 7 do
      local v = at(c, r)
      local hot = false
      if win then for _, w in ipairs(win) do if w[1] == c and w[2] == r then hot = true end end end
      Kit.rgb(gc, v == 0 and T.bg or (v == 1 and T.accent or YEL))
      gc:fillArc(ox + (c - 1) * s + 2, oy + (r - 1) * s + 2, s - 5, s - 5, 0, 360)
      if hot then Kit.rgb(gc, WHITE); gc:fillArc(ox + (c - 1) * s + 7, oy + (r - 1) * s + 7, s - 15, s - 15, 0, 360) end
    end end
    Kit.text(gc, "You", 8, oy + 4, A.me == 1 and T.accent or YEL, 9, "b")
    Kit.text(gc, "left / right, enter", 8, oy + 18, T.faint, 7)
    turnLine(gc, oy + 6 * s + 5)
  end
  GAMES.c4 = G
end

-- Battleship
do
  local G = { name = "Battleship" }
  local N, SHIPS = 8, { 4, 3, 3, 2 }
  local mine, shots, theirs, ready, oppReady, left, cpuAt, cpuBoard, cpuLeft, last
  local function placeFleet()
    local g = {}
    for i = 1, N * N do g[i] = 0 end
    for id, len in ipairs(SHIPS) do
      local done = false
      while not done do
        local horiz, c, r = rnd(2) == 1, rnd(N), rnd(N)
        local ok = true
        for k = 0, len - 1 do
          local x, y = c + (horiz and k or 0), r + (horiz and 0 or k)
          if x > N or y > N or g[(y - 1) * N + x] ~= 0 then ok = false end
        end
        if ok then for k = 0, len - 1 do g[(r + (horiz and 0 or k) - 1) * N + c + (horiz and k or 0)] = id end; done = true end
      end
    end
    return g
  end
  local function hitOn(g, i, hits)      -- returns 0 miss, 1 hit, 2 sunk
    local id = g[i]
    if id == 0 then return 0 end
    hits[i] = true
    for k = 1, N * N do if g[k] == id and not hits[k] then return 1 end end
    return 2
  end
  local function mark(i, res)
    theirs[i] = res
    if res == 2 then left = left - 1 end
    last = res == 0 and "Miss" or (res == 1 and "Hit!" or "Sunk!")
    if left == 0 then finish(true) end
    turn = (res == 0) and (3 - A.me) or A.me
  end
  local function incoming(i)
    local res = hitOn(mine, i, shots)
    if res == 0 then shots[i] = true end
    local alive = false
    for k = 1, N * N do if mine[k] ~= 0 and not shots[k] then alive = true end end
    if not alive then finish(false) end
    turn = (res == 0) and A.me or (3 - A.me)
    return res
  end
  function G.start()
    mine, shots, theirs, ready, oppReady, left, last = placeFleet(), {}, {}, false, A.mode == "cpu", #SHIPS, nil
    cpuBoard, cpuLeft = placeFleet(), {}
    turn, cur = 1, 1
  end
  function G.left() if (cur - 1) % N > 0 then cur = cur - 1 end end
  function G.right() if (cur - 1) % N < N - 1 then cur = cur + 1 end end
  function G.up() if cur > N then cur = cur - N end end
  function G.down() if cur <= N * (N - 1) then cur = cur + N end end
  function G.charIn(ch) if not ready and (ch == "r" or ch == "R") then mine = placeFleet() end end
  function G.enter()
    if not ready then ready = true; tell("mk") return end
    if not (oppReady and myTurn()) or theirs[cur] then return end
    if A.mode == "cpu" then mark(cur, hitOn(cpuBoard, cur, cpuLeft))
    else tell("mf" .. cur); turn = 0 end                     -- wait for the answer
  end
  function G.onMsg(d)
    local k = d:sub(1, 1)
    if k == "k" then oppReady = true
    elseif k == "f" then local i = tonumber(d:sub(2)); if i then tell("mh" .. i .. "," .. incoming(i)) end
    elseif k == "h" then local i, res = d:match("^h(%d+),(%d)$"); if i then mark(tonumber(i), tonumber(res)) end end
  end
  function G.tick()
    if A.mode == "cpu" and ready and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 700)
      if Kit.now() > cpuAt then
        cpuAt = nil
        local free = {}
        for i = 1, N * N do if not shots[i] then free[#free + 1] = i end end
        incoming(free[rnd(#free)])
      end
    end
  end
  local function grid(gc, ox, oy, s, own)
    for i = 1, N * N do
      local cx, cy = ox + ((i - 1) % N) * s, oy + math.floor((i - 1) / N) * s
      local c = T.card
      if own then
        if mine[i] ~= 0 then c = shots[i] and T.err or { 120, 130, 170 } elseif shots[i] then c = T.card2 end
      else
        if theirs[i] == 0 then c = T.card2 elseif theirs[i] then c = theirs[i] == 2 and YEL or T.accent end
      end
      Kit.rgb(gc, c); gc:fillRect(cx, cy, s - 1, s - 1)
      if not own and theirs[i] == 0 then Kit.rgb(gc, WHITE); gc:fillRect(cx + s / 2 - 2, cy + s / 2 - 2, 3, 3) end
      if not own and i == cur and ready and not A.over then Kit.rgb(gc, WHITE); gc:drawRect(cx, cy, s - 2, s - 2) end
      if own and shots[i] and mine[i] == 0 then Kit.rgb(gc, WHITE); gc:fillRect(cx + s / 2 - 1, cy + s / 2 - 1, 2, 2) end
    end
  end
  function G.paint(gc, x0, y0)
    Kit.text(gc, "YOUR FLEET", 10, y0, CYAN, 7, "b"); grid(gc, 10, y0 + 12, 13, true)
    Kit.text(gc, "THEIR WATERS", 136, y0, T.accent, 7, "b"); grid(gc, 136, y0 + 12, 19, false)
    local y = y0 + 122
    if not ready then
      Kit.text(gc, "r: shuffle ships", 10, y, T.muted, 8); Kit.text(gc, "enter: ready", 10, y + 12, YEL, 8, "b")
    elseif not oppReady then Kit.text(gc, "Waiting for them...", 10, y, T.faint, 8)
    else
      Kit.text(gc, last or "", 10, y, YEL, 9, "b")
      Kit.text(gc, A.over and "" or (turn == A.me and "Your shot" or "Their shot"), 10, y + 13, turn == A.me and YEL or T.faint, 8, "b")
      Kit.text(gc, left .. " ships left", 10, y + 25, T.faint, 7)
    end
  end
  GAMES.ship = G
end

-- ---------------------------------------------------------------------------
-- lobby + page
-- ---------------------------------------------------------------------------
local Play = { id = "play", name = "Play" }
local function lobbyRows()
  local rows = {}
  for _, id in ipairs(ORDER) do
    rows[#rows + 1] = { kind = "head", text = GAMES[id].name:upper() }
    rows[#rows + 1] = { kind = "act", act = "cpu", game = id, text = "Play the calculator" }
    rows[#rows + 1] = { kind = "act", act = "host", game = id, text = "Host an online match" }
  end
  rows[#rows + 1] = { kind = "head", text = "JOIN A FRIEND" }
  rows[#rows + 1] = { kind = "act", act = "join", text = "Enter a match code...", right = A.wins .. " won  " .. A.losses .. " lost", rightColor = YEL }
  return rows
end
local function hostMatch(id)
  if not Kit.has("bus") then Kit.toast("Online play needs newer nternet-Link firmware", "err") return end
  local L = "ABCDEFGHJKLMNPQRSTUVWXYZ"
  A.code = ""
  for _ = 1, 4 do local k = rnd(#L); A.code = A.code .. L:sub(k, k) end
  A.state, A.hostGame = "host", id
  Kit.send("BUS JOIN " .. chan(), function(kind, data) if kind == "error" then Kit.toast(tostring(data), "err"); leave(true) end end)
end
local function joinMatch(code)
  code = code:upper():gsub("[^A-Z]", "")
  if #code ~= 4 then Kit.toast("Codes are 4 letters", "err") return end
  if not Kit.has("bus") then Kit.toast("Online play needs newer nternet-Link firmware", "err") return end
  A.code, A.state, A.lastJ = code, "join", 0
  Kit.send("BUS JOIN " .. chan(), function(kind, data) if kind == "error" then Kit.toast(tostring(data), "err"); leave(true) end end)
end
function Play.paint(gc)
  local W = Kit.W
  if A.state == "lobby" then Kit.list(gc, lobbyRows(), A.lst) return end
  if A.state == "host" or A.state == "join" then
    Kit.textC(gc, A.state == "host" and GAMES[A.hostGame].name or "Joining", W / 2, 44, CYAN, 11, "b")
    Kit.textC(gc, A.state == "host" and "Tell your friend this code" or "Looking for the host of", W / 2, 66, T.muted, 9)
    Kit.textC(gc, A.code, W / 2, 84, YEL, 24, "b")
    Kit.textC(gc, "Waiting" .. string.rep(".", math.floor(Kit.now() / 400) % 4), W / 2, 124, T.faint, 9)
    Kit.textC(gc, "esc: cancel", W / 2, 150, T.faint, 7)
    return
  end
  A.game.paint(gc, 9, Kit.HEADER + 4)
  if A.over then
    Kit.rgb(gc, T.bg); Kit.rrect(gc, W / 2 - 92, 76, 184, 56, 8)
    Kit.rgb(gc, T.accent); Kit.rframe(gc, W / 2 - 92, 76, 184, 56, 8)
    Kit.textC(gc, A.msg, W / 2, 82, YEL, 16, "b")
    Kit.textC(gc, "enter: play again     esc: lobby", W / 2, 112, T.muted, 8)
  end
end
local function fwd(name)
  return function(...)
    if A.state == "lobby" then
      if name == "up" then Kit.moveSel(lobbyRows(), A.lst, -1) elseif name == "down" then Kit.moveSel(lobbyRows(), A.lst, 1) end
      return
    end
    if A.state == "play" and not A.over and A.game[name] then A.game[name](...) end
  end
end
for _, n in ipairs({ "up", "down", "left", "right", "charIn", "mouseMove" }) do Play[n] = fwd(n) end
function Play.enter()
  if A.state == "lobby" then
    local r = lobbyRows()[A.lst.sel]
    if not r then return end
    if r.act == "cpu" then startGame(r.game, "cpu", 1)
    elseif r.act == "host" then hostMatch(r.game)
    elseif r.act == "join" then Kit.prompt("Match code", "Type the 4 letter code from your friend", "", false, joinMatch) end
  elseif A.state == "play" then
    if A.over then
      if A.mode == "net" then tell("r") end
      local id
      for k, g in pairs(GAMES) do if g == A.game then id = k end end
      startGame(id, A.mode, A.me)
    elseif A.game.enter then A.game.enter() end
  end
end
function Play.back()
  if A.state == "lobby" then return false end
  leave(); return true
end

local App = { id = "arcade", name = "Arcade", blurb = "Play friends", theme = T, pages = { Play }, noStatus = true }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, CYAN); gc:drawRect(x, y, w - 4, h)
  Kit.rgb(gc, WHITE); gc:fillRect(x + 5, y + 6, 3, 12); gc:fillRect(x + w - 12, y + 16, 3, 12); gc:fillRect(x + 44, y + 14, 4, 4)
end
function App.open()
  A.wins, A.losses = tonumber(Kit.load("arc_w", 0)) or 0, tonumber(Kit.load("arc_l", 0)) or 0
  math.randomseed(Kit.now())
end
function App.close() if A.state ~= "lobby" then leave() end end
function App.animating() return A.state ~= "lobby" and (A.state ~= "play" or A.game.fast or A.mode == "cpu") end
local lastT
function App.tick(t)
  local dt = math.min(0.2, (t - (lastT or t)) / 1000); lastT = t
  if A.state == "join" and t - A.lastJ > 2000 then A.lastJ = t; Kit.send("BUS SEND " .. chan() .. "\tj") end
  if A.state == "play" and A.game.tick then A.game.tick(dt) end
end
function App.onEvent(text)
  local ch, _, body = text:match("^BUS ([^\t]*)\t([^\t]*)\t(.*)$")
  if not ch or not A.code or ch ~= chan() then return end
  local k, d = body:sub(1, 1), body:sub(2)
  if k == "j" and A.state == "host" then
    Kit.send("BUS SEND " .. chan() .. "\ts" .. A.hostGame); startGame(A.hostGame, "net", 1)
  elseif k == "j" and A.state == "play" and A.mode == "net" and A.me == 1 and A.hostGame and Kit.now() - A.t0 > 3000 then   -- still asking: they missed the start, so start over together
    Kit.send("BUS SEND " .. chan() .. "\ts" .. A.hostGame); startGame(A.hostGame, "net", 1)
  elseif k == "s" and A.state == "join" and GAMES[d] then startGame(d, "net", 2)
  elseif k == "m" and A.state == "play" and A.mode == "net" then A.game.onMsg(d)
  elseif k == "r" and A.state == "play" and A.over then
    local id
    for kk, g in pairs(GAMES) do if g == A.game then id = kk end end
    startGame(id, "net", A.me)
  elseif k == "q" and A.state == "play" then Kit.toast("The other player left"); leave(true) end
  Kit.redraw()
end
App.menu = { { "Back to the lobby", function() if A.state ~= "lobby" then leave() end end } }
Kit.register(App)
end

-- ===========================================================================
-- Putt Online: 18 holes of minigolf for 2 to 4 calculators over Wi-Fi (needs firmware cap "bus").
-- Everyone plays the hole at the same time and sees the others' balls. The course and the ball physics
-- are the ones from Putt in https://github.com/nspired-Hackers/nspire-apps
--   wire (bus channel pt.<code>, the bus adds who sent it):
--   J<name>  let me in          L<first>.<last>|id=name|..  who is in the lobby (from the host)
--   S<first>.<last>.<hole>|id=name|..  play       B<id>  no room, or already playing
--   H<hole>.<stroke>.<x>.<y>.<angle>.<power>.<clock>  a putt      N<hole>  next hole      Q  left
--   P<hole>.<strokes>.<x>.<y>.<a aiming, r rolling, d done>.<clock>.<scores>  where I am (every 3 s, so a
--   lost message always heals)
-- ===========================================================================
do
local T = {
  bg = { 22, 58, 40 }, card = { 18, 44, 32 }, card2 = { 40, 92, 64 }, line = { 84, 140, 108 },
  text = { 245, 248, 248 }, muted = { 200, 226, 210 }, faint = { 160, 196, 176 },
  accent = { 255, 214, 90 }, accentText = { 40, 32, 0 }, ok = { 120, 230, 150 }, warn = { 255, 214, 90 }, err = { 255, 110, 96 },
  headBg = { 18, 44, 32 }, headText = { 255, 214, 90 }, headFaint = { 160, 196, 176 }, font = "sansserif",
}
local W, H, now, clamp = 318, 212, Kit.now, Kit.clamp
local BALL = { { 255, 255, 255 }, { 255, 120, 110 }, { 110, 190, 255 }, { 255, 206, 74 } }
local U = { clamp = clamp }                              -- the few drawing helpers the course code uses
function U.col(gc, c) Kit.rgb(gc, c) end
function U.rect(gc, x, y, w, h, c) Kit.rgb(gc, c); gc:fillRect(x, y, w, h) end
function U.disc(gc, x, y, r, c) Kit.rgb(gc, c); gc:fillArc(x - r, y - r, 2 * r, 2 * r, 0, 360) end
function U.box(gc, x, y, w, h, r, c) Kit.rgb(gc, c); Kit.rrect(gc, x, y, w, h, r) end
function U.poly(gc, p, c) Kit.rgb(gc, c); gc:fillPolygon(p) end
function U.line(gc, a, b, c, d, col, pen) Kit.rgb(gc, col); gc:setPen(pen or "thin", "smooth"); gc:drawLine(a, b, c, d); if pen then gc:setPen("thin", "smooth") end end
function U.mix(a, b, t) return { a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t } end
function U.text(gc, s, x, y, c, size, style, align)      -- align: nil left, 0 centred, 1 right
  s = tostring(s); gc:setFont("sansserif", style or "r", size); Kit.rgb(gc, c)
  if align then local w = gc:getStringWidth(s); x = align == 1 and x - w or x - w / 2 end
  gc:drawString(s, x, y, "top")
end

-- ---------------------------------------------------------------------------
-- the course
-- ---------------------------------------------------------------------------
local function R(x, y, w, h) return { x, y, x + w, y, x + w, y + h, x, y + h } end
-- o: edge of the green   b: blocks   sand / water / ice: areas   slope: {area, push x, push y}   mill: {x, y, length, speed}   move: {w, h, x1, y1, x2, y2, seconds}   port: {in x, y, out x, y}
local HOLES = {
  { "Warm Up", 2, { 50, 110 }, { 268, 110 }, o = R(24, 80, 270, 60) },
  { "Around the Corner", 2, { 48, 166 }, { 270, 54 }, o = { 24, 30, 294, 30, 294, 80, 80, 80, 80, 190, 24, 190 }, b = { { 24, 30, 58, 30, 24, 64 } } },
  { "The Post", 2, { 44, 110 }, { 274, 110 }, o = R(20, 50, 278, 120), b = { R(150, 90, 14, 40) } },
  { "Sand Trap", 3, { 44, 110 }, { 274, 110 }, o = R(20, 50, 278, 120), sand = { R(120, 50, 60, 82) }, b = { R(214, 90, 10, 80) } },
  { "Pond View", 3, { 44, 150 }, { 274, 70 }, o = R(20, 40, 278, 140), water = { R(110, 86, 100, 48) } },
  { "Windmill", 3, { 44, 110 }, { 280, 110 }, o = R(20, 60, 282, 100), b = { R(150, 60, 12, 34), R(150, 126, 12, 34) }, mill = { { 156, 110, 30, 1.5 } } },
  { "Downhill", 2, { 44, 60 }, { 274, 160 }, o = R(20, 36, 278, 148), slope = { { R(100, 36, 100, 148), 0, 70 } }, b = { R(200, 36, 10, 90) } },
  { "Zigzag", 4, { 44, 56 }, { 280, 164 }, o = R(20, 34, 282, 152), b = { R(80, 34, 10, 104), R(150, 82, 10, 104), R(220, 34, 10, 104) } },
  { "Portal", 2, { 46, 60 }, { 270, 60 }, o = R(20, 34, 278, 152), b = { R(150, 34, 12, 152) }, port = { { 60, 156, 250, 156 } } },
  { "Ice Rink", 3, { 44, 110 }, { 276, 60 }, o = R(20, 34, 282, 152), ice = { R(90, 34, 140, 152) }, b = { R(150, 84, 24, 24), R(200, 130, 24, 24) } },
  { "The Gate", 3, { 44, 110 }, { 280, 110 }, o = R(20, 60, 282, 100), b = { R(150, 60, 12, 30), R(150, 130, 12, 30) }, move = { { 12, 26, 150, 88, 150, 106, 1.6 } } },
  { "Island", 3, { 44, 110 }, { 262, 110 }, o = R(20, 34, 282, 152), water = { R(150, 34, 48, 60), R(150, 126, 48, 60), R(198, 34, 104, 26), R(198, 160, 104, 26) } },
  { "Hourglass", 3, { 44, 110 }, { 278, 110 }, o = { 20, 40, 302, 40, 302, 180, 20, 180 }, b = { { 90, 40, 230, 40, 160, 98 }, { 90, 180, 230, 180, 160, 122 } } },
  { "Uphill Battle", 3, { 44, 160 }, { 160, 56 }, o = R(20, 34, 282, 152), slope = { { R(90, 80, 140, 60), 0, 90 } }, sand = { R(90, 34, 34, 46) } },
  { "Double Mill", 4, { 40, 60 }, { 284, 160 }, o = R(20, 34, 282, 152), b = { R(100, 34, 10, 50), R(100, 140, 10, 46), R(210, 34, 10, 50), R(210, 140, 10, 46) }, mill = { { 105, 112, 25, 2 }, { 215, 112, 25, -2.4 } } },
  { "Pinball", 3, { 40, 110 }, { 284, 110 }, o = R(20, 34, 282, 152), b = { { 110, 60, 126, 76, 110, 92, 94, 76 }, { 110, 128, 126, 144, 110, 160, 94, 144 }, { 160, 94, 176, 110, 160, 126, 144, 110 }, { 212, 60, 228, 76, 212, 92, 196, 76 }, { 212, 128, 228, 144, 212, 160, 196, 144 } } },
  { "Conveyor", 4, { 44, 160 }, { 276, 160 }, o = R(20, 34, 282, 152), b = { R(150, 90, 14, 96) }, slope = { { R(90, 34, 60, 152), 0, -80 }, { R(164, 34, 60, 152), 0, 80 } }, water = { R(90, 34, 128, 14) } },
  { "The Big One", 5, { 40, 166 }, { 284, 50 }, o = R(20, 30, 284, 160), b = { R(74, 80, 10, 110), R(140, 30, 10, 104), R(206, 84, 10, 106) }, sand = { R(84, 150, 56, 40) }, water = { R(150, 30, 56, 30) }, mill = { { 111, 72, 24, 1.8 } }, move = { { 10, 30, 256, 34, 256, 90, 2 } } },
}
local function inside(p, x, y) local c, n = false, #p; local j = n - 1; for i = 1, n, 2 do if (p[i + 1] > y) ~= (p[j + 1] > y) and x < (p[j] - p[i]) * (y - p[i + 1]) / (p[j + 1] - p[i + 1]) + p[i] then c = not c end j = i end return c end
local function area(list, x, y) for _, p in ipairs(list or {}) do if inside(p, x, y) then return true end end end
local RAD, CUP = 3.2, 6
local function movers(h, t)
  local s = {}
  for _, m in ipairs(h.mill or {}) do for k = 0, 1 do local a = t * m[4] + k * math.pi / 2; local cx, cy = math.cos(a) * m[3], math.sin(a) * m[3]; s[#s + 1] = { m[1] - cx, m[2] - cy, m[1] + cx, m[2] + cy, spin = m } end end
  for _, m in ipairs(h.move or {}) do local k = 0.5 - 0.5 * math.cos(t * math.pi / m[7]); local x, y = m[3] + (m[5] - m[3]) * k, m[4] + (m[6] - m[4]) * k; s[#s + 1] = { x, y, x + m[1], y, box = m, x = x, y = y }; s[#s + 1] = { x + m[1], y, x + m[1], y + m[2] }; s[#s + 1] = { x + m[1], y + m[2], x, y + m[2] }; s[#s + 1] = { x, y + m[2], x, y } end
  return s
end
local function edges(h) if h.seg then return h.seg end h.seg = {}; local function add(p) local n = #p; for i = 1, n, 2 do local j = i + 2; if j > n then j = 1 end h.seg[#h.seg + 1] = { p[i], p[i + 1], p[j], p[j + 1] } end end add(h.o); for _, b in ipairs(h.b or {}) do add(b) end return h.seg end
local function hit(b, s)
  local ex, ey = s[3] - s[1], s[4] - s[2]; local L = ex * ex + ey * ey; local k = U.clamp(((b.x - s[1]) * ex + (b.y - s[2]) * ey) / L, 0, 1)
  local nx, ny = b.x - s[1] - ex * k, b.y - s[2] - ey * k; local d2 = nx * nx + ny * ny
  if d2 < RAD * RAD and d2 > 1e-9 then
    local d = math.sqrt(d2); nx, ny = nx / d, ny / d; b.x = b.x + nx * (RAD - d); b.y = b.y + ny * (RAD - d); local v = b.vx * nx + b.vy * ny
    if v < 0 then b.vx = b.vx - 1.78 * v * nx; b.vy = b.vy - 1.78 * v * ny end
    if s.spin then b.vx = b.vx + nx * 26; b.vy = b.vy + ny * 26 end
    return true
  end
end
-- one small step. returns "in", "wet" or "stop"
local function step(h, b, t, dt)
  b.x = b.x + b.vx * dt; b.y = b.y + b.vy * dt
  for _, s in ipairs(edges(h)) do hit(b, s) end
  if b.mv then for _, s in ipairs(b.mv) do hit(b, s) end end
  local v = math.sqrt(b.vx * b.vx + b.vy * b.vy); local dx, dy = h[4][1] - b.x, h[4][2] - b.y; local d = math.sqrt(dx * dx + dy * dy)
  if d < CUP and v < 190 then return "in" end
  if d < CUP + 3 and v < 230 then b.vx = b.vx + dx * 26 * dt * 8; b.vy = b.vy + dy * 26 * dt * 8 end
  if area(h.water, b.x, b.y) then return "wet" end
  local fr = area(h.sand, b.x, b.y) and 330 or area(h.ice, b.x, b.y) and 22 or 88; local push
  for _, s in ipairs(h.slope or {}) do if inside(s[1], b.x, b.y) then b.vx = b.vx + s[2] * dt; b.vy = b.vy + s[3] * dt; push = true; fr = 44 end end
  for _, p in ipairs(h.port or {}) do local ax, ay = b.x - p[1], b.y - p[2]; if ax * ax + ay * ay < 64 then b.x, b.y = p[3], p[4]; local q = math.max(v, 60) / math.max(v, 1); b.vx, b.vy = b.vx * q, b.vy * q; b.jump = true end end
  v = math.sqrt(b.vx * b.vx + b.vy * b.vy); local nv = math.max(0, v - fr * dt); if v > 0 then b.vx, b.vy = b.vx * nv / v, b.vy * nv / v end
  if nv < 2 and not push then b.vx, b.vy = 0, 0 return "stop" end
end
local function off(p, dx, dy) local q = {}; for i = 1, #p, 2 do q[i] = p[i] + dx; q[i + 1] = p[i + 1] + dy end q[#q + 1] = q[1]; q[#q + 1] = q[2]; return q end
local function ground(gc, h, t)
  U.poly(gc, off(h.o, 0, 4), { 12, 34, 24 }); U.poly(gc, off(h.o, 0, 0), { 96, 190, 104 })
  gc:clipRect("set", 20, 26, 284, 170); if #h.o == 8 then for i = 0, 6 do if i % 2 == 0 then local x = h.o[1] + i * (h.o[3] - h.o[1]) / 7; U.rect(gc, x, h.o[2], (h.o[3] - h.o[1]) / 7, h.o[6] - h.o[2], { 104, 200, 112 }) end end end gc:clipRect("reset")
  for _, s in ipairs(h.sand or {}) do U.poly(gc, off(s, 0, 0), { 236, 214, 150 }) end
  for _, s in ipairs(h.ice or {}) do U.poly(gc, off(s, 0, 0), { 196, 234, 248 }) end
  for _, s in ipairs(h.water or {}) do U.poly(gc, off(s, 0, 0), { 58, 150, 220 }); for i = 0, 2 do local x, y = s[1] + 8 + i * (s[3] - s[1]) / 3, s[2] + 6 + (i % 2) * 8; U.line(gc, x + math.sin(t * 2 + i) * 3, y, x + 10 + math.sin(t * 2 + i) * 3, y, { 170, 220, 250 }) end end
  for _, s in ipairs(h.slope or {}) do
    U.poly(gc, off(s[1], 0, 0), { 78, 168, 92 }); local d = s[3] > 0 and 1 or -1
    for x = s[1][1] + 14, s[1][3] - 8, 24 do for k = 0, 3 do local y = s[1][2] + ((k / 4 + t * 0.35 * d) % 1) * (s[1][6] - s[1][2]); if y > s[1][2] + 6 and y < s[1][6] - 6 then U.line(gc, x - 4, y - 3 * d, x, y + 2 * d, { 150, 224, 156 }); U.line(gc, x + 4, y - 3 * d, x, y + 2 * d, { 150, 224, 156 }) end end end
  end
  for _, p in ipairs(h.port or {}) do U.disc(gc, p[1], p[2], 9, { 90, 60, 200 }); U.disc(gc, p[1], p[2], 5, { 30, 16, 80 }); U.disc(gc, p[3], p[4], 9, { 255, 150, 60 }); U.disc(gc, p[3], p[4], 5, { 120, 50, 10 }) end
  U.disc(gc, h[4][1], h[4][2], CUP + 0.5, { 16, 30, 22 })
  gc:setPen("medium", "smooth"); U.col(gc, { 240, 236, 220 }); gc:drawPolyLine(off(h.o, 0, 0)); gc:setPen("thin", "smooth")
  for _, b in ipairs(h.b or {}) do U.poly(gc, off(b, 0, 3), { 96, 62, 36 }); U.poly(gc, off(b, 0, 0), { 190, 134, 84 }) end
  for _, s in ipairs(movers(h, t)) do if s.spin then U.line(gc, s[1], s[2], s[3], s[4], { 226, 70, 70 }, "thick"); U.disc(gc, s.spin[1], s.spin[2], 5, { 250, 240, 220 }) elseif s.box then U.box(gc, s.x, s.y, s.box[1], s.box[2], 3, { 226, 70, 70 }) end end
  local fx, fy = h[4][1], h[4][2]; U.line(gc, fx, fy, fx, fy - 24, { 240, 240, 240 }, "medium"); U.poly(gc, { fx, fy - 24, fx + 13, fy - 19, fx, fy - 14, fx, fy - 24 }, { 240, 70, 70 })
end

-- ---------------------------------------------------------------------------
-- the match
-- ---------------------------------------------------------------------------
local MAXV, MAXN, AWAY, HURRY, CARD, SKIP = 400, 10, 20000, 60000, 8000, 45000
local COURSES = { { "Full round", 1, 18 }, { "Front nine", 1, 9 }, { "Back nine", 10, 18 }, { "Quick three", 4, 6 } }
-- state: menu, join, lobby, play     st (while playing): aim, roll, done, card
local G = { state = "menu", list = {}, lst = { sel = 1, top = 0 }, course = 1, name = "", id = "", t = 0, a = 0, p = 0.5 }
local Play = { id = "play", name = "Play" }

local function chan() return "pt." .. G.code end
local function tell(text, fast)
  if not G.code then return end
  local cmd = "BUS SEND " .. chan() .. "\t" .. text
  if fast and Kit.has("post") then Kit.post(cmd) else Kit.send(cmd) end
end
local function clean(s) return (Kit.trim((s or ""):gsub("[^%w %.%-]", "")):sub(1, 9)) end
local function who(id) for i, q in ipairs(G.list) do if q.id == id then return q, i end end end
local function me() return (who(G.id)) end
local function here(q) return not q.gone and (q.id == G.id or now() - q.seen < AWAY) end
local function host() for _, q in ipairs(G.list) do if here(q) then return q end end end
local function amHost() local h = host(); return h and h.id == G.id end
local function roster() local s = {}; for _, q in ipairs(G.list) do s[#s + 1] = q.id .. "=" .. q.name end return table.concat(s, "|") end
local function newPlayer(id, name) return { id = id, name = name ~= "" and name or "Player", seen = now(), scores = {}, hole = 0, n = 0, x = 0, y = 0, vx = 0, vy = 0 } end
local function readRoster(s)
  local L = {}
  for id, name in s:gmatch("|(%w+)=([^|]*)") do if #L < 4 and #id <= 8 then L[#L + 1] = newPlayer(id, clean(name)) end end
  return L
end
local function par(a, b) local s = 0; for i = a, b do s = s + HOLES[i][2] end return s end
local function total(q, upTo) local s = 0; for i = G.first, upTo do s = s + (q.scores[i] or 0) end return s end

local function face()
  local b, h = me(), HOLES[G.no]
  G.a, G.p = math.atan2(h[4][2] - b.y, h[4][1] - b.x), 0.5
end
local function where(fast)                                -- tell the others where I am
  local q, s = me(), {}
  if not q then return end
  for i = G.first, G.no do local v = q.scores[i]; s[#s + 1] = v and ("%X"):format(v) or "-" end
  G.beat = now()
  tell(("P%d.%d.%d.%d.%s.%d.%s"):format(G.no, q.n, q.x * 10, q.y * 10, q.done and "d" or G.st == "roll" and "r" or "a", (G.t % 1000) * 100, table.concat(s)), fast)
end
local function setHole(no)
  G.no, G.h, G.t, G.st, G.lastOut, G.cardAt = no, HOLES[no], 0, "aim", nil, nil; G.skipped = nil
  for _, q in ipairs(G.list) do
    if q.id == G.id or q.hole < no then q.hole, q.x, q.y, q.vx, q.vy, q.n, q.done, q.roll, q.to = no, G.h[3][1], G.h[3][2], 0, 0, 0, false, false, nil end
  end
  G.trail = {}; face(); where(true)
end
local function goTo(no)                                   -- the group has moved on
  local q = me()
  for i = G.first, no - 1 do if not q.scores[i] then q.scores[i] = MAXN end end
  setHole(no)
end
local function begin(first, last, no)
  G.first, G.last, G.state = first, last, "play"; Play.full = true
  for _, q in ipairs(G.list) do q.seen = now() end
  Kit.toast("Everyone plays at once. Good luck!")
  goTo(no)
end
local function leave(quiet)
  if G.code then
    if not quiet and G.state ~= "join" then tell("Q") end
    Kit.send("BUS LEAVE " .. chan())
  end
  G.state, G.code, G.list, Play.full = "menu", nil, {}, false
  Kit.redraw()
end
local function finishHole(n)
  local q = me(); q.done, q.n, q.scores[G.no], G.st, G.doneAt = true, n, n, "done", now(); where()
end
local function waiting()                                  -- how many are still on this hole
  local n = 0
  for _, q in ipairs(G.list) do if here(q) and (q.hole < G.no or (q.hole == G.no and not q.done)) then n = n + 1 end end
  return n
end
local function onward()
  if G.no < G.last then tell("N" .. G.no + 1); goTo(G.no + 1) else G.st, G.cardAt, G.skipped = "card", now(), true end
end
local function canSkip() return G.st == "done" and now() - G.doneAt > SKIP end   -- nobody should be stuck behind a player who walked off

-- the ball: mine is worked out here, the others are drawn from their putts and corrected when they stop
local function roll(q, dt, t)
  local n = clamp(math.ceil(math.sqrt(q.vx ^ 2 + q.vy ^ 2) * dt / 2.4), 1, 18)
  for i = 1, n do
    q.mv = movers(G.h, t + i * dt / n)
    local r = step(G.h, q, t, dt / n)
    if r then return r end
  end
end
local function tickPlay(dt)
  G.t = G.t + dt
  for _, q in ipairs(G.list) do
    if q.id ~= G.id and q.hole == G.no then
      if q.roll then
        local r = roll(q, dt, G.t)
        if r == "wet" then q.x, q.y = q.ox, q.oy end
        if r == "in" then q.x, q.y = G.h[4][1], G.h[4][2] end
        if r or now() - q.roll > 15000 then q.roll, q.vx, q.vy = false, 0, 0 end
      elseif q.to then
        local k = math.min(1, dt * 9); q.x, q.y = q.x + (q.to[1] - q.x) * k, q.y + (q.to[2] - q.y) * k
      end
    end
  end
  local b = me()
  if G.st == "roll" then
    G.rt = G.rt + dt
    local r = roll(b, dt, G.t)
    G.trail[#G.trail + 1] = { b.x, b.y }; if #G.trail > 9 then table.remove(G.trail, 1) end
    if r == "in" then
      local d = b.n - G.h[2]
      Kit.toast(b.n == 1 and "Hole in one!" or d <= -2 and "Eagle!" or d == -1 and "Birdie!" or d == 0 and "Par" or d == 1 and "Bogey" or "+" .. d)
      b.x, b.y = G.h[4][1], G.h[4][2]; finishHole(b.n)
    elseif r or G.rt > 14 then
      b.vx, b.vy = 0, 0
      if r == "wet" then b.x, b.y = b.ox, b.oy; b.n = b.n + 1; Kit.toast("Splash! One stroke penalty", "err") end
      if b.n >= MAXN then Kit.toast("10 strokes, moving on"); finishHole(MAXN) else G.st = "aim"; face(); where() end
    end
  end
  local left = waiting()
  if left == 0 and G.st == "done" then G.st, G.cardAt = "card", now() end
  if left > 0 and G.st == "card" and not G.skipped then G.st = "done" end   -- somebody came back
  if left == 1 and #G.list > 1 then G.lastOut = G.lastOut or now() elseif left ~= 1 then G.lastOut = nil end
  if G.st == "card" and G.no < G.last and amHost() and now() - G.cardAt > CARD then onward()
  elseif G.lastOut and now() - G.lastOut > HURRY and b.done and amHost() then
    onward()
  elseif G.lastOut and now() - G.lastOut > HURRY and not b.done and G.st == "aim" then Kit.toast("Time is up on this hole", "err"); finishHole(MAXN) end
  if now() - (G.beat or 0) > 3000 then where(true) end
end
local function putt()
  local b = me()
  b.ox, b.oy = b.x, b.y
  b.vx, b.vy, b.n = math.cos(G.a) * MAXV * G.p, math.sin(G.a) * MAXV * G.p, b.n + 1
  G.st, G.rt, G.trail = "roll", 0, {}
  tell(("H%d.%d.%d.%d.%d.%d.%d"):format(G.no, b.n, b.x * 10, b.y * 10, G.a * 1000, G.p * 1000, (G.t % 1000) * 100))
end

-- ---------------------------------------------------------------------------
-- lobby
-- ---------------------------------------------------------------------------
local function joinBus(after)
  Kit.send("BUS ID", function(kind, data) if kind == "status" then G.id = data:match("^BUS ID (%w+)") or G.id end end)
  Kit.send("BUS JOIN " .. chan(), function(kind, data)
    if kind == "error" then Kit.toast(tostring(data), "err"); leave(true) elseif after then after() end
  end)
end
local function needName(go)
  if not Kit.has("bus") then Kit.toast(Kit.S.ready and "Online play needs newer nternet-Link firmware" or "Plug in an nternet-Link to play online", "err") return end
  if G.name ~= "" then go() return end
  Kit.prompt("Your name", "What the other players see, up to 9 letters", "", false, function(t)
    G.name = clean(t); if G.name == "" then G.name = "Player" end
    Kit.save("putt_nm", G.name); go()
  end)
end
local function showLobby() local c = COURSES[G.course]; tell(("L%d.%d|%s"):format(c[2], c[3], roster())); G.said = now() end
local function hostRound()
  local L = "ABCDEFGHJKLMNPQRSTUVWXYZ"
  G.code = ""
  for _ = 1, 4 do local k = math.random(#L); G.code = G.code .. L:sub(k, k) end
  G.state, G.boss, G.list = "lobby", true, {}
  joinBus(function() G.list = { newPlayer(G.id, G.name) }; showLobby(); Kit.redraw() end)
end
local function joinRound(code)
  code = code:upper():gsub("[^A-Z]", "")
  if #code ~= 4 then Kit.toast("Codes are 4 letters", "err") return end
  G.code, G.state, G.boss, G.list, G.hostId, G.asked = code, "join", false, {}, nil, 0
  G.since = now()
  joinBus()
end
local function menuRows()
  return {
    { kind = "head", text = "PLAY WITH 1 TO 3 FRIENDS" },
    { kind = "act", act = "host", text = "Host a round" },
    { kind = "act", act = "join", text = "Join with a code..." },
    { kind = "head", text = "SETTINGS" },
    { kind = "act", act = "course", text = "Holes when you host", right = COURSES[G.course][1], rightColor = T.accent },
    { kind = "act", act = "name", text = "Your name", right = G.name ~= "" and G.name or "not set", rightColor = T.accent },
    { kind = "head", text = "GOOD TO KNOW" },
    { kind = "note", text = "Every player needs an nternet-Link." },
    { kind = "note", text = "Anyone who has the code can join and see names." },
  }
end
local function paintLobby(gc)
  Kit.textC(gc, G.state == "join" and "Looking for round" or G.boss and "Tell your friends this code" or "You are in! Round", W / 2, 28, T.muted, 9)
  Kit.textC(gc, G.code or "", W / 2, 40, T.accent, 24, "b")
  for i = 1, 4 do
    local q, x, y = G.list[i], 40 + ((i - 1) % 2) * 122, 84 + math.floor((i - 1) / 2) * 30
    U.box(gc, x, y, 116, 25, 7, T.card)
    U.disc(gc, x + 14, y + 12, 5, q and BALL[i] or T.line)
    U.text(gc, q and q.name or "open", x + 26, y + 4, q and T.text or T.line, 11, q and "b" or "r")
  end
  local c = COURSES[G.course]
  Kit.textC(gc, G.state == "join" and "Waiting" .. string.rep(".", math.floor(now() / 400) % 4) or not G.boss and "Waiting for the host to start"
    or #G.list < 2 and "Waiting for players" .. string.rep(".", math.floor(now() / 400) % 4) or "enter: start the " .. c[1]:lower(), W / 2, 154, (G.boss and #G.list > 1) and T.accent or T.muted, 11, "b")
  if G.state == "join" and now() - G.since > 12000 then Kit.textC(gc, "No answer yet. Is the code right, and the host still waiting?", W / 2, 172, T.accent, 7) end
  Kit.textC(gc, "esc: leave", W / 2, 186, T.faint, 7)
end

-- ---------------------------------------------------------------------------
-- drawing a hole and the scorecard
-- ---------------------------------------------------------------------------
local function paintHole(gc)
  local h, b = G.h, me()
  Kit.rgb(gc, T.bg); gc:fillRect(0, 0, W, H)
  ground(gc, h, G.t)
  if G.st == "roll" then for i, q in ipairs(G.trail) do U.disc(gc, q[1], q[2], 1 + i * 0.18, U.mix({ 96, 190, 104 }, { 255, 255, 255 }, i / 14)) end end
  local mine, hx, open_ = 1, 214, 0
  for i, q in ipairs(G.list) do
    if q.id == G.id then mine = i
    elseif q.hole == G.no and here(q) and not (q.done and not q.roll) then
      U.disc(gc, q.x + 1, q.y + 1.5, RAD, { 30, 80, 44 }); U.disc(gc, q.x, q.y, RAD, BALL[i])
      gc:setFont("sansserif", "b", 7); local tw = gc:getStringWidth(q.name); local nx, ny = clamp(q.x - tw / 2, 5, W - tw - 5), math.max(22, q.y - 17); U.box(gc, nx - 3, ny, tw + 6, 11, 4, { 14, 40, 26 }); U.text(gc, q.name, nx, ny - 0.5, BALL[i], 7, "b")
    end
  end
  if G.st == "aim" then for i = 1, 8 do local d = 8 + i * (6 + G.p * 9); if i <= 2 + G.p * 6 then U.disc(gc, b.x + math.cos(G.a) * d, b.y + math.sin(G.a) * d, 1.6, { 255, 255, 255 }) end end end
  if not b.done then
    U.disc(gc, b.x + 1, b.y + 1.5, RAD + 0.4, { 30, 80, 44 }); U.disc(gc, b.x, b.y, RAD + 0.4, BALL[mine])
    if G.st == "aim" then Kit.rgb(gc, { 20, 50, 34 }); gc:drawArc(b.x - 5.5, b.y - 5.5, 11, 11, 0, 360) end
  end
  U.rect(gc, 0, 0, W, 20, T.card)
  gc:setFont("sansserif", "b", 11); U.text(gc, Kit.fit(gc, G.no .. "  " .. h[1], 146), 8, 2, T.text, 11, "b"); U.text(gc, "Par " .. h[2], 158, 4, T.faint, 9)
  local x = 200
  for i, q in ipairs(G.list) do
    if q.id ~= G.id then
      U.disc(gc, x, 10, 4, here(q) and BALL[i] or T.line)
      U.text(gc, not here(q) and "-" or (q.hole > G.no or q.done) and "in" or q.hole == G.no and q.n or 0, x + 7, 4, here(q) and T.text or T.line, 9, q.done and "b" or "r"); x = x + 25
    end
  end
  U.text(gc, "#" .. b.n + (G.st == "aim" and 1 or 0), W - 8, 3, T.accent, 11, "b", 1)
  U.rect(gc, 0, 198, W, 14, T.card)
  if G.st == "aim" then
    U.box(gc, 8, 201, 90, 8, 4, T.line); U.box(gc, 8, 201, math.max(8, 90 * G.p), 8, 4, U.mix({ 95, 208, 138 }, { 255, 90, 80 }, G.p))
  end
  local note = G.st == "aim" and "arrows: aim, power   enter: hit" or G.st == "done" and (canSkip() and "enter: do not wait for " or "Waiting for ") .. waiting() .. " more" or ""
  if G.lastOut and waiting() == 1 then local s = math.max(0, math.ceil((HURRY - (now() - G.lastOut)) / 1000)); if s <= 45 then note = (b.done and "Next hole in " or "Last one out! ") .. s .. " s" end end
  U.text(gc, note, W - 8, 198, G.lastOut and not b.done and T.accent or T.faint, 7, "r", 1)
end
local function paintCard(gc)
  Kit.rgb(gc, T.bg); gc:fillRect(0, 0, W, H)
  U.rect(gc, 0, 0, W, 20, T.card)
  local over = G.no == G.last
  U.text(gc, over and "Final scores" or "Scorecard", 8, 2, T.text, 11, "b"); U.text(gc, "Hole " .. G.no, W - 8, 3, T.accent, 10, "b", 1)
  local a = math.max(G.first, G.no <= 9 and 1 or G.no - 8); local z = math.min(G.last, a + 8)
  U.text(gc, "Hole", 10, 26, T.faint, 9); U.text(gc, "Par", 10, 40, T.faint, 9)
  for i = a, z do local x = 96 + (i - a) * 17.5; U.text(gc, i, x, 26, T.faint, 9, "b", 0); U.text(gc, HOLES[i][2], x, 40, T.faint, 9, "r", 0) end
  U.text(gc, "Total", 308, 26, T.faint, 9, "b", 1)
  local best, tie = nil, false
  for _, q in ipairs(G.list) do if not q.gone then local s = total(q, G.no); if not best or s < best[1] then best, tie = { s, q }, false elseif s == best[1] then tie = true end end end
  for p, q in ipairs(G.list) do
    local y, c = 60 + (p - 1) * 26, here(q) and T.text or T.line
    U.box(gc, 6, y - 3, W - 12, 22, 6, q.id == G.id and T.card2 or T.card); U.disc(gc, 16, y + 8, 4, BALL[p])
    gc:setFont("sansserif", "b", 10); U.text(gc, Kit.fit(gc, q.name, 60), 24, y, c, 10, "b")
    for i = a, z do local v = q.scores[i]; if v then U.text(gc, v, 96 + (i - a) * 17.5, y, v < HOLES[i][2] and T.ok or v > HOLES[i][2] and T.err or c, 10, "b", 0) end end
    local s, w = total(q, G.no), par(G.first, G.no)
    U.text(gc, s .. " (" .. (s == w and "E" or ("%+d"):format(s - w)) .. ")", 308, y, T.accent, 10, "b", 1)
  end
  if best and not Kit.S.toast then U.text(gc, tie and (over and "It is a tie!" or "Tied for the lead") or best[2].name .. (over and " wins!" or " is ahead"), W / 2, 168, T.accent, over and 16 or 11, "b", 0) end
  U.rect(gc, 0, 198, W, 14, T.card)
  U.text(gc, over and (G.boss and "enter: back to the lobby   esc: leave" or "waiting for the host   esc: leave")
    or amHost() and "enter: next hole now" or "Next hole in " .. math.max(0, math.ceil((CARD - (now() - G.cardAt)) / 1000)), W / 2, 198, T.faint, 7, "r", 0)
end
function Play.paint(gc)
  if G.state == "menu" then Kit.list(gc, menuRows(), G.lst)
  elseif G.state ~= "play" then paintLobby(gc)
  elseif G.st == "card" then paintCard(gc) else paintHole(gc) end
end

-- ---------------------------------------------------------------------------
-- keys
-- ---------------------------------------------------------------------------
local lastKey = 0
local function aim(da, dp)
  if G.state ~= "play" or G.st ~= "aim" then return end
  local fine = now() - lastKey < 160 and 0.05 or 0.018; lastKey = now()
  G.a = G.a + da * fine; G.p = clamp(G.p + dp * 0.03, 0.05, 1)
end
function Play.left() aim(-1, 0) end
function Play.right() aim(1, 0) end
function Play.up() if G.state == "menu" then Kit.moveSel(menuRows(), G.lst, -1) else aim(0, 1) end end
function Play.down() if G.state == "menu" then Kit.moveSel(menuRows(), G.lst, 1) else aim(0, -1) end end
function Play.mouseMove(x, y)
  if G.state ~= "play" or G.st ~= "aim" then return end
  local b = me(); local dx, dy = x - b.x, y - b.y; local d = math.sqrt(dx * dx + dy * dy)
  if d > 5 then G.a = math.atan2(dy, dx); G.p = clamp(d / 150, 0.05, 1); Kit.redraw() end
end
function Play.mouseDown(x, y) if G.state == "play" and G.st == "aim" then Play.mouseMove(x, y); putt() end end
function Play.enter()
  if G.state == "menu" then
    local r = menuRows()[G.lst.sel]
    if not r then return end
    if r.act == "host" then needName(hostRound)
    elseif r.act == "join" then needName(function() Kit.prompt("Join a round", "Type the 4 letter code from the host", "", false, joinRound) end)
    elseif r.act == "course" then G.course = G.course % #COURSES + 1; Kit.save("putt_co", G.course)
    elseif r.act == "name" then Kit.prompt("Your name", "What the other players see, up to 9 letters", G.name, false, function(t) G.name = clean(t); Kit.save("putt_nm", G.name) end) end
  elseif G.state == "lobby" and G.boss then
    if #G.list < 2 then Kit.toast("Wait for at least one friend") return end
    local c = COURSES[G.course]
    tell(("S%d.%d.%d|%s"):format(c[2], c[3], c[2], roster())); begin(c[2], c[3], c[2])
  elseif G.state == "play" then
    if G.st == "aim" then putt()
    elseif G.st == "card" and G.no == G.last then
      if G.boss then
        local keep = {}
        for _, q in ipairs(G.list) do if here(q) then keep[#keep + 1] = newPlayer(q.id, q.name) end end
        G.list, G.state, Play.full = keep, "lobby", false; showLobby()
      end
    elseif canSkip() or (G.st == "card" and amHost()) then onward() end
  end
end
function Play.tab() return G.state ~= "menu" end          -- stay on this page during a round
function Play.back()
  if G.state == "menu" then return false end
  if G.state == "play" and not (G.st == "card" and G.no == G.last) then Kit.confirm("Leave the round?", "The others keep playing without you.", function() leave() end)
  else leave() end
  return true
end

-- ---------------------------------------------------------------------------
-- messages
-- ---------------------------------------------------------------------------
local function onMessage(from, body)
  local k, d = body:sub(1, 1), body:sub(2)
  local q = who(from)
  if q then q.seen = now(); if k ~= "Q" then q.gone = nil end end
  if k == "J" and G.boss then
    if G.state == "lobby" and #G.list > 0 then
      if not q and #G.list < 4 then G.list[#G.list + 1] = newPlayer(from, clean(d)); q = G.list[#G.list]; Kit.toast(q.name .. " joined") end
      if q then showLobby() else tell("B" .. from) end
    elseif G.state == "play" then
      if q then tell(("S%d.%d.%d|%s"):format(G.first, G.last, G.no, roster())) else tell("B" .. from) end
    end
  elseif k == "B" and d == G.id and G.state == "join" then Kit.toast("That round is full or has started", "err"); leave(true)
  elseif k == "L" and not G.boss and (G.state == "join" or from == G.hostId) then
    local a, z, rest = d:match("^(%d+)%.(%d+)(|.*)$")
    if not a then return end
    local L = readRoster(rest)
    local mine = false
    for _, p in ipairs(L) do if p.id == G.id then mine = true end end
    if mine then
      if G.state == "play" and not (G.st == "card" and G.no == G.last) then return end
      for i, c in ipairs(COURSES) do if c[2] == tonumber(a) and c[3] == tonumber(z) then G.shown = i end end
      G.hostId, G.list, G.state, Play.full, G.heard = from, L, "lobby", false, now()
    end
  elseif k == "S" and not G.boss and (G.state == "join" or (G.state == "lobby" and from == G.hostId)) then
    local a, z, no, rest = d:match("^(%d+)%.(%d+)%.(%d+)(|.*)$")
    a, z, no = tonumber(a), tonumber(z), tonumber(no)
    if not a or a < 1 or z > #HOLES or a > z or no < a or no > z then return end
    local L = readRoster(rest)
    for _, p in ipairs(L) do if p.id == G.id then G.hostId, G.list = from, L; begin(a, z, no) break end end
  elseif G.state == "play" and q then
    if k == "H" then
      local no, n, x, y, a, p, t = d:match("^(%d+)%.(%d+)%.(%-?%d+)%.(%-?%d+)%.(%-?%d+)%.(%d+)%.(%d+)$")
      if not no or tonumber(no) ~= G.no then return end
      q.hole, q.n, q.done, q.x, q.y = G.no, clamp(tonumber(n), 0, MAXN), false, clamp(x / 10, 0, W), clamp(y / 10, 0, H)
      q.ox, q.oy, q.to = q.x, q.y, nil
      local v = clamp(p / 1000, 0, 1) * MAXV
      q.vx, q.vy, q.roll = math.cos(a / 1000) * v, math.sin(a / 1000) * v, now()
    elseif k == "P" then
      local no, n, x, y, f, t, s = d:match("^(%d+)%.(%d+)%.(%-?%d+)%.(%-?%d+)%.(%a)%.(%d+)%.([%x%-]*)$")
      no = tonumber(no)
      if not no or no < G.first or no > G.last then return end
      q.hole, q.n, q.done, q.scores = no, clamp(tonumber(n), 0, MAXN), f == "d", {}
      for i = 1, math.min(#s, G.last - G.first + 1) do q.scores[G.first + i - 1] = tonumber(s:sub(i, i), 16) end
      if f ~= "r" then
        q.to = { clamp(x / 10, 0, W), clamp(y / 10, 0, H) }
        if q.roll and now() - q.roll > 400 then q.roll, q.vx, q.vy = false, 0, 0 end
        if not q.roll and math.abs(q.to[1] - q.x) + math.abs(q.to[2] - q.y) < 1 then q.x, q.y = q.to[1], q.to[2] end
      end
      local h = host()
      if h and h.id == from then
        if no > G.no then goTo(no)
        elseif no == G.no and G.st ~= "roll" and math.abs(t / 100 - G.t % 1000) > 0.45 then G.t = t / 100 end   -- keep the windmills together
      end
    elseif k == "N" then local no = tonumber(d); if no and no == G.no + 1 and no <= G.last then goTo(no) end
    elseif k == "Q" then q.gone = true; Kit.toast(q.name .. " left") end
  elseif k == "Q" and G.state == "lobby" then
    if from == G.hostId and not G.boss then Kit.toast("The host closed the round"); leave(true)
    elseif G.boss and q then for i, p in ipairs(G.list) do if p == q then table.remove(G.list, i) break end end showLobby() end
  end
end

local App = { id = "putt", name = "Putt Online", blurb = "Minigolf together", theme = T, pages = { Play }, noStatus = true }
function App.icon(gc, x, y, w, h)
  U.box(gc, x, y + 4, w - 4, h - 8, 5, { 96, 190, 104 }); U.disc(gc, x + w - 22, y + 18, 4, { 16, 30, 22 })
  U.line(gc, x + w - 22, y + 18, x + w - 22, y + 2, { 255, 255, 255 }); U.poly(gc, { x + w - 22, y + 2, x + w - 12, y + 6, x + w - 22, y + 10 }, { 240, 70, 70 })
  U.disc(gc, x + 14, y + 18, 3, BALL[1]); U.disc(gc, x + 26, y + 24, 3, BALL[3]); U.disc(gc, x + 34, y + 13, 3, BALL[2])
end
function App.open()
  G.name = clean(tostring(Kit.load("putt_nm", "") or "")); G.course = clamp(tonumber(Kit.load("putt_co", 1)) or 1, 1, #COURSES)
  math.randomseed(now()); math.random()
end
function App.close() if G.state ~= "menu" then leave() end end
function App.animating() return G.state ~= "menu" end
local lastT
function App.tick(t)
  local dt = math.min(0.12, (t - (lastT or t)) / 1000); lastT = t
  if G.state == "join" and t - G.asked > 2000 and Kit.S.ready then G.asked = t; tell("J" .. G.name) end
  if G.state == "lobby" and G.boss and #G.list > 0 and t - (G.said or 0) > 3000 then showLobby() end
  if G.state == "lobby" and not G.boss and t - G.heard > 20000 then Kit.toast("Lost the host", "err"); leave(true) end
  if G.state == "play" and me() then tickPlay(dt) end
end
function App.onLink(up) if up and G.code then joinBus() end end   -- the cable was out: get back on the channel
function App.onEvent(text)
  if text == "BUS DOWN" and G.code then Kit.toast("Lost the game server, retrying...", "err") return end
  if text == "BUS UP" and G.state == "play" then where() return end
  local ch, from, body = text:match("^BUS ([^\t]*)\t([^\t]*)\t(.*)$")
  if ch and G.code and ch == chan() and from ~= G.id then onMessage(from, body); Kit.redraw() end
end
App.menu = { { "Leave the round", function() if G.state ~= "menu" then leave() end end } }
App.G = G                                                 -- used by the tests, as is G.test: aim a decent putt
function G.test(tries)
  local b, h, best = me(), G.h, 1e9
  for _ = 1, tries do
    local a, p = math.random() * 2 * math.pi, 0.1 + 0.9 * math.random(); if math.random() < 0.3 then a = math.atan2(h[4][2] - b.y, h[4][1] - b.x) end
    local q, t, r = { x = b.x, y = b.y, vx = math.cos(a) * MAXV * p, vy = math.sin(a) * MAXV * p }, G.t
    for k = 1, 1500 do if k % 3 == 1 then q.mv = movers(h, t) end t = t + 1 / 150; r = step(h, q, t, 1 / 150); if r then break end end
    local d = r == "in" and 0 or r == "stop" and (q.x - h[4][1]) ^ 2 + (q.y - h[4][2]) ^ 2 or 1e8
    if d < best then best, G.a, G.p = d, a, p end
  end
end
Kit.register(App)
end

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

-- ===========================================================================
-- Orbit: follow the International Space Station live on a world map, see its
-- path for the next orbit and estimate when it next passes over you.
-- Needs firmware cap "fetch" (JGET). Pages: Map, Passes, Wi-Fi.
--   Live position: api.wheretheiss.at   Your location: ip-api.com (or type it in)
--   Path and passes are a circular orbit estimate made on the calculator.
-- ===========================================================================
do
local T = {
  bg = { 6, 17, 42 }, card = { 14, 34, 78 }, card2 = { 24, 56, 120 }, line = { 60, 100, 170 },
  text = { 235, 244, 255 }, muted = { 190, 212, 245 }, faint = { 130, 160, 210 },
  accent = { 255, 194, 74 }, accentText = { 6, 17, 42 }, ok = { 90, 230, 150 }, warn = { 255, 194, 74 }, err = { 255, 110, 100 },
  headBg = { 6, 17, 42 }, headText = { 235, 244, 255 }, headFaint = { 130, 160, 210 }, font = "sansserif",
}
local LAND, TRACK = { 34, 84, 150 }, { 91, 181, 242 }
local ISS_URL = "https://api.wheretheiss.at/v1/satellites/25544"
local GEO_URL = "http://ip-api.com/json/?fields=lat,lon,city"
local MAP_W, MAP_H = 120, 60
local MAP_HEX = "00000000000000000000000000000000000000000000000000000000000000000001FE0FF800000000000000000000000FE3FFFC00D00000180000000000192FC7FFF80000002003800000000018BEC07FF800000201FFF4100003C003CBF83FE0000C0037FFFFFF8087FFFFFFAE3F80007FCFF7FFFFFFFF03FFFFFFBC1C0600EFFFFFFFFFFFFE07FFFFF8300C0003DFFFFFFFFFFF5C0083FFF83A000022CFFFFFFFFFE0400000FFFE3F0000209FFFFFFFFF80C000007FFFBF80005FFFFFFFFFFFF08000001FFFFC00001FFFFFFFFFFFF00000001FFFFC00001FFD7BFFFFFFD00000001FFFF800005DF877FFFFFF900000001FFFE000007073FBFFFFF6000000001FFFE000007097FBFFFFFA200000000FFFC000003E00FFFFFFF0C000000007FF8000007F98FFFFFFF90000000001F0800000FFFEF7FFFFF80000000000F0000001FFFFF8FFFFF0000000000060400001FFFF7F1FDFC0000000000072080001FFFF3E0F1E8000000000001E000003FFFFBC0E1F08000000000003000003FFFFF00607000000000000011D0001FFFFF80601000000000000003F0000FFFFF80000040000000000003FE00043FFF00008300000000000003FE00001FFE00006E00000000000007FF80001FFC00002688000000000007FFE0000FF800002007000000000007FFF0000FF800000C03800000000003FFF0000FF800000000000000000001FFE0000FFC80000019000000000000FFE0000FF98000007D8000000000007FE0000FF1000000FF8000000000007FC00007F3000003FFC00000000000FF000007E0000003FFE00000000000FF000007E0000003FFE00000000000FE000003C0000001FFE00000000000FC0000020000000103C00000000001F80000000000000001C02000000001E00000000000000000002000000000C00000000000000000004000000001C000000000000000000080000000018000000000000000000000000000018000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000004000000000F01FFFFF800000000000E000002EFFFEFFFFFFFC00000102F4F0001FFFFFFFFFFFFFFF0001FFFFFF8001FFFFFFFFFFFFFFFE0023FFFFFC01C3FFFFFFFFFFFFFFFC0007FFFFFFF3FFFFFFFFFFFFFFFFFE0FFDFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF"
local INC, RE, WE = 51.64, 6371, 360 / 86164          -- inclination deg, Earth radius km, Earth spin deg/s
local rad, deg, sin, cos, asin, atan2 = math.rad, math.deg, math.sin, math.cos, math.asin, math.atan2
local O = { fix = nil, prev = nil, lastPoll = 0, polling = false, track = nil, me = nil, passes = nil, scan = nil, pst = { sel = 1, top = 0 }, runs = nil, err = nil }

local function buildRuns()                 -- land as horizontal runs: { row, firstCol, length }
  local runs, i = {}, 0
  local bits = {}
  for k = 1, #MAP_HEX do
    local v = tonumber(MAP_HEX:sub(k, k), 16)
    for b = 3, 0, -1 do i = i + 1; bits[i] = math.floor(v / 2 ^ b) % 2 == 1 end
  end
  for r = 0, MAP_H - 1 do
    local c = 0
    while c < MAP_W do
      if bits[r * MAP_W + c + 1] then
        local s0 = c
        while c < MAP_W and bits[r * MAP_W + c + 1] do c = c + 1 end
        runs[#runs + 1] = { r, s0, c - s0 }
      else c = c + 1 end
    end
  end
  return runs
end
local function wrapLon(l) return (l + 180) % 360 - 180 end

-- circular orbit from one position plus the direction of travel
local function orbitFrom(fix, ascending)
  local s = Kit.clamp(sin(rad(fix.lat)) / sin(rad(INC)), -1, 1)
  local u = asin(s)
  if not ascending then u = math.pi - u end
  local period = 2 * math.pi * math.sqrt((RE + fix.alt) ^ 3 / 398600.44)
  local node = fix.lon - deg(atan2(cos(rad(INC)) * sin(u), cos(u)))
  return { u = u, node = node, period = period, alt = fix.alt, t0 = fix.t }
end
local function orbitAt(o, dt)              -- dt seconds after the fix -> lat, lon
  local u = o.u + 2 * math.pi * dt / o.period
  local lat = deg(asin(sin(rad(INC)) * sin(u)))
  local lon = o.node + deg(atan2(cos(rad(INC)) * sin(u), cos(u))) - (WE + 5.0 / 86400) * dt
  return lat, wrapLon(lon)
end
local function elevation(o, lat, lon, me)  -- degrees above the horizon as seen from "me"
  local g = math.acos(Kit.clamp(sin(rad(lat)) * sin(rad(me.lat)) + cos(rad(lat)) * cos(rad(me.lat)) * cos(rad(lon - me.lon)), -1, 1))
  if g < 1e-6 then return 90 end
  return deg(math.atan((cos(g) - RE / (RE + o.alt)) / sin(g)))
end

local function startScan()
  if O.orbit and O.me then O.scan = { t = 0, cur = nil, orbit = O.orbit, at = O.fix.at }; O.passes = {}; O.passAt = O.fix.at end
end
local function scanStep()                  -- a slice of the 24 hour search each tick
  local sc = O.scan
  if not sc then return end
  for _ = 1, 150 do
    local lat, lon = orbitAt(sc.orbit, sc.t)
    local el = elevation(sc.orbit, lat, lon, O.me)
    if el > 10 then
      if not sc.cur then sc.cur = { start = sc.t, max = el } end
      if el > sc.cur.max then sc.cur.max = el end
      sc.cur.stop = sc.t
    elseif sc.cur then
      O.passes[#O.passes + 1] = sc.cur; sc.cur = nil
    end
    sc.t = sc.t + 20
    if sc.t > 86400 then O.scan = nil; Kit.redraw() return end
  end
end
local function setFix(lat, lon, alt, vel, vis, ts)
  O.prev = O.fix
  O.fix = { lat = lat, lon = lon, alt = alt, vel = vel, vis = vis, t = ts, at = Kit.now() }
  pcall(function() var.store("isslat", lat); var.store("isslon", lon); var.store("issalt", alt); var.store("issvel", vel) end)
  if O.prev and O.fix.t > O.prev.t then
    local asc = O.fix.lat > O.prev.lat
    local fresh = not O.orbit
    O.orbit = orbitFrom(O.fix, asc)
    O.track = {}
    for dt = 0, O.orbit.period, 60 do local la, lo = orbitAt(O.orbit, dt); O.track[#O.track + 1] = { la, lo } end
    if fresh then startScan() end
  end
end
local function poll()
  if O.polling or not Kit.S.ready then return end
  if not Kit.has("fetch") then O.err = "This firmware cannot fetch web data: update nternet-Link" return end
  O.polling, O.lastPoll = true, Kit.now()
  Kit.send("JGET " .. ISS_URL .. "\tlatitude,longitude,altitude,velocity,visibility,timestamp", function(kind, data)
    O.polling = false
    if kind ~= "result" then O.err = tostring(data) return end
    local f = Kit.split(data, "\n")
    local lat, lon = tonumber(f[1]), tonumber(f[2])
    if not lat or not lon then O.err = "Unexpected reply from the tracker" return end
    O.err = nil
    setFix(lat, lon, tonumber(f[3]) or 420, tonumber(f[4]) or 27600, f[5] or "", tonumber(f[6]) or 0)
    Kit.status("", "info")
  end)
end
local function locate()
  Kit.status("Finding where you are...", "info")
  Kit.send("JGET " .. GEO_URL .. "\tlat,lon,city", function(kind, data)
    if kind ~= "result" then Kit.status("Could not find your location: type it in", "warn") return end
    local f = Kit.split(data, "\n")
    if tonumber(f[1]) and tonumber(f[2]) then
      O.me = { lat = tonumber(f[1]), lon = tonumber(f[2]), name = f[3] ~= "" and f[3] or "your network" }
      Kit.save("orb_lat", O.me.lat); Kit.save("orb_lon", O.me.lon); Kit.save("orb_name", O.me.name)
      Kit.status("Location: " .. O.me.name, "ok"); startScan()
    end
  end)
end
local function typeLocation()
  Kit.prompt("Your latitude", "Degrees, north is positive (Austin is 30.27)", O.me and tostring(O.me.lat) or "", false, function(a)
    local lat = tonumber(a)
    if not lat or lat < -90 or lat > 90 then Kit.toast("Latitude is -90 to 90", "err") return end
    Kit.prompt("Your longitude", "Degrees, east is positive (Austin is -97.74)", O.me and tostring(O.me.lon) or "", false, function(b)
      local lon = tonumber(b)
      if not lon or lon < -180 or lon > 180 then Kit.toast("Longitude is -180 to 180", "err") return end
      O.me = { lat = lat, lon = lon, name = "typed in" }
      Kit.save("orb_lat", lat); Kit.save("orb_lon", lon); Kit.save("orb_name", "typed in"); startScan()
    end)
  end)
end

-- ---- map page ----
local Map = { id = "map", name = "Map" }
function Map.open() poll() end
function Map.paint(gc)
  local W, H = Kit.W, Kit.H
  local mx, my, cw, ch = 9, Kit.HEADER + 3, 2.5, 2.5
  local mw, mh = MAP_W * cw, MAP_H * ch
  O.runs = O.runs or buildRuns()
  Kit.rgb(gc, T.card); gc:fillRect(mx, my, mw, mh)
  Kit.rgb(gc, LAND)
  for _, r in ipairs(O.runs) do gc:fillRect(mx + math.floor(r[2] * cw), my + math.floor(r[1] * ch), math.ceil(r[3] * cw), math.ceil(ch)) end
  Kit.rgb(gc, T.line); gc:drawLine(mx, my + mh / 2, mx + mw, my + mh / 2)
  local function xy(lat, lon) return mx + (lon + 180) / 360 * mw, my + (90 - lat) / 180 * mh end
  if O.track then
    Kit.rgb(gc, TRACK)
    for i, p in ipairs(O.track) do if i % 2 == 0 then local x, y = xy(p[1], p[2]); gc:fillRect(x - 1, y - 1, 2, 2) end end
  end
  if O.me then local x, y = xy(O.me.lat, O.me.lon); Kit.rgb(gc, { 255, 255, 255 }); gc:fillPolygon({ x, y - 5, x + 4, y + 3, x - 4, y + 3 }) end
  local f = O.fix
  if f then
    local lat, lon = f.lat, f.lon
    if O.orbit then lat, lon = orbitAt(O.orbit, (Kit.now() - f.at) / 1000) end       -- glide between fixes
    local x, y = xy(lat, lon)
    Kit.rgb(gc, T.accent); gc:drawArc(x - 7, y - 7, 14, 14, 0, 360); gc:fillArc(x - 3, y - 3, 6, 6, 0, 360)
    local ty = my + mh + 3
    Kit.text(gc, string.format("%.2f%s  %.2f%s", math.abs(lat), lat >= 0 and "N" or "S", math.abs(lon), lon >= 0 and "E" or "W"), mx, ty, T.text, 10, "b")
    Kit.textR(gc, string.format("%d km up   %d km/h", f.alt, f.vel), mx + mw, ty, T.accent, 9, "b")
    Kit.text(gc, f.vis == "daylight" and "In sunlight" or (f.vis == "eclipsed" and "In Earth's shadow" or ""), mx, ty + 14, T.faint, 7)
    Kit.textR(gc, "enter: store in variables", mx + mw, ty + 14, T.faint, 7)
  else
    Kit.textC(gc, O.err or (Kit.S.wifi.up and "Asking where the station is..." or "Connect Wi-Fi to track the station (tab)"), W / 2, my + mh + 6, O.err and T.err or T.muted, 9, "b")
  end
end
function Map.enter() if O.fix then Kit.toast("Stored isslat, isslon, issalt, issvel") end; poll() end

-- ---- passes page ----
local Passes = { id = "passes", name = "Passes" }
local function fmtIn(s)
  if s < 90 then return "now" end
  local h, m = math.floor(s / 3600), math.floor((s % 3600) / 60)
  return h > 0 and string.format("in %dh %02dm", h, m) or string.format("in %d min", m)
end
local function passRows()
  local rows = { { kind = "head", text = "YOUR LOCATION" } }
  rows[#rows + 1] = { kind = "act", act = "auto", text = "Find me from my network",
    right = O.me and string.format("%.1f, %.1f", O.me.lat, O.me.lon) or "not set", rightColor = T.accent }
  rows[#rows + 1] = { kind = "act", act = "type", text = "Type latitude and longitude..." }
  rows[#rows + 1] = { kind = "head", text = "NEXT PASSES OVER YOU   (estimate, next 24 hours)" }
  if not O.me then rows[#rows + 1] = { kind = "note", text = "Set your location first." }
  elseif not O.orbit then rows[#rows + 1] = { kind = "note", text = "Waiting for two position fixes from the Map page..." }
  elseif O.scan then rows[#rows + 1] = { kind = "note", text = "Working it out... " .. math.floor(O.scan.t / 864) .. "%" }
  elseif O.passes and #O.passes == 0 then rows[#rows + 1] = { kind = "note", text = "No passes above 10 degrees in the next day." }
  elseif O.passes then
    local age = (Kit.now() - O.passAt) / 1000
    for _, p in ipairs(O.passes) do
      if p.stop > age then
        rows[#rows + 1] = { kind = "item", text = fmtIn(p.start - age), sub = string.format("lasts %d min", math.max(1, math.floor((p.stop - p.start) / 60 + 0.5))),
          right = string.format("up to %d deg high", p.max), rightColor = p.max > 40 and T.ok or T.faint }
      end
    end
  end
  rows[#rows + 1] = { kind = "head", text = "GOOD TO KNOW" }
  rows[#rows + 1] = { kind = "note", text = "Higher passes are easier to spot. You only see it near dawn or dusk." }
  return rows
end
function Passes.paint(gc) Kit.list(gc, passRows(), O.pst) end
function Passes.up() Kit.moveSel(passRows(), O.pst, -1) end
function Passes.down() Kit.moveSel(passRows(), O.pst, 1) end
function Passes.enter()
  local r = passRows()[O.pst.sel]
  if r and r.act == "auto" then locate() elseif r and r.act == "type" then typeLocation() end
end

local App = { id = "orbit", name = "Orbit", blurb = "Track the ISS", theme = T, pages = { Map, Passes } }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, LAND); gc:fillRect(x + 6, y + 6, 22, 10); gc:fillRect(x + 40, y + 12, 30, 14)
  Kit.rgb(gc, T.accent); gc:drawArc(x + 50, y + 2, 12, 12, 0, 360); gc:fillArc(x + 54, y + 6, 4, 4, 0, 360)
end
function App.open()
  local lat, lon = tonumber(Kit.load("orb_lat")), tonumber(Kit.load("orb_lon"))
  if lat and lon and not O.me then O.me = { lat = lat, lon = lon, name = Kit.load("orb_name", "saved") } end
end
function App.onLink(up) if up then poll() end end
function App.onWifi(up) if up then poll() end end
function App.animating() return O.scan ~= nil end
function App.tick(t)
  if Kit.page() and Kit.page().id ~= "wifi" and Kit.S.wifi.up and t - O.lastPoll > (O.orbit and 15000 or 4000) then poll() end
  scanStep()
end
App.menu = {
  { "Refresh position", function() poll() end },
  { "Find my location", function() locate() end },
  { "Type my location", function() typeLocation() end },
}
Kit.register(App)
end

-- ===========================================================================
-- Ticker: a live watchlist with charts for stocks, indexes, crypto and exchange
-- rates. Needs firmware cap "fetch" (JGET). Pages: Watch, Chart, Wi-Fi.
--   Data: Yahoo Finance chart feed (unofficial, free, may be delayed). The address
--   is in QUOTE_URL below so it is easy to point at another source.
--   Symbols use Yahoo names: AAPL, ^GSPC (S&P 500), BTC-USD, EURUSD=X
-- ===========================================================================
do
local T = {
  bg = { 11, 11, 11 }, card = { 32, 32, 32 }, card2 = { 58, 58, 58 }, line = { 100, 100, 100 },
  text = { 255, 255, 255 }, muted = { 215, 215, 215 }, faint = { 160, 160, 160 },
  accent = { 242, 183, 5 }, accentText = { 17, 17, 17 }, ok = { 47, 224, 138 }, warn = { 242, 183, 5 }, err = { 255, 90, 90 },
  headBg = { 242, 183, 5 }, headText = { 17, 17, 17 }, headFaint = { 96, 72, 0 }, font = "sansserif",
}
local QUOTE_URL = "https://query1.finance.yahoo.com/v8/finance/chart/%s?range=%s&interval=%s"
local PATHS = "chart.result.0.meta.regularMarketPrice,chart.result.0.meta.chartPreviousClose,chart.result.0.meta.currency," ..
              "chart.result.0.meta.shortName,chart.result.0.indicators.quote.0.close.*"
local RANGES = { { "1D", "1d", "5m" }, { "5D", "5d", "30m" }, { "1M", "1mo", "1d" }, { "6M", "6mo", "1d" }, { "1Y", "1y", "1wk" } }
local K = { list = {}, wst = { sel = 1, top = 0 }, sel = 1, range = 1, next = 1, lastCycle = 0, busy = false, series = {} }

local function urlenc(s) return (s:gsub("[^%w%-_%.]", function(c) return string.format("%%%02X", c:byte()) end)) end
local function saveList()
  local out = {}
  for _, q in ipairs(K.list) do out[#out + 1] = q.sym end
  Kit.save("tk_list", table.concat(out, ","))
end
local function fmt(v)
  if not v then return "--" end
  local a = math.abs(v)
  local s = a >= 1000 and string.format("%.0f", v) or (a >= 10 and string.format("%.2f", v) or string.format("%.4f", v))
  if a >= 1000 then                                           -- thousands separators
    local neg = s:sub(1, 1) == "-"
    if neg then s = s:sub(2) end
    s = s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
    if neg then s = "-" .. s end
  end
  return s
end
local function pct(q)
  if not (q.price and q.prev and q.prev ~= 0) then return nil end
  return (q.price - q.prev) / q.prev * 100
end
local function fetch(q, rangeIdx, done)
  if K.busy or not Kit.S.ready then return false end
  if not Kit.has("fetch") then Kit.status("This firmware cannot fetch web data: update nternet-Link", "err") return false end
  local r = RANGES[rangeIdx]
  K.busy = true
  Kit.send("JGET " .. string.format(QUOTE_URL, urlenc(q.sym), r[2], r[3]) .. "\t" .. PATHS, function(kind, data)
    K.busy = false
    if kind ~= "result" then q.err = tostring(data); Kit.redraw() return end
    local f = Kit.split(data, "\n")
    local price = tonumber(f[1])
    if not price then q.err = "no data" return end
    q.err = nil
    local pts = {}
    for v in ((f[5] or "") .. ","):gmatch("([^,]*),") do local n = tonumber(v); if n then pts[#pts + 1] = n end end
    if rangeIdx == 1 then q.price, q.prev, q.cur, q.name, q.at = price, tonumber(f[2]), f[3] or "", f[4] or "", Kit.now() end
    K.series[q.sym .. ":" .. rangeIdx] = { pts = pts, prev = tonumber(f[2]), last = price, at = Kit.now() }
    if done then done() end
    Kit.redraw()
  end)
  return true
end
local function addSymbol()
  Kit.prompt("Add a symbol", "AAPL, ^GSPC, BTC-USD, EURUSD=X ...", "", false, function(t)
    t = Kit.trim(t):upper():gsub("%s", "")
    if t == "" then return end
    for _, q in ipairs(K.list) do if q.sym == t then Kit.toast(t .. " is already on the list") return end end
    if #K.list >= 12 then Kit.toast("12 symbols at most", "err") return end
    K.list[#K.list + 1] = { sym = t }; saveList(); K.next = #K.list; K.lastCycle = 0
  end)
end
local function selected() return K.list[K.sel] end

-- ---- watch page ----
local Watch = { id = "watch", name = "Watch" }
local function rowAt(i) return i >= 1 and i <= #K.list end
function Watch.paint(gc)
  local W, H = Kit.W, Kit.H
  local top, rh = Kit.HEADER + 3, 21
  local st = K.wst
  local n = #K.list + 1
  st.sel = Kit.clamp(st.sel, 1, n)
  local vis = math.floor((H - Kit.STATUS_H - top) / rh)
  st.top = Kit.clamp(st.top, math.max(0, st.sel - vis), st.sel - 1)
  for i = st.top + 1, math.min(n, st.top + vis) do
    local y = top + (i - st.top - 1) * rh
    if i == st.sel then Kit.rgb(gc, T.card2); Kit.rrect(gc, 4, y, W - 8, rh - 2, 4); Kit.rgb(gc, T.accent); gc:fillRect(4, y + 2, 2, rh - 6) end
    local q = K.list[i]
    if not q then Kit.text(gc, "+ Add a symbol...", 12, y + 3, T.accent, 9, "b")
    else
      Kit.text(gc, q.sym, 12, y + 1, T.text, 10, "b")
      Kit.text(gc, Kit.fit(gc, q.err and ("! " .. q.err) or (q.name or "loading..."), 120), 12, y + 12, q.err and T.err or T.faint, 7)
      local p = pct(q)
      Kit.textR(gc, fmt(q.price), W - 74, y + 3, T.text, 10, "b")
      if p then
        local c = p >= 0 and T.ok or T.err
        Kit.rgb(gc, c); Kit.rrect(gc, W - 66, y + 2, 58, 15, 4)
        Kit.textC(gc, string.format("%+.2f%%", p), W - 37, y + 3, { 0, 0, 0 }, 8, "b")
      end
    end
  end
end
function Watch.up() K.wst.sel = math.max(1, K.wst.sel - 1) end
function Watch.down() K.wst.sel = math.min(#K.list + 1, K.wst.sel + 1) end
function Watch.enter()
  if not rowAt(K.wst.sel) then addSymbol() return end
  K.sel = K.wst.sel; Kit.goPageId("chart")
end
function Watch.del()
  local q = K.list[K.wst.sel]
  if q then Kit.confirm("Remove symbol", "Remove " .. q.sym .. " from the watchlist?", function() table.remove(K.list, K.wst.sel); saveList() end) end
end
function Watch.charIn(ch) if ch == "+" then addSymbol() end end

-- ---- chart page ----
local Chart = { id = "chart", name = "Chart" }
local function loadChart()
  local q = selected()
  if q and not K.series[q.sym .. ":" .. K.range] then K.want = true end
end
function Chart.open() loadChart() end
function Chart.paint(gc)
  local W, H = Kit.W, Kit.H
  local q = selected()
  if not q then Kit.textC(gc, "Pick a symbol on the Watch page", W / 2, 90, T.muted, 9) return end
  local s = K.series[q.sym .. ":" .. K.range]
  local top = Kit.HEADER + 4
  Kit.text(gc, q.sym, 8, top, T.accent, 12, "b")
  Kit.text(gc, Kit.fit(gc, q.name or "", 130), 8, top + 16, T.faint, 7)
  local last, prev = s and s.last or q.price, s and s.prev or q.prev
  Kit.textR(gc, fmt(last) .. " " .. (q.cur or ""), W - 8, top, T.text, 12, "b")
  if last and prev and prev ~= 0 then
    local p = (last - prev) / prev * 100
    Kit.textR(gc, string.format("%+.2f%%  %s", p, RANGES[K.range][1]), W - 8, top + 16, p >= 0 and T.ok or T.err, 9, "b")
  end
  local cx, cy, cw, ch = 8, top + 32, W - 16, 100
  Kit.rgb(gc, T.card); gc:fillRect(cx, cy, cw, ch)
  if s and #s.pts >= 2 then
    local lo, hi = math.huge, -math.huge
    for _, v in ipairs(s.pts) do lo = math.min(lo, v); hi = math.max(hi, v) end
    if hi == lo then hi = lo + 1 end
    local up = s.pts[#s.pts] >= (s.prev or s.pts[1])
    if s.prev and s.prev > lo and s.prev < hi then
      local py = cy + ch - 4 - (s.prev - lo) / (hi - lo) * (ch - 8)
      Kit.rgb(gc, T.line)
      for x = cx, cx + cw - 4, 8 do gc:fillRect(x, py, 4, 1) end
    end
    local poly, n = {}, #s.pts
    for i, v in ipairs(s.pts) do
      poly[#poly + 1] = cx + 2 + (i - 1) / (n - 1) * (cw - 4)
      poly[#poly + 1] = cy + ch - 4 - (v - lo) / (hi - lo) * (ch - 8)
    end
    Kit.rgb(gc, up and T.ok or T.err); gc:setPen("medium", "smooth"); gc:drawPolyLine(poly); gc:setPen("thin", "smooth")
    Kit.text(gc, fmt(hi), cx + 3, cy + 1, T.faint, 7); Kit.text(gc, fmt(lo), cx + 3, cy + ch - 11, T.faint, 7)
  else
    Kit.textC(gc, q.err and ("Could not load: " .. q.err) or "Loading the chart...", W / 2, cy + 42, q.err and T.err or T.muted, 9)
  end
  local x = 8
  for i, r in ipairs(RANGES) do
    Kit.rgb(gc, i == K.range and T.accent or T.card); Kit.rrect(gc, x, cy + ch + 5, 30, 15, 4)
    Kit.textC(gc, r[1], x + 15, cy + ch + 6, i == K.range and T.accentText or T.muted, 8, "b")
    x = x + 34
  end
  Kit.textR(gc, "enter: send to a list", W - 8, cy + ch + 8, T.faint, 7)
end
function Chart.left() K.range = math.max(1, K.range - 1); loadChart() end
function Chart.right() K.range = math.min(#RANGES, K.range + 1); loadChart() end
function Chart.up() K.sel = math.max(1, K.sel - 1); loadChart() end
function Chart.down() K.sel = math.min(#K.list, K.sel + 1); loadChart() end
function Chart.enter()
  local q = selected()
  local s = q and K.series[q.sym .. ":" .. K.range]
  if not s or #s.pts == 0 then return end
  local ok = pcall(function() var.store("tkprice", s.pts) end)
  Kit.toast(ok and (#s.pts .. " prices stored in list tkprice") or "Could not store the list", ok and "info" or "err")
end

local App = { id = "ticker", name = "Ticker", blurb = "Markets", theme = T, pages = { Watch, Chart } }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, T.ok); gc:setPen("medium", "smooth")
  gc:drawPolyLine({ x, y + 28, x + 14, y + 22, x + 26, y + 25, x + 40, y + 12, x + 54, y + 16, x + 76, y + 3 }); gc:setPen("thin", "smooth")
end
function App.open()
  if #K.list > 0 then return end
  local saved = Kit.load("tk_list", "^GSPC,AAPL,BTC-USD,EURUSD=X")
  if type(saved) ~= "string" or saved == "" then saved = "^GSPC,AAPL,BTC-USD,EURUSD=X" end
  for _, sym in ipairs(Kit.split(saved, ",")) do if sym ~= "" then K.list[#K.list + 1] = { sym = sym } end end
end
function App.onLink(up) if up then K.lastCycle = 0; K.busy = false end end
function App.onWifi(up) if up then K.lastCycle = 0 end end
function App.tick(t)
  if not (Kit.S.ready and Kit.S.wifi.up) or K.busy or #K.list == 0 then return end
  local pg = Kit.page() and Kit.page().id
  if pg == "wifi" then return end
  if K.want and pg == "chart" and selected() then K.want = false; fetch(selected(), K.range) return end
  -- quotes: one symbol at a time, the whole list once a minute
  if K.next <= #K.list then
    local q = K.list[K.next]
    if fetch(q, 1) then K.next = K.next + 1 end
  elseif t - K.lastCycle > 60000 then K.lastCycle = t; K.next = 1 end
end
App.menu = {
  { "Add a symbol", function() addSymbol() end },
  { "Refresh now", function() K.next = 1; K.series = {}; K.want = true end },
}
Kit.register(App)
end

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

-- ===========================================================================
-- nScroll: an endless scroller. The main page is memes and photos, one per screen,
-- painted at the calculator's own resolution. A second page has text posts.
--   Memes: down / click next, up back, left / right channel, enter zoom (arrows look around)
--          q sharper or faster, i load times, r newest
--   Posts: the same keys, no zoom
--   Memes come from Lemmy, posts from Bluesky: public addresses, no account, no key.
--   Needs firmware capabilities: fetch (JGET) and, for pictures, pic (firmware 5.8). Uses time for "3h".
--
-- What is hidden: anything marked NSFW, every post or author that carries a content label,
-- and authors who ask not to be shown to apps without a sign-in.
-- ===========================================================================
do
local T = {
  bg = { 10, 12, 18 }, card = { 24, 28, 38 }, card2 = { 44, 52, 70 }, line = { 58, 66, 86 },
  text = { 255, 255, 255 }, muted = { 200, 208, 224 }, faint = { 140, 150, 172 },
  accent = { 0, 220, 200 }, accentText = { 0, 34, 32 }, ok = { 0, 220, 200 }, warn = { 255, 200, 70 }, err = { 255, 90, 110 },
  headBg = { 10, 12, 18 }, headText = { 255, 255, 255 }, headFaint = { 140, 150, 172 }, font = "sansserif",
}
local HEART, REPOST, REPLY = { 255, 80, 120 }, { 90, 220, 120 }, { 110, 170, 255 }

-- name, what it is, who made the feed, the feed's own name.   To add one, copy a line.
local FEEDS = {
  { "Discover", "What is popular right now", "z72i7hdynmk6r22z27h6tvur", "whats-hot" },
  { "News", "Verified news outlets", "kkf4naxqmweop7dv4l2iqqf5", "verified-news" },
  { "Cats", "It is cats", "jfhpnnst6flqway4eaeqzj2a", "cats" },
  { "NBA", "Basketball talk", "25zp6dqvuu53muwi6fy7ln3u", "nba-convo" },
  { "College hoops", "College basketball", "wdsx45erphqsmuag3w2fq3k7", "CollegeBball" },
  { "Formula 1", "Races, teams and arguments", "gkvpokm7ec5j5yxls6xk4e3z", "formula-one" },
  { "Game dev", "People making games", "4jrld6fwpnwqehtce56qshzv", "game-dev" },
  { "Star Wars", "A long time ago", "oio4hkxaop4ao4wz2pp3f4cr", "starwars" },
  { "Tech", "Technology headlines", "cndfx4udwgvpjaakvxvh7wm5", "flipboard-tech" },
  { "Space", "Posts by astronomers", "jcoy7v3a2t4rcfdh6i4kza25", "astro" },
  { "Books", "What people are reading", "geoqe3qls5mwezckxxsewys2", "aaaexopfwwyk6" },
  { "Cooking", "Dinner ideas", "geoqe3qls5mwezckxxsewys2", "aaai43yetqshu" },
  { "Indie music", "New finds", "o7h5luxtujwgu62w5am7j2tj", "indie-music" },
  { "Birds", "Bird photos, described", "ffkgesg3jsv2j7aagkzrtcvt", "aaagllxbcbsje" },
  { "Animals", "Mammals of every size", "ffkgesg3jsv2j7aagkzrtcvt", "aaan2gurxv3kk" },
}
local URL = "https://public.api.bsky.app/xrpc/app.bsky.feed.getFeed?feed=at://did:plc:%s/app.bsky.feed.generator/%s&limit=%d"
-- "*" paths come back as one comma separated line. None of these values can hold a comma.
local HEADS = { "cursor", "feed.*.post.cid", "feed.*.post.author.handle", "feed.*.post.likeCount", "feed.*.post.repostCount",
                "feed.*.post.replyCount", "feed.*.post.indexedAt", "feed.*.post.embed.$type" }
-- Free text can hold anything, line breaks too, so each block ends with the post's cid as an end mark.
local EACH = { "feed.%d.post.labels.*.val", "feed.%d.post.author.labels.*.val", "feed.%d.post.embed.external.title",
               "feed.%d.post.record.text", "feed.%d.post.cid" }
-- Photo descriptions can be long and a reply stops at 6000 bytes, so they go last.
local LAST = { "feed.%d.post.embed.images.0.alt", "feed.%d.post.cid" }
local MAX_CMD = 1080            -- the nternet-Link drops longer command lines
local PER_PAGE = 4              -- posts per request, when the command has room for them
local AHEAD = 4                 -- load more when fewer than this many posts are left
local KEEP = 60                 -- posts kept to scroll back through
local METERS = 0.049            -- one calculator screen is 49 mm tall
local HARMLESS = { bot = true, ["vip-protection"] = true }

local S = { feed = 1, posts = {}, at = 1, seen = {}, cursor = "", gen = 0, busy = false, want = false, ended = false,
            err = nil, errT = 0, cap = PER_PAGE, dry = 0, empty = 0, off = 0, count = 0, total = 0, clock = nil, clockT = 0, anim = nil }

-- ---- text -----------------------------------------------------------------
local SWAP = { ["\226\128\152"] = "'", ["\226\128\153"] = "'", ["\226\128\156"] = '"', ["\226\128\157"] = '"',
  ["\226\128\147"] = "-", ["\226\128\148"] = "-", ["\226\128\166"] = "...", ["\226\128\162"] = "*", ["\226\134\146"] = "->",
  ["\226\128\168"] = "\n", ["\226\128\169"] = "\n", ["\194\160"] = " ", ["\194\173"] = "" }
-- keeps Latin, Greek and Cyrillic, drops emoji. Second value: true if most of it cannot be shown.
local function clean(s)
  local lost = 0
  s = s:gsub("[\192-\255][\128-\191]*", function(c)
    if SWAP[c] then return SWAP[c] end
    local b = c:byte()
    if #c == 2 and b >= 194 and b <= 211 and b ~= 204 and b ~= 205 then return c end
    if b >= 212 and b <= 237 and b ~= 226 then lost = lost + 1 end      -- a letter from a script the calculator has no font for
    return ""
  end)
  s = s:gsub("\r", ""):gsub("\t", " "):gsub("[%z\1-\9\11-\31]", "")
  s = s:gsub("[ ]+", " "):gsub(" ?\n ?", "\n"):gsub("\n\n+", "\n")
  s = Kit.trim(s)
  return s, lost * 2 > #s
end
local function encode(s)
  return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function short(n)
  n = tonumber(n) or 0
  if n >= 1e6 then return string.format("%.1fM", n / 1e6) end
  if n >= 1e4 then return string.format("%.0fK", n / 1e3) end
  if n >= 1e3 then return string.format("%.1fK", n / 1e3) end
  return string.format("%d", n)
end
local function unixOf(iso)
  local y, m, d, h, mi = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+)")
  if not y then return nil end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y = y - 1; m = m + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * (m - 3) + 2) / 5) + d - 719469
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60
end
local function age(post)
  if not S.clock or not post.unix then return "" end
  local s = math.max(0, S.clock + (Kit.now() - S.clockT) / 1000 - post.unix)
  if s < 3600 then return math.max(1, math.floor(s / 60)) .. "m" end
  if s < 86400 then return math.floor(s / 3600) .. "h" end
  if s < 86400 * 365 then return math.floor(s / 86400) .. "d" end
  return math.floor(s / 86400 / 365) .. "y"
end
local function distance(n) return string.format("%.1f m", n * METERS) end

-- ---- loading --------------------------------------------------------------
local load
local function request(n)                 -- the JGET command for n posts from S.cursor
  local f = FEEDS[S.feed]
  local url = string.format(URL, f[3], f[4], n)
  if S.cursor ~= "" then url = url .. "&cursor=" .. encode(S.cursor) end
  local p = {}
  for _, h in ipairs(HEADS) do p[#p + 1] = h end
  for _, part in ipairs({ EACH, LAST }) do
    for i = 0, n - 1 do for _, e in ipairs(part) do p[#p + 1] = string.format(e, i) end end
  end
  return "JGET " .. url .. "\t" .. table.concat(p, ",")
end
local function blocked(labels)
  for l in labels:gmatch("[^,]+") do if not HARMLESS[l] then return true end end
  return false
end
local function parse(data)                -- reply -> list of posts, next cursor, number of posts sent
  local l = Kit.split(data, "\n")
  local cids = (l[2] or "") ~= "" and Kit.split(l[2], ",") or {}
  local col = {}
  for i = 3, 8 do col[i] = Kit.split(l[i] or "", ",") end
  local out, k = {}, 9
  local function upTo(mark)               -- the lines before the end mark, or nil if the reply was cut short
    local part = {}
    while l[k] do
      if l[k] == mark then k = k + 1 return table.concat(part, "\n") end
      part[#part + 1] = l[k]; k = k + 1
    end
    return nil, table.concat(part, "\n")
  end
  local found = {}
  for i, cid in ipairs(cids) do
    local labels, title = (l[k] or "") .. "," .. (l[k + 1] or ""), l[k + 2] or ""
    k = k + 3
    local raw = upTo(cid)
    if not raw then break end
    found[i] = { labels = labels, title = title, raw = raw }
  end
  for i, f in ipairs(found) do
    local cid = cids[i]
    local alt, cut = upTo(cid)
    local text, odd = clean(f.raw)
    local kind = (col[8][i] or ""):match("embed%.(%a+)") or ""
    local tag = (kind == "images" or kind == "gallery") and "PHOTO" or kind == "video" and "VIDEO" or kind == "external" and "LINK"
                or kind == "recordWithMedia" and "PHOTO + QUOTE" or kind == "record" and "QUOTE" or nil
    local extra = clean(tag == "LINK" and f.title or alt or cut or "")
    if not S.seen[cid] then
      S.seen[cid] = true
      if not blocked(f.labels) and not odd and (text ~= "" or extra ~= "") then
        out[#out + 1] = { who = (col[3][i] or "?"):gsub("%.bsky%.social$", ""), text = text, tag = tag, extra = extra, feed = S.feed,
                          likes = short(col[4][i]), reposts = short(col[5][i]), replies = short(col[6][i]), unix = unixOf(col[7][i]) }
      end
    end
  end
  return out, l[1] or "", #cids
end
local function step(d)                    -- move one post and start the slide
  S.at = S.at + d; S.off = 0
  S.anim = { from = d, t0 = Kit.now() }
  if d > 0 and S.at > (S.far or 1) then
    S.far = S.at; S.count = S.count + 1; S.total = S.total + 1
    if S.count % 50 == 0 then Kit.toast(S.count .. " posts, " .. distance(S.count) .. " of scrolling") end
  end
  while #S.posts > KEEP and S.at > KEEP / 2 do table.remove(S.posts, 1); S.at = S.at - 1; S.far = S.far - 1 end
  load()
end
local function flow()                     -- this feed has run out: carry on with the next one
  S.feed = S.feed % #FEEDS + 1
  S.cursor, S.dry, S.cap, S.empty = "", 0, PER_PAGE, S.empty + 1
  if S.empty > #FEEDS then S.ended = true end
end
function load(force)
  if S.busy or S.ended or not Kit.S.ready then return end
  if not force and #S.posts - S.at >= AHEAD then return end
  if S.err and not force and Kit.now() - S.errT < 15000 then return end
  if #request(1) > MAX_CMD then flow() end   -- some feeds grow their page marker until it no longer fits
  local n = S.cap
  while n > 1 and #request(n) > MAX_CMD do n = n - 1 end
  S.busy = true
  local gen = S.gen
  local sent = Kit.send(request(n), function(kind, data)
    if gen ~= S.gen then return end       -- the feed was changed while this was on its way
    S.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if S.cap > 1 and (data:find("TOO BIG", 1, true) or data:find("NOT JSON", 1, true)) then S.cap = math.floor(S.cap / 2) return load(true) end
      if data:find("HTTP [45]") and not data:find("HTTP 429", 1, true) and #S.posts > 0 then flow() return load() end
      S.errT = Kit.now()
      S.err = data:find("HTTP 5", 1, true) and "This feed is not answering right now" or data:find("HTTP 429", 1, true) and "Slow down: too many requests"
              or data:find("HTTP 4", 1, true) and "This feed is gone" or data:find("NO WIFI", 1, true) and "No Wi-Fi" or data
      return
    end
    local first = #S.posts == 0
    local got, cursor, count = parse(data)
    S.err = nil
    for _, p in ipairs(got) do S.posts[#S.posts + 1] = p end
    if #got > 0 then S.dry, S.empty = 0, 0 else S.dry = S.dry + 1 end
    if cursor == "" or (count == 0 and cursor == S.cursor) or S.dry >= 8 then flow() else S.cursor = cursor end
    if first and #got > 0 then S.at, S.far = 1, 1; S.count = S.count + 1; S.total = S.total + 1; S.want = false
    elseif S.want and S.posts[S.at + 1] then S.want = false; step(1) end
    load()
  end)
  if not sent then S.busy = false end
end
local function restart()                  -- newest posts of the current feed
  S.gen = S.gen + 1
  S.posts, S.seen, S.at, S.far, S.off, S.cursor, S.dry = {}, {}, 1, 1, 0, "", 0
  S.busy, S.want, S.ended, S.err, S.anim, S.cap, S.empty = false, false, false, nil, nil, PER_PAGE, 0
  load(true)
end
local function pickFeed(i)
  S.feed = (i - 1) % #FEEDS + 1
  Kit.save("ns_feed", S.feed); Kit.save("ns_total", S.total)
  restart()
end

-- ---- drawing --------------------------------------------------------------
local TOP, SIDE = 48, 36                  -- where the text starts, width of the column with the counts
local function heart(gc, x, y)
  gc:fillArc(x, y, 8, 8, 0, 360); gc:fillArc(x + 6, y, 8, 8, 0, 360)
  gc:fillPolygon({ x, y + 5, x + 14, y + 5, x + 7, y + 13, x, y + 5 })
end
local function loop(gc, x, y)
  gc:fillRect(x + 1, y + 2, 9, 2); gc:fillRect(x + 1, y + 2, 2, 7)
  gc:fillRect(x + 4, y + 10, 9, 2); gc:fillRect(x + 11, y + 5, 2, 7)
  gc:fillPolygon({ x + 9, y - 1, x + 14, y + 3, x + 9, y + 7, x + 9, y - 1 })
  gc:fillPolygon({ x + 5, y + 7, x, y + 11, x + 5, y + 15, x + 5, y + 7 })
end
local function bubble(gc, x, y)
  Kit.rrect(gc, x, y, 14, 10, 4); gc:fillPolygon({ x + 3, y + 8, x + 9, y + 8, x + 3, y + 14, x + 3, y + 8 })
end
local function layout(gc, p)              -- wraps once per post: measuring text is slow on the calculator
  if p.lines then return end
  local w, room = Kit.W - SIDE - 22, Kit.H - TOP - 20
  for _, size in ipairs({ 14, 12, 10, 9 }) do
    gc:setFont("sansserif", "r", size)
    local lh, rows = math.floor(size * 1.5), {}
    if p.text ~= "" then for _, s in ipairs(Kit.wrap(gc, p.text, w)) do rows[#rows + 1] = { s = s, size = size, h = lh } end end
    if p.tag then
      if #rows > 0 then rows[#rows + 1] = { h = 5 } end
      rows[#rows + 1] = { tag = p.tag, h = 15 }
      if p.extra ~= "" then
        gc:setFont("sansserif", "i", 9)
        for _, s in ipairs(Kit.wrap(gc, p.extra, w - 8)) do rows[#rows + 1] = { s = s, size = 9, alt = true, h = 13 } end
      end
    end
    local h = 0
    for _, r in ipairs(rows) do h = h + r.h end
    p.lines, p.height = rows, h
    if h <= room then break end
  end
  p.room = room
end
local FACES = { { 0, 150, 140 }, { 200, 80, 110 }, { 90, 110, 220 }, { 200, 130, 30 }, { 130, 80, 190 }, { 60, 140, 70 } }
local function drawPost(gc, p, dy, off)
  layout(gc, p)
  local W, H = Kit.W, Kit.H
  local top = Kit.HEADER + 3 + dy
  Kit.rgb(gc, T.card); Kit.rrect(gc, 4, top, W - 8, H - Kit.HEADER - 18, 8)
  local sum = 0
  for i = 1, #p.who do sum = sum + p.who:byte(i) end
  Kit.rgb(gc, FACES[sum % #FACES + 1]); gc:fillArc(10, top + 4, 17, 17, 0, 360)
  Kit.textC(gc, p.who:sub(1, 1):upper(), 18.5, top + 6, T.text, 9, "b")
  Kit.textR(gc, age(p), W - 12, top + 6, T.faint, 8)
  gc:setFont("sansserif", "b", 9)
  Kit.text(gc, Kit.fit(gc, p.who, W - 78), 32, top + 5, T.muted, 9, "b")
  local y0 = TOP + dy
  local ct, cb = math.max(Kit.HEADER, y0), math.min(H - 16, y0 + p.room)
  if cb > ct then
    gc:clipRect("set", 0, ct, W - SIDE - 4, cb - ct)
    local y = y0 - off
    for _, r in ipairs(p.lines) do
      if y + r.h > ct and y < cb then
        if r.tag then
          gc:setFont("sansserif", "b", 7)
          Kit.rgb(gc, T.card2); Kit.rrect(gc, 10, y + 1, gc:getStringWidth(r.tag) + 10, 12, 4)
          Kit.text(gc, r.tag, 15, y + 2, T.accent, 7, "b")
        elseif r.s then
          if r.alt then Kit.rgb(gc, T.line); gc:fillRect(11, y, 2, r.h) end
          Kit.text(gc, r.s, r.alt and 18 or 12, y, r.alt and T.muted or T.text, r.size, r.alt and "i" or "r")
        end
      end
      y = y + r.h
    end
    gc:clipRect("reset")
  end
  local cx = W - 8 - SIDE / 2
  local y = top + 38
  if y > Kit.HEADER - 14 and y < H then
    Kit.rgb(gc, HEART); heart(gc, cx - 7, y); Kit.textC(gc, p.likes, cx, y + 16, T.muted, 7, "b")
    Kit.rgb(gc, REPOST); loop(gc, cx - 7, y + 40); Kit.textC(gc, p.reposts, cx, y + 57, T.muted, 7, "b")
    Kit.rgb(gc, REPLY); bubble(gc, cx - 7, y + 82); Kit.textC(gc, p.replies, cx, y + 98, T.muted, 7, "b")
  end
end
local function overflow(p) return p.lines and math.max(0, p.height - p.room) or 0 end
local SLIDE = 180

local Feed = { id = "feed", name = "Posts" }
function Feed.paint(gc)
  local W, H = Kit.W, Kit.H
  local p = S.posts[S.at]
  if not p then
    local msg = S.err or (not Kit.S.ready and "Plug in your nternet-Link") or (S.ended and "Nothing to show in this feed right now") or "Loading " .. FEEDS[S.feed][1] .. "..."
    local hint = (S.err or S.ended) and "enter: try again     right: next feed" or (Kit.S.ready and not Kit.S.wifi.up and "Not on Wi-Fi yet? Press shift + tab") or ""
    gc:setFont("sansserif", "b", 11)
    Kit.textC(gc, Kit.fit(gc, msg, W - 20), W / 2, 90, S.err and T.err or T.muted, 11, "b")
    Kit.textC(gc, hint, W / 2, 112, T.faint, 8)
    return
  end
  local a, dy = S.anim, 0
  if a then
    local f = (Kit.now() - a.t0) / SLIDE
    if f >= 1 then S.anim = nil else dy = math.floor(a.from * (1 - f) * (1 - f) * (H - Kit.HEADER)) end
  end
  if dy ~= 0 then
    local other = S.posts[S.at - S.anim.from]
    if other then drawPost(gc, other, dy - S.anim.from * (H - Kit.HEADER), 0) end
  end
  drawPost(gc, p, dy, S.off)
  Kit.rgb(gc, T.bg); gc:fillRect(0, H - 14, W, 14)
  Kit.text(gc, FEEDS[p.feed][1], 6, H - 13, T.accent, 7, "b")
  local note = (S.off < overflow(p) and "down: read on") or (S.posts[S.at + 1] and "down: next") or (S.ended and "You reached the end of everything")
               or S.err or "loading more..."
  Kit.textC(gc, note, W / 2, H - 13, S.err and not S.posts[S.at + 1] and T.err or T.faint, 7)
  Kit.textR(gc, S.count .. "  |  " .. distance(S.count), W - 6, H - 13, T.faint, 7)
end
function Feed.open() if #S.posts == 0 then load() end end
function Feed.down()
  local p = S.posts[S.at]
  if not p then return Feed.enter() end
  local more = overflow(p)
  if S.off < more then S.off = math.min(more, S.off + p.room - 26) return end
  if S.posts[S.at + 1] then step(1)
  elseif not S.ended then S.want = true; load(true) end
end
function Feed.up()
  if S.off > 0 then S.off = math.max(0, S.off - (S.posts[S.at].room - 26)) return end
  S.want = false
  if S.at > 1 then step(-1) end
end
function Feed.enter()
  if S.posts[S.at] then return Feed.down() end
  if not S.busy then restart() end
end
function Feed.mouseDown() Feed.enter() end
local function here() local p = S.posts[S.at]; return p and p.feed or S.feed end
function Feed.left() pickFeed(here() - 1) end
function Feed.right() pickFeed(here() + 1) end
function Feed.charIn(ch) if ch == "r" or ch == "R" then restart() end end

-- ===========================================================================
-- memes and photos
-- ===========================================================================
-- name, what it is, Lemmy community.   To add one, copy a line.
local CHANNELS = {
  { "Memes", "The main event", "memes@lemmy.world" },
  { "Funny", "Funny pictures", "funny@sh.itjust.works" },
  { "me_irl", "Same", "me_irl@lemmy.world" },
  { "Programmer humor", "It works on my calculator", "programmer_humor@programming.dev" },
  { "Science memes", "Peer reviewed", "science_memes@mander.xyz" },
  { "History memes", "Old news", "historymemes@piefed.social" },
  { "Star Wars memes", "Hello there", "starwarsmemes@lemmy.world" },
  { "Star Trek memes", "Set phasers to funny", "tenforward@lemmy.world" },
  { "RPG memes", "Roll for humor", "rpgmemes@ttrpg.network" },
  { "Linux memes", "Btw", "linuxmemes@lemmy.world" },
  { "Comics", "Comic strips", "comicstrips@lemmy.world" },
  { "Cats", "Cat photos", "cat@lemmy.world" },
  { "Dogs", "Dog photos", "dogs@lemmy.world" },
  { "Owls", "Superb owls", "superbowl@lemmy.world" },
  { "Photos", "Interesting pictures", "pics@lemmy.world" },
}
local LIST = "https://lemmy.world/api/v3/post/list?type_=All&sort=Hot&limit=%d&community_name=%s"
local COLS = { "next_page", "posts.*.post.id", "posts.*.post.nsfw", "posts.*.community.nsfw", "posts.*.post.url_content_type",
               "posts.*.post.thumbnail_url", "posts.*.post.published", "posts.*.counts.score", "posts.*.counts.comments" }
local BAR = 28                            -- title and channel under the picture
-- name, screen pixels per picture pixel, most bytes to send
local QUALITY = { { "sharp", 1, 9000 }, { "medium", 1.5, 6000 }, { "fast", 2, 4000 } }
local M = { ch = 1, list = {}, at = 1, far = 0, seen = {}, cursor = "", gen = 0, busy = false, ended = false, cap = 5, dry = 0,
            err = nil, errT = 0, q = 1, zoom = nil, info = false, job = nil, paintMs = nil }

-- ---- picture code -> rectangles (format: see the PIC service) ----------------
-- Works in slices so the calculator stays responsive. out.cols[i] = { x, y, w, h, x, y, w, h, ... } for colour i
local function decoder(data)
  local nl = data:find("\n", 1, true)
  local W, H, n, sw, sh = (nl and data:sub(1, nl - 1) or ""):match("^P1 (%d+) (%d+) (%d+) (%d+) (%d+)$")
  if not W then return nil end
  W, H, n = tonumber(W), tonumber(H), tonumber(n)
  local byte = data.byte
  local pal, cols, area = {}, {}, {}
  for c = 0, n - 1 do pal[c] = { byte(data, nl + 1 + c * 3, nl + 3 + c * 3) }; cols[c] = {}; area[c] = 0 end
  local out = { W = W, H = H, pal = pal, cols = cols, n = n, rects = 0, sw = tonumber(sw), sh = tonumber(sh) }
  local i, y = nl + 1 + n * 3, 0
  local xs, cs, k = { 0 }, { -1 }, 1      -- the row above as runs: start and colour of each
  local open = {}                         -- start x -> { place in its colour's list, width, colour } of rectangles that may grow
  return function(ms)                     -- true when finished, nil on damaged data
    local t0 = Kit.now()
    while y < H do
      local nx, nc, m = {}, {}, 0         -- this row as runs
      local x, a, last = 0, 1, -1
      while x < W do
        local b = byte(data, i)
        if not b then return nil end
        i = i + 1
        local what, len = math.floor(b / 16), b % 16 + 1
        if len == 16 then
          local e = byte(data, i)
          if not e then return nil end
          len = 16 + e; i = i + 1
        end
        local stop = x + len
        if stop > W then return nil end
        if what < 15 then
          if what >= n then return nil end
          if what ~= last then m = m + 1; nx[m] = x; nc[m] = what; last = what end
        else                              -- copy the runs above between x and stop
          if y == 0 then return nil end
          while a < k and xs[a + 1] <= x do a = a + 1 end
          local p = a
          while p <= k and xs[p] < stop do
            local c = cs[p]
            if c ~= last then m = m + 1; nx[m] = xs[p] > x and xs[p] or x; nc[m] = c; last = c end
            p = p + 1
          end
        end
        x = stop
      end
      local now = {}
      for j = 1, m do
        local x0, c = nx[j], nc[j]
        local w = (nx[j + 1] or W) - x0
        local o = open[x0]
        area[c] = area[c] + w
        if o and o[2] == w and o[3] == c then local l = cols[c]; l[o[1] + 3] = l[o[1] + 3] + 1
        else
          local l = cols[c]
          local at = #l + 1
          l[at] = x0; l[at + 1] = y; l[at + 2] = w; l[at + 3] = 1
          o = { at, w, c }; out.rects = out.rects + 1
        end
        now[x0] = o
      end
      open = now; xs, cs, k = nx, nc, m
      y = y + 1
      if y < H and Kit.now() - t0 > ms then return false end
    end
    local base = 0                        -- the most common colour is painted once, as the background
    for c = 1, n - 1 do if area[c] > area[base] then base = c end end
    out.rects = out.rects - #cols[base] / 4
    cols[base] = {}; out.base = base
    return true, out
  end
end
local function paintPic(gc, p, x0, y0, w, h)
  local s = math.min(w / p.W, h / p.H)
  if s < 1.5 and s > 1 then s = 1 end     -- whole pixels keep small lettering readable
  local pw, ph = math.floor(p.W * s), math.floor(p.H * s)
  x0 = x0 + math.floor((w - pw) / 2); y0 = y0 + math.floor((h - ph) / 2)
  local c = p.pal[p.base]
  gc:setColorRGB(c[1], c[2], c[3]); gc:fillRect(x0, y0, pw, ph)
  local floor = math.floor
  for i = 0, p.n - 1 do
    local l = p.cols[i]
    if #l > 0 then
      c = p.pal[i]; gc:setColorRGB(c[1], c[2], c[3])
      if s == 1 then
        for j = 1, #l, 4 do gc:fillRect(x0 + l[j], y0 + l[j + 1], l[j + 2], l[j + 3]) end
      else
        for j = 1, #l, 4 do
          local xa, ya = floor(l[j] * s), floor(l[j + 1] * s)
          gc:fillRect(x0 + xa, y0 + ya, floor((l[j] + l[j + 2]) * s) - xa, floor((l[j + 1] + l[j + 3]) * s) - ya)
        end
      end
    end
  end
end

-- ---- loading ----------------------------------------------------------------
local pump
local function picCmd(p, zoom)
  local q = QUALITY[M.q]
  local side = zoom and (p.small and 256 or 384) or (p.small and 256 or 320)
  local z = zoom or { 100, 50, 50 }
  return string.format("PIC %s?format=jpg&thumbnail=%d\t%d\t%d\t15\t%d\t%d\t%d\t%d", p.url, side,
                       math.floor(Kit.W / q[2]), math.floor((Kit.H - BAR) / q[2]), q[3], z[1], z[2], z[3])
end
local function getPic(p, zoom)
  M.busy = true
  local gen, q, t0 = M.gen, M.q, Kit.now()
  local sent = Kit.send(picCmd(p, zoom), function(kind, data)
    if gen ~= M.gen then return end
    M.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if data:find("UNPLUGGED", 1, true) or data:find("TIMED OUT", 1, true) or data:find("NO RESPONSE", 1, true) or data:find("PIC NET", 1, true) then
        M.err, M.errT = "The picture did not arrive", Kit.now()          -- worth another try in a moment
      elseif not p.small then p.small = true                             -- too big for the nternet-Link's memory: ask for a smaller original
      else p.bad = true; if zoom then M.zoom = nil; p.bad = nil; p.noZoom = true end end
    elseif q == M.q then
      M.err = nil
      local d = { data = data, ms = Kit.now() - t0, bytes = #data }
      if zoom then if M.zoom == zoom then zoom.pic = d end else p.pic = d end
    end
    pump()
  end)
  if not sent then M.busy = false end
end
local function getPage()
  M.busy = true
  local gen, n = M.gen, M.cap
  local cols = {}
  for i, c in ipairs(COLS) do cols[i] = c end
  for i = 0, n - 1 do cols[#cols + 1] = "posts." .. i .. ".post.name" end
  local url = string.format(LIST, n, CHANNELS[M.ch][3]) .. (M.cursor ~= "" and "&page_cursor=" .. encode(M.cursor) or "")
  local sent = Kit.send("JGET " .. url .. "\t" .. table.concat(cols, ","), function(kind, data)
    if gen ~= M.gen then return end
    M.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if M.cap > 1 and (data:find("TOO BIG", 1, true) or data:find("NOT JSON", 1, true)) then M.cap = math.floor(M.cap / 2) return pump() end
      M.errT = Kit.now()
      M.err = data:find("HTTP 429", 1, true) and "Slow down: too many requests" or data:find("HTTP", 1, true) and "The meme server is not answering right now"
              or data:find("NO WIFI", 1, true) and "No Wi-Fi" or data
      return
    end
    M.err = nil
    local l = Kit.split(data, "\n")
    local col = {}
    for i = 2, #COLS do col[i] = Kit.split(l[i] or "", ",") end
    local new = 0
    for i, id in ipairs(col[2]) do
      local url = (col[6][i] or ""):match("^(https://[%w%.%-]+/pictrs/image/[%w%.%-]+)")
      if id ~= "" and not M.seen[id] then
        M.seen[id] = true
        if url and col[3][i] == "false" and col[4][i] == "false" and (col[5][i] or ""):sub(1, 6) == "image/" then
          M.list[#M.list + 1] = { url = url, title = clean(l[#COLS + i] or ""), unix = unixOf(col[7][i]), score = short(col[8][i]), comments = short(col[9][i]) }
          new = new + 1
        end
      end
    end
    M.dry = new > 0 and 0 or M.dry + 1
    if (l[1] or "") == "" or l[1] == M.cursor or M.dry >= 10 then M.ended = true end
    M.cursor = l[1] or ""
    pump()
  end)
  if not sent then M.busy = false end
end
-- One request at a time, most wanted first: the picture on screen, more posts, then the next two pictures.
function pump()
  local p = M.list[M.at]
  if p and p.bad then                     -- cannot be shown: drop it
    table.remove(M.list, M.at)
    if M.at > #M.list and M.at > 1 and M.ended then M.at = #M.list end
    return pump()
  end
  local z = M.zoom
  local want = z or p
  if want and not want.rects and want.pic and not M.job then
    local d = decoder(want.pic.data)
    if d then M.job = { run = d, to = want } elseif z then M.zoom = nil else p.bad = true return pump() end
  end
  if p and p.title and M.at > M.far then M.far = M.at; S.count = S.count + 1; S.total = S.total + 1 end
  if M.busy or not Kit.S.ready or not Kit.has("pic") then return end
  if M.err and Kit.now() - M.errT < 8000 then return end
  if z and not z.pic then return getPic(p, z) end
  if p and not p.pic then return getPic(p) end
  if not M.ended and #M.list - M.at < 3 then return getPage() end
  for i = M.at + 1, M.at + 2 do
    local q = M.list[i]
    if q and not q.pic and not q.bad then return getPic(q) end
  end
end
local function tickJob()                  -- turn picture code into rectangles, a slice at a time
  local j = M.job
  if not j then return end
  local ok, out = j.run(45)
  if ok == false then return end
  M.job = nil
  if ok then
    j.to.rects = out
    local shownNow = j.to == (M.zoom or M.list[M.at])
    if shownNow then Kit.redraw(true) end
  elseif j.to == M.zoom then M.zoom = nil; Kit.redraw(true)
  else j.to.bad = true end
  pump()
  local n = M.list[M.at + 1]              -- have the next one ready before it is asked for
  if not M.job and n and n.pic and not n.rects and not n.bad then
    local d = decoder(n.pic.data)
    if d then M.job = { run = d, to = n } else n.bad = true end
  end
end
local function moveTo(i)
  M.at = i; M.zoom = nil
  if M.job and M.job.to ~= M.list[i] then M.job = nil end
  for k, p in ipairs(M.list) do           -- keep memory small: rectangles for 3 pictures, code for 7
    if k < i - 1 or k > i + 1 then p.rects = nil end
    if k < i - 3 or k > i + 3 then p.pic = nil end
  end
  while M.at > 40 do table.remove(M.list, 1); M.at = M.at - 1; M.far = M.far - 1 end
  pump()
end
local function memes()                    -- newest of the current channel
  M.gen = M.gen + 1
  M.list, M.seen, M.at, M.far, M.cursor, M.dry, M.cap = {}, {}, 1, 0, "", 0, 5
  M.busy, M.ended, M.err, M.zoom, M.job = false, false, nil, nil, nil
  pump()
end
local function pickChannel(i)
  M.ch = (i - 1) % #CHANNELS + 1
  Kit.save("ns_ch", M.ch); Kit.save("ns_total", S.total)
  memes()
end

-- ---- the page -----------------------------------------------------------------
local Memes = { id = "memes", name = "Memes", full = true }
function Memes.quiet() local p = M.list[M.at]; return p ~= nil and p.rects ~= nil end
function Memes.open() pump() end
function Memes.paint(gc)
  local W, H = Kit.W, Kit.H
  local p = M.list[M.at]
  local r = (M.zoom and M.zoom.rects) or (p and p.rects)
  Kit.rgb(gc, T.bg); gc:fillRect(0, 0, W, H)
  if r then
    local t0 = Kit.now()
    paintPic(gc, r, 0, 0, W, H - BAR)
    M.paintMs = Kit.now() - t0
  else
    local old = Kit.S.ready and not Kit.has("pic")
    local msg = not Kit.S.ready and "Plug in your nternet-Link" or old and "Pictures need firmware 5.8 or newer" or M.err
                or (M.ended and not p and "That was every meme. Nice work.") or "Loading " .. CHANNELS[M.ch][1] .. "..."
    gc:setFont("sansserif", "b", 11)
    Kit.textC(gc, Kit.fit(gc, msg, W - 20), W / 2, 78, M.err and T.err or T.muted, 11, "b")
    Kit.textC(gc, old and "tab: text posts work without it" or M.ended and not p and "right: next channel" or (Kit.S.ready and not Kit.S.wifi.up and "Not on Wi-Fi yet? Press shift + tab")
              or "tab: posts and channels", W / 2, 98, T.faint, 8)
  end
  Kit.rgb(gc, T.card); gc:fillRect(0, H - BAR, W, BAR)
  if p then
    gc:setFont("sansserif", "b", 9)
    Kit.text(gc, Kit.fit(gc, p.title, W - 12), 6, H - BAR + 1, T.text, 9, "b")
    Kit.rgb(gc, HEART); heart(gc, 6, H - 13)
    local left = p.score .. "   " .. p.comments .. (p.comments == "1" and " comment   " or " comments   ") .. age(p)
    if M.info and r then
      local d = (M.zoom or p).pic
      left = string.format("%s   sent %.1f KB in %.1f s   %d blocks drawn in %d ms", p.score, d.bytes / 1000, d.ms / 1000, r.rects, M.paintMs)
    end
    Kit.text(gc, left, 24, H - 14, T.muted, 7)
  end
  if not M.info or not r then
    Kit.textR(gc, M.zoom and (M.zoom.rects and "arrows: look around   enter: back" or "zooming in...") or CHANNELS[M.ch][1] .. "   " .. S.count, W - 6, H - 14, T.accent, 7, "b")
  end
end
local function look(dx, dy)
  local z = M.zoom
  if not z then return false end
  local x, y = Kit.clamp(z[2] + dx * 50, 0, 100), Kit.clamp(z[3] + dy * 50, 0, 100)
  if x ~= z[2] or y ~= z[3] then M.zoom = { z[1], x, y }; M.job = nil; pump() end
  return true
end
function Memes.down()
  if look(0, 1) then return end
  if M.list[M.at + 1] then moveTo(M.at + 1) elseif M.list[M.at] and not M.ended then moveTo(M.at + 1) elseif not M.list[M.at] and M.err then M.err = nil; pump()
  elseif M.ended then moveTo(#M.list + 1) end
end
function Memes.up() if look(0, -1) then return end if M.at > 1 then moveTo(M.at - 1) end end
function Memes.left() if not look(-1, 0) then pickChannel(M.ch - 1) end end
function Memes.right() if not look(1, 0) then pickChannel(M.ch + 1) end end
function Memes.enter()
  local p = M.list[M.at]
  if M.zoom then M.zoom = nil; pump()
  elseif p and p.rects and not p.noZoom then M.zoom = { 200, 50, 0 }; M.job = nil; pump()
  else Memes.down() end
end
function Memes.mouseDown() if M.zoom then M.zoom = nil; pump() else Memes.down() end end
function Memes.back() if M.zoom then M.zoom = nil; pump() return true end return false end
function Memes.charIn(ch)
  ch = ch:lower()
  if ch == "r" then memes()
  elseif ch == "i" then M.info = not M.info
  elseif ch == "q" then
    M.q = M.q % #QUALITY + 1; M.zoom, M.job = nil, nil
    Kit.save("ns_q", M.q)
    for _, p in ipairs(M.list) do p.pic, p.rects = nil, nil end
    M.gen = M.gen + 1; M.busy = false
    Kit.toast("Pictures: " .. QUALITY[M.q][1]); pump()
  end
end

-- ===========================================================================
-- the list of channels and feeds
-- ===========================================================================
local Feeds = { id = "feeds", name = "Channels" }
local function rows()
  local r = { { kind = "head", text = "SCROLLED  " .. S.count .. " (" .. distance(S.count) .. ")     ALL TIME  " .. S.total .. " (" .. distance(S.total) .. ")" },
              { kind = "head", text = "MEMES AND PHOTOS" } }
  for i, c in ipairs(CHANNELS) do r[#r + 1] = { kind = "item", text = c[1], sub = c[2], right = i == M.ch and "on" or nil, rightColor = T.ok, ch = i } end
  r[#r + 1] = { kind = "head", text = "TEXT POSTS" }
  for i, f in ipairs(FEEDS) do r[#r + 1] = { kind = "item", text = f[1], sub = f[2], right = i == S.feed and "on" or nil, rightColor = T.ok, feed = i } end
  return r
end
local st = { sel = 3, top = 0 }
function Feeds.open() st.sel = M.ch + 2 end
function Feeds.paint(gc) Kit.list(gc, rows(), st, nil, Kit.H - 4) end
function Feeds.up() Kit.moveSel(rows(), st, -1) end
function Feeds.down() Kit.moveSel(rows(), st, 1) end
function Feeds.enter()
  local r = rows()[st.sel]
  if r and r.ch then pickChannel(r.ch); Kit.goPageId("memes")
  elseif r and r.feed then pickFeed(r.feed); Kit.goPageId("feed") end
end

local App = { id = "scroll", name = "nScroll", blurb = "Memes, forever", theme = T, pages = { Memes, Feed, Feeds }, noStatus = true }
local function on(id) local p = Kit.page(); return p and p.id == id end
function App.open()
  local function saved(key, hi) return Kit.clamp(math.floor(tonumber(Kit.load(key, 1)) or 1), 1, hi) end
  S.feed, M.ch, M.q = saved("ns_feed", #FEEDS), saved("ns_ch", #CHANNELS), saved("ns_q", #QUALITY)
  S.total = math.floor(tonumber(Kit.load("ns_total", 0)) or 0)
end
function App.close() Kit.save("ns_total", S.total) end
function App.onLink(up)
  if not up then S.busy = false; M.busy = false return end
  if Kit.has("time") and not S.clock then Kit.time(function(u) if u then S.clock, S.clockT = u, Kit.now() end end) end
  S.err, M.err = nil, nil
  if on("feed") then load() else pump() end
end
function App.onWifi(up) if up then S.err, M.err = nil, nil; if on("feed") then load() else pump() end end end
function App.tick()
  if on("feed") then if S.want and not S.busy then load(true) elseif S.err then load() end
  elseif on("memes") then tickJob(); if M.err and not M.busy then pump() end end
end
function App.animating() return S.anim ~= nil end
App.menu = {
  { "Memes", function() Kit.goPageId("memes") end },
  { "Text posts", function() Kit.goPageId("feed") end },
  { "Channels", function() Kit.goPageId("feeds") end },
  { "Reset my scroll count", function() S.count, S.total = 0, 0; Kit.save("ns_total", 0); Kit.redraw() end },
}
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, T.card2); Kit.rrect(gc, x + 14, y - 3, 40, 13, 3)
  Kit.rgb(gc, T.card); Kit.rrect(gc, x + 8, y + 5, 52, 26, 5)
  Kit.rgb(gc, T.text); gc:fillRect(x + 14, y + 12, 26, 2); gc:fillRect(x + 14, y + 17, 20, 2)
  Kit.rgb(gc, HEART); heart(gc, x + 43, y + 12)
end
Kit.register(App)
end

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

-- ===========================================================================
-- Weather: a small EXAMPLE app. Copy this file to start your own.
-- It shows the whole pattern: a theme, pages, a web request through the nternet-Link,
-- the clock, saved settings, and registering with the kit.
--   Needs firmware capabilities: fetch (JGET) and time.
--   Data: open-meteo.com (free, no key). Location: ip-api.com, or type it in.
-- ===========================================================================
do
-- 1. Colours. Every app picks its own.
local T = {
  bg = { 20, 60, 110 }, card = { 34, 84, 148 }, card2 = { 60, 116, 190 }, line = { 120, 170, 230 },
  text = { 255, 255, 255 }, muted = { 215, 232, 255 }, faint = { 170, 200, 240 },
  accent = { 255, 214, 80 }, accentText = { 20, 40, 70 }, ok = { 130, 240, 170 }, warn = { 255, 214, 80 }, err = { 255, 140, 130 },
  headBg = { 20, 60, 110 }, headText = { 255, 255, 255 }, headFaint = { 170, 200, 240 }, font = "sansserif",
}
local URL = "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s&current_weather=true&daily=temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=5"
local PATHS = "current_weather.temperature,current_weather.windspeed,current_weather.weathercode,daily.temperature_2m_max.*,daily.temperature_2m_min.*,utc_offset_seconds"
local WORDS = { [0] = "Clear", [1] = "Mostly clear", [2] = "Partly cloudy", [3] = "Cloudy", [45] = "Fog", [51] = "Drizzle", [61] = "Rain",
                [63] = "Rain", [65] = "Heavy rain", [71] = "Snow", [80] = "Showers", [95] = "Thunderstorm" }

-- 2. State. One table keeps it tidy.
local S = { lat = nil, lon = nil, place = "", now = nil, hi = {}, lo = {}, at = nil, busy = false, err = nil, fahrenheit = false }

local function shown(c) return S.fahrenheit and (c * 9 / 5 + 32) or c end
local function numbers(csv) local t = {}; for v in (csv .. ","):gmatch("([^,]*),") do t[#t + 1] = tonumber(v) end return t end

-- 3. Talking to the internet: ask the nternet-Link, get the answer in a callback.
local function refresh()
  if S.busy or not Kit.S.ready or not S.lat then return end
  S.busy = true
  Kit.send("JGET " .. string.format(URL, S.lat, S.lon) .. "\t" .. PATHS, function(kind, data)
    S.busy = false
    if kind ~= "result" then S.err = tostring(data) return end
    local f = Kit.split(data, "\n")
    if not tonumber(f[1]) then S.err = "Unexpected reply" return end
    S.err = nil
    S.now = { temp = tonumber(f[1]), wind = tonumber(f[2]) or 0, code = tonumber(f[3]) or 0 }
    S.hi, S.lo = numbers(f[4] or ""), numbers(f[5] or "")
    if Kit.has("time") then Kit.time(function(unix) if unix then S.at = Kit.clock(unix, (tonumber(f[6]) or 0) / 60) end end) end
  end)
end
local function locate()
  Kit.status("Finding where you are...", "info")
  Kit.send("JGET http://ip-api.com/json/?fields=lat,lon,city\tlat,lon,city", function(kind, data)
    local f = Kit.split(tostring(data), "\n")
    if kind ~= "result" or not tonumber(f[1]) then Kit.status("Could not find you: use menu, Type my location", "warn") return end
    S.lat, S.lon, S.place = f[1], f[2], f[3] or ""
    Kit.save("wx_lat", S.lat); Kit.save("wx_lon", S.lon); Kit.save("wx_place", S.place)   -- kept in the document
    Kit.status("", "info"); refresh()
  end)
end
local function typeLocation()
  Kit.prompt("Latitude", "Degrees, north is positive", S.lat or "", false, function(a)
    if not tonumber(a) then return end
    Kit.prompt("Longitude", "Degrees, east is positive", S.lon or "", false, function(b)
      if not tonumber(b) then return end
      S.lat, S.lon, S.place = a, b, "your spot"
      Kit.save("wx_lat", a); Kit.save("wx_lon", b); Kit.save("wx_place", S.place); refresh()
    end)
  end)
end

-- 4. A page: paint it, and say what the keys do.
local Now = { id = "now", name = "Now" }
function Now.paint(gc)
  local W = Kit.W
  if not S.now then
    Kit.textC(gc, S.err or (not Kit.S.wifi.up and "Connect Wi-Fi first (tab)" or (S.lat and "Getting the weather..." or "enter: find my location")),
              W / 2, 90, S.err and T.err or T.muted, 10, "b")
    return
  end
  Kit.text(gc, S.place, 12, Kit.HEADER + 6, T.muted, 10, "b")
  if S.at then Kit.textR(gc, "updated " .. S.at, W - 12, Kit.HEADER + 8, T.faint, 7) end
  Kit.text(gc, string.format("%.0f", shown(S.now.temp)), 12, Kit.HEADER + 22, T.text, 24, "b")
  Kit.text(gc, S.fahrenheit and "F" or "C", 12 + 16 * #string.format("%.0f", shown(S.now.temp)) + 4, Kit.HEADER + 26, T.accent, 12, "b")
  Kit.textR(gc, WORDS[S.now.code] or "Weather", W - 12, Kit.HEADER + 26, T.accent, 12, "b")
  Kit.textR(gc, string.format("wind %.0f km/h", S.now.wind), W - 12, Kit.HEADER + 44, T.muted, 9)
  local n = math.min(5, #S.hi)
  for i = 1, n do                                             -- a card per day
    local x = 10 + (i - 1) * ((W - 20) / 5)
    Kit.rgb(gc, T.card); Kit.rrect(gc, x + 1, 100, (W - 20) / 5 - 3, 62, 6)
    Kit.textC(gc, i == 1 and "today" or ("+" .. (i - 1) .. "d"), x + (W - 20) / 10, 104, T.faint, 7, "b")
    Kit.textC(gc, string.format("%.0f", shown(S.hi[i])), x + (W - 20) / 10, 118, T.text, 12, "b")
    Kit.textC(gc, string.format("%.0f", shown(S.lo[i] or 0)), x + (W - 20) / 10, 140, T.faint, 9)
  end
  Kit.textC(gc, "enter: refresh     u: C / F", W / 2, 170, T.faint, 7)
end
function Now.enter() if S.lat then refresh() else locate() end end
function Now.charIn(ch) if ch == "u" or ch == "U" then S.fahrenheit = not S.fahrenheit; Kit.save("wx_f", S.fahrenheit and 1 or 0) end end

-- 5. The app: name, theme, pages, and the hooks the kit calls.
local App = { id = "weather", name = "Weather", blurb = "Example app", theme = T, pages = { Now } }   -- the Wi-Fi page is added for you
function App.open()                                           -- runs each time the app is opened
  S.lat, S.lon, S.place = Kit.load("wx_lat"), Kit.load("wx_lon"), Kit.load("wx_place", "")
  S.fahrenheit = tonumber(Kit.load("wx_f", 0)) == 1
end
function App.onLink(up) if up then refresh() end end          -- the nternet-Link was plugged in (or the app opened while it was)
function App.onWifi(up) if up then refresh() end end          -- Wi-Fi came up
App.menu = {                                                  -- extra items in the calculator's menu key
  { "Find my location", function() locate() end },
  { "Type my location", function() typeLocation() end },
  { "Refresh", function() refresh() end },
}
Kit.register(App)                                             -- 6. Hand it to the kit. That is the whole app.
end
