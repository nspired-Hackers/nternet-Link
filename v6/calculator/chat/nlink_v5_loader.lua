platform.apilevel = "2.7"
-- nternet-Link V5 loader. Put THIS in nlink_v5.tns (Script Editor, Set Script, save).
-- It never needs updating: it loads the calculator app from the board, so a Wi-Fi
-- update of the board updates the calculator app too.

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
-- nternet-Link V5 loader (needs NLink above it). This is all that lives in
-- nlink_v5.tns. The calculator app itself is stored on the board:
--   1. connect to the board, ask "APP INFO"  ->  "APP <version> <bytes> <crc>"
--   2. same as the copy saved in this document?  run the saved copy
--      otherwise download it ("APP GET <offset> <length>"), save it, run it
--   3. no board within a few seconds but a saved copy?  run the saved copy
-- So updating the board over Wi-Fi updates the calculator app as well.
-- The app takes over the same link (NLINK_HANDOFF) and can ask the loader to
-- fetch a newer app later (NLINK_LOADER.reload) without reopening the document.
-- ===========================================================================

local LOADER_VERSION = "1"
local PIECE = 6000          -- bytes per saved piece (the document refused 32 KB strings)
local GET = 6000            -- bytes per download request
local WAIT_MS = 5000        -- how long to wait for the board before running the saved copy

local L = { state = "start", msg = "Looking for the board...", got = 0, total = 0, t0 = 0 }
local link

local function nowMs() return timer.getMilliSecCounter() end
local function redraw() platform.window:invalidate() end

-- ---------------------------------------------------------------------------
-- copy saved in the document
-- ---------------------------------------------------------------------------
local function recall(k) local v; pcall(function() v = var.recall(k) end); return v end
local function store(k, v) return pcall(function() var.store(k, v) end) end

-- (every downloaded piece is CRC checked by the link; the saved copy is checked by reading
--  it back right after saving, and by its length each time it is opened)
local function loadCache()
  local ver, n = recall("nlc_ver"), tonumber(recall("nlc_n") or "")
  local crc, len = tonumber(recall("nlc_crc") or ""), tonumber(recall("nlc_len") or "")
  if type(ver) ~= "string" or not n or not crc or not len then return nil end
  local parts = {}
  for i = 1, n do
    local p = recall("nlc_" .. i)
    if type(p) ~= "string" then return nil end
    parts[i] = p
  end
  local code = table.concat(parts)
  if #code ~= len then return nil end                -- damaged or changed: do not trust it
  return { ver = ver, code = code, crc = crc }
end

local function saveCache(ver, code, crc)
  local n = math.ceil(#code / PIECE)
  for i = 1, n do
    if not store("nlc_" .. i, code:sub((i - 1) * PIECE + 1, i * PIECE)) then return false end
  end
  store("nlc_n", n); store("nlc_crc", crc); store("nlc_len", #code)
  if not store("nlc_ver", ver) then return false end
  local back = loadCache()                           -- read it back: the document must keep it exactly
  if not (back and back.code == code) then store("nlc_ver", "bad"); return false end
  return true
end

-- ---------------------------------------------------------------------------
-- running the app
-- ---------------------------------------------------------------------------
local cache = loadCache()
local ran = false

local function runApp(code, ver, fresh)
  local f, err = loadstring(code, "=nlink_app")
  if not f then L.state, L.msg = "error", "The app did not load: " .. tostring(err) return false end
  NLINK_HANDOFF = link
  NLINK_LOADER.version, NLINK_LOADER.fresh = ver, fresh
  L.state = "running"
  local ok, e = pcall(f)
  if not ok then L.state, L.msg = "error", "The app stopped: " .. tostring(e) return false end
  ran = true
  if on.construction then on.construction() end      -- the app's own start
  redraw()
  return true
end

-- ---------------------------------------------------------------------------
-- download
-- ---------------------------------------------------------------------------
local want   -- { ver, len, crc }
local parts = {}

local function fail(text)
  if cache and not ran then runApp(cache.code, cache.ver, false) return end
  L.state, L.msg = "error", text
  redraw()
end

local function nextPiece()
  if L.got >= want.len then
    local code = table.concat(parts)
    parts = {}
    if #code ~= want.len then fail("The download was damaged. Close and reopen to try again.") return end
    local saved = saveCache(want.ver, code, want.crc)
    cache = { ver = want.ver, code = code, crc = want.crc }
    runApp(code, want.ver, saved and "saved" or "unsaved")
    return
  end
  link:command("APP GET " .. L.got .. " " .. math.min(GET, want.len - L.got))
end

local function onAppInfo(text)
  local ver, len, crc = text:match("^APP (%S+) (%d+) (%x+)$")
  if not ver then fail("Unexpected reply from the board: " .. text) return end
  want = { ver = ver, len = tonumber(len), crc = tonumber(crc, 16) }
  if cache and cache.crc == want.crc and cache.ver == ver then
    runApp(cache.code, cache.ver, false)
    return
  end
  L.state, L.got, L.total, L.t0, parts = "download", 0, want.len, nowMs(), {}
  L.msg = "Loading calculator app " .. ver .. " from the board..."
  nextPiece()
  redraw()
end

local handlers = {
  onReady = function(ver)
    if L.state == "start" or L.state == "wait" or L.state == "reload" then
      L.state, L.msg = "info", "Board found (firmware " .. tostring(ver) .. ")"
      link:command("APP INFO")
      redraw()
    end
  end,
  onStatus = function(text, cmd, progress)
    if progress then return end
    if cmd == "APP INFO" then onAppInfo(text) end
  end,
  onResult = function(body, cmd)
    if cmd and cmd:sub(1, 8) == "APP GET " and L.state == "download" then
      parts[#parts + 1] = body
      L.got = L.got + #body
      redraw()
      nextPiece()
    end
  end,
  onError = function(text, cmd)
    if cmd == "APP INFO" then
      fail("This board's firmware is too old to send the app. Update it from the Arduino IDE.")
    elseif cmd and cmd:sub(1, 8) == "APP GET " then
      fail("Download stopped: " .. tostring(text) .. ". Close and reopen to try again.")
    end
  end,
  onConn = function(up)
    if not up and L.state == "download" then fail("The board was unplugged during the download.") end
    redraw()
  end,
}

link = NLink.new(handlers)

-- the app can ask for a newer copy (after the board updated itself over Wi-Fi)
local installScreen   -- (defined below)
NLINK_LOADER = {
  loaderVersion = LOADER_VERSION,
  reload = function()
    link.handlers = handlers
    ran = false
    for k in pairs(on) do on[k] = nil end            -- the old app's keys and screen go away
    installScreen()
    L.state, L.msg = "reload", "Loading the new calculator app..."
    platform.window:invalidate()
    if link.ready then handlers.onReady(link.fw) end
  end,
}

-- ---------------------------------------------------------------------------
-- screen (only while loading)
-- ---------------------------------------------------------------------------
local function paint(gc)
  if L.state == "running" then return end
  local W, H = platform.window:width(), platform.window:height()
  gc:setColorRGB(24, 24, 24); gc:fillRect(0, 0, W, H)
  gc:setColorRGB(255, 150, 30); gc:setFont("serif", "b", 16)
  local t = "nternet-Link"
  gc:drawString(t, (W - gc:getStringWidth(t)) / 2, 40, "top")
  gc:setColorRGB(255, 255, 255); gc:setFont("sansserif", "r", 9)
  local y = 80
  local function line(s)
    gc:drawString(s, math.max(6, (W - gc:getStringWidth(s)) / 2), y, "top"); y = y + 16
  end
  if L.state == "download" and L.total > 0 then
    line(L.msg)
    local bw = W - 60
    gc:setColorRGB(84, 84, 84); gc:fillRect(30, y + 4, bw, 8)
    gc:setColorRGB(255, 150, 30); gc:fillRect(30, y + 4, math.floor(bw * L.got / L.total), 8)
    y = y + 22
    gc:setColorRGB(210, 210, 210)
    local secs = math.max(0.001, (nowMs() - L.t0) / 1000)
    line(string.format("%d of %d KB   (%.1f KB/s)", math.floor(L.got / 1024), math.floor(L.total / 1024), L.got / 1024 / secs))
  elseif L.state == "error" then
    gc:setColorRGB(255, 80, 70)
    for w in (L.msg .. " "):gmatch("(.-%. )") do line(w) end
  else
    line(L.msg)
    if L.state == "wait" and not cache then
      gc:setColorRGB(210, 210, 210)
      line("Plug in the nternet-Link into the top of the calculator.")
      line("The calculator app is stored on the board.")
    end
  end
  gc:setColorRGB(170, 170, 170); gc:setFont("sansserif", "r", 7)
  gc:drawString("loader " .. LOADER_VERSION, 4, H - 12, "top")
end

local startT
local function tick()
  if not ran then
    link:tick()
    if L.state == "start" then L.state = "wait" end
    if L.state == "wait" and cache and nowMs() - startT > WAIT_MS then
      runApp(cache.code, cache.ver, false)       -- no board: the saved copy
    end
    redraw()
  end
end

installScreen = function()
  on.paint, on.timer = paint, tick
end
installScreen()

local started = false
local function start()
  if started then return end
  started = true
  startT = nowMs()
  if cache then L.msg = "Looking for the board (saved app " .. cache.ver .. " ready)..." end
  if not link:start() then
    if cache then runApp(cache.code, cache.ver, false) else L.state, L.msg = "error", "This OS has no USB link (needs OS 4.5 or newer)." end
  end
  timer.start(0.1)
end
function on.construction() start() end
function on.activate() start() end
