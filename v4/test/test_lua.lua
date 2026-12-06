-- Cross-check nlink.lua against reference frames from the C++ codec.
-- Run: lua5.4 test/test_lua.lua   (from the project root)

-- Stubs for the Nspire environment bits nlink.lua touches at load time
local now = 0
timer = { getMilliSecCounter = function() return now end }

dofile("calculator/nlink.lua")

local failures = 0
local function check(cond, msg)
  if cond then print("ok:   " .. msg)
  else print("FAIL: " .. msg) failures = failures + 1 end
end

-- Fake port capturing writes
local captured = ""
local fakePort = {
  write = function(_, s) captured = captured .. s end,
  read = function() end,
}

local statusGot, resultGot, errGot
local link = NLink.new{
  onStatus = function(s) statusGot = s end,
  onResult = function(b) resultGot = b end,
  onError = function(e) errGot = e end,
}
link.port = fakePort
link.connected = true
link.ready = true

-- 1. Lua TX frames must be byte-identical to the C++ codec's
link:_sendFrame("C", "PING")
check(captured == "~1C00|UElORw==|4636\n",
      "Lua frame for C/0/PING matches C++ reference")

captured = ""
link.txSeq = 5
link:_sendFrame("S", "WIFI OK 192.168.1.42")
check(captured == "~1S05|V0lGSSBPSyAxOTIuMTY4LjEuNDI=|9400\n",
      "Lua frame for S/5/'WIFI OK …' matches C++ reference")

-- 2. Lua RX: parse a C++-style status frame
link:_processLine("~1S05|V0lGSSBPSyAxOTIuMTY4LjEuNDI=|9400")
check(statusGot == "WIFI OK 192.168.1.42", "Lua parses C++ status frame payload")

-- 3. Corrupt frame is rejected (and NAK sent), handler not fired
statusGot = nil
captured = ""
link:_processLine("~1S05|V0lGSSBPSyAxOTIuMTY4LjEuNDI=|9401")  -- bad CRC
check(statusGot == nil, "Lua rejects corrupt frame")
check(captured:sub(1, 3) == "~1N", "Lua sends NAK on corrupt frame")

-- 4. Chunked body reassembly with END verification
-- Body "hello world" split in two D frames + E with len,crc
local function b64(s)  -- quick local encoder for building test frames
  local B = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local out = {}
  for i = 1, #s, 3 do
    local a, b2, c = s:byte(i, i + 2)
    local n = a * 65536 + (b2 or 0) * 256 + (c or 0)
    local c1 = math.floor(n / 262144) % 64
    local c2 = math.floor(n / 4096) % 64
    local c3 = math.floor(n / 64) % 64
    local c4 = n % 64
    out[#out + 1] = B:sub(c1 + 1, c1 + 1) .. B:sub(c2 + 1, c2 + 1)
        .. (b2 and B:sub(c3 + 1, c3 + 1) or "=")
        .. (c and B:sub(c4 + 1, c4 + 1) or "=")
  end
  return table.concat(out)
end

-- CRC helper mirroring the frame body checksum
local function crcOf(bodyStr)
  -- reuse the library's own crc via a frame: build body, ask _processLine to
  -- accept it — instead compute with a local copy of the algorithm
  local crc = 0xFFFF
  for i = 1, #bodyStr do
    crc = (crc ~ (bodyStr:byte(i) << 8)) & 0xFFFF
    for _ = 1, 8 do
      if (crc & 0x8000) ~= 0 then crc = ((crc << 1) ~ 0x1021) & 0xFFFF
      else crc = (crc << 1) & 0xFFFF end
    end
  end
  return crc
end

local function makeFrame(t, seq, payload)
  local body = t .. string.format("%02X", seq) .. "|" .. b64(payload)
  return "~1" .. body .. "|" .. string.format("%04X", crcOf(body))
end

resultGot, errGot = nil, nil
link:command("INFO")
link:_processLine(makeFrame("D", 10, "hello "))
link:_processLine(makeFrame("D", 11, "world"))
local bodyCrc = crcOf("hello world")
link:_processLine(makeFrame("E", 12, string.format("11,%x", bodyCrc)))
check(resultGot == "hello world", "Lua reassembles chunked body")
check(errGot == nil, "no error on valid body")

-- 5. A missing D requests one body replay without repeating the operation.
resultGot, errGot, captured = nil, nil, ""
link:command("SNAP")
link:_processLine(makeFrame("D", 13, "hello "))
captured = ""
link:_processLine(makeFrame("E", 14, string.format("11,%x", bodyCrc)))
check(resultGot == nil and captured == makeFrame("N", 14, "0E") .. "\n",
      "truncated body requests retransmission of the response")
link:_processLine(makeFrame("D", 15, "hello world"))
link:_processLine(makeFrame("E", 16, string.format("11,%x", bodyCrc)))
check(resultGot == "hello world", "replayed response delivered")
resultGot = nil
link:_processLine(makeFrame("E", 16, string.format("11,%x", bodyCrc)))
check(resultGot == nil, "late terminal replay ignored")

-- Lost acknowledgements retain the original sequence and stop after acceptance.
captured = ""
link.txSeq = 255
link:command("ASK test")
link:_processLine(makeFrame("S", 44, "WIFI NONE"))
local original = captured
now = 2001
link:tick()
check(captured == original .. original, "timeout retries the identical command frame")
link:_processLine(makeFrame("A", 17, ""))
local writes = captured
check(not link:command("SNAP") and captured == writes, "second operation blocked after ACK")
now = now + 3000
link:tick()
check(captured == writes, "accepted operation is never resubmitted")
now = now + 120001
link:tick()
local timeoutError = errGot
link:_processLine(makeFrame("D", 42, "late"))
link:_processLine(makeFrame("h", 43, "NLINK,test,wifi"))
check(timeoutError == "RESPONSE_TIMEOUT" and link.body == nil and link:command("PING"),
      "lost END drains late replies through a fresh handshake")
link:_processLine(makeFrame("S", 18, "PONG"))

-- A serial read may stop in the middle of a line; the next marker supersedes it.
statusGot = nil
link:command("PING")
local piece = "~1S99|partial"
fakePort.getValue = function() return piece end
link:_onData(fakePort)
piece = makeFrame("S", 19, "PONG") .. "\n"
link:_onData(fakePort)
check(statusGot == "PONG", "new marker recovers from truncated line")
captured = ""
check(not link:command(string.rep("x", 364)) and captured == "", "overlong command rejected before writing")

-- A corrupted END also asks the sender to replay the whole response. The
-- intact prefix from the first attempt must be discarded, including at wrap.
for _, loseFirstChunk in ipairs({false, true}) do
  resultGot, errGot, captured = nil, nil, ""
  link:command("SNAP")
  link:_processLine(makeFrame("A", 253, ""))
  if not loseFirstChunk then link:_processLine(makeFrame("D", 254, "hello ")) end
  link:_processLine(makeFrame("D", 255, "world"))
  local e = makeFrame("E", 0, string.format("11,%x", bodyCrc))
  link:_processLine(e:sub(1, -2) .. (e:sub(-1) == "0" and "1" or "0"))
  check(captured:sub(-#makeFrame("N", 0, "00")-1) == makeFrame("N", 0, "00") .. "\n",
        "bad END requests body replay across sequence wrap")
  link:_processLine(makeFrame("D", 1, "hello "))
  link:_processLine(makeFrame("D", 2, "world"))
  link:_processLine(makeFrame("E", 3, string.format("11,%x", bodyCrc)))
  check(resultGot == "hello world" and not errGot, "replay replaces partial or complete prefix")
end

-- The damaged frame may even have the wrong type. A replay starts with A to
-- discard previously accumulated bytes, independently of that damaged type.
resultGot = nil
link:command("INFO")
link:_processLine(makeFrame("D", 4, "hello world"))
local damagedEnd = makeFrame("E", 5, string.format("11,%x", bodyCrc)):gsub("~1E", "~1D")
link:_processLine(damagedEnd)
link:_processLine(makeFrame("A", 6, ""))
link:_processLine(makeFrame("D", 7, "hello world"))
link:_processLine(makeFrame("E", 8, string.format("11,%x", bodyCrc)))
check(resultGot == "hello world", "replay ACK resets body when damaged END looked like DATA")

-- Old firmware carries a decimal sequence solely in its N payload.
link.txSeq, captured = 42, ""
link:command("PING")
local ping = captured
link:_processLine(makeFrame("N", 99, "42"))
check(captured == ping .. ping, "legacy decimal NAK retries the matching command")
link:_processLine(makeFrame("S", 4, "PONG"))

-- Exercise disconnects using the real ASI callbacks and simulated ports.
asi = {CONNECTED = 1, DISCONNECTED = 2, ERROR = 3, stopScanning = function() end}
local function port()
  return {
    connect = function(self, cb) self.event = cb end,
    setReadListener = function(self, cb) self.listener = cb end,
    setReadTimeout = function() end,
    read = function() end, write = function() end,
    getValue = function(self) return self.data end
  }
end
local session = NLink.new{}
local old, fresh = port(), port()
session:_onPortFound(old)
old:event(asi.CONNECTED)
old.data = makeFrame("h", 0, "NLINK,test,wifi") .. "\n"
old.listener()
local previousGet = old.getValue
old.getValue = function() error("must not fetch stale data on read timeout") end
local skippedStale = pcall(old.listener, old, "timeout")
old.getValue = previousGet
check(skippedStale, "read timeout rearms without replaying the previous ASI buffer")
session:command("INFO")
old.data = makeFrame("D", 1, "old data") .. "\n~1D"
old.listener()
old:event(asi.ERROR, "detached")
session:_onPortFound(fresh)
if fresh.event then fresh:event(asi.CONNECTED) end
old:event(asi.DISCONNECTED)
old.listener()
fresh.data = makeFrame("h", 0, "NLINK,test,wifi") .. "\n"
if fresh.listener then fresh.listener() end
check(session.ready and session.port == fresh and not session.body,
      "disconnect clears state and old callbacks cannot tear down a new session")

print(failures == 0 and "\nAll Lua tests passed." or ("\nFAILURES: " .. failures))
os.exit(failures)
