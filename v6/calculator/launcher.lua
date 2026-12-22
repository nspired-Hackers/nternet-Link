-- ===========================================================================
-- Launcher: the one script that stays on the calculator. Apps are files stored
-- on the nternet-Link (firmware cap "store"); this lists them, downloads the one you
-- pick over the link, checks it, keeps a copy in this document and runs it.
-- The Store page installs, updates and removes apps over Wi-Fi.
--   device commands: APPS LIST / CATALOG / INSTALL <name> / REMOVE <name> /
--                    INFO <name> / GET <name> <offset> <n>
--   list and catalog lines:  name <tab> bytes <tab> crc <tab> title=..;ver=..;needs=..;blurb=..
-- ===========================================================================
do
local L = { apps = {}, cat = nil, catErr = nil, ast = { sel = 1, top = 0 }, sst = { sel = 1, top = 0 }, loaded = {}, job = nil, listed = false }
local T = Kit.theme()

local xor
if bit32 then xor = bit32.bxor else
  xor = function(a, b)
    local r, p = 0, 1
    while a > 0 or b > 0 do
      if a % 2 ~= b % 2 then r = r + p end
      a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
    end
    return r
  end
end
local CRC_T
local function crc16(s)                         -- CRC16-CCITT, table driven (same result as the firmware)
  if not CRC_T then
    CRC_T = {}
    for i = 0, 255 do
      local c = i * 256
      for _ = 1, 8 do if c >= 0x8000 then c = xor((c * 2) % 0x10000, 0x1021) else c = (c * 2) % 0x10000 end end
      CRC_T[i] = c
    end
  end
  local crc = 0xFFFF
  for i = 1, #s do crc = xor((crc % 256) * 256, CRC_T[xor(math.floor(crc / 256), s:byte(i))]) end
  return crc
end
local function parseLines(body)
  local out = {}
  for line in (body .. "\n"):gmatch("(.-)\n") do
    local f = Kit.split(line, "\t")
    if f[1] and f[1] ~= "" and tonumber(f[2]) then
      local a = { name = f[1], bytes = tonumber(f[2]), crc = (f[3] or ""):upper(), title = f[1], ver = "", needs = "", blurb = "" }
      for k, v in ((f[4] or "") .. ";"):gmatch("(%w+)=([^;]*);") do a[k] = v end
      out[#out + 1] = a
    end
  end
  table.sort(out, function(x, y) return x.title < y.title end)
  return out
end
local function missing(a)                       -- a capability this firmware lacks, or nil
  for cap in (a.needs or ""):gmatch("[^,]+") do if not Kit.has(cap) then return cap end end
end
local function installed(name) for _, a in ipairs(L.apps) do if a.name == name then return a end end end
local function refresh()
  if not Kit.S.ready then return end
  if not Kit.has("store") then L.listed = true; L.noStore = true return end
  Kit.send("APPS LIST", function(kind, data)
    L.listed = true
    if kind == "result" then L.apps = parseLines(data) else Kit.status(tostring(data), "err") end
  end)
end
local function loadCatalog()
  L.cat, L.catErr = nil, nil
  Kit.send("APPS CATALOG", function(kind, data)
    if kind == "result" then L.cat = parseLines(data) else L.cat = {}; L.catErr = tostring(data) end
  end)
end

local function start(a, code)
  local before = #Kit.apps
  local fn, err = loadstring(code, a.name)
  if not fn then Kit.status("App " .. a.title .. " is damaged: " .. tostring(err), "err") return end
  local ok, e2 = pcall(fn)
  if not ok or #Kit.apps == before then Kit.status("App " .. a.title .. " failed to start: " .. tostring(e2), "err") return end
  L.loaded[a.name] = { app = Kit.apps[#Kit.apps], crc = a.crc }
  Kit.buildMenu()
  Kit.openApp(L.loaded[a.name].app)
end
local function fetchPiece()
  local j = L.job
  if not j then return end
  if #j.code >= j.app.bytes then
    L.job = nil
    local code = j.code
    if #code ~= j.app.bytes or string.format("%04X", crc16(code)) ~= j.app.crc then
      Kit.status("Download of " .. j.app.title .. " did not check out: try again", "err") return
    end
    pcall(function() var.store("nl_code_" .. j.app.name, code); var.store("nl_crc_" .. j.app.name, j.app.crc) end)
    Kit.status("", "info")
    start(j.app, code)
    return
  end
  Kit.send(string.format("APPS GET %s %d %d", j.app.name, #j.code, 4096), function(kind, data)
    if kind ~= "result" or #data == 0 then L.job = nil; Kit.status("Could not load " .. j.app.title .. ": " .. tostring(data), "err") return end
    j.code = j.code .. data
    fetchPiece()
  end)
end
local function run(a)
  if L.job then return end
  local need = missing(a)
  if need then Kit.toast("Needs nternet-Link firmware with: " .. need, "err") return end
  local ld = L.loaded[a.name]
  if ld and ld.crc == a.crc then Kit.openApp(ld.app) return end
  local code, crc
  pcall(function() code = var.recall("nl_code_" .. a.name); crc = var.recall("nl_crc_" .. a.name) end)
  if type(code) == "string" and crc == a.crc and #code == a.bytes then start(a, code) return end
  L.job = { app = a, code = "" }
  Kit.status("Loading " .. a.title .. " from the nternet-Link...", "info")
  fetchPiece()
end

-- ---- installed apps ----
local Apps = { id = "apps", name = "Apps" }
local function appRows()
  local rows = { { kind = "head", text = "ON YOUR NTERNET-LINK   (enter = open, del = remove)" } }
  if not Kit.S.ready then rows[#rows + 1] = { kind = "note", text = "Looking for your nternet-Link... plug it into the top of the calculator." }
  elseif L.noStore then rows[#rows + 1] = { kind = "note", text = "This nternet-Link firmware has no app storage. Update it first." }
  elseif not L.listed then rows[#rows + 1] = { kind = "note", text = "Reading the app list..." }
  elseif #L.apps == 0 then
    rows[#rows + 1] = { kind = "note", text = "No apps installed yet." }
    rows[#rows + 1] = { kind = "act", act = "store", text = "Get apps from the Store..." }
  end
  for _, a in ipairs(L.apps) do
    local need = missing(a)
    rows[#rows + 1] = { kind = "item", act = "run", app = a, text = a.title, sub = a.blurb ~= "" and a.blurb or nil,
      right = need and ("needs " .. need) or (L.loaded[a.name] and "running" or ("v" .. a.ver)), rightColor = need and T.err or (L.loaded[a.name] and T.ok or T.faint) }
  end
  if #L.apps > 0 then
    rows[#rows + 1] = { kind = "head", text = "MORE" }
    rows[#rows + 1] = { kind = "act", act = "store", text = "Get more apps from the Store..." }
  end
  return rows
end
function Apps.open() if Kit.S.ready and not L.job then refresh() end end
function Apps.paint(gc)
  Kit.list(gc, appRows(), L.ast)
  local j = L.job
  if j then
    local W = Kit.W
    Kit.rgb(gc, T.card); Kit.rrect(gc, 30, 84, W - 60, 44, 8); Kit.rgb(gc, T.accent); Kit.rframe(gc, 30, 84, W - 60, 44, 8)
    Kit.textC(gc, "Loading " .. j.app.title, W / 2, 90, T.text, 10, "b")
    Kit.rgb(gc, T.card2); gc:fillRect(44, 112, W - 88, 6)
    Kit.rgb(gc, T.accent); gc:fillRect(44, 112, math.floor((W - 88) * math.min(1, #j.code / math.max(1, j.app.bytes))), 6)
  end
end
function Apps.up() Kit.moveSel(appRows(), L.ast, -1) end
function Apps.down() Kit.moveSel(appRows(), L.ast, 1) end
function Apps.enter()
  local r = appRows()[L.ast.sel]
  if not r then return end
  if r.act == "run" then run(r.app) elseif r.act == "store" then Kit.goPageId("store") end
end
local function remove(a)
  Kit.confirm("Remove app", "Remove " .. a.title .. " from this nternet-Link? You can install it again from the Store.", function()
    Kit.send("APPS REMOVE " .. a.name, function(kind, data)
      if kind == "error" then Kit.status(tostring(data), "err") else Kit.toast(a.title .. " removed") end
      pcall(function() var.store("nl_code_" .. a.name, ""); var.store("nl_crc_" .. a.name, "") end)
      refresh()
    end)
  end)
end
function Apps.del() local r = appRows()[L.ast.sel]; if r and r.act == "run" then remove(r.app) end end

-- ---- store ----
local Store = { id = "store", name = "Store" }
local function storeRows()
  local rows = { { kind = "head", text = "APP STORE   (enter = install or update, del = remove)" } }
  if L.noStore then rows[#rows + 1] = { kind = "note", text = "This nternet-Link firmware has no app storage. Update it first." }
  elseif not L.cat then rows[#rows + 1] = { kind = "note", text = Kit.S.wifi.up and "Getting the list of apps..." or "Connect Wi-Fi first (tab), then come back." }
  elseif L.catErr then rows[#rows + 1] = { kind = "note", text = "Could not reach the store: " .. L.catErr }
  elseif #L.cat == 0 then rows[#rows + 1] = { kind = "note", text = "The store is empty." } end
  for _, a in ipairs(L.cat or {}) do
    local have = installed(a.name)
    local state = not have and "install" or (have.crc ~= a.crc and "update" or "installed")
    local need = missing(a)
    rows[#rows + 1] = { kind = "item", act = "get", app = a, state = state, text = a.title,
      sub = (a.blurb ~= "" and (a.blurb .. "   ") or "") .. math.ceil(a.bytes / 1024) .. " KB" .. (need and ("   needs " .. need) or ""),
      right = L.installing == a.name and "installing..." or state, rightColor = state == "installed" and T.ok or T.accent }
  end
  rows[#rows + 1] = { kind = "head", text = "ACTIONS" }
  rows[#rows + 1] = { kind = "act", act = "reload", text = "Refresh the store" }
  return rows
end
function Store.open() if Kit.S.ready and Kit.has("store") and (not L.cat or L.catErr) then loadCatalog() end end
function Store.paint(gc) Kit.list(gc, storeRows(), L.sst) end
function Store.up() Kit.moveSel(storeRows(), L.sst, -1) end
function Store.down() Kit.moveSel(storeRows(), L.sst, 1) end
function Store.enter()
  local r = storeRows()[L.sst.sel]
  if not r then return end
  if r.act == "reload" then loadCatalog() return end
  if r.act ~= "get" or L.installing then return end
  if r.state == "installed" then Kit.toast(r.app.title .. " is already installed") return end
  L.installing = r.app.name
  Kit.status("Installing " .. r.app.title .. "...", "info")
  Kit.send("APPS INSTALL " .. r.app.name, function(kind, data)
    L.installing = nil
    if kind == "error" then Kit.status(tostring(data), "err") else Kit.toast(r.app.title .. " installed"); L.loaded[r.app.name] = nil end
    refresh()
  end)
end
function Store.del()
  local r = storeRows()[L.sst.sel]
  local have = r and r.act == "get" and installed(r.app.name)
  if have then remove(have) end
end

local App = { id = "home", name = "nternet-Link", theme = T, pages = { Apps, Store } }
function App.onLink(up) if up then refresh() else L.listed = false; L.job = nil end end
function App.onWifi(up) if up and Kit.page() == Store then Store.open() end end
function App.animating() return L.job ~= nil end
App.menu = { { "Refresh app list", function() refresh() end }, { "Open the Store", function() Kit.goPageId("store") end } }
Kit.register(App)
Kit.homeApp = App
end
