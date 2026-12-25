-- Calc Empire: a lemonade tycoon for the TI-Nspire CX
platform.apilevel = "2.0"

local floor, max, min, random, abs = math.floor, math.max, math.min, math.random, math.abs

---------------------------------------------------------------- data
BIZ = {
  { name = "Lemonade Stand", short = "Stand",       cost = 4, rate = 0.5, boss = "Penny" },
  { name = "Juice Truck",    short = "Truck",       cost = 1000, rate = 10, boss = "Rico" },
  { name = "Corner Cafe",    short = "Cafe",        cost = 45000, rate = 170, boss = "Marisol" },
  { name = "Bottling Plant", short = "Bottling",    cost = 1.2e6, rate = 1900, boss = "Gus" },
  { name = "Supermarket",    short = "Market",      cost = 4.5e7, rate = 3.2e4, boss = "Dana" },
  { name = "Soda Factory",   short = "Factory",     cost = 2.6e9, rate = 8e5, boss = "Otto" },
  { name = "Shipping Port",  short = "Port",        cost = 2e11, rate = 2.6e7, boss = "Capt. Reyes" },
  { name = "Skyscraper HQ",  short = "HQ",          cost = 1.8e13, rate = 1e9, boss = "Ms. Vance" },
}
MAXLV = 100
CITY = {
  { name = "Zest Town",    goal = 4, lv = 40, buyout = 1.8e8,  tree = "round" },
  { name = "Coral Bay",    goal = 5, lv = 42, buyout = 1.6e10,  tree = "palm" },
  { name = "Dune City",    goal = 6, lv = 45, buyout = 1.2e12, tree = "cactus" },
  { name = "Frostpeak",    goal = 7, lv = 45, buyout = 8e13, tree = "pine" },
  { name = "Neon Heights", goal = 8, lv = 50, buyout = 8e15, tree = "round" },
}
CITYMULT = { 1, 2.5, 6, 15, 40 }
WEATHER = {
  { name = "Sunny",     best = 4 },
  { name = "Cloudy",    best = 3 },
  { name = "Rainy",     best = 2 },
  { name = "Heat wave", best = 5 },
  { name = "Stormy",    best = 1 },
}
PRICES = { "Bargain", "Cheap", "Fair", "Pricey", "Premium" }
RECIPES = { "Classic", "Pink Berry", "Mint Chill", "Honey Gold", "Ginger Kick",
            "Mango Sun", "Lavender", "Spicy Lime", "Blue Frost", "Royal Zest" }
KINDS = { { "Stingy", 0.95, 1.15 }, { "Fair", 1.05, 1.35 }, { "Generous", 1.2, 1.7 } }
WHO = { "School fair", "Food blogger", "Beach party", "Office lunch", "Wedding", "Movie crew",
        "Marathon", "Hotel chain", "Film festival", "Science camp", "Food court", "Cruise line" }

---------------------------------------------------------------- state
function newState()
  local s = { v = 1, cash = 5, earned = 0, life = 0, city = 1, price = 3, w = 1, wn = 2, wt = 200,
              share = 0, out = 0, play = 0, ctime = 0, combo = 0, bestCombo = 0, squeezes = 0,
              perfects = 0, deals = 0, trips = 0, clean = 0, golds = 0, ads = 0, won = 0, wonAt = 0,
              ordT = 25, goldT = 150, boost = 0, seen = 0, day = 0.3, walked = 0, spin = 0,
              lv = {}, mgr = {}, stock = {}, rec = {}, ach = {}, ord = {} }
  for i = 1, 8 do s.lv[i] = 0; s.mgr[i] = 0; s.stock[i] = 0 end
  for i = 1, #RECIPES do s.rec[i] = 0 end
  for i = 1, 30 do s.ach[i] = 0 end
  return s
end
S = newState()
E = { toasts = {} }                       -- economy helpers; nothing in E is saved

function toast(t, c) local q = E.toasts; q[#q + 1] = { t = t, c = c or 1, life = 2.6 }; if #q > 4 then table.remove(q, 1) end end

local SUF = { "K", "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No", "Dc" }
function fmt(n)
  if n < 0 then return "-" .. fmt(-n) end
  if n < 100 and n ~= floor(n) then return string.format("%.1f", n) end
  if n < 1000 then return string.format("%d", floor(n)) end
  local i = 0
  while n >= 999.5 and i < #SUF do n = n / 1000; i = i + 1 end
  return string.format(n < 10 and "%.2f" or n < 100 and "%.1f" or "%.0f", n) .. SUF[i]
end
function clockText(s)
  local h, m = floor(s / 3600), floor(s / 60) % 60
  if h > 0 then return h .. "h " .. m .. "m" end
  return m .. "m " .. floor(s % 60) .. "s"
end

---------------------------------------------------------------- income
GROW = 1.135
local POWC = {}
local function gpow(n) local v = POWC[n]; if not v then v = GROW ^ n; POWC[n] = v end; return v end

function mile(lv) return (lv >= 25 and 2 or 1) * (lv >= 50 and 3 or 1) * (lv >= 100 and 5 or 1) end
function stage(lv) return lv >= 100 and 4 or lv >= 50 and 3 or lv >= 25 and 2 or lv > 0 and 1 or 0 end
function nextMile(lv) return lv < 25 and 25 or lv < 50 and 50 or lv < 100 and 100 or nil end
function open(i) return i <= CITY[S.city].goal end

function count(t) local n = 0; for i = 1, #t do n = n + t[i] end; return n end
function calcPerm() E.perm = CITYMULT[S.city] * (1 + 0.02 * count(S.ach)) * (1 + 0.05 * count(S.rec)) end
function priceMult()
  local d = S.price - WEATHER[S.w].best
  return ({ [0] = 1.3, 1.1, 0.85, 0.65, 0.5 })[abs(d)], d
end
function bizRate(i) local l = S.lv[i]; if l == 0 then return 0 end; return BIZ[i].rate * l * mile(l) * E.perm end
-- the income everything else is measured by; boosts are left out so they cannot feed on themselves
function calcRate()
  calcPerm()
  local t = 0
  for i = 1, 8 do t = t + bizRate(i) end
  E.base = t
  E.mult = priceMult() * (1 - S.share) * (S.boost > 0 and 2 or 1)
  E.rate = t * E.mult
  return E.rate
end

function buyCost(i, n) return BIZ[i].cost * gpow(S.lv[i]) * (gpow(n) - 1) / (GROW - 1) end
function buyCount(i, mode)
  local lv = S.lv[i]
  if lv == 0 then return 1 end
  local left = MAXLV - lv
  if mode == 1 then return min(1, left) elseif mode == 2 then return min(10, left) end
  local n, m = 0, nextMile(lv)
  if not m then return 0 end
  while n < m - lv and buyCost(i, n + 1) <= S.cash do n = n + 1 end
  return max(1, n)
end
function mgrCost(i) return BIZ[i].cost * 15 end

function pay(n) S.cash = S.cash + n; S.earned = S.earned + n; S.life = S.life + n end

function buy(i, mode)
  if not open(i) then return false, "Opens in a later city" end
  if i > 1 and S.lv[i - 1] == 0 then return false, "Build the " .. BIZ[i - 1].short .. " first" end
  if S.lv[i] >= MAXLV then return false, "Already level " .. MAXLV end
  local n = buyCount(i, mode)
  local c = buyCost(i, n)
  if S.cash < c then return false, "You need $" .. fmt(c) end
  local st = stage(S.lv[i])
  S.cash = S.cash - c; S.lv[i] = S.lv[i] + n
  calcRate()
  local st2 = stage(S.lv[i])
  if st2 > st then
    if st == 0 then toast(BIZ[i].name .. " is open!", 2) else toast(BIZ[i].short .. " Lv " .. S.lv[i] .. ": income x" .. ({ 0, 2, 3, 5 })[st2] .. "!", 2) end
  end
  return true, st2 > st
end
function hire(i)
  if S.lv[i] == 0 then return false, "Build it first" end
  if S.mgr[i] == 1 then return false, BIZ[i].boss .. " already runs this" end
  local c = mgrCost(i)
  if S.cash < c then return false, BIZ[i].boss .. " costs $" .. fmt(c) end
  S.cash = S.cash - c; S.mgr[i] = 1
  pay(S.stock[i]); S.stock[i] = 0
  toast(BIZ[i].boss .. " now runs the " .. BIZ[i].short, 2)
  return true
end
HOLD = 120                                 -- seconds of sales a place without a manager can hold
function collect()
  local t = 0
  for i = 1, 8 do t = t + S.stock[i]; S.stock[i] = 0 end
  if t > 0 then pay(t) end
  return t
end

---------------------------------------------------------------- actions worth cash
function squeezeValue() return max(1, E.rate * 0.9) end
-- q: 2 perfect, 1 good, 0 miss
function squeezed(q)
  S.squeezes = S.squeezes + 1
  if q == 0 then S.combo = 0; return 0 end
  if q == 2 then S.combo = S.combo + 1; S.perfects = S.perfects + 1 end
  S.bestCombo = max(S.bestCombo, S.combo)
  local v = squeezeValue() * (q == 2 and 1.5 or 0.7) * (1 + min(S.combo, 20) * 0.05)
  pay(v)
  local found
  if q == 2 and S.combo >= 10 and S.combo % 5 == 0 and random() < 0.16 then
    local left = {}
    for i = 1, #RECIPES do if S.rec[i] == 0 then left[#left + 1] = i end end
    if #left > 0 then
      found = left[random(#left)]; S.rec[found] = 1; calcRate()
      toast("New recipe: " .. RECIPES[found] .. "! +5% forever", 2)
    end
  end
  return v, found
end

function newOrder()
  local big = S.lv[2] > 0 and random() < 0.45
  local k = random(#KINDS)
  local K = KINDS[k]
  -- stored in seconds of income, so an order never goes stale
  return { who = random(#WHO), big = big and 1 or 0, k = k, sec = big and random(100, 170) or random(18, 38),
           lim = K[2] + random() * (K[3] - K[2]), ask = 1, pat = 2, t = random(150, 240) }
end
function orderValue(o) return max(8, E.base * priceMult() * (1 - S.share) * o.sec) * o.ask end
-- returns "yes", "no" (try again) or "gone"
function offer(n)
  local o = S.ord[n]
  if o.ask <= o.lim + 0.001 then
    local v = orderValue(o)
    table.remove(S.ord, n); S.deals = S.deals + 1
    if o.big == 1 then E.cargo = v else pay(v) end
    return "yes", v, o
  end
  o.pat = o.pat - 1
  if o.pat <= 0 then table.remove(S.ord, n); S.walked = S.walked + 1; return "gone" end
  return "no"
end
function delivered(frac, coins)
  local v = (E.cargo or 0) * frac + coins * squeezeValue() * 0.5
  E.cargo = nil; S.trips = S.trips + 1
  if frac >= 1 then S.clean = S.clean + 1 end
  pay(v)
  return v
end

function adCost() return max(200, E.base * 75) end
function advertise()
  if S.out == 1 then return false, "The rival is gone" end
  if S.share <= 0 then return false, "They have no customers here yet" end
  local c = adCost()
  if S.cash < c then return false, "You need $" .. fmt(c) end
  S.cash = S.cash - c; S.ads = S.ads + 1; S.share = max(0, S.share - 0.04); calcRate()
  return true
end
function buyout()
  if S.out == 1 then return false, "You already own them" end
  if S.ctime < 300 then return false, "They have not arrived yet" end
  if S.share > 0.10 then return false, "Get their share to 10% first" end
  local c = CITY[S.city].buyout
  if S.cash < c then return false, "You need $" .. fmt(c) end
  S.cash = S.cash - c; S.out = 1; S.share = 0; calcRate()
  toast("You bought out Sourpuss Inc!", 2)
  return true
end

function goalMet() local c = CITY[S.city]; return S.lv[c.goal] >= c.lv and S.out == 1 end
function moveOn()
  if not goalMet() then return false end
  if S.city == 5 then
    if S.won == 0 then S.won = 1; S.wonAt = S.play end
    return "won"
  end
  S.city = S.city + 1
  S.cash = 5; S.earned = 0; S.share = 0; S.out = 0; S.ctime = 0; S.boost = 0; S.ord = {}; S.combo = 0
  for i = 1, 8 do S.lv[i] = 0; S.mgr[i] = 0; S.stock[i] = 0 end
  E.cargo = nil
  calcRate()
  return "city"
end

---------------------------------------------------------------- achievements
local function lvAny(n) for i = 1, 8 do if S.lv[i] >= n then return true end end end
local function lvAll(n) for i = 1, CITY[S.city].goal do if S.lv[i] < n then return false end end; return true end
ACH = {
  { "First Drop", "Squeeze a lemon", function() return S.squeezes >= 1 end },
  { "Warming Up", "Squeeze 100 times", function() return S.squeezes >= 100 end },
  { "Iron Wrist", "Squeeze 1000 times", function() return S.squeezes >= 1000 end },
  { "On a Roll", "10 perfect in a row", function() return S.bestCombo >= 10 end },
  { "Untouchable", "30 perfect in a row", function() return S.bestCombo >= 30 end },
  { "Sharp Eye", "250 perfect squeezes", function() return S.perfects >= 250 end },
  { "Wheels Up", "Buy the Juice Truck", function() return S.lv[2] > 0 end },
  { "Barista", "Open the Corner Cafe", function() return S.lv[3] > 0 end },
  { "Industrial", "Open the Bottling Plant", function() return S.lv[4] > 0 end },
  { "Aisle One", "Open the Supermarket", function() return S.lv[5] > 0 end },
  { "Fizz Boss", "Open the Soda Factory", function() return S.lv[6] > 0 end },
  { "Set Sail", "Open the Shipping Port", function() return S.lv[7] > 0 end },
  { "Top Floor", "Build the Skyscraper HQ", function() return S.lv[8] > 0 end },
  { "Growing Up", "Any business at Lv 50", function() return lvAny(50) end },
  { "Maxed Out", "Any business at Lv 100", function() return lvAny(100) end },
  { "Well Rounded", "All in a city at Lv 50", function() return lvAll(50) end },
  { "Delegator", "Hire 4 managers", function() return count(S.mgr) >= 4 end },
  { "Hands Free", "Hire 8 managers", function() return count(S.mgr) >= 8 end },
  { "Dealmaker", "Close 10 deals", function() return S.deals >= 10 end },
  { "Silver Tongue", "Close 100 deals", function() return S.deals >= 100 end },
  { "On the Road", "Finish 5 deliveries", function() return S.trips >= 5 end },
  { "Smooth Driver", "10 deliveries, no damage", function() return S.clean >= 10 end },
  { "Road Legend", "50 deliveries", function() return S.trips >= 50 end },
  { "Gold Rush", "Catch 10 golden lemons", function() return S.golds >= 10 end },
  { "Mad Men", "Run 25 ad campaigns", function() return S.ads >= 25 end },
  { "Hostile Takeover", "Buy out a rival", function() return S.out == 1 end },
  { "Moving Out", "Reach your 2nd city", function() return S.city >= 2 end },
  { "Coast to Coast", "Reach your 5th city", function() return S.city >= 5 end },
  { "Head Chef", "Find all 10 recipes", function() return count(S.rec) >= 10 end },
  { "Calc Emperor", "Finish all 5 cities", function() return S.won == 1 end },
}
function checkAch()
  for i = 1, #ACH do
    if S.ach[i] == 0 and ACH[i][3]() then
      S.ach[i] = 1; calcRate(); toast("Award: " .. ACH[i][1] .. "  +2%", 2)
    end
  end
end

---------------------------------------------------------------- the clock
local slow = 0
function nextWeather() local r = random(100); return r <= 32 and 1 or r <= 58 and 2 or r <= 78 and 3 or r <= 91 and 4 or 5 end
function tick(dt)
  S.play = S.play + dt; S.ctime = S.ctime + dt
  S.day = (S.day + dt / 480) % 1
  if S.boost > 0 then S.boost = max(0, S.boost - dt) end
  calcRate()
  local m = E.mult * dt
  for i = 1, 8 do
    if S.lv[i] > 0 then
      local r = bizRate(i)
      if S.mgr[i] == 1 then pay(r * m)
      else S.stock[i] = min(max(S.stock[i], r * HOLD * E.mult), S.stock[i] + r * m) end
    end
  end
  slow = slow + dt
  if slow < 0.5 then return end
  local d = slow; slow = 0
  S.wt = S.wt - d
  if S.wt <= 0 then S.w = S.wn; S.wn = nextWeather(); S.wt = random(150, 260); E.newWeather = true end
  if S.out == 0 and S.ctime > 300 then
    if S.share == 0 and S.seen < S.city then S.seen = S.city; S.share = 0.05; toast("Sourpuss Inc. moved into town!", 3) end
    S.share = min(0.35, S.share + d / 9000)
  end
  for i = #S.ord, 1, -1 do local o = S.ord[i]; o.t = o.t - d; if o.t <= 0 and E.busyOrder ~= o then table.remove(S.ord, i) end end
  if S.lv[1] > 0 then S.ordT = S.ordT - d end
  if S.ordT <= 0 then
    S.ordT = random(50, 85)
    if #S.ord < 3 then S.ord[#S.ord + 1] = newOrder(); E.newOrder = true end
  end
  S.goldT = S.goldT - d
  checkAch()
end

---------------------------------------------------------------- save text
function encode(v)
  local t = type(v)
  if t == "number" then return string.format("%.12g", v) .. ";" end
  local out = { "{" }
  for k, x in pairs(v) do
    if type(x) == "number" or type(x) == "table" then out[#out + 1] = (type(k) == "number" and "#" .. k or k) .. "=" .. encode(x) end
  end
  out[#out + 1] = "}"
  return table.concat(out)
end
function decode(s)
  local p = 1
  local function val(depth)
    if depth > 4 then error("deep") end
    if s:sub(p, p) ~= "{" then
      local a, b, n = s:find("^([%d%.eE%+%-]+);", p); p = b + 1; return assert(tonumber(n))
    end
    p = p + 1
    local t = {}
    while s:sub(p, p) ~= "}" do
      local a, b, h, k = s:find("^(#?)(%w+)=", p); p = b + 1
      t[h == "#" and tonumber(k) or k] = val(depth + 1)
    end
    p = p + 1
    return t
  end
  return val(0)
end
function saveText() local b = encode(S); local c = 7; for i = 1, #b do c = (c * 31 + b:byte(i)) % 65521 end; return "CE1:" .. c .. ":" .. b end
function loadText(txt)
  if type(txt) ~= "string" then return false end
  local c, b = txt:match("CE1:(%d+):(%b{})")
  if not b then return false end
  local h = 7; for i = 1, #b do h = (h * 31 + b:byte(i)) % 65521 end
  if h ~= tonumber(c) then return false end
  local ok, t = pcall(decode, b)
  if not ok or type(t) ~= "table" then return false end
  local n = newState()
  for k, v in pairs(n) do
    if type(v) == "table" and type(t[k]) == "table" then
      if k == "ord" then n.ord = t.ord else for i = 1, #v do if type(t[k][i]) == "number" then v[i] = t[k][i] end end end
    elseif type(v) == "number" and type(t[k]) == "number" then n[k] = t[k] end
  end
  n.city = max(1, min(5, floor(n.city)))
  S = n; E.cargo = nil; calcRate()
  return true
end
calcRate()
---------------------------------------------------------------- 3D city
-- A real perspective camera. Everything that stands still is projected once per camera
-- position and kept as a list of ready shapes, so a still camera costs almost no maths.
local floor, max, min, random, abs = math.floor, math.max, math.min, math.random, math.abs
local sin, cos, pi, sqrt = math.sin, math.cos, math.pi, math.sqrt
local sort = table.sort

W3 = { yaw = 0, want = 0, off = 0.42, offWant = 0.42, dist = 8.4, detail = 2, items = {}, ground = {}, stale = true, sel = 1 }
local RING, ROAD = 4.7, 6.9
local CX, CY, F = 159, 108, 205
local PITCH = 0.36
local sp, cp = sin(PITCH), cos(PITCH)

THEME = {
  { g = { 104, 176, 84 },  far = { 74, 140, 80 },   road = { 82, 84, 92 },  pave = { 186, 182, 170 }, leaf = { 58, 148, 62 },  sky = { 120, 190, 240 }, haze = { 206, 232, 246 } },
  { g = { 226, 206, 150 }, far = { 66, 158, 186 },  road = { 104, 98, 92 }, pave = { 214, 202, 178 }, leaf = { 46, 156, 88 },  sky = { 88, 186, 236 },  haze = { 214, 240, 240 } },
  { g = { 214, 158, 98 },  far = { 178, 98, 62 },   road = { 96, 78, 72 },  pave = { 206, 176, 140 }, leaf = { 70, 138, 72 },  sky = { 240, 178, 112 }, haze = { 252, 226, 176 } },
  { g = { 226, 234, 242 }, far = { 142, 164, 190 }, road = { 92, 100, 114 }, pave = { 190, 200, 212 }, leaf = { 44, 108, 88 }, sky = { 146, 180, 214 }, haze = { 226, 236, 246 } },
  { g = { 62, 58, 88 },    far = { 88, 54, 128 },   road = { 40, 40, 58 },  pave = { 98, 94, 126 },   leaf = { 92, 74, 168 }, sky = { 88, 62, 150 },   haze = { 236, 120, 170 } },
}

-- daylight: how much of each colour channel gets through, and whether lamps are on
function setLight()
  local d = S.day                            -- 0 midnight, 0.5 noon
  local h = max(0, min(1, (0.27 - abs(d - 0.5)) * 9 + 0.5))      -- 1 day, 0 night
  local dusk = max(0, 1 - abs(h - 0.5) * 2)
  local w = S.w
  local dim = (w == 1 or w == 4) and 1 or w == 2 and 0.9 or w == 3 and 0.78 or 0.66
  local L = W3.L or {}; W3.L = L
  L.r = (0.36 + 0.64 * h) * dim + 0.12 * dusk
  L.g = (0.40 + 0.60 * h) * dim
  L.b = (0.62 + 0.38 * h) * dim - 0.05 * dusk
  L.h, L.dusk, L.lamps, L.dim = h, dusk, h < 0.45 or w == 5, dim
  W3.phase = floor(S.day * 48)
  W3.stale = true
end

local LR, LG, LB, LAMP = 1, 1, 1, false
local function shade(c, k)
  return min(255, floor(c[1] * k * LR)), min(255, floor(c[2] * k * LG)), min(255, floor(c[3] * k * LB))
end

---------------------------------------------------------------- camera
local tx, ty, tz, sy, cy, D = 0, 0, 0, 0, 1, 8
local function aim()
  local a = W3.yaw
  local r = RING * W3.push
  tx, ty, tz = sin(a) * r, 1.05, cos(a) * r
  local b = a + W3.off
  sy, cy = sin(b), cos(b)
  D = W3.dist
end
local function proj(x, y, z)
  x, y, z = x - tx, y - ty, z - tz
  local x1, z1 = x * cy - z * sy, x * sy + z * cy
  local d = D - (z1 * cp + y * sp)
  if d < 0.6 then return nil end
  local k = F / d
  return floor(CX + x1 * k + 0.5), floor(CY - (y * cp - z1 * sp) * k + 0.5), d, k
end
W3.proj = proj

---------------------------------------------------------------- building kit
-- A building is a list of groups; each group is a stack of parts drawn bottom to top.
local K = {}
local function newB() return { groups = {} } end
local function add(b, p)
  if p.y == 0 and not p.join or #b.groups == 0 then b.groups[#b.groups + 1] = { p, u = p.u, w = p.w }
  else local g = b.groups[p.group or #b.groups]; g[#g + 1] = p end
  return p
end
-- u: along the street, w: towards the street, y: up. du, dw: full size. o: options
function K.box(b, u, w, y, du, dw, h, c, o) o = o or {}; o.t = 1; o.u, o.w, o.y, o.du, o.dw, o.h, o.c = u, w, y, du, dw, h, c; return add(b, o) end
function K.roof(b, u, w, y, du, dw, h, c, o) o = o or {}; o.t = 2; o.u, o.w, o.y, o.du, o.dw, o.h, o.c = u, w, y, du, dw, h, c; return add(b, o) end
function K.cyl(b, u, w, y, r, h, c, o) o = o or {}; o.t = 3; o.u, o.w, o.y, o.r, o.h, o.c = u, w, y, r, h, c; return add(b, o) end
function K.ball(b, u, w, y, r, c, o) o = o or {}; o.t = 4; o.u, o.w, o.y, o.r, o.c = u, w, y, r, c; return add(b, o) end
function K.awn(b, u, w, y, du, dw, drop, c, c2, n) return add(b, { t = 5, u = u, w = w, y = y, du = du, dw = dw, h = drop, c = c, c2 = c2, n = n or 4, join = true }) end
function K.lemon(b, u, w, y, r, o) o = o or {}; o.t = 6; o.u, o.w, o.y, o.r = u, w, y, r; return add(b, o) end

local WHITE, CREAM, RED, BLUE, YEL = { 246, 244, 236 }, { 240, 226, 190 }, { 218, 70, 62 }, { 62, 122, 200 }, { 250, 208, 48 }
local GREEN, DARK, GLASS, STEEL, WOOD = { 74, 160, 92 }, { 62, 66, 78 }, { 116, 176, 210 }, { 176, 186, 196 }, { 170, 118, 70 }
local BRICK, TEAL, ORANGE, NAVY, GOLD = { 188, 98, 72 }, { 52, 156, 158 }, { 242, 142, 52 }, { 44, 62, 104 }, { 236, 184, 62 }
local LITG = { 255, 226, 130 }
-- decals sit on a wall: { face, u0, v0, u1, v1, colour, glows at night }; face 1 = street side
local function door(u, h) return { 1, u - 0.07, 0, u + 0.07, h or 0.42, { 88, 58, 44 } } end
local function sign(u0, v0, u1, v1, c) return { 1, u0, v0, u1, v1, c, true } end

local MODEL = {}
MODEL[1] = function(b, s)
  if s >= 3 then
    K.box(b, 0, -0.35, 0, 1.7, 0.9, 0.95, CREAM, { top = { 214, 196, 150 }, dec = { door(0.8, 0.6), { 1, 0.1, 0.3, 0.6, 0.75, GLASS, true } } })
    K.awn(b, 0, 0.1, 0.9, 1.7, 0.4, 0.22, YEL, WHITE, 6)
    K.box(b, 0, -0.35, 0.95, 1.8, 1, 0.08, YEL, { join = true })
    if s == 4 then K.cyl(b, 0, -0.35, 1.03, 0.12, 0.3, STEEL); K.lemon(b, 0, -0.35, 1.75, 0.5) else K.lemon(b, 0, -0.35, 1.3, 0.28) end
    K.box(b, -0.55, 0.62, 0, 0.5, 0.35, 0.36, WOOD); K.box(b, 0.45, 0.62, 0, 0.5, 0.35, 0.36, WOOD)
  else
    local w = s == 1 and 1.05 or 1.45
    K.box(b, 0, 0, 0, w, 0.5, 0.45, WOOD, { top = { 214, 166, 108 }, dec = { sign(0.2, 0.2, 0.8, 0.75, YEL) } })
    K.box(b, -w / 2 + 0.05, -0.2, 0.45, 0.06, 0.06, 0.55, WHITE); K.box(b, w / 2 - 0.05, -0.2, 0.45, 0.06, 0.06, 0.55, WHITE)
    K.cyl(b, -0.22, 0, 0.45, 0.09, 0.22, { 252, 232, 120 }); K.lemon(b, 0.2, 0, 0.55, 0.09)
    K.awn(b, 0, -0.3, 1.16, w + 0.15, 0.7, 0.2, YEL, WHITE, s == 1 and 5 or 7)
    if s == 2 then K.box(b, 0.95, 0.35, 0, 0.32, 0.32, 0.3, { 200, 140, 80 }); K.lemon(b, 0.95, 0.35, 0.36, 0.12); K.lemon(b, 0, -0.1, 1.42, 0.2, { join = true, group = 1 }) end
  end
end
local function truck(b, u, w, c)
  K.box(b, u, w, 0.14, 1.15, 0.55, 0.62, c, { join = nil, y0 = true, top = WHITE, dec = { { 1, 0.12, 0.42, 0.62, 0.85, { 60, 50, 60 }, true }, { 1, 0, 0, 1, 0.14, WHITE }, { 2, 0.15, 0.45, 0.85, 0.85, GLASS } } })
  local g = b.groups[#b.groups]
  g[#g + 1] = { t = 7, u = u - 0.35, w = w + 0.28, y = 0.13, r = 0.13 }; g[#g + 1] = { t = 7, u = u + 0.35, w = w + 0.28, y = 0.13, r = 0.13 }
  K.awn(b, u - 0.15, w + 0.27, 0.72, 0.62, 0.3, 0.1, RED, WHITE, 4)
  K.lemon(b, u, w, 0.92, 0.16)
end
MODEL[2] = function(b, s)
  if s == 4 then K.box(b, 0, -0.65, 0, 2, 0.6, 1.1, { 92, 170, 190 }, { top = STEEL, dec = { sign(0.1, 0.78, 0.9, 0.95, YEL), { 1, 0.08, 0, 0.46, 0.65, DARK }, { 1, 0.54, 0, 0.92, 0.65, DARK } } }) end
  b.fresh = true; truck(b, s >= 3 and -0.5 or 0, -0.1, GREEN)
  if s >= 3 then b.fresh = true; truck(b, 0.65, 0.3, ORANGE) end
  if s >= 2 then
    K.cyl(b, -0.7, 0.75, 0, 0.03, 0.55, WHITE); K.awn(b, -0.7, 0.5, 0.62, 0.55, 0.5, 0.06, RED, WHITE, 3); K.box(b, -0.7, 0.75, 0.24, 0.4, 0.3, 0.04, WOOD)
  end
end
MODEL[3] = function(b, s)
  local h = s == 1 and 0.85 or s == 2 and 1.5 or 2.1
  local dec = { door(0.5, 0.55 / h * 0.9), { 1, 0.06, 0.12 / h, 0.38, 0.6 / h, GLASS, true }, { 1, 0.62, 0.12 / h, 0.94, 0.6 / h, GLASS, true } }
  K.box(b, 0, -0.25, 0, 1.6, 1.2, h, BRICK, { top = { 150, 130, 120 }, dec = dec, win = s > 1 and { s - 1, 4, 0.95 / h, 0.95 } or nil })
  K.awn(b, 0, 0.35, 0.86, 1.64, 0.36, 0.18, TEAL, WHITE, 6)
  K.box(b, 0, -0.25, h, 1.7, 1.3, 0.09, CREAM)
  if s == 4 then K.cyl(b, 0, -0.25, h + 0.09, 0.42, 0.25, CREAM); K.ball(b, 0, -0.25, h + 0.42, 0.42, TEAL) else K.box(b, 0.45, -0.4, h + 0.09, 0.2, 0.2, 0.28, BRICK) end
  if s >= 2 then for i = -1, 1, 2 do K.cyl(b, i * 0.6, 0.8, 0, 0.16, 0.26, WOOD, { top = CREAM }) end end
end
local function tank(b, u, w, r, h, c) K.cyl(b, u, w, 0, r, h, c or STEEL, { bands = true }) end
MODEL[4] = function(b, s)
  K.box(b, -0.3, -0.2, 0, 1.45, 1.35, 0.9, { 126, 168, 150 }, { top = { 150, 160, 160 }, dec = { { 1, 0.1, 0, 0.45, 0.62, DARK }, { 1, 0.55, 0.35, 0.92, 0.65, GLASS, true }, sign(0.1, 0.74, 0.9, 0.93, YEL) } })
  if s >= 3 then K.box(b, -0.3, -0.4, 0.9, 1.1, 0.8, 0.6, { 142, 182, 166 }, { top = STEEL, win = { 1, 4, 0.25, 0.8 } }) else K.roof(b, -0.3, -0.2, 0.9, 1.5, 1.4, 0.35, { 196, 92, 72 }) end
  tank(b, 0.78, -0.4, 0.3, s >= 2 and 1.5 or 1.05)
  if s >= 2 then tank(b, 0.78, 0.32, 0.26, 1.1, YEL) end
  if s == 4 then K.cyl(b, -0.3, -0.4, 1.5, 0.2, 0.55, { 250, 220, 90 }); K.cyl(b, -0.3, -0.4, 2.05, 0.09, 0.25, { 250, 220, 90 }) end
end
MODEL[5] = function(b, s)
  local h = s >= 3 and 1.5 or 0.95
  K.box(b, 0, -0.3, 0, 2.1, 1.3, h, WHITE, { top = { 170, 176, 180 }, dec = { { 1, 0.05, 0.06, 0.4, 0.5 / h, GLASS, true }, { 1, 0.6, 0.06, 0.95, 0.5 / h, GLASS, true }, { 1, 0.43, 0, 0.57, 0.55 / h, DARK, true }, sign(0, 0.62 / h, 1, 0.88 / h, RED) }, win = s >= 3 and { 1, 6, 0.68, 0.92 } or nil })
  if s >= 2 then K.box(b, 0, 0, h, 0.9, 0.3, 0.42, RED, { dec = { sign(0.12, 0.2, 0.88, 0.8, YEL) } }) end
  if s == 4 then K.box(b, -0.6, -0.6, h, 0.6, 0.5, 0.5, GLASS, { win = { 1, 3, 0.1, 0.9 } }); K.lemon(b, 0, 0, h + 0.68, 0.28) end
  K.box(b, -0.7, 0.75, 0, 0.5, 0.26, 0.17, BLUE); K.box(b, 0.2, 0.75, 0, 0.5, 0.26, 0.17, ORANGE)
end
MODEL[6] = function(b, s)
  K.box(b, -0.15, -0.1, 0, 1.75, 1.3, 0.85, { 176, 120, 100 }, { top = DARK, dec = { { 1, 0.08, 0, 0.32, 0.6, DARK }, sign(0.4, 0.55, 0.95, 0.9, ORANGE) }, win = { 1, 6, 0.2, 0.45 } })
  for i = 0, 2 do K.roof(b, -0.73 + i * 0.58, -0.1, 0.85, 0.58, 1.3, 0.32, { 120, 132, 144 }, { side = true }) end
  local n = s >= 3 and 3 or s
  for i = 1, n do K.cyl(b, 0.92, -0.6 + (i - 1) * 0.42, 0, 0.14, 1.9 - i * 0.18, { 206, 200, 192 }, { rim = RED, smoke = true }) end
  if s == 4 then K.cyl(b, -0.15, -0.1, 1.15, 0.36, 0.7, ORANGE, { bands = true }) end
end
MODEL[7] = function(b, s)
  b.water = true
  local C = { RED, BLUE, ORANGE, GREEN, YEL, TEAL }
  K.box(b, -0.7, -0.45, 0, 0.7, 0.9, 0.7, STEEL, { top = { 200, 208, 214 }, dec = { { 1, 0.2, 0, 0.8, 0.7, NAVY } } }); K.roof(b, -0.7, -0.45, 0.7, 0.76, 0.95, 0.22, NAVY)
  for i = 0, min(2, s) - 1 do for j = 0, min(2, s - 1) do K.box(b, 0.15 + i * 0.62, -0.62, j * 0.27, 0.56, 0.3, 0.26, C[(i * 2 + j * 3) % 6 + 1], { ribs = true }) end end
  if s >= 2 then
    K.box(b, 0.2, -0.15, 0, 0.1, 0.1, 1.7, GOLD); K.box(b, 0.2, 0.1, 1.7, 0.12, 1.3, 0.12, GOLD); K.box(b, 0.2, 0.45, 1.05, 0.03, 0.03, 0.65, DARK)
  end
  local l = s >= 3 and 1.9 or 1
  K.box(b, 0, 0.62, 0, l, 0.42, 0.24, s >= 3 and { 168, 52, 48 } or WHITE, { top = CREAM })
  K.box(b, -l / 2 + 0.25, 0.62, 0.24, 0.3, 0.32, 0.36, WHITE, { win = { 1, 2, 0.4, 0.8 } })
  if s >= 3 then for i = 0, 2 do K.box(b, -0.2 + i * 0.4, 0.62, 0.24, 0.34, 0.32, s == 4 and 0.4 or 0.2, C[i + 2], { ribs = true }) end end
end
MODEL[8] = function(b, s)
  local h = ({ 1.7, 2.6, 3.5, 4.3 })[s]
  K.box(b, 0, 0, 0, 1.75, 1.6, 0.42, { 208, 210, 214 }, { top = { 160, 166, 172 }, dec = { { 1, 0.06, 0.1, 0.4, 0.8, GLASS, true }, { 1, 0.6, 0.1, 0.94, 0.8, GLASS, true }, { 1, 0.43, 0, 0.57, 0.85, GOLD, true } } })
  K.box(b, 0, 0, 0.42, 1.25, 1.15, h * 0.62, { 74, 122, 168 }, { top = STEEL, win = { 4 + s, 5, 0.03, 0.97 } })
  K.box(b, 0, 0, 0.42 + h * 0.62, 0.9, 0.82, h * 0.38, { 92, 146, 192 }, { top = STEEL, win = { 2 + s, 4, 0.04, 0.96 } })
  if s >= 3 then K.lemon(b, 0, 0, 0.42 + h + 0.3, 0.32) else K.box(b, 0, 0, 0.42 + h, 0.4, 0.4, 0.14, DARK) end
  if s == 4 then K.cyl(b, 0, 0, 0.42 + h + 0.58, 0.03, 0.6, WHITE, { beacon = true }) end
end
local function emptyLot(b, locked)
  if locked then
    K.ball(b, -0.55, -0.4, 0.42, 0.36, nil, { leaf = true, trunk = true }); K.ball(b, 0.5, -0.1, 0.36, 0.3, nil, { leaf = true, trunk = true }); K.ball(b, 0, -0.75, 0.46, 0.38, nil, { leaf = true, trunk = true })
  else
    K.box(b, -0.35, 0.3, 0, 0.05, 0.05, 0.5, WOOD); K.box(b, 0.35, 0.3, 0, 0.05, 0.05, 0.5, WOOD)
    K.box(b, 0, 0.3, 0.42, 1, 0.05, 0.42, WHITE, { dec = { sign(0.06, 0.12, 0.94, 0.88, GREEN), { 1, 0.2, 0.4, 0.8, 0.6, WHITE } } })
    K.box(b, -0.7, -0.5, 0, 0.4, 0.4, 0.16, { 196, 160, 110 }); K.box(b, 0.6, -0.5, 0, 0.6, 0.3, 0.2, STEEL)
  end
end

---------------------------------------------------------------- the town
local town = {}
local HOUSE = { { 226, 188, 150 }, { 176, 200, 214 }, { 230, 214, 150 }, { 204, 160, 160 }, { 170, 196, 160 }, { 214, 206, 196 } }
local ROOFS = { { 176, 82, 66 }, { 92, 102, 122 }, { 142, 96, 72 }, { 74, 112, 120 } }
local function place(b, a, r) b.a, b.r = a, r; b.sa, b.ca = sin(a), cos(a); return b end
local function rnd(n) return (sin(n * 127.1 + S.city * 311.7) * 43758.5453) % 1 end
function buildTown()
  town = {}
  for i = 1, 8 do
    local b = place(newB(), (i - 1) * pi / 4, RING)
    b.lot = i; b.st = stage(S.lv[i])
    if b.st > 0 then MODEL[i](b, b.st) else emptyLot(b, not open(i)) end
    town[#town + 1] = b
  end
  -- the park in the middle
  local b = place(newB(), 0, 0); K.cyl(b, 0, 0, 0, 0.75, 0.16, { 206, 204, 198 }, { top = { 92, 176, 214 } }); K.cyl(b, 0, 0, 0.16, 0.12, 0.6, { 214, 212, 206 }); K.lemon(b, 0, 0, 0.98, 0.3); town[#town + 1] = b
  for i = 1, 5 do local t = place(newB(), i * 1.257 + 0.3, 1.75); K.ball(t, 0, 0, 0.55, 0.36, nil, { leaf = true, trunk = true }); t.tree = true; town[#town + 1] = t end
  -- houses and trees outside the ring road
  for i = 1, 26 do
    local a, r = i * 0.2417 + rnd(i) * 0.1, 8.5 + rnd(i + 40) * 3.4
    local t = place(newB(), a, r); t.outer = true
    if i % 2 == 0 then
      local w, h = 0.9 + rnd(i + 9) * 0.5, 0.6 + rnd(i + 70) * (0.4 + S.city * 0.32)
      K.box(t, 0, 0, 0, w, 0.9, h, HOUSE[i % 6 + 1], { win = { h > 1.2 and 3 or 1, 3, 0.25, 0.85 }, top = STEEL })
      if h < 1.3 then K.roof(t, 0, 0, h, w + 0.12, 1.02, 0.4, S.city == 4 and { 244, 248, 252 } or ROOFS[i % 4 + 1]) end
    else K.ball(t, 0, 0, 0.62, 0.42 + rnd(i) * 0.14, nil, { leaf = true, trunk = true }); t.tree = true end
    town[#town + 1] = t
  end
  W3.town = town; W3.stale = true
end

---------------------------------------------------------------- projecting
local out                                   -- shapes of the group being built
local function quad(r, g, b, x1, y1, x2, y2, x3, y3, x4, y4) out[#out + 1] = { 1, r, g, b, { x1, y1, x2, y2, x3, y3, x4, y4, x1, y1 } } end
local function rect(r, g, b, x, y, w, h) if w > 0 and h > 0 then out[#out + 1] = { 2, r, g, b, x, y, w, h } end end
local function disc(r, g, b, x, y, w, h) if w > 0 and h > 0 then out[#out + 1] = { 3, r, g, b, x, y, w, h } end end

local NEAR                                  -- draw the small stuff on this building?
local function face(p, id, light, ax, ay, bx, by, cx, cy2, dx, dy)      -- a,b bottom; c,d top (b under c)
  local r, g, b = shade(p.c, light)
  quad(r, g, b, ax, ay, bx, by, cx, cy2, dx, dy)
  local wide, tall = abs(bx - ax), ay - dy
  if wide < 5 or tall < 6 then return end
  local function at(u, v)
    local x1, y1 = ax + (bx - ax) * u, ay + (by - ay) * u
    local x2, y2 = dx + (cx - dx) * u, dy + (cy2 - dy) * u
    return floor(x1 + (x2 - x1) * v + 0.5), floor(y1 + (y2 - y1) * v + 0.5)
  end
  local function patch(u0, v0, u1, v1, c, k)
    local x1, y1 = at(u0, v0); local x2, y2 = at(u1, v0); local x3, y3 = at(u1, v1); local x4, y4 = at(u0, v1)
    local r, g, b
    if k then r, g, b = c[1], c[2], c[3] else r, g, b = shade(c, light) end
    quad(r, g, b, x1, y1, x2, y2, x3, y3, x4, y4)
  end
  local w = p.win
  if w and (NEAR or tall > (W3.detail == 0 and 22 or 12)) then
    local rows, cols, v0, v1 = w[1], w[2], w[3], w[4]
    if id % 2 == 0 then cols = max(2, cols - 1) end
    local step = (v1 - v0) / rows
    if not NEAR then rows = min(rows, floor(tall / 6) + 1); step = (v1 - v0) / rows end
    for i = 0, rows - 1 do
      local a, z = v0 + step * (i + 0.2), v0 + step * (i + 0.8)
      if NEAR and wide > 18 and tall / rows > 5 then
        for j = 0, cols - 1 do
          local lit = LAMP and (i * 7 + j * 5 + id * 3 + (p.du * 10)) % 5 > 1.4
          patch((j + 0.18) / cols, a, (j + 0.82) / cols, z, lit and LITG or GLASS, lit)
        end
      else local lit = LAMP and i % 2 == 0; patch(0.08, a, 0.92, z, lit and { 210, 180, 110 } or GLASS, lit) end
    end
  end
  if p.ribs and NEAR then for i = 1, 4 do local x1, y1 = at(i / 5, 0); local x2, y2 = at(i / 5, 1); local r, g, b = shade(p.c, light * 0.8); out[#out + 1] = { 4, r, g, b, x1, y1, x2, y2 } end end
  if p.dec then
    for i = 1, #p.dec do
      local d = p.dec[i]
      if d[1] == id then patch(d[2], d[3], d[4], min(1, d[5]), (LAMP and d[7] and d[6] == GLASS) and LITG or d[6], LAMP and d[7]) end
    end
  end
end

local function lemon(x, y, r)
  local kk = LAMP and 1.9 or 1.02
  local R, G, B = shade(YEL, kk)
  local r2, g2, b2 = shade({ 214, 160, 30 }, kk)
  local w = floor(r * 1.28)
  if r < 3 then disc(R, G, B, x - r, y - r, r * 2, r * 2) return end
  disc(r2, g2, b2, x - w - floor(r * 0.28), y - floor(r * 0.3), floor(r * 0.6), floor(r * 0.6)); disc(r2, g2, b2, x + w - floor(r * 0.32), y - floor(r * 0.3), floor(r * 0.6), floor(r * 0.6))
  disc(r2, g2, b2, x - w, y - r, w * 2, r * 2)
  disc(R, G, B, x - w, y - r, floor(w * 1.88), floor(r * 1.82))
  disc(255, 246, 170, x - floor(w * 0.6), y - floor(r * 0.7), floor(w * 0.6), floor(r * 0.45))
  local a, b, c = shade({ 70, 160, 70 }, 1)
  disc(a, b, c, x + floor(w * 0.1), y - floor(r * 1.32), floor(r * 0.8), floor(r * 0.42))
end
W3.lemon = lemon

local function tree(x, y, r, base, leaf, kind)
  local R, G, B = shade(leaf, 0.78); local a, b, c = shade(leaf, 1.05); local h, i, j = shade({ 120, 84, 56 }, 0.9)
  local tw = max(1, floor(r * 0.28))
  if kind == "pine" then
    rect(h, i, j, x - floor(tw / 2), y, tw, max(1, base - y))
    local top = y - floor(r * 2)
    for n = 0, 2 do
      local w, y0 = floor(r * (0.6 + n * 0.25)), top + floor(n * r * 0.75)
      out[#out + 1] = { 1, R, G, B, { x - w, y0 + floor(r * 1.25), x + w, y0 + floor(r * 1.25), x, y0, x - w, y0 + floor(r * 1.25) } }
      if S.city == 4 then local p, q, s = shade({ 240, 246, 252 }, 1); local ww = floor(w * 0.45); out[#out + 1] = { 1, p, q, s, { x - ww, y0 + floor(r * 0.56), x + ww, y0 + floor(r * 0.56), x, y0, x - ww, y0 + floor(r * 0.56) } } end
    end
  elseif kind == "palm" then
    local t = y - floor(r * 0.9)
    rect(h, i, j, x - floor(tw / 2), t, max(1, tw - 1), max(1, base - t))
    for n = -1, 1, 2 do
      local w = floor(r * 1.25)
      out[#out + 1] = { 1, R, G, B, { x, t - 2, x + n * w, t + floor(r * 0.65), x + n * floor(w * 0.6), t - floor(r * 0.25), x, t - 2 } }
      out[#out + 1] = { 1, a, b, c, { x, t, x + n * floor(w * 1.1), t - floor(r * 0.1), x + n * floor(w * 0.5), t - floor(r * 0.6), x, t } }
    end
  elseif kind == "cactus" then
    local w = max(2, floor(r * 0.5)); local t = y - floor(r * 0.7)
    rect(R, G, B, x - floor(w / 2), t, w, max(1, base - t)); rect(a, b, c, x - floor(w / 2), t, max(1, floor(w / 2)), max(1, base - t))
    rect(R, G, B, x + floor(w / 2), t + floor(r * 0.8), w, max(1, floor(w * 0.6))); rect(R, G, B, x + w, t + floor(r * 0.3), max(1, floor(w * 0.7)), floor(r * 0.7))
  else
    rect(h, i, j, x - floor(tw / 2), y, tw, max(1, base - y))
    disc(R, G, B, x - r, y - r, r * 2, r * 2); disc(a, b, c, x - r, y - r, floor(r * 1.5), floor(r * 1.45))
  end
end

local function putPart(b, p, items)
  local sa, ca, R = b.sa, b.ca, b.r
  local ox, oz = sa * R, ca * R
  local function wp(u, y, w) return proj(ox + u * ca + w * sa, y, oz - u * sa + w * ca) end
  local t = p.t
  if t == 1 then
    local hu, hw, u, w, y, h = p.du / 2, p.dw / 2, p.u, p.w, p.y, p.h
    -- corners: 1 front left, 2 front right, 3 back right, 4 back left (front = street)
    local ax, ay, d1 = wp(u - hu, y, w + hw); local bx, by, d2 = wp(u + hu, y, w + hw)
    local cx, cy2, d3 = wp(u + hu, y, w - hw); local dx, dy, d4 = wp(u - hu, y, w - hw)
    if not (d1 and d2 and d3 and d4) then return end
    local ex, ey, e1 = wp(u - hu, y + h, w + hw); local fx, fy, e2 = wp(u + hu, y + h, w + hw)
    local gx, gy, e3 = wp(u + hu, y + h, w - hw); local hx, hy, e4 = wp(u - hu, y + h, w - hw)
    if not (e1 and e2 and e3 and e4) then return end
    if max(ax, bx, cx, dx) < 0 or min(ax, bx, cx, dx) > 318 then return end
    -- a wall faces us when its bottom edge runs left to right
    local n = sa * 0.55 + ca * 0.35; local m = ca * 0.55 - sa * 0.35
    if cx > dx == false and cx ~= dx then face(p, 3, 0.8 - 0.16 * n, cx, cy2, dx, dy, hx, hy, gx, gy) end
    if ax > dx then face(p, 4, 0.8 - 0.18 * m, dx, dy, ax, ay, ex, ey, hx, hy) end
    if cx > bx then face(p, 2, 0.8 + 0.18 * m, bx, by, cx, cy2, gx, gy, fx, fy) end
    if bx > ax then face(p, 1, 0.86 + 0.16 * n, ax, ay, bx, by, fx, fy, ex, ey) end
    local r, g, bl = shade(p.top or p.c, 1.08)
    if ey > gy or fy > hy then quad(r, g, bl, ex, ey, fx, fy, gx, gy, hx, hy) end
  elseif t == 2 then
    local hu, hw, u, w, y, h = p.du / 2, p.dw / 2, p.u, p.w, p.y, p.h
    local ax, ay, d1 = wp(u - hu, y, w + hw); local bx, by, d2 = wp(u + hu, y, w + hw)
    local cx, cy2, d3 = wp(u + hu, y, w - hw); local dx, dy, d4 = wp(u - hu, y, w - hw)
    local ex, ey, e1, fx, fy, e2
    if p.side then ex, ey, e1 = wp(u - hu * 0.7, y + h, w + hw); fx, fy, e2 = wp(u - hu * 0.7, y + h, w - hw)
    else ex, ey, e1 = wp(u - hu, y + h, w); fx, fy, e2 = wp(u + hu, y + h, w) end
    if not (d1 and d2 and d3 and d4 and e1 and e2) then return end
    local function tri(k, x1, y1, x2, y2, x3, y3) if (x2 - x1) * (y3 - y1) - (y2 - y1) * (x3 - x1) < 0 then local r, g, bl = shade(p.c, k); out[#out + 1] = { 1, r, g, bl, { x1, y1, x2, y2, x3, y3, x1, y1 } } end end
    local function slope(k, x1, y1, x2, y2, x3, y3, x4, y4) if (x2 - x1) * (y3 - y1) - (y2 - y1) * (x3 - x1) < 0 then local r, g, bl = shade(p.c, k); quad(r, g, bl, x1, y1, x2, y2, x3, y3, x4, y4) end end
    if p.side then
      slope(1.08, bx, by, cx, cy2, fx, fy, ex, ey); slope(0.72, dx, dy, ax, ay, ex, ey, fx, fy)
      tri(0.8, cx, cy2, dx, dy, fx, fy); tri(0.92, ax, ay, bx, by, ex, ey)
    else
      slope(0.82, cx, cy2, dx, dy, ex, ey, fx, fy); tri(0.74, dx, dy, ax, ay, ex, ey); tri(0.8, bx, by, cx, cy2, fx, fy)
      slope(1.02, ax, ay, bx, by, fx, fy, ex, ey)
    end
  elseif t == 3 then
    local x, y1, d, k = wp(p.u, p.y, p.w); if not d then return end
    local x2, y2, d2, k2 = wp(p.u, p.y + p.h, p.w); if not d2 then return end
    local r = max(1, floor(p.r * k + 0.5)); local e = floor(r * sp + 0.5)
    if x + r < 0 or x - r > 318 then return end
    if r < 3 then local a, b2, c = shade(p.c, 0.92); rect(a, b2, c, x - floor(r / 2), y2, r, y1 - y2) else
      local a, b2, c = shade(p.c, 0.7); disc(a, b2, c, x - r, y1 - e, r * 2, e * 2); rect(a, b2, c, x - r, y2, r * 2, y1 - y2)
      a, b2, c = shade(p.c, 0.9); rect(a, b2, c, x - floor(r * 0.8), y2, floor(r * 1.35), y1 - y2 + floor(e * 0.7))
      a, b2, c = shade(p.c, 1.08); rect(a, b2, c, x - floor(r * 0.55), y2, floor(r * 0.6), y1 - y2 + floor(e * 0.8))
      if p.bands and NEAR then a, b2, c = shade(p.c, 0.6); for i = 1, 2 do rect(a, b2, c, x - r, y1 + floor((y2 - y1) * i / 3), r * 2, 1) end end
      if p.rim then a, b2, c = shade(p.rim, 0.95); rect(a, b2, c, x - r, y2, r * 2, max(2, floor(r * 0.7))) end
      a, b2, c = shade(p.top or p.c, 1.1); disc(a, b2, c, x - r, y2 - e, r * 2, max(2, e * 2))
    end
    if p.smoke then W3.smoke[#W3.smoke + 1] = { x, y2, r } end
    if p.beacon then W3.beacon = { x, y2 } end
  elseif t == 4 then
    local x, y, d, k = wp(p.u, p.y, p.w); if not d then return end
    local r = max(1, floor(p.r * k + 0.5)); if x + r < 0 or x - r > 318 then return end
    if p.leaf then local _, y0 = wp(p.u, 0, p.w); tree(x, y, r, y0 or y, THEME[S.city].leaf, CITY[S.city].tree)
    else local a, b2, c = shade(p.c, 0.8); disc(a, b2, c, x - r, y - r, r * 2, r * 2); a, b2, c = shade(p.c, 1.1); disc(a, b2, c, x - floor(r * 0.85), y - floor(r * 0.9), floor(r * 1.3), floor(r * 1.2)) end
  elseif t == 5 then
    if not b.facing then return end
    local hu = p.du / 2
    local ax, ay, d1 = wp(p.u - hu, p.y, p.w); local bx, by, d2 = wp(p.u + hu, p.y, p.w)
    local cx, cy2, d3 = wp(p.u + hu, p.y - p.h, p.w + p.dw); local dx, dy, d4 = wp(p.u - hu, p.y - p.h, p.w + p.dw)
    if not (d1 and d2 and d3 and d4) then return end
    local n = NEAR and p.n or 1
    local r, g, bl = shade(p.c, 1); quad(r, g, bl, ax, ay, bx, by, cx, cy2, dx, dy)
    if n > 1 then
      r, g, bl = shade(p.c2, 1)
      for i = 1, n - 1, 2 do
        local u, v = i / n, (i + 1) / n
        quad(r, g, bl, floor(ax + (bx - ax) * u), floor(ay + (by - ay) * u), floor(ax + (bx - ax) * v), floor(ay + (by - ay) * v), floor(dx + (cx - dx) * v), floor(dy + (cy2 - dy) * v), floor(dx + (cx - dx) * u), floor(dy + (cy2 - dy) * u))
      end
      r, g, bl = shade(p.c, 0.72); quad(r, g, bl, dx, dy, cx, cy2, cx, cy2 + 2, dx, dy + 2)
    end
  elseif t == 6 then
    local x, y, d, k = wp(p.u, p.y, p.w); if not d then return end
    if x > -20 and x < 338 then lemon(x, y, max(1, floor(p.r * k + 0.5))) end
  elseif t == 7 then
    if not b.facing or b.side < 0.35 then return end
    local x, y, d, k = wp(p.u, p.y, p.w); if not d then return end
    local r = max(1, floor(p.r * k + 0.5)); disc(30, 30, 36, x - r, y - r, r * 2, r * 2); local q = floor(r / 2); disc(170, 174, 180, x - q, y - q, q * 2, q * 2)
  end
end

local function groundQuad(r, g, b, a1, r1, a2, r2)
  local x1, y1, d1 = proj(sin(a1) * r1, 0, cos(a1) * r1); local x2, y2, d2 = proj(sin(a2) * r1, 0, cos(a2) * r1)
  local x3, y3, d3 = proj(sin(a2) * r2, 0, cos(a2) * r2); local x4, y4, d4 = proj(sin(a1) * r2, 0, cos(a1) * r2)
  if not (d1 and d2 and d3 and d4) or min(d1, d2, d3, d4) < 1.2 then return end
  if max(x1, x2, x3, x4) < 0 or min(x1, x2, x3, x4) > 318 then return end
  quad(r, g, b, x1, y1, x2, y2, x3, y3, x4, y4)
end

function project()
  W3.push = W3.push or 1
  aim()
  local L = W3.L; LR, LG, LB, LAMP = L.r, L.g, L.b, L.lamps
  local T = THEME[S.city]
  out = {}; W3.smoke = {}; W3.beacon = nil
  -- roads
  local r, g, b = shade(T.pave, 0.96)
  local seg = W3.detail == 0 and 16 or W3.detail == 1 and 22 or 28
  for i = 0, seg - 1 do
    local a1, a2 = i * 2 * pi / seg, (i + 1) * 2 * pi / seg
    groundQuad(r, g, b, a1, ROAD - 0.95, a2, ROAD + 0.95)
  end
  r, g, b = shade(T.road, 0.95)
  for i = 0, seg - 1 do groundQuad(r, g, b, i * 2 * pi / seg, ROAD - 0.66, (i + 1) * 2 * pi / seg, ROAD + 0.66) end
  r, g, b = shade({ 244, 226, 140 }, 1)
  if W3.detail > 0 then for i = 0, seg - 1 do groundQuad(r, g, b, (i + 0.25) * 2 * pi / seg, ROAD - 0.035, (i + 0.7) * 2 * pi / seg, ROAD + 0.035) end end
  -- lots with their shadows
  for i = 1, 8 do
    local t = town[i]
    local sa, ca = t.sa, t.ca
    local function lotQuad(c, k, u0, w0, u1, w1)
      local function wp(u, w) return proj(sa * RING + u * ca + w * sa, 0, ca * RING - u * sa + w * ca) end
      local x1, y1, d1 = wp(u0, w0); local x2, y2, d2 = wp(u1, w0); local x3, y3, d3 = wp(u1, w1); local x4, y4, d4 = wp(u0, w1)
      if d1 and d2 and d3 and d4 then local r, g, b = shade(c, k); quad(r, g, b, x1, y1, x2, y2, x3, y3, x4, y4) end
    end
    if t.st > 0 then
      lotQuad(T.pave, i == W3.sel and 1.08 or 0.98, -1.25, -1.05, 1.25, 1.2)
      if t.water then lotQuad({ 60, 142, 188 }, 1, -1.2, 0.3, 1.2, 1.12) end
      if not t.water then lotQuad(T.pave, 0.76, -0.75, -0.75, 1.2, 0.62) end
    elseif open(i) then lotQuad({ 190, 160, 116 }, 0.95, -1.15, -1, 1.15, 1) end
  end
  W3.ground = out
  -- everything that stands up, back to front
  local items = {}
  local camx, camz = tx + sy * D * cp, tz + cy * D * cp
  for i = 1, #town do
    local t = town[i]
    local x, z = t.sa * t.r, t.ca * t.r
    local x0, _, d = proj(x, 0, z)
    local ok = d and x0 > -130 and x0 < 448
    if ok and t.outer then
      -- hide what stands between the camera and the street
      ok = (x * sy + z * cy) < 2.5 and d > 7
      if ok and (W3.detail == 1 and i % 3 == 0 or W3.detail == 0 and i % 4 ~= 0) then ok = false end
    end
    if ok and W3.detail == 0 and t.tree and not t.outer and i % 2 == 0 then ok = false end
    if ok then
      t.side = ((camx - x) * t.sa + (camz - z) * t.ca) / d; t.facing = t.side > 0
      NEAR = W3.detail > 0 and (d < (W3.detail == 2 and 9.6 or 7.5) and not W3.moving or t.lot == W3.sel) or W3.detail == 0 and t.lot == W3.sel and not W3.moving
      local gs = {}
      for j = 1, #t.groups do
        local G = t.groups[j]
        local _, _, gd = proj(x + G.u * t.ca + G.w * t.sa, 0, z - G.u * t.sa + G.w * t.ca)
        if gd then
          out = {}
          for n = 1, #G do putPart(t, G[n]) end
          gs[#gs + 1] = { d = gd, out }
        end
      end
      sort(gs, function(p, q) return p.d > q.d end)
      local all = {}
      for j = 1, #gs do local o = gs[j][1]; for n = 1, #o do all[#all + 1] = o[n] end end
      items[#items + 1] = { d = d, ops = all }
    end
  end
  sort(items, function(p, q) return p.d > q.d end)
  W3.items = items
  -- where to float the coins over each lot
  W3.tag = {}
  for i = 1, 8 do
    local t = town[i]
    local x, y, d = proj(t.sa * RING, t.st > 0 and (i == 8 and 2.2 + t.st * 0.8 or 1.7) or 1, t.ca * RING)
    if d and x > 0 and x < 318 and d < 13 then W3.tag[i] = { x, y } end
  end
  W3.stale = false
end

---------------------------------------------------------------- drawing
function drawOps(gc, ops)
  local setc, poly, rect2, arc, line = gc.setColorRGB, gc.fillPolygon, gc.fillRect, gc.fillArc, gc.drawLine
  local r, g, b
  for i = 1, #ops do
    local o = ops[i]; local k = o[1]
    if o[2] ~= r or o[3] ~= g or o[4] ~= b then r, g, b = o[2], o[3], o[4]; setc(gc, r, g, b) end
    if k == 1 then poly(gc, o[5]) elseif k == 2 then rect2(gc, o[5], o[6], o[7], o[8])
    elseif k == 3 then arc(gc, o[5], o[6], o[7], o[8], 0, 360) else line(gc, o[5], o[6], o[7], o[8]) end
  end
end

function drawSky(gc, horizon, turn)
  local L, T = W3.L, THEME[S.city]
  local h, dusk, dim = L.h, L.dusk, L.dim
  local function mix(a, b, k) return floor(a + (b - a) * k) end
  local s1, s2, s3 = mix(14, T.sky[1], h) * dim, mix(20, T.sky[2], h) * dim, mix(52, T.sky[3], h) * dim
  local z1, z2, z3 = mix(40, T.haze[1], h) * dim + 70 * dusk, mix(46, T.haze[2], h) * dim + 14 * dusk, mix(86, T.haze[3], h) * dim - 20 * dusk
  local n = 6
  local top = 0
  for i = 0, n - 1 do
    local k = i / (n - 1)
    local y = floor(horizon * (i + 1) / n)
    gc:setColorRGB(max(0, min(255, mix(s1, z1, k))), max(0, min(255, mix(s2, z2, k))), max(0, min(255, mix(s3, z3, k)))); gc:fillRect(0, top, 318, y - top + 1); top = y
  end
  if h < 0.35 then
    gc:setColorRGB(230, 232, 250)
    for i = 1, 16 do gc:fillRect((i * 83 - floor(turn * 60)) % 318, (i * 37) % max(1, horizon - 6), i % 4 == 0 and 2 or 1, i % 4 == 0 and 2 or 1) end
  end
  if S.w ~= 5 and S.w ~= 3 then
    local p = h > 0.5 and S.day or (S.day + 0.5) % 1
    local x, y = floor((60 + p * 200 - turn * 70) % 420 - 50), floor(horizon * 0.62 - sin(p * pi) * horizon * 0.2)
    if h > 0.5 then
      local r = S.w == 4 and 15 or 11
      gc:setColorRGB(255, 236, 170); gc:fillArc(x - r - 3, y - r - 3, r * 2 + 6, r * 2 + 6, 0, 360); gc:setColorRGB(255, 214, 70); gc:fillArc(x - r, y - r, r * 2, r * 2, 0, 360)
    else gc:setColorRGB(236, 238, 226); gc:fillArc(x - 8, y - 8, 16, 16, 0, 360); gc:setColorRGB(s1, s2, s3); gc:fillArc(x - 3, y - 10, 15, 15, 0, 360) end
  end
  -- clouds
  local c = floor((150 + 98 * h) * (0.35 + 0.65 * dim))
  gc:setColorRGB(c, c, min(255, c + 8))
  local nc = S.w == 1 and 2 or S.w == 4 and 1 or 4
  for i = 1, nc do
    local x, y = (i * 107 + S.play * 1.6 - turn * 90) % 400 - 60, horizon * (0.18 + (i * 0.37) % 0.4)
    gc:fillArc(x, y, 26, 11, 0, 360); gc:fillArc(x + 14, y - 5, 24, 16, 0, 360); gc:fillArc(x + 28, y, 24, 11, 0, 360)
  end
end
function drawHills(gc, horizon, turn)
  local L, T = W3.L, THEME[S.city]
  gc:setColorRGB(floor(T.far[1] * L.r), floor(T.far[2] * L.g), floor(T.far[3] * L.b))
  local p = { 0, horizon + 2 }
  local s = (turn * 90) % 40
  local base = floor(turn * 90 / 40)
  for i = -1, 9 do
    local n = (base + i) % 14
    p[#p + 1] = floor(i * 40 - s + 10); p[#p + 1] = floor(horizon - 3 - ((n * 7) % 5) * (S.city == 2 and 0.4 or 2.4) - (S.city >= 3 and (n % 2) * 6 or 0))
  end
  p[#p + 1] = 318; p[#p + 1] = horizon + 2; p[#p + 1] = 0; p[#p + 1] = horizon + 2
  p[3] = min(p[3], 0)
  gc:fillPolygon(p)
end

-- small moving things
local CARC = { { 222, 74, 66 }, { 70, 130, 214 }, { 246, 196, 60 }, { 240, 240, 240 } }
local function carBox(gc, a, r, y, dl, dw, h, c)
  local sa, ca = sin(a), cos(a)
  local ox, oz = sa * r, ca * r
  local hl, hw = dl / 2, dw / 2
  local ax, ay, d1 = proj(ox - hl * ca + hw * sa, y, oz + hl * sa + hw * ca); local bx, by, d2 = proj(ox + hl * ca + hw * sa, y, oz - hl * sa + hw * ca)
  local cx, cy2, d3 = proj(ox + hl * ca - hw * sa, y, oz - hl * sa - hw * ca); local dx, dy, d4 = proj(ox - hl * ca - hw * sa, y, oz + hl * sa - hw * ca)
  if not (d1 and d2 and d3 and d4) then return end
  local t = floor(h * F / d1 * cp + 0.5)
  local function q(k, x1, y1, x2, y2) if x2 > x1 then gc:setColorRGB(shade(c, k)); gc:fillPolygon({ x1, y1, x2, y2, x2, y2 - t, x1, y1 - t, x1, y1 }) end end
  q(0.85, cx, cy2, dx, dy); q(0.7, dx, dy, ax, ay); q(0.75, bx, by, cx, cy2); q(0.95, ax, ay, bx, by)
  gc:setColorRGB(shade(c, 1.1)); gc:fillPolygon({ ax, ay - t, bx, by - t, cx, cy2 - t, dx, dy - t, ax, ay - t })
end
local function drawMover(gc, m)
  if m.car then
    carBox(gc, m.a, m.r, 0.05, 0.62, 0.3, 0.16, CARC[m.car]); carBox(gc, m.a, m.r, 0.21, 0.34, 0.26, 0.13, GLASS)
    if LAMP then local x, y = proj(sin(m.a + m.dir * 0.05) * m.r, 0.14, cos(m.a + m.dir * 0.05) * m.r); if x then gc:setColorRGB(255, 240, 170); gc:fillRect(x - 1, y - 1, 3, 3) end end
  else
    local x, y, d, k = proj(sin(m.a) * m.r, 0, cos(m.a) * m.r)
    if not x then return end
    local h = max(3, floor(k * 0.36)); local w = max(2, floor(h * 0.4))
    y = y - (floor(m.a * 40) % 2)
    gc:setColorRGB(shade({ 60, 64, 92 }, 1)); gc:fillRect(x - floor(w / 2), y - floor(h * 0.45), w, floor(h * 0.45))
    gc:setColorRGB(shade(m.c, 1)); gc:fillRect(x - floor(w / 2), y - floor(h * 0.8), w, floor(h * 0.42))
    gc:setColorRGB(shade({ 238, 196, 160 }, 1)); gc:fillArc(x - floor(w / 2), y - h - 1, w + 1, w + 1, 0, 360)
  end
end
W3.movers = {}
function buildMovers()
  local m = {}
  for i = 1, 4 do m[#m + 1] = { car = i, a = i * 1.62, r = ROAD + (i % 2 == 0 and 0.32 or -0.32), dir = i % 2 == 0 and 1 or -1, v = 0.10 + i * 0.012 } end
  for i = 1, 7 do m[#m + 1] = { a = i * 0.9, r = ROAD - 0.82 + (i % 3) * 0.06, dir = i % 2 == 0 and 1 or -1, v = 0.022 + i * 0.002, c = CARC[i % 4 + 1] } end
  W3.movers = m
end
function moveWorld(dt)
  for i = 1, #W3.movers do local m = W3.movers[i]; m.a = m.a + m.v * m.dir * dt end
  -- ease the camera, taking the short way round
  local d = (W3.want - W3.yaw + pi) % (2 * pi) - pi
  local e = W3.offWant - W3.off
  local z = (W3.distWant or 8.4) - W3.dist
  if abs(d) > 0.004 or abs(e) > 0.004 or abs(z) > 0.02 then
    local k = min(1, dt * 5.5)
    W3.yaw = W3.yaw + d * k; W3.off = W3.off + e * k; W3.dist = W3.dist + z * k
    W3.stale = true; W3.moving = abs(d) > 0.05
  elseif W3.moving then W3.moving = false; W3.stale = true end
  if W3.phase ~= floor(S.day * 48) or E.newWeather then E.newWeather = nil; setLight() end
end

function drawCity(gc)
  if W3.stale then project() end
  local L, T = W3.L, THEME[S.city]
  LR, LG, LB, LAMP = L.r, L.g, L.b, L.lamps
  local horizon = floor(CY - 1.05 * cp * 0 - F * sp / cp + 0.5) + 4
  local turn = W3.yaw + W3.off
  drawSky(gc, horizon, turn)
  drawHills(gc, horizon, turn)
  gc:setColorRGB(shade(T.g, 0.86)); gc:fillRect(0, horizon + 1, 318, 24)
  gc:setColorRGB(shade(T.g, 1)); gc:fillRect(0, horizon + 25, 318, 212 - horizon)
  drawOps(gc, W3.ground)
  -- merge the movers into the sorted scenery
  local mv = {}
  local lim = W3.detail == 2 and #W3.movers or W3.detail == 1 and 6 or 3
  for i = 1, lim do
    local m = W3.movers[i]
    local x, _, d = proj(sin(m.a) * m.r, 0, cos(m.a) * m.r)
    if d and x > -20 and x < 338 and d > 2 then mv[#mv + 1] = { d = d, m } end
  end
  sort(mv, function(p, q) return p.d > q.d end)
  local j = 1
  local items = W3.items
  for i = 1, #items do
    local it = items[i]
    while mv[j] and mv[j].d > it.d do drawMover(gc, mv[j][1]); j = j + 1 end
    drawOps(gc, it.ops)
  end
  while mv[j] do drawMover(gc, mv[j][1]); j = j + 1 end
  -- smoke, beacon, rain, snow
  local now = S.play
  for i = 1, #W3.smoke do
    local s = W3.smoke[i]
    for n = 0, 2 do
      local k = (now * 0.35 + n / 3 + i * 0.2) % 1
      local r = floor(s[3] * (0.8 + k * 1.6)); local c = floor((170 + 60 * k) * (0.45 + 0.55 * L.h))
      gc:setColorRGB(c, c, c); gc:fillArc(floor(s[1] - r + k * 14), floor(s[2] - r - k * 30), r * 2, r * 2, 0, 360)
    end
  end
  if W3.beacon and floor(now * 1.5) % 2 == 0 then gc:setColorRGB(255, 60, 60); gc:fillArc(W3.beacon[1] - 3, W3.beacon[2] - 3, 6, 6, 0, 360) end
  if S.w == 3 or S.w == 5 then
    local snow = S.city == 4
    gc:setColorRGB(snow and 255 or 176, snow and 255 or 200, snow and 255 or 226)
    local t = now * (snow and 40 or 260)
    for i = 1, (S.w == 5 and 34 or 22) do
      local x, y = (i * 47 + floor(now * 6) * (snow and 3 or 17)) % 318, floor((i * 61 + t) % 212)
      if snow then gc:fillRect(x, y, 2, 2) else gc:drawLine(x, y, x - 2, y + 7) end
    end
  end
end
---------------------------------------------------------------- drawing helpers
local INK, PANEL, PANEL2, SOFT, SUN = { 24, 28, 44 }, { 34, 40, 62 }, { 48, 56, 84 }, { 158, 168, 196 }, { 255, 212, 64 }
local OK, BAD, PAPER = { 96, 214, 128 }, { 244, 104, 92 }, { 244, 246, 252 }
local function col(gc, c) gc:setColorRGB(c[1], c[2], c[3]) end
local function box(gc, c, x, y, w, h) col(gc, c); gc:fillRect(x, y, w, h) end
local function rbox(gc, c, x, y, w, h)                         -- soft corners
  col(gc, c); gc:fillRect(x + 1, y, w - 2, h); gc:fillRect(x, y + 1, w, h - 2)
end
local function font(gc, size, bold) gc:setFont("sansserif", bold and "b" or "r", size == 8 and 7 or size) end
local function text(gc, s, x, y, c, al)
  col(gc, c)
  if al then local w = gc:getStringWidth(s); x = al == "c" and x - w / 2 or x - w end
  gc:drawString(s, floor(x), y, "top")
end
local function bar(gc, x, y, w, h, k, c, bg) box(gc, bg or INK, x, y, w, h); k = max(0, min(1, k)); if k > 0 then box(gc, c, x, y, max(1, floor(w * k)), h) end end
local function keycap(gc, k, label, x, y)                      -- [K] label; returns the next x
  font(gc, 8, true); local w = floor(gc:getStringWidth(k)) + 6
  rbox(gc, PAPER, x, y + 1, w, 13); text(gc, k, x + 3, y, INK)
  font(gc, 8); text(gc, label, x + w + 3, y, PAPER)
  return x + w + 9 + floor(gc:getStringWidth(label))
end
local function wrap(gc, s, w)
  local lines, l = {}, ""
  for word in s:gmatch("%S+") do
    local n = l == "" and word or l .. " " .. word
    if gc:getStringWidth(n) > w and l ~= "" then lines[#lines + 1] = l; l = word else l = n end
  end
  lines[#lines + 1] = l
  return lines
end
local function coin(gc, x, y, r) gc:setColorRGB(206, 142, 30); gc:fillArc(x - r, y - r, r * 2, r * 2, 0, 360); gc:setColorRGB(255, 214, 78); gc:fillArc(x - r + 1, y - r + 1, r * 2 - 3, r * 2 - 3, 0, 360) end
local function weatherIcon(gc, w, x, y)
  if w == 1 or w == 4 then
    col(gc, w == 4 and { 255, 120, 50 } or SUN); gc:fillArc(x - 5, y - 5, 10, 10, 0, 360)
    for i = 0, 3 do local a = i * pi / 4; gc:drawLine(x - floor(cos(a) * 8), y - floor(sin(a) * 8), x + floor(cos(a) * 8), y + floor(sin(a) * 8)) end
  else
    gc:setColorRGB(206, 214, 228); gc:fillArc(x - 8, y - 3, 9, 8, 0, 360); gc:fillArc(x - 4, y - 7, 10, 11, 0, 360); gc:fillArc(x + 1, y - 3, 8, 8, 0, 360)
    if w == 3 then gc:setColorRGB(110, 180, 255); for i = -1, 1 do gc:drawLine(x + i * 4, y + 5, x + i * 4 - 1, y + 9) end end
    if w == 5 then col(gc, SUN); gc:fillPolygon({ x + 1, y + 3, x - 4, y + 9, x, y + 8, x - 2, y + 13, x + 5, y + 6, x + 1, y + 7, x + 1, y + 3 }) end
  end
end

Scr = {}                                   -- every screen: paint(gc), key(k), and optionally step(dt), enter()
cur = "title"
UI = { mode = 1, menu = 1, pops = {}, auto = true, slow = 0, paints = 0, det = 0, ms = 60, sq = 20 }
function go(name) cur = name; UI.hold = nil; local s = Scr[name]; if s.enter then s.enter() end end
local function pop(t, x, y, c) local p = UI.pops; p[#p + 1] = { t = t, x = x, y = y, c = c or SUN, a = 0 }; if #p > 7 then table.remove(p, 1) end end
local function drawPops(gc)
  font(gc, 11, true)
  for i = 1, #UI.pops do local p = UI.pops[i]; local y = floor(p.y - p.a * 34); text(gc, p.t, p.x + 1, y + 1, INK, "c"); text(gc, p.t, p.x, y, p.c, "c") end
end
local function drawToasts(gc, y)
  local q = E.toasts
  local n = q[1]
  if not n then return end
  font(gc, 9, true)
  local w = min(300, floor(gc:getStringWidth(n.t)) + 20)
  local s = n.life > 2.4 and floor((n.life - 2.4) * -100) or 0
  local c = n.c == 2 and SUN or n.c == 3 and BAD or PAPER
  rbox(gc, INK, 159 - floor(w / 2) - 1, y + s - 1, w + 2, 20); rbox(gc, c, 159 - floor(w / 2), y + s, w, 18); text(gc, n.t, 159, y + s + 1, n.c == 3 and PAPER or INK, "c")
end
local function say(ok, why) if not ok and why then E.toasts = { { t = why, c = 1, life = 1.6 } } end end

local function topbar(gc)
  box(gc, INK, 0, 0, 318, 22)
  coin(gc, 11, 11, 7)
  font(gc, 12, true); local s = "$" .. fmt(S.cash); text(gc, s, 22, 1, PAPER)
  local x = 28 + floor(gc:getStringWidth(s))
  font(gc, 9); text(gc, "+" .. fmt(E.rate) .. "/s", x, 4, OK)
  if S.boost > 0 then font(gc, 9, true); rbox(gc, SUN, 196, 3, 48, 16); text(gc, "x2 " .. floor(S.boost) .. "s", 220, 4, INK, "c") end
  weatherIcon(gc, S.w, 300, 10)
  font(gc, 8); local d = priceMult(); text(gc, floor(d * 100 + 0.5) .. "%", 288, 5, d >= 1.1 and OK or d < 0.8 and BAD or SOFT, "r")
end
local function page(gc, title, right)
  box(gc, PANEL, 0, 0, 318, 212)
  box(gc, SUN, 0, 0, 318, 24); box(gc, { 224, 170, 30 }, 0, 24, 318, 2)
  font(gc, 12, true); text(gc, title, 10, 2, INK)
  font(gc, 9, true); text(gc, right or "$" .. fmt(S.cash), 310, 5, INK, "r")
end
local function foot(gc, ...)
  box(gc, INK, 0, 195, 318, 17); local x = 6; local a = { ... }
  for i = 1, #a, 2 do x = keycap(gc, a[i], a[i + 1], x, 196) end
end

---------------------------------------------------------------- title
Scr.title = { step = function(dt) W3.want = W3.want + dt * 0.12; W3.yaw = W3.want; W3.stale = true end }
function Scr.title.enter() W3.offWant = 0.42; UI.spin = true end
function Scr.title.paint(gc)
  drawCity(gc)
  box(gc, INK, 0, 26, 318, 50); box(gc, SUN, 0, 26, 318, 2); box(gc, SUN, 0, 74, 318, 2)
  font(gc, 24, true); text(gc, "CALC EMPIRE", 161, 31, { 190, 120, 20 }, "c"); text(gc, "CALC EMPIRE", 159, 29, SUN, "c")
  LR, LG, LB, LAMP = 1, 1, 1, false
  out = {}; lemon(22, 51, 13); lemon(296, 51, 13); drawOps(gc, out)
  box(gc, INK, 0, 168, 318, 44)
  font(gc, 7); text(gc, "v1.2", 312, 198, SOFT, "r")
  font(gc, 12, true)
  text(gc, S.play > 5 and "Press enter to continue" or "Press enter to open your stand", 159, 170, PAPER, "c")
  font(gc, 9)
  text(gc, S.play > 5 and CITY[S.city].name .. "   $" .. fmt(S.cash) .. "   played " .. clockText(S.play) or "From one lemon to five cities", 159, 190, SOFT, "c")
end
function Scr.title.key(k) if k == "enter" then W3.want = (W3.sel - 1) * pi / 4; UI.spin = false; go(S.play > 5 and "city" or "help") end end

---------------------------------------------------------------- the city
Scr.city = {}
MODES = { "x1", "x10", "MAX" }
local function pick(i) W3.sel = i; W3.want = (i - 1) * pi / 4; W3.offWant = 0.42; W3.distWant = i == 8 and 8.4 + stage(S.lv[8]) * 0.9 or 8.4; W3.stale = true end
W3.pick = pick
function Scr.city.enter() pick(W3.sel); if W3.town == nil then buildTown() end end
function Scr.city.paint(gc)
  drawCity(gc)
  -- full tills
  for i = 1, 8 do
    local t = W3.tag[i]
    if t and S.lv[i] > 0 and S.mgr[i] == 0 then
      local full = S.stock[i] / max(0.01, bizRate(i) * HOLD * E.mult)
      if full > 0.15 then
        local y = t[2] - 8 - floor(abs(sin(S.play * 3 + i)) * (full > 0.95 and 6 or 2))
        coin(gc, t[1], y, full > 0.95 and 8 or 5)
        if full > 0.95 then font(gc, 9, true); text(gc, "!", t[1], y - 9, INK, "c") end
      end
    end
  end
  if S.goldT <= 0 then
    local x, y = floor(159 + sin(S.play * 1.3) * 110), floor(56 + sin(S.play * 2.9) * 14)
    gc:setColorRGB(255, 244, 190); gc:fillArc(x - 17, y - 15, 34, 30, 0, 360)
    out = {}; LR, LG, LB, LAMP = 1, 1, 1, false; lemon(x, y, 10); drawOps(gc, out)
    rbox(gc, INK, x - 34, y + 16, 68, 15); font(gc, 8, true); text(gc, "G = catch!", x, y + 16, SUN, "c")
  end
  drawPops(gc)
  if UI.view then
    font(gc, 9, true); rbox(gc, INK, 6, 194, 150, 15); text(gc, CITY[S.city].name .. "  $" .. fmt(S.cash), 11, 194, SUN); drawToasts(gc, 26); return
  end
  topbar(gc)
  -- card
  local i = W3.sel; local b, lv = BIZ[i], S.lv[i]
  box(gc, INK, 0, 160, 318, 52); box(gc, SUN, 0, 160, 318, 2)
  font(gc, 11, true); text(gc, b.name, 8, 163, PAPER)
  if not open(i) then
    font(gc, 9); text(gc, "Opens when you move to the next city", 8, 180, SOFT)
  elseif lv == 0 then
    font(gc, 9)
    local need = i > 1 and S.lv[i - 1] == 0
    text(gc, need and "Build the " .. BIZ[i - 1].name .. " first" or "Empty lot. Ready to build", 8, 180, SOFT)
    if not need then
      local can = S.cash >= b.cost
      rbox(gc, can and OK or PANEL2, 206, 165, 106, 28); font(gc, 10, true); text(gc, "BUILD", 259, 163, can and INK or SOFT, "c"); text(gc, "$" .. fmt(b.cost), 259, 176, can and INK or SOFT, "c")
    end
  else
    local x = 14 + floor(gc:getStringWidth(b.name)); font(gc, 9, true); text(gc, "Lv " .. lv, x, 165, SUN)
    local m = nextMile(lv)
    local from = lv >= 50 and 50 or lv >= 25 and 25 or 0
    bar(gc, 8, 180, 62, 7, m and (lv - from) / (m - from) or 1, m and SUN or OK, PANEL2)
    font(gc, 8); text(gc, m and "Lv " .. m .. ": x" .. (m == 25 and 2 or m == 50 and 3 or 5) or "MAX LEVEL", 75, 176, SOFT)
    if S.mgr[i] == 1 then text(gc, b.boss .. " runs it", 198, 176, OK, "r") end
    local n = buyCount(i, UI.mode)
    if n > 0 then
      local c = buyCost(i, n); local can = S.cash >= c
      rbox(gc, can and OK or PANEL2, 206, 165, 106, 28); font(gc, 10, true)
      text(gc, "UPGRADE +" .. n, 259, 163, can and INK or SOFT, "c"); text(gc, "$" .. fmt(c), 259, 176, can and INK or SOFT, "c")
    end
    if S.mgr[i] == 0 then
      local c = mgrCost(i); local can = S.cash >= c
      font(gc, 8, true); local s = "M hire $" .. fmt(c)
      local w = floor(gc:getStringWidth(s)) + 8
      rbox(gc, can and OK or PANEL2, 203 - w, 177, w, 14); text(gc, s, 203 - w + 4, 177, can and INK or SOFT)
    end
  end
  local kx = keycap(gc, "tab", "menu", 6, 195)
  kx = keycap(gc, "S", "squeeze", kx, 195)
  kx = keycap(gc, "C", "collect", kx, 195)
  kx = keycap(gc, "O", "orders", kx, 195)
  if #S.ord > 0 then rbox(gc, BAD, kx - 4, 196, 13, 13); font(gc, 8, true); text(gc, tostring(#S.ord), kx + 2, 195, PAPER, "c") end
  kx = keycap(gc, "X", MODES[UI.mode], 274, 195)
  if goalMet() and floor(S.play * 1.5) % 2 == 0 then font(gc, 10, true); rbox(gc, OK, 74, 140, 170, 18); text(gc, "F: city complete!", 159, 141, INK, "c") end
  drawToasts(gc, 26)
end
local function doBuy()
  local i = W3.sel
  local ok, why = buy(i, UI.mode)
  say(ok, why)
  if ok then
    local t = W3.tag[i]
    pop("Lv " .. S.lv[i], t and t[1] or 159, (t and t[2] or 90), OK)
    if why then buildTown(); pick(i); W3.pulse = 1 end
  end
end
local function gold()
  if S.goldT > 0 then return end
  S.goldT = random(150, 280); S.golds = S.golds + 1
  if random() < 0.35 then S.boost = 45; toast("Golden rush! x2 income for 45s", 2)
  else local v = max(25, E.base * 40); pay(v); pop("+$" .. fmt(v), 159, 80) end
end
local HOT = { s = "squeeze", o = "orders", p = "price", r = "rival", f = "map", a = "awards", h = "help", b = "book" }
function Scr.city.key(k)
  if UI.view then
    if k == "left" then W3.offWant = W3.offWant - 0.4 elseif k == "right" then W3.offWant = W3.offWant + 0.4
    elseif k == "g" then gold() elseif k ~= "up" and k ~= "down" then UI.view = false; W3.offWant = 0.42 end
    return
  end
  if k == "enter" then doBuy()
  elseif k == "left" or k == "right" then
    pick((W3.sel - 1 + (k == "right" and 1 or -1)) % CITY[S.city].goal + 1)
  elseif k == "up" then W3.offWant = min(1.1, W3.offWant + 0.3) elseif k == "down" then W3.offWant = max(-1.1, W3.offWant - 0.3)
  elseif k == "m" then local ok, why = hire(W3.sel); say(ok, why)
  elseif k == "x" then UI.mode = UI.mode % 3 + 1
  elseif k == "c" or k == "space" then local v = collect(); if v > 0 then pop("+$" .. fmt(v), 159, 110) else say(false, "Nothing to collect yet") end
  elseif k == "g" then gold()
  elseif k == "v" then UI.view = true
  elseif k == "tab" or k == "esc" then go("menu")
  elseif tonumber(k) and tonumber(k) >= 1 and tonumber(k) <= CITY[S.city].goal then pick(tonumber(k))
  elseif HOT[k] then go(HOT[k]) end
end

---------------------------------------------------------------- menu
local MENU = { { "Squeeze lemons", "squeeze", "S" }, { "Order board", "orders", "O" }, { "Set prices", "price", "P" }, { "Rival company", "rival", "R" },
  { "City map", "map", "F" }, { "Recipe book", "book", "B" }, { "Awards", "awards", "A" }, { "Free camera", "view", "V" }, { "Options and save", "options", "" }, { "How to play", "help", "H" } }
Scr.menu = {}
function Scr.menu.paint(gc)
  page(gc, CITY[S.city].name, "$" .. fmt(S.cash))
  for i = 1, #MENU do
    local x, y = i <= 5 and 8 or 163, 32 + ((i - 1) % 5) * 32
    local on = i == UI.menu
    rbox(gc, on and SUN or PANEL2, x, y, 148, 27); font(gc, 10, true); text(gc, MENU[i][1], x + 9, y + 5, on and INK or PAPER)
    if MENU[i][3] ~= "" then text(gc, MENU[i][3], x + 140, y + 5, on and INK or SOFT, "r") end
    if i == 2 and #S.ord > 0 then rbox(gc, BAD, x + 104, y + 6, 15, 15); text(gc, tostring(#S.ord), x + 112, y + 5, PAPER, "c") end
  end
  foot(gc, "enter", "open", "esc", "back to the city")
end
function Scr.menu.key(k)
  local m = UI.menu
  if k == "up" then UI.menu = (m - 2) % #MENU + 1 elseif k == "down" then UI.menu = m % #MENU + 1
  elseif k == "left" or k == "right" then UI.menu = (m + 4) % #MENU + 1
  elseif k == "enter" then local t = MENU[m][2]; if t == "view" then go("city"); UI.view = true else go(t) end
  elseif k == "esc" or k == "tab" then go("city") elseif HOT[k] then go(HOT[k]) end
end

---------------------------------------------------------------- squeezing
local Q = { t = 0, zone = 0.5, half = 0.09, squash = 0, fill = 0, cool = 0, drops = {}, last = nil, lastT = 0, serve = 0 }
Scr.squeeze = { live = true }
function Scr.squeeze.enter() Q.t = 0; Q.zone = 0.62; Q.last = nil; Q.cool = 0.3; Q.shown, Q.shown2, Q.dirty = nil, nil, true end
local function mark() local p = Q.t % 2; return p < 1 and p or 2 - p end
function Scr.squeeze.step(dt)
  dt = min(dt, 0.1)                        -- a slow picture must not make the bar leap
  Q.t = Q.t + dt * (0.95 + min(S.combo, 24) * 0.022)
  Q.cool = max(0, Q.cool - dt)
  if Q.lastT > 0 then Q.lastT = max(0, Q.lastT - dt); if Q.lastT == 0 then Q.squash, Q.dirty = 0, true end end
  local n = E.toasts[1]; local key = n and (n.life > 2.4 and n or n.t)
  if key ~= Q.toast then Q.toast, Q.dirty = key, true end
end
-- the part to redraw: just the meter, unless the scene behind it changed
function Scr.squeeze.region() if Q.dirty then Q.dirty = false; return end return 0, 157, 318, 25 end
local QW, QG = 0.085, 0.2                  -- half widths of the perfect and good zones
local FACES = { { 238, 196, 160 }, { 176, 122, 84 }, { 224, 172, 128 }, { 120, 82, 60 }, { 246, 212, 184 } }
local function meter(gc)
  box(gc, INK, 0, 157, 318, 25)
  local X, W = 12, 294
  box(gc, PANEL2, X, 164, W, 16)
  local function zone(hw, c) local x0, x1 = max(0, Q.zone - hw), min(1, Q.zone + hw); box(gc, c, X + floor(x0 * W), 164, floor((x1 - x0) * W), 16) end
  zone(QG, { 92, 166, 100 }); zone(QW, SUN)
  local p = mark(); Q.shown2, Q.shown = Q.shown, p              -- remember what the player can see
  box(gc, PAPER, X + floor(p * W) - 2, 160, 4, 21)
end
function Scr.squeeze.paint(gc)
  local T = THEME[S.city]
  local L = W3.L; LR, LG, LB, LAMP = L.r, L.g, L.b, false
  drawSky(gc, 70, 0.6); drawHills(gc, 70, 0.6)
  gc:setColorRGB(shade(T.g, 1)); gc:fillRect(0, 71, 318, 60)
  LR, LG, LB = min(1, L.r + 0.25), min(1, L.g + 0.25), min(1, L.b + 0.2)
  -- the queue
  for i = 4, 1, -1 do
    local x = 196 + i * 30; local y = 78 + floor(sin(S.play * 2.4 + i * 1.7) * 2)
    local n = (floor(S.squeezes / 5) + i) % 5 + 1
    gc:setColorRGB(shade(CARC[n % 4 + 1], 0.95)); gc:fillArc(x - 13, y + 18, 26, 40, 0, 360); gc:fillRect(x - 13, y + 36, 26, 24)
    gc:setColorRGB(shade(FACES[n], 1)); gc:fillArc(x - 9, y, 19, 21, 0, 360)
    gc:setColorRGB(shade({ 70 + n * 14, 44 + n * 8, 34 }, 1)); gc:fillArc(x - 10, y - 3, 21, 14, 0, 180)
    gc:setColorRGB(30, 30, 40); gc:fillRect(x - 5, y + 9, 2, 3); gc:fillRect(x + 3, y + 9, 2, 3); gc:drawArc(x - 4, y + 10, 8, 6, 180, 180)
  end
  -- stand
  gc:setColorRGB(shade(WOOD, 0.75)); gc:fillRect(6, 30, 8, 104); gc:fillRect(178, 30, 8, 104)
  for i = 0, 7 do
    gc:setColorRGB(shade(i % 2 == 0 and YEL or WHITE, 1)); local x = i * 24
    gc:fillPolygon({ x + 4, 22, x + 28, 22, x + 26, 42, x + 2, 42, x + 4, 22 }); gc:fillArc(x + 2, 36, 24, 13, 180, 180)
  end
  gc:setColorRGB(shade({ 214, 166, 108 }, 1.05)); gc:fillPolygon({ 10, 118, 308, 118, 318, 132, 0, 132, 10, 118 })
  gc:setColorRGB(shade(WOOD, 0.95)); gc:fillRect(0, 132, 318, 26); gc:setColorRGB(shade(WOOD, 0.78)); for i = 0, 5 do gc:fillRect(i * 58 + 8, 132, 2, 26) end
  -- juicer
  gc:setColorRGB(shade(STEEL, 0.65)); gc:fillArc(66, 112, 72, 18, 0, 360); gc:setColorRGB(shade(STEEL, 1.05)); gc:fillArc(66, 107, 72, 18, 0, 360)
  gc:setColorRGB(shade(STEEL, 0.8)); gc:fillPolygon({ 90, 116, 114, 116, 102, 92, 90, 116 })
  local sq = Q.squash
  out = {}
  local ly = 84 + floor(sq * 9)
  local w, h = floor(27 + sq * 8), floor(21 - sq * 7)
  local a, b, c = shade({ 214, 160, 30 }, 1); disc(a, b, c, 102 - w - 5, ly - 5, 12, 10); disc(a, b, c, 102 + w - 7, ly - 5, 12, 10); disc(a, b, c, 102 - w, ly - h, w * 2, h * 2)
  a, b, c = shade(YEL, 1.05); disc(a, b, c, 102 - w, ly - h, floor(w * 1.86), floor(h * 1.8)); disc(255, 248, 186, 102 - floor(w * 0.6), ly - floor(h * 0.7), floor(w * 0.5), floor(h * 0.4))
  a, b, c = shade({ 70, 160, 70 }, 1); disc(a, b, c, 104, ly - h - 6, 17, 9)
  drawOps(gc, out)
  -- glass
  local gx = 150
  gc:setColorRGB(shade({ 210, 232, 244 }, 1)); gc:fillPolygon({ gx, 92, gx + 24, 92, gx + 20, 126, gx + 4, 126, gx, 92 })
  local f = floor(30 * (S.squeezes % 5) / 5)
  if f > 0 then gc:setColorRGB(shade({ 252, 224, 92 }, 1)); local k = f / 34 * 4; gc:fillPolygon({ floor(gx + 4 - k), 124 - f, floor(gx + 20 + k), 124 - f, gx + 19, 124, gx + 5, 124, floor(gx + 4 - k), 124 - f }) end
  gc:setColorRGB(255, 255, 255); gc:drawLine(gx + 4, 95, gx + 7, 122)
  if Q.squash > 0 then gc:setColorRGB(255, 232, 90); for i = 0, 3 do gc:fillArc(118 + i * 10, 80 + (i - 2) * (i - 2) * 3, 4, 5, 0, 360) end end
  -- the meter
  box(gc, INK, 0, 158, 318, 54)
  meter(gc)
  if Q.last then
    font(gc, 16, true); local t = Q.last
    text(gc, t[1], 103, 47, INK, "c"); text(gc, t[1], 102, 46, t[2], "c")
  end
  topbar(gc)
  font(gc, 9, true); text(gc, "Combo " .. S.combo, 12, 182, S.combo >= 10 and SUN or PAPER)
  font(gc, 8); text(gc, S.combo >= 10 and "Keep going: rare recipes!" or "10 perfect in a row finds recipes", 306, 183, SOFT, "r")
  keycap(gc, "enter", "squeeze when the bar is on yellow", 12, 196); keycap(gc, "esc", "back", 262, 196)
  drawPops(gc); drawToasts(gc, 26)
end
function Scr.squeeze.key(k)
  if k == "enter" or k == "space" then
    if Q.cool > 0 then return end
    -- judged on where the bar was last drawn (or the frame before), not where it has moved to since
    local d = abs((Q.shown or mark()) - Q.zone)
    if Q.shown2 then d = min(d, abs(Q.shown2 - Q.zone)) end
    local q = d <= QW + 0.008 and 2 or d <= QG and 1 or 0
    local v = squeezed(q)
    Q.cool = 0.22; Q.lastT = 0.3
    Q.last = q == 2 and { "PERFECT! +$" .. fmt(v), SUN } or q == 1 and { "Good +$" .. fmt(v), OK } or { "Miss", BAD }
    if q > 0 then
      Q.squash = 1
      -- the next zone goes to the side the bar is heading for
      local up = Q.t % 2 < 1
      Q.zone = up and (random() < 0.5 and random(70, 86) or random(20, 40)) / 100 or (random() < 0.5 and random(14, 30) or random(60, 80)) / 100
      Q.shown, Q.shown2 = nil, nil
    end
  elseif k == "esc" or k == "tab" or k == "s" then go("city") end
end

---------------------------------------------------------------- orders
local O = { i = 1, say = nil, t = 0 }
local LINES = { no = { "Too much! Lower it.", "Hmm... a bit less?", "I could walk away..." }, }
Scr.orders = { live = true }
function Scr.orders.enter() O.i = 1; O.say = nil; E.newOrder = nil end
function Scr.orders.step(dt) O.t = max(0, O.t - dt); E.busyOrder = S.ord[O.i] end
function Scr.orders.paint(gc)
  page(gc, "Order board")
  if #S.ord == 0 then
    font(gc, 12, true); text(gc, "No orders right now", 159, 84, PAPER, "c"); font(gc, 9)
    text(gc, "Someone new calls about once a minute.", 159, 106, SOFT, "c")
  end
  O.i = max(1, min(O.i, #S.ord))
  for i = 1, #S.ord do
    local o = S.ord[i]; local y = 31 + (i - 1) * 45; local on = i == O.i
    rbox(gc, on and PAPER or PANEL2, 8, y, 302, 41)
    local a, b = on and INK or PAPER, on and { 90, 98, 120 } or SOFT
    -- their mood is written on their face
    local fx, fy = 30, y + 20
    col(gc, FACES[o.who % 5 + 1]); gc:fillArc(fx - 14, fy - 14, 28, 28, 0, 360)
    gc:setColorRGB(30, 30, 40); gc:fillRect(fx - 6, fy - 4, 3, 4); gc:fillRect(fx + 4, fy - 4, 3, 4)
    if o.pat == 2 then gc:drawArc(fx - 6, fy, 12, 8, 180, 180) else gc:drawArc(fx - 6, fy + 5, 12, 8, 0, 180) end
    font(gc, 10, true); text(gc, WHO[o.who], 52, y + 2, a)
    font(gc, 8); text(gc, KINDS[o.k][1] .. (o.big == 1 and "  -  big order, you drive it" or "  -  pick up"), 52, y + 19, b)
    font(gc, 12, true); text(gc, "$" .. fmt(orderValue(o)), 302, y + 2, on and { 30, 130, 70 } or OK, "r")
    font(gc, 9, true); text(gc, floor(o.ask * 100 + 0.5) .. "%", 296, y + 20, a, "r")
    if on then text(gc, "<", 256, y + 20, { 200, 130, 20 }); text(gc, ">", 308, y + 20, { 200, 130, 20 }, "r") end
    bar(gc, 52, y + 35, 160, 3, o.t / 240, on and { 230, 160, 40 } or SOFT, on and { 214, 218, 230 } or INK)
  end
  if O.say and O.t > 0 then font(gc, 11, true); rbox(gc, O.c, 40, 170, 238, 20); text(gc, O.say, 159, 170, INK, "c") end
  foot(gc, "< >", "ask for more or less", "enter", "offer", "esc", "back")
end
function Scr.orders.key(k)
  local o = S.ord[O.i]
  if k == "up" then O.i = max(1, O.i - 1) elseif k == "down" then O.i = min(#S.ord, O.i + 1)
  elseif k == "left" and o then o.ask = max(0.8, o.ask - 0.05) elseif k == "right" and o then o.ask = min(2, o.ask + 0.05)
  elseif k == "enter" and o then
    local r, v, d = offer(O.i)
    O.t = 2.2
    if r == "yes" then
      if d.big == 1 then go("drive") else O.say = "Deal! +$" .. fmt(v); O.c = OK end
    elseif r == "no" then O.say = LINES.no[random(3)]; O.c = SUN else O.say = "They walked away."; O.c = BAD end
  elseif k == "esc" or k == "tab" or k == "o" then E.busyOrder = nil; go("city") end
end

---------------------------------------------------------------- prices
Scr.price = {}
function Scr.price.paint(gc)
  page(gc, "Set prices")
  weatherIcon(gc, S.w, 24, 46); font(gc, 11, true); text(gc, WEATHER[S.w].name, 40, 36, PAPER)
  font(gc, 9); text(gc, "Next: " .. WEATHER[S.wn].name .. " in " .. clockText(max(0, S.wt)), 308, 39, SOFT, "r")
  for i = 1, 5 do
    local x = 10 + (i - 1) * 60; local on = i == S.price; local h = 24 + i * 9
    rbox(gc, on and SUN or PANEL2, x, 126 - h, 56, h)
    font(gc, 9, true); text(gc, ("$"):rep(i), x + 28, 128 - h, on and INK or SOFT, "c"); text(gc, PRICES[i], x + 28, 128, on and SUN or SOFT, "c")
  end
  local m, d = priceMult()
  local t, c = "Perfect price. The line is moving fast.", OK
  if d == 1 then t, c = "A few people think it is too much.", SUN elseif d > 1 then t, c = "Customers are walking away. Way too high!", BAD
  elseif d == -1 then t, c = "Selling well. You could charge a bit more.", SUN elseif d < -1 then t, c = "Sold out in seconds. You are giving it away!", BAD end
  rbox(gc, INK, 8, 147, 302, 42); font(gc, 10, true); text(gc, t, 159, 149, c, "c"); font(gc, 9); text(gc, "Income is at " .. floor(m * 100 + 0.5) .. "%.  Hot days sell at higher prices.", 159, 168, PAPER, "c")
  foot(gc, "< >", "change the price", "esc", "back")
end
function Scr.price.key(k)
  if k == "left" then S.price = max(1, S.price - 1); calcRate() elseif k == "right" then S.price = min(5, S.price + 1); calcRate()
  elseif k == "esc" or k == "tab" or k == "enter" or k == "p" then go("city") end
end

---------------------------------------------------------------- the rival
Scr.rival = {}
local function sour(gc, x, y, r)
  gc:setColorRGB(150, 176, 60); gc:fillArc(x - r, y - r, r * 2, r * 2, 0, 360); gc:setColorRGB(176, 202, 84); gc:fillArc(x - r, y - r, floor(r * 1.8), floor(r * 1.75), 0, 360)
  gc:setColorRGB(34, 38, 30); gc:fillPolygon({ x - floor(r * 0.65), y - floor(r * 0.45), x - 3, y - floor(r * 0.15), x - floor(r * 0.5), y, x - floor(r * 0.65), y - floor(r * 0.45) }); gc:fillPolygon({ x + floor(r * 0.65), y - floor(r * 0.45), x + 3, y - floor(r * 0.15), x + floor(r * 0.5), y, x + floor(r * 0.65), y - floor(r * 0.45) })
  gc:setPen("medium", "smooth"); gc:drawArc(x - floor(r * 0.5), y + floor(r * 0.3), r, floor(r * 0.7), 0, 180); gc:setPen("thin", "smooth")
end
function Scr.rival.paint(gc)
  page(gc, "Sourpuss Inc.")
  sour(gc, 44, 72, 32)
  font(gc, 9, true)
  local c = CITY[S.city]
  if S.out == 1 then text(gc, "You own them now.", 92, 50, OK); font(gc, 9); text(gc, "All of " .. c.name .. " drinks your lemonade.", 92, 70, SOFT)
  elseif S.ctime < 300 then text(gc, "Not in " .. c.name .. " yet.", 92, 50, PAPER); font(gc, 9); text(gc, "They open in " .. clockText(300 - S.ctime) .. ".", 92, 70, SOFT)
  else
    text(gc, "They hold " .. string.format("%.1f", S.share * 100) .. "% of customers", 92, 36, PAPER)
    bar(gc, 92, 56, 214, 12, S.share / 0.35, BAD, INK); box(gc, OK, 92 + floor(214 * 0.1 / 0.35), 53, 2, 18)
    font(gc, 8); text(gc, "Get them to the green line (10%), then", 92, 72, SOFT); text(gc, "buy the whole company.", 92, 86, SOFT)
  end
  local a = S.out == 0 and S.ctime >= 300
  local cost = adCost(); local can = a and S.share > 0 and S.cash >= cost
  rbox(gc, can and OK or PANEL2, 10, 114, 145, 46); font(gc, 10, true); text(gc, "Ad campaign: -4%", 82, 118, can and INK or SOFT, "c"); text(gc, "$" .. fmt(cost), 82, 136, can and INK or SOFT, "c")
  can = a and S.share <= 0.1 and S.cash >= c.buyout
  rbox(gc, can and OK or PANEL2, 163, 114, 145, 46); text(gc, "Buy them out", 235, 118, can and INK or SOFT, "c"); text(gc, "$" .. fmt(c.buyout), 235, 136, can and INK or SOFT, "c")
  drawToasts(gc, 168)
  foot(gc, "enter", "run an ad", "B", "buy them out", "esc", "back")
end
function Scr.rival.key(k)
  if k == "enter" then local ok, why = advertise(); say(ok, why) elseif k == "b" then local ok, why = buyout(); say(ok, why)
  elseif k == "esc" or k == "tab" or k == "r" then go("city") end
end

---------------------------------------------------------------- the five cities
Scr.map = {}
function Scr.map.enter() UI.sure = nil end
function Scr.map.paint(gc)
  page(gc, "City map", "Played " .. clockText(S.play))
  local X, Y = { 34, 96, 159, 222, 284 }, { 76, 56, 78, 56, 76 }
  gc:setPen("medium", "smooth"); for i = 1, 4 do col(gc, i < S.city and SUN or PANEL2); gc:drawLine(X[i], Y[i], X[i + 1], Y[i + 1]) end; gc:setPen("thin", "smooth")
  for i = 1, 5 do
    local T = THEME[i]; local r = i == S.city and 19 or 15
    col(gc, i <= S.city and SUN or PANEL2); gc:fillArc(X[i] - r, Y[i] - r, r * 2, r * 2, 0, 360); col(gc, i <= S.city and T.g or INK); r = r - 3; gc:fillArc(X[i] - r, Y[i] - r, r * 2, r * 2, 0, 360)
    font(gc, 11, true); text(gc, (i < S.city or S.won == 1) and "OK" or tostring(i), X[i], Y[i] - 10, i <= S.city and INK or SOFT, "c")
    font(gc, 8); text(gc, CITY[i].name, max(32, min(286, X[i])), Y[i] + 19, i == S.city and SUN or SOFT, "c")
  end
  local c = CITY[S.city]
  local a, b = S.lv[c.goal] >= c.lv, S.out == 1
  rbox(gc, INK, 8, 116, 302, 74)
  font(gc, 10, true); text(gc, "To finish " .. c.name .. ":", 18, 118, PAPER)
  font(gc, 9)
  col(gc, a and OK or PANEL2); gc:fillRect(18, 139, 10, 10); text(gc, BIZ[c.goal].name .. " at level " .. c.lv .. "  (now " .. S.lv[c.goal] .. ")", 34, 135, a and OK or SOFT)
  col(gc, b and OK or PANEL2); gc:fillRect(18, 155, 10, 10); text(gc, "Buy out Sourpuss Inc.", 34, 151, b and OK or SOFT)
  if S.city < 5 then text(gc, "Reward: all income x" .. (CITYMULT[S.city + 1] / CITYMULT[S.city]) .. ", and the " .. BIZ[CITY[S.city + 1].goal].name, 18, 169, SUN)
  else text(gc, S.won == 1 and "You did it! Keep playing as long as you like." or "This is the last city. Finish it to win!", 18, 169, SUN) end
  if UI.sure then rbox(gc, SUN, 30, 88, 258, 40); font(gc, 10, true); text(gc, "Sell up and start fresh in " .. CITY[S.city + 1].name .. "?", 159, 90, INK, "c"); font(gc, 9); text(gc, "enter = go       esc = stay", 159, 108, INK, "c") end
  drawToasts(gc, 96)
  foot(gc, "enter", S.city < 5 and "move to the next city" or "finish the game", "esc", "back")
end
function Scr.map.key(k)
  if k == "enter" then
    if not goalMet() then say(false, "Not finished here yet")
    elseif S.city < 5 and not UI.sure then UI.sure = true
    else
      local r = moveOn(); UI.sure = nil
      if r == "won" then go("win") else W3.sel = 1; W3.yaw = 0; buildTown(); setLight(); toast("Welcome to " .. CITY[S.city].name .. "!", 2); go("city") end
    end
  elseif k == "esc" or k == "tab" or k == "f" then if UI.sure then UI.sure = nil else go("city") end end
end

---------------------------------------------------------------- recipes and awards
Scr.book = {}
function Scr.book.paint(gc)
  page(gc, "Recipe book", count(S.rec) .. " of 10")
  local C = { { 250, 226, 90 }, { 246, 130, 160 }, { 130, 226, 180 }, { 240, 180, 50 }, { 214, 160, 90 }, { 255, 160, 60 }, { 190, 150, 236 }, { 170, 220, 60 }, { 110, 180, 250 }, { 200, 60, 120 } }
  for i = 1, 10 do
    local x, y = 8 + ((i - 1) % 5) * 61, 34 + floor((i - 1) / 5) * 68; local on = S.rec[i] == 1
    rbox(gc, on and PAPER or PANEL2, x, y, 57, 62)
    col(gc, on and { 206, 216, 228 } or PANEL); gc:fillPolygon({ x + 17, y + 7, x + 41, y + 7, x + 38, y + 39, x + 20, y + 39, x + 17, y + 7 })
    if on then col(gc, C[i]); gc:fillPolygon({ x + 18, y + 15, x + 40, y + 15, x + 37, y + 38, x + 21, y + 38, x + 18, y + 15 }) end
    font(gc, 8); text(gc, on and RECIPES[i] or "???", x + 28, y + 43, on and INK or SOFT, "c")
  end
  font(gc, 9); text(gc, "Each recipe adds 5% to all income, forever.", 159, 168, SOFT, "c"); text(gc, "Get 10 perfect squeezes in a row to find them.", 159, 180, SOFT, "c")
  foot(gc, "esc", "back")
end
function Scr.book.key(k) go("city") end
Scr.awards = {}
function Scr.awards.enter() UI.aw = 0 end
function Scr.awards.paint(gc)
  page(gc, "Awards", count(S.ach) .. " of " .. #ACH)
  for n = 1, 6 do
    local i = (UI.aw or 0) * 6 + n; local a = ACH[i]
    if a then
      local on = S.ach[i] == 1; local y = 30 + (n - 1) * 27
      rbox(gc, on and PAPER or PANEL2, 8, y, 302, 24)
      if on then coin(gc, 24, y + 12, 9) else col(gc, INK); gc:fillArc(15, y + 3, 18, 18, 0, 360) end
      font(gc, 10, true); text(gc, a[1], 42, y + 3, on and INK or SOFT); font(gc, 8); text(gc, a[2], 302, y + 5, on and { 90, 98, 120 } or SOFT, "r")
    end
  end
  foot(gc, "< >", "page " .. (UI.aw or 0) + 1 .. " of 5", "esc", "back"); font(gc, 8); text(gc, "each one: +2% income", 312, 196, SUN, "r")
end
function Scr.awards.key(k) if k == "right" or k == "down" then UI.aw = (UI.aw + 1) % 5 elseif k == "left" or k == "up" then UI.aw = (UI.aw - 1) % 5 elseif k == "esc" or k == "tab" or k == "enter" or k == "a" then go("city") end end

---------------------------------------------------------------- help, options, winning
local HELP = {
  { "Welcome, boss!", "Your lemonade stand is waiting. Pick a lot with left and right, then press enter to build or upgrade it.", "Press C to collect the money. Hire a manager with M and that place collects by itself.", "Levels 25, 50 and 100 give huge boosts, and the building grows." },
  { "Make money faster", "S: squeeze lemons. Stop the bar on yellow. Perfect streaks pay more and find rare recipes.", "O: answer orders. Ask for more, but do not push too far. Big orders are yours to drive.", "P: match your price to the weather. The right price is worth a lot." },
  { "Winning", "Sourpuss Inc. steals your customers. Run ads against them, then buy them out with R.", "Finish both goals on the city map (F) to move on. There are five cities, and it takes many hours.", "SAVE with ctrl + S before you close the game, or your progress is lost." },
}
Scr.help = {}
function Scr.help.enter() UI.hp = 1 end
function Scr.help.paint(gc)
  local h = HELP[UI.hp or 1]
  page(gc, h[1], (UI.hp or 1) .. " of 3")
  local y = 34
  for i = 2, 4 do
    font(gc, 10); local l = wrap(gc, h[i], 280)
    col(gc, SUN); gc:fillArc(8, y + 4, 8, 8, 0, 360)
    for n = 1, #l do text(gc, l[n], 24, y, PAPER); y = y + 16 end
    y = y + 5
  end
  foot(gc, "enter", (UI.hp or 1) < 3 and "next" or "play", "esc", "skip")
end
function Scr.help.key(k) if k == "left" then UI.hp = max(1, UI.hp - 1) elseif k == "esc" or k == "tab" then go("city") elseif k == "enter" or k == "right" then if UI.hp < 3 then UI.hp = UI.hp + 1 elseif k == "enter" then go("city") end end end

Scr.options = {}
local OPT = { "Graphics", "Copy my save", "Load a copied save", "Erase everything" }
function Scr.options.enter() UI.op = 1; UI.sure = nil; UI.note = "Save with ctrl + S before you close the game." end
function Scr.options.paint(gc)
  page(gc, "Options and save", "v1.2  " .. floor(UI.ms) .. " ms")
  for i = 1, 4 do
    local y = 32 + (i - 1) * 30; local on = i == UI.op
    rbox(gc, on and SUN or PANEL2, 8, y, 302, 26); font(gc, 10, true); text(gc, OPT[i], 18, y + 4, on and INK or PAPER)
    local v = i == 1 and (UI.auto and "Auto (" .. ({ [0] = "fast", "medium", "best" })[W3.detail] .. ")" or ({ [0] = "Fast", "Medium", "Best" })[W3.detail]) or i == 4 and UI.sure and "Press enter again" or ""
    text(gc, v, 300, y + 4, on and INK or SOFT, "r")
  end
  font(gc, 9); local l = wrap(gc, UI.note or "", 296); for i = 1, #l do text(gc, l[i], 159, 156 + (i - 1) * 15, SUN, "c") end
  foot(gc, "enter", "choose", "esc", "back")
end
local function fresh() W3.sel = 1; buildTown(); setLight(); W3.stale = true end
function Scr.options.key(k)
  if k == "up" then UI.op = (UI.op - 2) % 4 + 1; UI.sure = nil elseif k == "down" then UI.op = UI.op % 4 + 1; UI.sure = nil
  elseif k == "enter" then
    if UI.op == 1 then
      if UI.auto then UI.auto = false; W3.detail = 2 elseif W3.detail > 0 then W3.detail = W3.detail - 1 else UI.auto = true; W3.detail = 2; UI.slow, UI.paints = 0, 0 end
      W3.stale = true
    elseif UI.op == 2 then
      local ok = clipboard and pcall(clipboard.addText, saveText())
      UI.note = ok and "Copied. Open a newer version of the game and choose Load a copied save." or "Copying does not work on this calculator."
    elseif UI.op == 3 then
      local ok, t = pcall(function() return clipboard.getText() end)
      if ok and loadText(t) then fresh(); UI.note = "Loaded. Welcome back!" else UI.note = "There is no Calc Empire save on the clipboard." end
    elseif UI.sure then S = newState(); E.toasts = {}; E.cargo = nil; calcRate(); fresh(); go("title") else UI.sure = true end
  elseif k == "esc" or k == "tab" then go("menu") end
end

Scr.win = { step = function(dt) W3.want = W3.want + dt * 0.25; W3.yaw = W3.want; W3.stale = true end }
function Scr.win.paint(gc)
  drawCity(gc)
  for i = 1, 40 do local c = CARC[i % 4 + 1]; col(gc, c); gc:fillRect((i * 79 + floor(sin(S.play + i) * 12)) % 318, floor((i * 47 + S.play * 60) % 212), 4, 3) end
  rbox(gc, INK, 34, 42, 250, 116); rbox(gc, PAPER, 37, 45, 244, 110)
  font(gc, 16, true); text(gc, "Calc Emperor!", 159, 46, { 200, 130, 10 }, "c")
  font(gc, 10); text(gc, "All five cities run on your lemonade.", 159, 72, INK, "c")
  font(gc, 10, true); text(gc, "Time: " .. clockText(S.wonAt), 159, 92, INK, "c"); text(gc, "Earned: $" .. fmt(S.life), 159, 108, INK, "c"); text(gc, "Awards: " .. count(S.ach) .. " of 30", 159, 124, INK, "c")
  font(gc, 9); text(gc, "enter: keep playing", 159, 139, { 110, 118, 140 }, "c")
end
function Scr.win.key(k) if k == "enter" or k == "esc" then go("city") end end
---------------------------------------------------------------- deliveries: the road runs at you
local V = {}
local HZ, FZ, CAMH, NEARZ, PZ = 64, 205, 2.25, 3.0, 5.2
local SEG, NSEG = 3.2, 24
local LANE, HALF = 1.5, 2.45
Scr.drive = { live = true }
function Scr.drive.enter()
  V = { z = 0, len = 950, x = 0, lane = 0, v = 0, boost = 3, boostT = 0, brakeT = 0, cargo = 100, coins = 0, hit = 0, shake = 0, t = 0, cars = {}, gen = 34, go = 1.6, seed = random(1000) }
end
local function bend(i) if i < 14 then return 0 end; return (sin(i * 0.045 + V.seed) * 0.05 + sin(i * 0.017 + V.seed * 2) * 0.045) * min(1, (i - 14) / 20) end
local function rise(i) return (sin(i * 0.061 + V.seed) * 1.1 + sin(i * 0.027) * 1.5) * min(1, i / 30) end
local function advance(dt)
  if V.done then V.done = V.done + dt; return end
  if V.go > 0 then V.go = V.go - dt; return end
  V.t = V.t + dt
  V.boostT = max(0, V.boostT - dt); V.brakeT = max(0, V.brakeT - dt); V.hit = max(0, V.hit - dt); V.shake = max(0, V.shake - dt * 3)
  local top = (22 + V.z / V.len * 6) * (V.boostT > 0 and 1.55 or 1) * (V.brakeT > 0 and 0.55 or 1)
  V.v = V.v + (top - V.v) * min(1, dt * 3)
  V.z = V.z + V.v * dt
  local dx = V.lane * LANE - V.x
  V.x = V.x + dx * min(1, dt * 9); V.lean = dx
  -- traffic, always with a way through
  while V.gen < V.z + 85 and V.gen < V.len - 25 do
    local free = max(-1, min(1, (V.free or 0) + random(-1, 1))); V.free = free     -- never more than one lane away
    local hard = V.gen / V.len
    for l = -1, 1 do
      if l ~= free then
        if random() < 0.42 + hard * 0.3 then V.cars[#V.cars + 1] = { z = V.gen + random() * 2, l = l, v = 9.5, c = random(4), k = random() < 0.25 and 2 or 1 } end
      elseif random() < 0.7 then for n = 0, 2 do V.cars[#V.cars + 1] = { z = V.gen + n * 4 + 4, l = l, coin = true, v = 0 } end end
    end
    V.gen = V.gen + 32 - hard * 5
  end
  for i = #V.cars, 1, -1 do
    local c = V.cars[i]
    local was = c.z - (V.z + PZ)
    c.z = c.z + c.v * dt
    local d = c.z - V.z - PZ
    if d < 0.9 and was > -1.9 and not c.used and abs(c.l * LANE - V.x) < (c.coin and 0.95 or 0.85) then
      if c.coin then c.used = true; V.coins = V.coins + 1; UI.pops[#UI.pops + 1] = { t = "+1", x = 159 + floor(V.x * 20), y = 130, c = SUN, a = 0.3 }
      elseif V.hit <= 0 and d > -1.6 then V.cargo = max(20, V.cargo - 12); V.hit = 1.4; V.shake = 1; V.v = V.v * 0.4; c.used = true end
    end
    if d < -2.4 or c.used then table.remove(V.cars, i) end
  end
  if V.z >= V.len then V.done = 0; V.paid = delivered(V.cargo / 100, V.coins) end
end

function Scr.drive.step(dt)
  local left = min(dt, 0.3)
  while left > 0.001 do advance(min(left, 0.07)); left = left - 0.07 end
end

local function carShape(gc, x0, y0, k, k2, x1, y1, w, h, c, cab)          -- near end, far end
  local hw = floor(w * k / 2); local t = max(1, floor(h * k)); local hw2, t2 = floor(w * k2 / 2), floor(h * k2)
  local lift = max(1, floor(0.12 * k)); local lift2 = floor(0.12 * k2)
  gc:setColorRGB(shade({ 50, 52, 60 }, 0.8)); gc:fillPolygon({ x0 - hw - 1, y0 + 1, x0 + hw + 1, y0 + 1, x1 + hw2, y1, x1 - hw2, y1, x0 - hw - 1, y0 + 1 })
  local yb, yt, zb, zt = y0 - lift, y0 - lift - t, y1 - lift2, y1 - lift2 - t2
  if x1 - hw2 < x0 - hw then gc:setColorRGB(shade(c, 0.7)); gc:fillPolygon({ x0 - hw, yb, x0 - hw, yt, x1 - hw2, zt, x1 - hw2, zb, x0 - hw, yb }) end
  if x1 + hw2 > x0 + hw then gc:setColorRGB(shade(c, 0.76)); gc:fillPolygon({ x0 + hw, yb, x0 + hw, yt, x1 + hw2, zt, x1 + hw2, zb, x0 + hw, yb }) end
  gc:setColorRGB(shade(c, 1.12)); gc:fillPolygon({ x0 - hw, yt, x0 + hw, yt, x1 + hw2, zt, x1 - hw2, zt, x0 - hw, yt })
  gc:setColorRGB(shade(c, 0.95)); gc:fillRect(x0 - hw, yt, hw * 2, t)
  local wh = max(1, floor(0.2 * k)); gc:setColorRGB(26, 26, 32); gc:fillRect(x0 - hw + 1, y0 - wh, max(1, wh), wh); gc:fillRect(x0 + hw - wh - 1, y0 - wh, max(1, wh), wh)
  return hw, t, yt
end
local function at(d)                        -- point on the road d metres ahead: x of the middle, y, scale
  local f = (V.z % SEG)
  local n = (d + f) / SEG; local i = floor(n); local u = n - i
  local a, b = V.row[i], V.row[i + 1]
  if not a or not b then return end
  local k = FZ / d
  return a.wx + (b.wx - a.wx) * u, a.wy + (b.wy - a.wy) * u, k
end
local function house(gc, side, x, y, k, k2, x2, y2, n)
  local c = HOUSE[n % 6 + 1]; local w, h = 2.6, (1.8 + (n % 4) * (0.7 + S.city * 0.4))
  local xa, xb = floor(x), floor(x + side * w * k); local t = floor(h * k)
  if t < 3 then return end
  local xc = floor(x2); local t2 = floor(h * k2)
  -- the wall along the street, then the wall that faces us
  gc:setColorRGB(shade(c, 0.76)); gc:fillPolygon({ xa, y, xa, y - t, xc, y2 - t2, xc, y2, xa, y })
  gc:setColorRGB(shade(c, 0.98)); local l = min(xa, xb); gc:fillRect(l, y - t, abs(xb - xa), t)
  gc:setColorRGB(shade(ROOFS[n % 4 + 1], 1)); gc:fillRect(l - 1, y - t - max(1, floor(0.16 * k)), abs(xb - xa) + 2, max(1, floor(0.16 * k)))
  if t > 16 and W3.detail > 0 then
    local rows = min(4, floor(h / 0.9)); local ww = floor(w * k * 0.2)
    for r = 0, rows - 1 do for q = 0, 2 do
      local lit = LAMP and (r + q + n) % 3 > 0
      if lit then col(gc, LITG) else gc:setColorRGB(shade(GLASS, 1)) end
      gc:fillRect(l + floor(abs(xb - xa) * (0.12 + q * 0.3)), y - t + floor(t * (r + 0.25) / rows), max(1, ww), max(1, floor(t / rows * 0.5)))
    end end
  end
end
function Scr.drive.paint(gc)
  local L, T = W3.L, THEME[S.city]
  LR, LG, LB, LAMP = L.r, L.g, L.b, L.lamps
  local base = floor(V.z / SEG); local frac = V.z % SEG
  local sx = V.shake > 0 and random(-3, 3) or 0
  local cam = V.x * 0.72
  -- the shape of the road ahead
  local row = {}; V.row = row
  local y0 = rise(base) + (rise(base + 1) - rise(base)) * (frac / SEG) + CAMH
  local x, dx = 0, -bend(base) * (frac / SEG)
  local step = 1
  for i = 0, NSEG do
    local d = i * SEG - frac
    row[i] = { d = d, wx = x, wy = rise(base + i) - y0 }
    dx = dx + bend(base + i); x = x + dx
  end
  local function P(i)
    local r = row[i]; local d = max(NEARZ * 0.8, r.d); local k = FZ / d
    return 159 + (r.wx - cam) * k + sx, HZ - r.wy * k, k
  end
  local turn = V.z * 0.0006 + row[14].wx * -0.02
  drawSky(gc, HZ + 6, turn + 3); if W3.detail == 2 then drawHills(gc, HZ + 6, turn + 3) end
  gc:setColorRGB(shade(T.g, 0.9)); gc:fillRect(0, HZ + 7, 318, 212 - HZ)
  local things = {}
  for i = 1, #V.cars do local c = V.cars[i]; local d = c.z - V.z; if d > NEARZ and d < (NSEG - 3) * SEG then local n = floor((d + frac) / SEG); things[n] = things[n] or {}; local q = things[n]; q[#q + 1] = c end end
  local px, py, pk = P(NSEG)
  px, py = floor(px), floor(py)
  for i = NSEG - 1, 0, -1 do
    local x, y, k = P(i); x, y = floor(x), floor(y)
    local odd = floor((base + i) / 2) % 2 == 0      -- long stripes: short ones flicker at low frame rates
    if y > py and y > HZ - 30 and py < 212 then
      if i < 16 then gc:setColorRGB(shade(T.g, (floor((base + i) / 3) % 2 == 0) and 1 or 0.93)); gc:fillRect(0, py, 318, min(212, y) - py + 1) end
      local w, pw = floor(HALF * k), floor(HALF * pk)
      if i < 12 then local r, pr = floor(HALF * 1.12 * k), floor(HALF * 1.12 * pk); gc:setColorRGB(shade(odd and WHITE or RED, 0.95)); gc:fillPolygon({ x - r, y, x + r, y, px + pr, py, px - pr, py, x - r, y }) end
      gc:setColorRGB(shade(T.road, odd and 1 or 0.95)); gc:fillPolygon({ x - w, y, x + w, y, px + pw, py, px - pw, py, x - w, y })
      if odd and i < 12 then
        gc:setColorRGB(shade({ 240, 240, 230 }, 1))
        for l = -1, 1, 2 do local a, b = l * LANE / 2, 0.05; gc:fillPolygon({ floor(x + (a - b) * k), y, floor(x + (a + b) * k) + 1, y, floor(px + (a + b) * pk) + 1, py, floor(px + (a - b) * pk), py, floor(x + (a - b) * k), y }) end
      end
      if base + i == floor((V.len + PZ) / SEG) then for n = 0, 7 do gc:setColorRGB(shade(n % 2 == 0 and WHITE or DARK, 1)); gc:fillPolygon({ floor(x - w + w * n / 4), y, floor(x - w + w * (n + 1) / 4), y, floor(px - pw + pw * (n + 1) / 4), py, floor(px - pw + pw * n / 4), py, floor(x - w + w * n / 4), y }) end end
    end
    -- the roadside
    local s = base + i
    if s % 3 == 0 and i > 0 and i < 8 + W3.detail * 5 and k > 0 then
      for side = -1, 1, 2 do
        local n = (s * 7 + (side + 1) * 5) % 23
        local r = row[i]
        local ex = 159 + (r.wx + side * (HALF + 1.1 + (n % 3) * 0.5) - cam) * k + sx
        if n % 5 < 2 then
          local q = row[min(NSEG, i + 1)]; local k2 = FZ / max(1, q.d)
          if ex > -260 and ex < 578 then house(gc, side, 159 + (r.wx + side * (HALF + 1.3) - cam) * k + sx, y, k, k2, 159 + (q.wx + side * (HALF + 1.3) - cam) * k2 + sx, floor(HZ - q.wy * k2), s) end
        elseif ex > -60 and ex < 378 then
          out = {}; local R = max(1, floor(0.75 * k)); if R < 70 then tree(floor(ex), y - floor(1.25 * k), R, y, T.leaf, CITY[S.city].tree); drawOps(gc, out) end
        end
      end
    end
    local q = things[i]
    if q then
      table.sort(q, function(a, b) return a.z > b.z end)
      for n = 1, #q do
        local c = q[n]; local d = c.z - V.z
        local wx, wy, k = at(d)
        if wx then
          local X, Y = floor(159 + (wx + c.l * LANE - cam) * k + sx), floor(HZ - wy * k)
          if c.coin then out = {}; lemon(X, Y - floor(0.45 * k) - floor(abs(sin(S.play * 5 + c.z)) * 0.12 * k), max(1, floor(0.2 * k))); drawOps(gc, out)
          else
            local ln = c.k == 2 and 2.6 or 1.7
            local wx2, wy2, k2 = at(d + ln)
            if wx2 then
              local X2, Y2 = floor(159 + (wx2 + c.l * LANE - cam) * k2 + sx), floor(HZ - wy2 * k2)
              if c.k == 2 then
                local hw, t, yt = carShape(gc, X, Y, k, k2, X2, Y2, 1.15, 1.25, { 206, 210, 218 }); gc:setColorRGB(shade(CARC[c.c], 0.95)); gc:fillRect(X - floor(hw * 0.7), yt + floor(t * 0.25), floor(hw * 1.4), max(1, floor(t * 0.28)))
                gc:setColorRGB(LAMP and 255 or 200, 50, 44); gc:fillRect(X - hw, yt + floor(t * 0.8), max(1, floor(hw * 0.25)), max(1, floor(t * 0.1))); gc:fillRect(X + hw - max(1, floor(hw * 0.25)), yt + floor(t * 0.8), max(1, floor(hw * 0.25)), max(1, floor(t * 0.1)))
              else
                local hw, t, yt = carShape(gc, X, Y, k, k2, X2, Y2, 1.05, 0.42, CARC[c.c])
                -- cabin
                local u = floor((X2 - X) * 0.35); local cw = floor(hw * 0.8); local ct = max(1, floor(0.34 * k)); local yy = yt - floor((yt - (Y2 - 0.54 * k2)) * 0.3)
                gc:setColorRGB(shade(GLASS, 0.8)); gc:fillPolygon({ X + u - cw, yy, X + u + cw, yy, X + u + floor(cw * 0.8), yy - ct, X + u - floor(cw * 0.8), yy - ct, X + u - cw, yy })
                gc:setColorRGB(shade(CARC[c.c], 1.08)); gc:fillRect(X + u - floor(cw * 0.8), yy - ct - max(1, floor(ct * 0.15)), max(1, floor(cw * 1.6)), max(1, floor(ct * 0.25)))
                gc:setColorRGB(LAMP and 255 or 206, 48, 44); local lw = max(1, floor(hw * 0.28)); gc:fillRect(X - hw, yt + floor(t * 0.25), lw, max(1, floor(t * 0.3))); gc:fillRect(X + hw - lw, yt + floor(t * 0.25), lw, max(1, floor(t * 0.3)))
              end
            end
          end
        end
      end
    end
    px, py, pk = x, y, k
  end
  -- our truck
  if not (V.hit > 0 and floor(V.hit * 10) % 2 == 0) then
    local wx, wy, k = at(PZ); local wx2, wy2, k2 = at(PZ + 2.1)
    local X, Y = floor(159 + (wx + V.x - cam) * k + sx), floor(HZ - wy * k); local X2, Y2 = floor(159 + (wx2 + V.x + (V.lean or 0) * 0.35 - cam) * k2 + sx), floor(HZ - wy2 * k2)
    local hw, t, yt = carShape(gc, X, Y, k, k2, X2, Y2, 1.12, 0.98, GREEN)
    gc:setColorRGB(shade(WHITE, 1)); gc:fillRect(X - hw, yt, hw * 2, 4)
    gc:setColorRGB(shade({ 54, 128, 74 }, 1)); gc:fillRect(X - floor(hw * 0.8), yt + 7, floor(hw * 0.76), floor(t * 0.62)); gc:fillRect(X + floor(hw * 0.04), yt + 7, floor(hw * 0.76), floor(t * 0.62))
    out = {}; lemon(X, yt + floor(t * 0.45), 7); lemon(X + floor((X2 - X) * 0.4), yt - 7, 6); drawOps(gc, out)
    gc:setColorRGB(V.brakeT > 0 and 255 or 210, 50, 44); gc:fillRect(X - hw + 2, yt + t - 10, 6, 4); gc:fillRect(X + hw - 8, yt + t - 10, 6, 4)
    gc:setColorRGB(shade(STEEL, 0.9)); gc:fillRect(X - hw, yt + t - 5, hw * 2, 3)
    if V.boostT > 0 then gc:setColorRGB(255, 180, 60); for n = -1, 1, 2 do gc:fillPolygon({ X + n * 18 - 5, Y - 4, X + n * 18 + 5, Y - 4, X + n * 18, Y + 10 + random(0, 8), X + n * 18 - 5, Y - 4 }) end end
  end
  if S.w == 3 or S.w == 5 then gc:setColorRGB(200, 214, 234); for i = 1, 8 do local a, b = (i * 47 + floor(S.play * 9) * 29) % 318, (i * 61 + S.play * 400) % 212; gc:drawLine(floor(a), floor(b), floor(a + (a - 159) * 0.05), floor(b + 10)) end end
  -- instruments
  box(gc, INK, 0, 0, 318, 22)
  font(gc, 8, true); text(gc, "CARGO", 6, 4, SOFT); bar(gc, 44, 7, 60, 9, V.cargo / 100, V.cargo > 60 and OK or V.cargo > 30 and SUN or BAD, PANEL2)
  bar(gc, 114, 9, 116, 5, V.z / V.len, SUN, PANEL2); box(gc, PAPER, 112 + floor(116 * min(1, V.z / V.len)), 6, 4, 11)
  coin(gc, 246, 11, 6); font(gc, 9, true); text(gc, tostring(V.coins), 255, 3, PAPER)
  for i = 1, 3 do box(gc, i <= V.boost and { 255, 150, 50 } or PANEL2, 276 + i * 10, 6, 7, 11) end
  drawPops(gc)
  if V.go > 0 then
    rbox(gc, INK, 24, 30, 270, 44); font(gc, 12, true); text(gc, V.go > 0.5 and "Deliver $" .. fmt(E.cargo or 0) or "GO!", 159, 31, SUN, "c")
    font(gc, 9); text(gc, "< > change lane    up: turbo    down: brake", 159, 53, PAPER, "c")
  end
  if V.done then
    rbox(gc, INK, 54, 46, 210, 104); rbox(gc, PAPER, 57, 49, 204, 98)
    font(gc, 16, true); text(gc, V.cargo >= 100 and "Perfect delivery!" or "Delivered!", 159, 51, { 200, 130, 10 }, "c")
    font(gc, 10); text(gc, "Cargo " .. V.cargo .. "%     Lemons " .. V.coins, 159, 80, INK, "c")
    font(gc, 16, true); text(gc, "+$" .. fmt(V.paid), 159, 97, { 30, 140, 70 }, "c"); font(gc, 9); text(gc, "enter: back to the city", 159, 126, { 110, 118, 140 }, "c")
  end
end
function Scr.drive.key(k)
  if V.done then if V.done > 0.4 and (k == "enter" or k == "esc") then go("city") end return end
  if k == "left" then V.lane = max(-1, V.lane - 1) elseif k == "right" then V.lane = min(1, V.lane + 1)
  elseif (k == "up" or k == "enter") and V.boost > 0 and V.boostT <= 0 and V.go <= 0 then V.boost = V.boost - 1; V.boostT = 1.8
  elseif k == "down" then V.brakeT = 0.7
  elseif k == "4" then V.lane = max(-1, V.lane - 1) elseif k == "6" then V.lane = min(1, V.lane + 1)
  elseif k == "esc" then V.cargo = min(V.cargo, 40); V.done = 0; V.paid = delivered(V.cargo / 100, V.coins) end
end

---------------------------------------------------------------- calculator events
local last, marked = nil, 0
local function frame()
  local now = timer.getMilliSecCounter()
  local dt = last and (now - last) / 1000 or 0.05
  last = now
  if dt < 0 or dt > 5 then dt = 0.05 end    -- the calculator slept, or its counter wrapped round
  if cur ~= "title" then local left = dt; while left > 0 do tick(min(left, 0.25)); left = left - 0.25 end end
  local s = Scr[cur]
  if s.step then s.step(min(dt, 0.25)) end
  if cur == "city" or cur == "title" or cur == "win" then moveWorld(min(dt, 0.25))
  elseif W3.phase ~= floor(S.day * 48) or E.newWeather then E.newWeather = nil; setLight() end
  if cur == "title" then S.day = (S.day + dt / 60) % 1 end
  for i = #UI.pops, 1, -1 do local p = UI.pops[i]; p.a = p.a + dt * 1.1; if p.a > 1 then table.remove(UI.pops, i) end end
  local q = E.toasts; if q[1] then q[1].life = q[1].life - dt; if q[1].life <= 0 then table.remove(q, 1) end end
  marked = marked + dt
  if marked > 15 and cur ~= "title" then marked = 0; if document and document.markChanged then document.markChanged() end end
end
-- A calculator draws far slower than a computer. The clock is paced to the drawing time, and a new picture is
-- never requested while the last one is still waiting, or the requests pile up and the game stops responding.
local period, pending, asked, ticked, ERR, part = 0.1, false, 0, 0, nil, false
local function fail(e) if not ERR then ERR = tostring(e); LASTERR = ERR end end
local function redraw(x, y, w, h)
  pending, asked, part = true, timer.getMilliSecCounter(), x ~= nil
  if x then platform.window:invalidate(x, y, w, h) else platform.window:invalidate() end
end
local function startClock() timer.stop(); timer.start(period) end
local function beat()
  ticked = timer.getMilliSecCounter()
  local ok, e = pcall(frame); if not ok then fail(e) end
  local waited = ticked - asked
  if pending and waited >= 0 and waited < 1000 then return end
  if Scr[cur].region and not ERR then redraw(Scr[cur].region()) else redraw() end
end
local function press(k)
  if ERR then ERR = nil; redraw(); return end
  local ok, e = pcall(Scr[cur].key, k); if not ok then fail(e) end
  local idle = timer.getMilliSecCounter() - ticked
  if idle > 1500 or idle < 0 then startClock(); beat() end     -- the clock stopped: wake it
  redraw()
end
function on.timer()
  beat()
  local want
  if cur == "squeeze" then want = max(0.03, min(0.3, UI.sq * 0.0016 + 0.008)) else want = max(0.06, min(0.5, UI.ms * 0.0016 + 0.02)) end
  want = floor(want * 100 + 0.5) / 100
  if abs(want - period) > max(0.009, period * 0.2) then period = want; startClock() end
end
function on.construction()
  math.randomseed(timer.getMilliSecCounter() % 100000 + 7); random(); random()
  buildTown(); buildMovers(); setLight(); calcRate()
  if cursor and cursor.hide then pcall(cursor.hide) end
  if toolpalette and toolpalette.register then
    local function f(n) return function() if n == "view" then go("city"); UI.view = true else if cur ~= "drive" then go(n) end end; platform.window:invalidate() end end
    pcall(function() toolpalette.register({ { "Calc Empire", { "Squeeze lemons", f("squeeze") }, { "Order board", f("orders") }, { "Set prices", f("price") }, { "Rival company", f("rival") }, { "City map", f("map") }, { "Awards", f("awards") }, { "Free camera", f("view") }, { "Options and save", f("options") }, { "How to play", f("help") } } }) end)
  end
  go("title")
  startClock()
end
function on.resize() platform.window:invalidate() end
function on.getFocus() if cursor and cursor.hide then pcall(cursor.hide) end end
function on.save() return saveText() end
function on.restore(t)
  if loadText(t) then buildTown(); setLight() end
end
function on.destroy() timer.stop() end
function on.arrowKey(k) press(k) end
function on.enterKey() press("enter") end
function on.returnKey() press("enter") end
function on.mouseDown() press("enter") end
function on.escapeKey() press("esc") end
function on.tabKey() press("tab") end
function on.backspaceKey() press("esc") end
function on.charIn(c) press(c == " " and "space" or c:lower()) end
function on.paint(gc, x, y, w, h)
  local t0 = timer.getMilliSecCounter()
  pending = false
  -- a repaint of just the squeeze meter; anything bigger gets the whole screen
  local small = not ERR and cur == "squeeze" and h and y >= 150 and h <= 45
  local ok, e = pcall(small and meter or Scr[cur].paint, gc); if not ok then fail(e) end
  local ms = timer.getMilliSecCounter() - t0
  if ms >= 0 and ms < 5000 then
    if part then UI.sq = UI.sq * 0.8 + ms * 0.2 elseif not small then UI.ms = UI.ms * 0.7 + ms * 0.3 end
  end
  part = false
  if ERR then                               -- show what went wrong instead of silently stopping
    gc:setColorRGB(150, 30, 30); gc:fillRect(4, 40, 310, 130)
    gc:setColorRGB(255, 255, 255); gc:setFont("sansserif", "b", 10); gc:drawString("Something broke. Send a photo of this.", 10, 44, "top")
    gc:setFont("sansserif", "r", 9)
    for i = 0, 5 do gc:drawString(ERR:sub(i * 44 + 1, i * 44 + 44), 10, 66 + i * 14, "top") end
    gc:drawString("Press any key to carry on.", 10, 152, "top")
  end
  -- drop detail when this calculator cannot keep up
  if UI.auto and W3.detail > 0 and (cur == "city" or cur == "drive" or cur == "title") then
    UI.slow = UI.slow + max(0, ms); UI.paints = UI.paints + 1
    if UI.paints >= 6 then
      if UI.slow / UI.paints > (cur == "drive" and 65 or 80) then W3.detail = W3.detail - 1; W3.stale = true end
      UI.slow, UI.paints = 0, 0
    end
  end
end
