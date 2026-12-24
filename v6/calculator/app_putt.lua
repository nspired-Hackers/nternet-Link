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
