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
