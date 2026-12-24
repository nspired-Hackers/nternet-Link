platform.apilevel = "2.7"
-- nternet-Link putt, standalone. Built by build_apps.py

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
