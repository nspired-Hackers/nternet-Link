platform.apilevel = "2.7"
-- nternet-Link scroll, standalone. Built by build_apps.py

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
