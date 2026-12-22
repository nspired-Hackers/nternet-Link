-- ===========================================================================
-- Arcade: Pong, Tic Tac Toe, Connect 4 and Battleship. Play the calculator, or a
-- friend over Wi-Fi with a 4 letter match code (needs firmware cap "bus").
--   wire (bus channel g.<code>):  j = guest is here   s<game> = host starts
--   m<data> = a move   q = left the match   r = rematch
-- ===========================================================================
do
local T = {
  bg = { 7, 5, 26 }, card = { 24, 20, 60 }, card2 = { 44, 36, 100 }, line = { 80, 70, 150 },
  text = { 255, 255, 255 }, muted = { 200, 200, 255 }, faint = { 150, 150, 210 },
  accent = { 255, 61, 203 }, accentText = { 255, 255, 255 }, ok = { 60, 240, 140 }, warn = { 255, 233, 74 }, err = { 255, 90, 90 },
  headBg = { 7, 5, 26 }, headText = { 255, 61, 203 }, headFaint = { 150, 150, 210 }, font = "sansserif",
}
local CYAN, YEL, WHITE = { 35, 230, 255 }, { 255, 233, 74 }, { 255, 255, 255 }
local A = { game = nil, mode = nil, me = 1, code = nil, state = "lobby", lst = { sel = 1, top = 0 }, lastJ = 0, msg = "", wins = 0, losses = 0 }
local GAMES, ORDER = {}, { "pong", "ttt", "c4", "ship" }
local rnd = math.random

local function chan() return "g." .. A.code end
local function tell(data, fast)
  if A.mode ~= "net" then return end
  local text = "BUS SEND " .. chan() .. "\t" .. data
  if fast then Kit.post(text) else Kit.send(text) end
end
local function finish(won, draw)
  if A.over then return end
  A.over = true
  if draw then A.msg = "Draw!"
  elseif won then A.msg = "You win!"; A.wins = A.wins + 1
  else A.msg = "You lose"; A.losses = A.losses + 1 end
  Kit.save("arc_w", A.wins); Kit.save("arc_l", A.losses)
end
local function startGame(id, mode, me)
  A.game, A.mode, A.me, A.state, A.over, A.msg = GAMES[id], mode, me, "play", false, ""
  A.t0 = Kit.now()
  A.game.start()
  Kit.redraw()
end
local function leave(silent)
  if A.mode == "net" or A.state == "host" or A.state == "join" then
    if not silent and A.code then tell("q"); if A.mode ~= "net" then Kit.send("BUS SEND " .. chan() .. "\tq") end end
    if A.code then Kit.send("BUS LEAVE " .. chan()) end
  end
  A.game, A.mode, A.code, A.state, A.over = nil, nil, nil, "lobby", false
  Kit.redraw()
end

-- ---------------------------------------------------------------------------
-- Pong: each side decides its own paddle hits, so lag never makes you miss
-- ---------------------------------------------------------------------------
do
  local P = { name = "Pong", fast = true }
  local FW, FH, PH, PW = 300, 150, 30, 5
  local b, pad, score, lastSend, lastY
  local function serve(dir)
    local a = (rnd() - 0.5) * 1.0
    b = { x = FW / 2, y = FH / 2, vx = dir * 150 * math.cos(a), vy = 150 * math.sin(a), wait = 700 }
  end
  local function ballMsg() return string.format("mb%d,%d,%d,%d,%d,%d", b.x, b.y, b.vx, b.vy, score[1], score[2]) end
  function P.start() pad = { FH / 2, FH / 2 }; score = { 0, 0 }; lastSend, lastY = 0, -1; serve(A.me == 1 and 1 or -1); if A.mode == "net" and A.me == 1 then tell(ballMsg()) end end
  local function movePad(d) pad[A.me] = Kit.clamp(pad[A.me] + d, PH / 2, FH - PH / 2) end
  function P.up() movePad(-14) end
  function P.down() movePad(14) end
  function P.mouseMove(x, y) pad[A.me] = Kit.clamp((y - 44) * FH / 150, PH / 2, FH - PH / 2); Kit.redraw() end
  function P.tick(dt)
    if A.over then return end
    local me, op = A.me, 3 - A.me
    if A.mode == "cpu" then                                   -- the calculator plays the other paddle
      local target = (b.vx > 0) == (op == 2) and b.y or FH / 2
      local d = Kit.clamp(target - pad[op], -95 * dt, 95 * dt)
      pad[op] = Kit.clamp(pad[op] + d, PH / 2, FH - PH / 2)
    end
    if b.wait > 0 then b.wait = b.wait - dt * 1000 return end
    b.x, b.y = b.x + b.vx * dt, b.y + b.vy * dt
    if b.y < 3 then b.y = 3; b.vy = math.abs(b.vy) elseif b.y > FH - 3 then b.y = FH - 3; b.vy = -math.abs(b.vy) end
    for side = 1, 2 do
      local mine = (side == me) or A.mode == "cpu"
      local edge = side == 1 and (12 + PW) or (FW - 12 - PW)
      local toward = (side == 1 and b.vx < 0) or (side == 2 and b.vx > 0)
      if toward and ((side == 1 and b.x <= edge) or (side == 2 and b.x >= edge)) then
        if not mine then b.x = edge; b.frozen = true          -- wait for the other calculator to say what happened
        elseif math.abs(b.y - pad[side]) <= PH / 2 + 4 then
          local sp = math.min(330, math.sqrt(b.vx * b.vx + b.vy * b.vy) * 1.06)
          local ang = (b.y - pad[side]) / (PH / 2) * 0.9
          b.vx = (side == 1 and 1 or -1) * sp * math.cos(ang); b.vy = sp * math.sin(ang); b.x = edge
          tell(ballMsg())
        elseif (side == 1 and b.x < -6) or (side == 2 and b.x > FW + 6) then
          score[3 - side] = score[3 - side] + 1
          if score[3 - side] >= 7 then finish(3 - side == me) end
          serve(side == 1 and -1 or 1)
          tell(ballMsg())
        end
      end
    end
    if A.mode == "net" and Kit.now() - lastSend > 150 and math.abs(pad[me] - lastY) > 1 then
      lastSend, lastY = Kit.now(), pad[me]; tell(string.format("mp%d", pad[me]), true)
    end
  end
  function P.onMsg(d)
    if d:sub(1, 1) == "p" then pad[3 - A.me] = tonumber(d:sub(2)) or pad[3 - A.me]
    elseif d:sub(1, 1) == "b" then
      local x, y, vx, vy, s1, s2 = d:match("^b(-?%d+),(-?%d+),(-?%d+),(-?%d+),(%d+),(%d+)$")
      if x then
        b = { x = tonumber(x), y = tonumber(y), vx = tonumber(vx), vy = tonumber(vy), wait = 0 }
        if tonumber(s1) + tonumber(s2) > score[1] + score[2] then b.wait = 600 end
        score = { tonumber(s1), tonumber(s2) }
        if score[1] >= 7 or score[2] >= 7 then finish(score[A.me] >= 7) end
      end
    end
  end
  function P.paint(gc, x0, y0)
    local sx = 1
    Kit.rgb(gc, CYAN); gc:drawRect(x0, y0, FW, FH)
    for y = 0, FH - 6, 12 do gc:fillRect(x0 + FW / 2 - 1, y0 + y + 2, 2, 6) end
    Kit.textC(gc, tostring(score[1]), x0 + FW * 0.3, y0 + 6, YEL, 24, "b")
    Kit.textC(gc, tostring(score[2]), x0 + FW * 0.7, y0 + 6, YEL, 24, "b")
    Kit.rgb(gc, WHITE)
    gc:fillRect(x0 + 12, y0 + pad[1] - PH / 2, PW, PH); gc:fillRect(x0 + FW - 12 - PW, y0 + pad[2] - PH / 2, PW, PH)
    if b.wait <= 0 or math.floor(Kit.now() / 150) % 2 == 0 then gc:fillRect(x0 + b.x - 3, y0 + b.y - 3, 6, 6) end
    Kit.text(gc, A.me == 1 and "YOU" or "THEM", x0 + 4, y0 + FH + 2, CYAN, 7, "b")
    Kit.textR(gc, A.me == 2 and "YOU" or (A.mode == "cpu" and "CALCULATOR" or "THEM"), x0 + FW - 4, y0 + FH + 2, CYAN, 7, "b")
    Kit.textC(gc, "up / down or touchpad   first to 7", x0 + FW / 2, y0 + FH + 2, T.faint, 7)
  end
  GAMES.pong = P
end

-- ---------------------------------------------------------------------------
-- shared for the turn based games
-- ---------------------------------------------------------------------------
local turn, cur
local function myTurn() return turn == A.me and not A.over end
local function turnLine(gc, y)
  local s = A.over and "" or (turn == A.me and "Your turn" or (A.mode == "cpu" and "Calculator is thinking..." or "Waiting for the other player..."))
  Kit.textC(gc, s, Kit.W / 2, y, turn == A.me and YEL or T.faint, 9, "b")
end

-- Tic Tac Toe
do
  local G = { name = "Tic Tac Toe" }
  local bd, cpuAt
  local LINES = { { 1, 2, 3 }, { 4, 5, 6 }, { 7, 8, 9 }, { 1, 4, 7 }, { 2, 5, 8 }, { 3, 6, 9 }, { 1, 5, 9 }, { 3, 5, 7 } }
  local function winner()
    for _, l in ipairs(LINES) do if bd[l[1]] ~= 0 and bd[l[1]] == bd[l[2]] and bd[l[2]] == bd[l[3]] then return bd[l[1]], l end end
    for i = 1, 9 do if bd[i] == 0 then return nil end end
    return 0
  end
  local function place(i, who)
    bd[i] = who; turn = 3 - who
    local w = winner()
    if w then finish(w == A.me, w == 0) end
  end
  local function cpuMove()
    local me = 3 - A.me
    for _, who in ipairs({ me, A.me }) do                     -- win, else block
      for _, l in ipairs(LINES) do
        local n, empty = 0, nil
        for _, i in ipairs(l) do if bd[i] == who then n = n + 1 elseif bd[i] == 0 then empty = i end end
        if n == 2 and empty then return empty end
      end
    end
    if bd[5] == 0 then return 5 end
    local free = {}
    for i = 1, 9 do if bd[i] == 0 then free[#free + 1] = i end end
    return free[rnd(#free)]
  end
  function G.start() bd = { 0, 0, 0, 0, 0, 0, 0, 0, 0 }; turn, cur, cpuAt = 1, 5, nil end
  function G.left() if cur % 3 ~= 1 then cur = cur - 1 end end
  function G.right() if cur % 3 ~= 0 then cur = cur + 1 end end
  function G.up() if cur > 3 then cur = cur - 3 end end
  function G.down() if cur < 7 then cur = cur + 3 end end
  function G.enter() if myTurn() and bd[cur] == 0 then place(cur, A.me); tell("m" .. cur) end end
  function G.onMsg(d) local i = tonumber(d); if i and bd[i] == 0 and turn ~= A.me then place(i, 3 - A.me) end end
  function G.tick()
    if A.mode == "cpu" and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 600)
      if Kit.now() > cpuAt then cpuAt = nil; place(cpuMove(), 3 - A.me) end
    end
  end
  function G.paint(gc, x0, y0)
    local s, ox, oy = 44, Kit.W / 2 - 66, y0 + 2
    local _, wl = winner()
    for i = 1, 9 do
      local cx, cy = ox + ((i - 1) % 3) * s, oy + math.floor((i - 1) / 3) * s
      Kit.rgb(gc, T.card); Kit.rrect(gc, cx + 1, cy + 1, s - 3, s - 3, 5)
      if i == cur and not A.over then Kit.rgb(gc, YEL); Kit.rframe(gc, cx + 1, cy + 1, s - 3, s - 3, 5) end
      local hot = wl and (wl[1] == i or wl[2] == i or wl[3] == i)
      if bd[i] == 1 then
        Kit.rgb(gc, hot and YEL or T.accent); gc:setPen("medium", "smooth")
        gc:drawLine(cx + 10, cy + 10, cx + s - 12, cy + s - 12); gc:drawLine(cx + s - 12, cy + 10, cx + 10, cy + s - 12); gc:setPen("thin", "smooth")
      elseif bd[i] == 2 then
        Kit.rgb(gc, hot and YEL or CYAN); gc:setPen("medium", "smooth"); gc:drawArc(cx + 9, cy + 9, s - 20, s - 20, 0, 360); gc:setPen("thin", "smooth")
      end
    end
    Kit.text(gc, "You are " .. (A.me == 1 and "X" or "O"), 8, oy + 4, A.me == 1 and T.accent or CYAN, 9, "b")
    turnLine(gc, oy + 3 * s + 3)
  end
  GAMES.ttt = G
end

-- Connect 4
do
  local G = { name = "Connect 4" }
  local bd, cpuAt, win
  local function at(c, r) return (c < 1 or c > 7 or r < 1 or r > 6) and -1 or bd[(r - 1) * 7 + c] end
  local function drop(c, who, test)
    for r = 6, 1, -1 do
      if at(c, r) == 0 then if not test then bd[(r - 1) * 7 + c] = who end return r end
    end
  end
  local function wins(c, r, who)
    for _, d in ipairs({ { 1, 0 }, { 0, 1 }, { 1, 1 }, { 1, -1 } }) do
      local n, cells = 1, { { c, r } }
      for sgn = -1, 1, 2 do
        local x, y = c + d[1] * sgn, r + d[2] * sgn
        while at(x, y) == who do n = n + 1; cells[#cells + 1] = { x, y }; x, y = x + d[1] * sgn, y + d[2] * sgn end
      end
      if n >= 4 then return cells end
    end
  end
  local function play(c, who)
    local r = drop(c, who)
    if not r then return false end
    turn = 3 - who
    win = wins(c, r, who)
    if win then finish(who == A.me)
    else
      local full = true
      for i = 1, 7 do if at(i, 1) == 0 then full = false end end
      if full then finish(false, true) end
    end
    return true
  end
  local function cpuMove()
    local me = 3 - A.me
    for _, who in ipairs({ me, A.me }) do
      for c = 1, 7 do
        local r = drop(c, who, true)
        if r then bd[(r - 1) * 7 + c] = who; local w = wins(c, r, who); bd[(r - 1) * 7 + c] = 0; if w then return c end end
      end
    end
    local pref = { 4, 3, 5, 2, 6, 1, 7 }
    local ok = {}
    for _, c in ipairs(pref) do if drop(c, me, true) then ok[#ok + 1] = c end end
    return ok[math.min(#ok, rnd(3))]
  end
  function G.start() bd = {}; for i = 1, 42 do bd[i] = 0 end; turn, cur, cpuAt, win = 1, 4, nil, nil end
  function G.left() cur = math.max(1, cur - 1) end
  function G.right() cur = math.min(7, cur + 1) end
  function G.enter() if myTurn() and play(cur, A.me) then tell("m" .. cur) end end
  function G.down() G.enter() end
  function G.onMsg(d) local c = tonumber(d); if c and turn ~= A.me then play(c, 3 - A.me) end end
  function G.tick()
    if A.mode == "cpu" and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 600)
      if Kit.now() > cpuAt then cpuAt = nil; play(cpuMove(), 3 - A.me) end
    end
  end
  function G.paint(gc, x0, y0)
    local s, ox, oy = 21, Kit.W / 2 - 74, y0 + 14
    if myTurn() then Kit.rgb(gc, A.me == 1 and T.accent or YEL); gc:fillArc(ox + (cur - 1) * s + 3, oy - 14, s - 7, s - 7, 0, 360) end
    Kit.rgb(gc, { 30, 60, 200 }); Kit.rrect(gc, ox - 3, oy - 1, 7 * s + 5, 6 * s + 3, 6)
    for r = 1, 6 do for c = 1, 7 do
      local v = at(c, r)
      local hot = false
      if win then for _, w in ipairs(win) do if w[1] == c and w[2] == r then hot = true end end end
      Kit.rgb(gc, v == 0 and T.bg or (v == 1 and T.accent or YEL))
      gc:fillArc(ox + (c - 1) * s + 2, oy + (r - 1) * s + 2, s - 5, s - 5, 0, 360)
      if hot then Kit.rgb(gc, WHITE); gc:fillArc(ox + (c - 1) * s + 7, oy + (r - 1) * s + 7, s - 15, s - 15, 0, 360) end
    end end
    Kit.text(gc, "You", 8, oy + 4, A.me == 1 and T.accent or YEL, 9, "b")
    Kit.text(gc, "left / right, enter", 8, oy + 18, T.faint, 7)
    turnLine(gc, oy + 6 * s + 5)
  end
  GAMES.c4 = G
end

-- Battleship
do
  local G = { name = "Battleship" }
  local N, SHIPS = 8, { 4, 3, 3, 2 }
  local mine, shots, theirs, ready, oppReady, left, cpuAt, cpuBoard, cpuLeft, last
  local function placeFleet()
    local g = {}
    for i = 1, N * N do g[i] = 0 end
    for id, len in ipairs(SHIPS) do
      local done = false
      while not done do
        local horiz, c, r = rnd(2) == 1, rnd(N), rnd(N)
        local ok = true
        for k = 0, len - 1 do
          local x, y = c + (horiz and k or 0), r + (horiz and 0 or k)
          if x > N or y > N or g[(y - 1) * N + x] ~= 0 then ok = false end
        end
        if ok then for k = 0, len - 1 do g[(r + (horiz and 0 or k) - 1) * N + c + (horiz and k or 0)] = id end; done = true end
      end
    end
    return g
  end
  local function hitOn(g, i, hits)      -- returns 0 miss, 1 hit, 2 sunk
    local id = g[i]
    if id == 0 then return 0 end
    hits[i] = true
    for k = 1, N * N do if g[k] == id and not hits[k] then return 1 end end
    return 2
  end
  local function mark(i, res)
    theirs[i] = res
    if res == 2 then left = left - 1 end
    last = res == 0 and "Miss" or (res == 1 and "Hit!" or "Sunk!")
    if left == 0 then finish(true) end
    turn = (res == 0) and (3 - A.me) or A.me
  end
  local function incoming(i)
    local res = hitOn(mine, i, shots)
    if res == 0 then shots[i] = true end
    local alive = false
    for k = 1, N * N do if mine[k] ~= 0 and not shots[k] then alive = true end end
    if not alive then finish(false) end
    turn = (res == 0) and A.me or (3 - A.me)
    return res
  end
  function G.start()
    mine, shots, theirs, ready, oppReady, left, last = placeFleet(), {}, {}, false, A.mode == "cpu", #SHIPS, nil
    cpuBoard, cpuLeft = placeFleet(), {}
    turn, cur = 1, 1
  end
  function G.left() if (cur - 1) % N > 0 then cur = cur - 1 end end
  function G.right() if (cur - 1) % N < N - 1 then cur = cur + 1 end end
  function G.up() if cur > N then cur = cur - N end end
  function G.down() if cur <= N * (N - 1) then cur = cur + N end end
  function G.charIn(ch) if not ready and (ch == "r" or ch == "R") then mine = placeFleet() end end
  function G.enter()
    if not ready then ready = true; tell("mk") return end
    if not (oppReady and myTurn()) or theirs[cur] then return end
    if A.mode == "cpu" then mark(cur, hitOn(cpuBoard, cur, cpuLeft))
    else tell("mf" .. cur); turn = 0 end                     -- wait for the answer
  end
  function G.onMsg(d)
    local k = d:sub(1, 1)
    if k == "k" then oppReady = true
    elseif k == "f" then local i = tonumber(d:sub(2)); if i then tell("mh" .. i .. "," .. incoming(i)) end
    elseif k == "h" then local i, res = d:match("^h(%d+),(%d)$"); if i then mark(tonumber(i), tonumber(res)) end end
  end
  function G.tick()
    if A.mode == "cpu" and ready and turn ~= A.me and not A.over then
      cpuAt = cpuAt or (Kit.now() + 700)
      if Kit.now() > cpuAt then
        cpuAt = nil
        local free = {}
        for i = 1, N * N do if not shots[i] then free[#free + 1] = i end end
        incoming(free[rnd(#free)])
      end
    end
  end
  local function grid(gc, ox, oy, s, own)
    for i = 1, N * N do
      local cx, cy = ox + ((i - 1) % N) * s, oy + math.floor((i - 1) / N) * s
      local c = T.card
      if own then
        if mine[i] ~= 0 then c = shots[i] and T.err or { 120, 130, 170 } elseif shots[i] then c = T.card2 end
      else
        if theirs[i] == 0 then c = T.card2 elseif theirs[i] then c = theirs[i] == 2 and YEL or T.accent end
      end
      Kit.rgb(gc, c); gc:fillRect(cx, cy, s - 1, s - 1)
      if not own and theirs[i] == 0 then Kit.rgb(gc, WHITE); gc:fillRect(cx + s / 2 - 2, cy + s / 2 - 2, 3, 3) end
      if not own and i == cur and ready and not A.over then Kit.rgb(gc, WHITE); gc:drawRect(cx, cy, s - 2, s - 2) end
      if own and shots[i] and mine[i] == 0 then Kit.rgb(gc, WHITE); gc:fillRect(cx + s / 2 - 1, cy + s / 2 - 1, 2, 2) end
    end
  end
  function G.paint(gc, x0, y0)
    Kit.text(gc, "YOUR FLEET", 10, y0, CYAN, 7, "b"); grid(gc, 10, y0 + 12, 13, true)
    Kit.text(gc, "THEIR WATERS", 136, y0, T.accent, 7, "b"); grid(gc, 136, y0 + 12, 19, false)
    local y = y0 + 122
    if not ready then
      Kit.text(gc, "r: shuffle ships", 10, y, T.muted, 8); Kit.text(gc, "enter: ready", 10, y + 12, YEL, 8, "b")
    elseif not oppReady then Kit.text(gc, "Waiting for them...", 10, y, T.faint, 8)
    else
      Kit.text(gc, last or "", 10, y, YEL, 9, "b")
      Kit.text(gc, A.over and "" or (turn == A.me and "Your shot" or "Their shot"), 10, y + 13, turn == A.me and YEL or T.faint, 8, "b")
      Kit.text(gc, left .. " ships left", 10, y + 25, T.faint, 7)
    end
  end
  GAMES.ship = G
end

-- ---------------------------------------------------------------------------
-- lobby + page
-- ---------------------------------------------------------------------------
local Play = { id = "play", name = "Play" }
local function lobbyRows()
  local rows = {}
  for _, id in ipairs(ORDER) do
    rows[#rows + 1] = { kind = "head", text = GAMES[id].name:upper() }
    rows[#rows + 1] = { kind = "act", act = "cpu", game = id, text = "Play the calculator" }
    rows[#rows + 1] = { kind = "act", act = "host", game = id, text = "Host an online match" }
  end
  rows[#rows + 1] = { kind = "head", text = "JOIN A FRIEND" }
  rows[#rows + 1] = { kind = "act", act = "join", text = "Enter a match code...", right = A.wins .. " won  " .. A.losses .. " lost", rightColor = YEL }
  return rows
end
local function hostMatch(id)
  if not Kit.has("bus") then Kit.toast("Online play needs newer nternet-Link firmware", "err") return end
  local L = "ABCDEFGHJKLMNPQRSTUVWXYZ"
  A.code = ""
  for _ = 1, 4 do local k = rnd(#L); A.code = A.code .. L:sub(k, k) end
  A.state, A.hostGame = "host", id
  Kit.send("BUS JOIN " .. chan(), function(kind, data) if kind == "error" then Kit.toast(tostring(data), "err"); leave(true) end end)
end
local function joinMatch(code)
  code = code:upper():gsub("[^A-Z]", "")
  if #code ~= 4 then Kit.toast("Codes are 4 letters", "err") return end
  if not Kit.has("bus") then Kit.toast("Online play needs newer nternet-Link firmware", "err") return end
  A.code, A.state, A.lastJ = code, "join", 0
  Kit.send("BUS JOIN " .. chan(), function(kind, data) if kind == "error" then Kit.toast(tostring(data), "err"); leave(true) end end)
end
function Play.paint(gc)
  local W = Kit.W
  if A.state == "lobby" then Kit.list(gc, lobbyRows(), A.lst) return end
  if A.state == "host" or A.state == "join" then
    Kit.textC(gc, A.state == "host" and GAMES[A.hostGame].name or "Joining", W / 2, 44, CYAN, 11, "b")
    Kit.textC(gc, A.state == "host" and "Tell your friend this code" or "Looking for the host of", W / 2, 66, T.muted, 9)
    Kit.textC(gc, A.code, W / 2, 84, YEL, 24, "b")
    Kit.textC(gc, "Waiting" .. string.rep(".", math.floor(Kit.now() / 400) % 4), W / 2, 124, T.faint, 9)
    Kit.textC(gc, "esc: cancel", W / 2, 150, T.faint, 7)
    return
  end
  A.game.paint(gc, 9, Kit.HEADER + 4)
  if A.over then
    Kit.rgb(gc, T.bg); Kit.rrect(gc, W / 2 - 92, 76, 184, 56, 8)
    Kit.rgb(gc, T.accent); Kit.rframe(gc, W / 2 - 92, 76, 184, 56, 8)
    Kit.textC(gc, A.msg, W / 2, 82, YEL, 16, "b")
    Kit.textC(gc, "enter: play again     esc: lobby", W / 2, 112, T.muted, 8)
  end
end
local function fwd(name)
  return function(...)
    if A.state == "lobby" then
      if name == "up" then Kit.moveSel(lobbyRows(), A.lst, -1) elseif name == "down" then Kit.moveSel(lobbyRows(), A.lst, 1) end
      return
    end
    if A.state == "play" and not A.over and A.game[name] then A.game[name](...) end
  end
end
for _, n in ipairs({ "up", "down", "left", "right", "charIn", "mouseMove" }) do Play[n] = fwd(n) end
function Play.enter()
  if A.state == "lobby" then
    local r = lobbyRows()[A.lst.sel]
    if not r then return end
    if r.act == "cpu" then startGame(r.game, "cpu", 1)
    elseif r.act == "host" then hostMatch(r.game)
    elseif r.act == "join" then Kit.prompt("Match code", "Type the 4 letter code from your friend", "", false, joinMatch) end
  elseif A.state == "play" then
    if A.over then
      if A.mode == "net" then tell("r") end
      local id
      for k, g in pairs(GAMES) do if g == A.game then id = k end end
      startGame(id, A.mode, A.me)
    elseif A.game.enter then A.game.enter() end
  end
end
function Play.back()
  if A.state == "lobby" then return false end
  leave(); return true
end

local App = { id = "arcade", name = "Arcade", blurb = "Play friends", theme = T, pages = { Play }, noStatus = true }
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, CYAN); gc:drawRect(x, y, w - 4, h)
  Kit.rgb(gc, WHITE); gc:fillRect(x + 5, y + 6, 3, 12); gc:fillRect(x + w - 12, y + 16, 3, 12); gc:fillRect(x + 44, y + 14, 4, 4)
end
function App.open()
  A.wins, A.losses = tonumber(Kit.load("arc_w", 0)) or 0, tonumber(Kit.load("arc_l", 0)) or 0
  math.randomseed(Kit.now())
end
function App.close() if A.state ~= "lobby" then leave() end end
function App.animating() return A.state ~= "lobby" and (A.state ~= "play" or A.game.fast or A.mode == "cpu") end
local lastT
function App.tick(t)
  local dt = math.min(0.2, (t - (lastT or t)) / 1000); lastT = t
  if A.state == "join" and t - A.lastJ > 2000 then A.lastJ = t; Kit.send("BUS SEND " .. chan() .. "\tj") end
  if A.state == "play" and A.game.tick then A.game.tick(dt) end
end
function App.onEvent(text)
  local ch, _, body = text:match("^BUS ([^\t]*)\t([^\t]*)\t(.*)$")
  if not ch or not A.code or ch ~= chan() then return end
  local k, d = body:sub(1, 1), body:sub(2)
  if k == "j" and A.state == "host" then
    Kit.send("BUS SEND " .. chan() .. "\ts" .. A.hostGame); startGame(A.hostGame, "net", 1)
  elseif k == "j" and A.state == "play" and A.mode == "net" and A.me == 1 and A.hostGame and Kit.now() - A.t0 > 3000 then   -- still asking: they missed the start, so start over together
    Kit.send("BUS SEND " .. chan() .. "\ts" .. A.hostGame); startGame(A.hostGame, "net", 1)
  elseif k == "s" and A.state == "join" and GAMES[d] then startGame(d, "net", 2)
  elseif k == "m" and A.state == "play" and A.mode == "net" then A.game.onMsg(d)
  elseif k == "r" and A.state == "play" and A.over then
    local id
    for kk, g in pairs(GAMES) do if g == A.game then id = kk end end
    startGame(id, "net", A.me)
  elseif k == "q" and A.state == "play" then Kit.toast("The other player left"); leave(true) end
  Kit.redraw()
end
App.menu = { { "Back to the lobby", function() if A.state ~= "lobby" then leave() end end } }
Kit.register(App)
end
