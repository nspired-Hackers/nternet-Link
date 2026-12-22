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
