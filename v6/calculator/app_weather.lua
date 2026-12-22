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
