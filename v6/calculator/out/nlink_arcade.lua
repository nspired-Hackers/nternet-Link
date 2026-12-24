platform.apilevel = "2.7"
-- nternet-Link arcade, standalone. Built by build_apps.py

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
