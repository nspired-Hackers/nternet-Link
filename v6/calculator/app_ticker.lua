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
