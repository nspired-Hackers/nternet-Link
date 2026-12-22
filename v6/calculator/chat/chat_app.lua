-- ===========================================================================
-- nternet-Link V5 app: Chat, Wi-Fi, AI and Help pages (needs NLink above it)
-- Look and feel follows the V4 "mini Claude" GUI; Wi-Fi flow follows V3.
--   tab / shift+tab ... switch page        menu ... pages + actions
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- Look
-- ---------------------------------------------------------------------------
-- The calculator app and the board firmware are released as a pair with the same
-- number. Keep this equal to NLINK_FW_VERSION in firmware/nlink_v5/nlink_config.h.
local APP_VERSION = "5.6.0"

local THEMES = {
  -- the nternet-Link look (default)
  -- The handheld LCD shows few shades and little contrast, so the palette is small and
  -- every step is far apart: no faint grey text, cards clearly lighter than the page.
  otter = {
    bg = { 24, 24, 24 }, card = { 56, 56, 56 }, card2 = { 84, 84, 84 }, line = { 112, 112, 112 },
    bubble = { 100, 100, 100 },  -- your chat bubbles
    text = { 255, 255, 255 }, muted = { 210, 210, 210 }, faint = { 170, 170, 170 },
    accent = { 255, 150, 30 },  -- nternet-Link orange (tangerine #F7931E)
    ok = { 90, 220, 90 }, warn = { 255, 200, 40 }, err = { 255, 80, 70 },
    dark = { 24, 24, 24 },
  },
  -- "Minimal look": like the stock TI-Nspire screens, black sans serif text on white
  ti = {
    bg = { 255, 255, 255 }, card = { 232, 232, 232 }, card2 = { 200, 200, 200 }, line = { 120, 120, 120 },
    bubble = { 196, 216, 248 },  -- your chat bubbles (light blue, like TI selections)
    text = { 0, 0, 0 }, muted = { 40, 40, 40 }, faint = { 80, 80, 80 },
    accent = { 0, 80, 200 },
    ok = { 0, 130, 0 }, warn = { 170, 90, 0 }, err = { 210, 0, 0 },
    dark = { 255, 255, 255 },
  },
}
local C = {}
for k, v in pairs(THEMES.otter) do C[k] = v end
local SERIF = "serif"            -- titles and chat; "sansserif" with the TI font setting
local HEADER, TABS, INPUT_H, STATUS_H, M = 20, 0, 22, 12, 6   -- one row: logo, title, tabs, status
local PAGES = { "chat", "wifi", "ai", "settings", "help" }
local PAGE_NAMES = { chat = "Chat", wifi = "Wi-Fi", ai = "AI", settings = "Settings", help = "Help" }
local PAGE_SHORT = { settings = "Set" }   -- used only if the header row is too full
-- Chat text: AI answers and your bubbles. Nspire sizes: 7 9 10 11 12 16 24.
local FONT_FAMILY, FONT_AI, FONT_USER = "serif", 11, 10   -- default: option C (family follows SERIF)
-- Text size steps the Help page can switch between: { answer size, bubble size }
local SIZES = { { 9, 9 }, { 10, 10 }, { 11, 10 }, { 12, 11 }, { 16, 12 } }
local sizeIdx = 3

-- ---------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------
local S = {
  page = "chat",
  status = "", statusKind = "info",
  msgs = {},                 -- { role = "user"|"assistant"|"sys"|"err", text = }
  scroll = 0, stick = true, jumpTo = nil,
  input = "",
  thinking = false, receiving = 0, phase = 0,
  ready = false, fw = nil,
  wifi = { up = false, ssid = "", ip = "", rssi = "" },
  saved = {},                -- { ssid=, cur=bool }
  nearby = {},               -- { ssid=, rssi=, secure=, saved= }
  scanning = false, scanned = false,
  wifiSel = 1, wifiTop = 0,
  ais = {},                  -- { id=, name=, haskey=, active=, model=, blurb= }
  aiSel = 1, aiTop = 0,
  setSel = 1, setTop = 0,
  helpScroll = 0,
  modal = nil,               -- text entry  { title, prompt, text, masked, show, done }
  confirm = nil,             -- yes/no      { title, msg, yes }
  minimal = false,           -- graphics: minimal (no animations, still logo) to cut lag; saved in the document
  light = false,             -- theme: light (black on white, like the TI screens) or dark; saved
  sans = false,              -- font: TI sans serif instead of serif; saved
  pretty = true,             -- draw LaTeX formulas (off = linear text), saved in the document
}
local link
local W, H = 318, 212

local function redraw() platform.window:invalidate() end
local function nowMs() return timer.getMilliSecCounter() end
local function setStatus(text, kind)
  text = text or ""
  if text ~= S.status then S.statusT = nowMs() end   -- new text fades in
  S.status = text; S.statusKind = kind or "info"; redraw()
end
local FADE = 1   -- 0..1: everything drawn through rgb() blends in from the background (intro)
local function rgb(gc, c)
  if FADE >= 1 then gc:setColorRGB(c[1], c[2], c[3]) return end
  local b = C.bg
  gc:setColorRGB(math.floor(b[1] + (c[1] - b[1]) * FADE + 0.5), math.floor(b[2] + (c[2] - b[2]) * FADE + 0.5),
                 math.floor(b[3] + (c[3] - b[3]) * FADE + 0.5))
end
-- ---------------------------------------------------------------------------
-- Animation core. Everything moves on real time (milliseconds), so it looks
-- the same at any frame rate. The screen is redrawn ~25 times a second only
-- while something is moving, then drops back to a slow tick to save power.
-- ---------------------------------------------------------------------------
local ANIM = { dt = 0, busy = false, last = nil, v = {} }
local function smoothstep(t) t = math.max(0, math.min(1, t)); return t * t * (3 - 2 * t) end
-- glide a shown value toward its target (tau = time constant in ms)
local function smooth(key, target, tau)
  if S.minimal then ANIM.v[key] = target; return target end   -- minimal graphics: jump, no glide
  local cur = ANIM.v[key]
  if cur == nil then ANIM.v[key] = target; return target end
  local d = target - cur
  if math.abs(d) < 0.35 then ANIM.v[key] = target; return target end
  cur = cur + d * (1 - math.exp(-ANIM.dt / (tau or 80)))
  ANIM.busy = true
  ANIM.v[key] = cur
  return cur
end
-- eased 0..1 progress of something that started at t0 and lasts ms
local function since(t0, ms)
  if not t0 or S.minimal then return 1 end
  local p = (nowMs() - t0) / ms
  if p < 1 then ANIM.busy = true end
  return smoothstep(p)
end
-- draw fn with colours faded toward the background by f (0 = invisible)
local function withFade(f, fn)
  local old = FADE
  FADE = old * f
  fn()
  FADE = old
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

local function activeAi()
  for _, a in ipairs(S.ais) do if a.active then return a end end
  return nil
end

-- The chat is kept in the document (var.store), so reopening shows it again.
local function esc(s) return (s:gsub("~", "~t"):gsub("\n", "~n"):gsub("|", "~p")) end
local function unesc(s) return (s:gsub("~p", "|"):gsub("~n", "\n"):gsub("~t", "~")) end
local ROLE_CH = { user = "u", assistant = "a", sys = "s", err = "e" }
local CH_ROLE = { u = "user", a = "assistant", s = "sys", e = "err" }

local function saveChat()
  local parts, total = {}, 0
  for i = #S.msgs, 1, -1 do                       -- newest first, up to ~6000 chars
    local m = S.msgs[i]
    if not m.streaming then
      local rec = (ROLE_CH[m.role] or "s") .. esc(m.text)
      total = total + #rec
      if total > 6000 or #parts >= 30 then break end
      table.insert(parts, 1, rec)
    end
  end
  pcall(function() var.store("nlink_chat", table.concat(parts, "|")) end)
end

local function loadChat()
  local s
  pcall(function() s = var.recall("nlink_chat") end)
  if type(s) ~= "string" or s == "" then return 0 end
  for rec in (s .. "|"):gmatch("(.-)|") do
    local role = CH_ROLE[rec:sub(1, 1)]
    if role then table.insert(S.msgs, { role = role, text = unesc(rec:sub(2)) }) end
  end
  S.restored = #S.msgs
  return #S.msgs
end

local function addMsg(role, text)
  table.insert(S.msgs, { role = role, text = text, born = nowMs() })
  while #S.msgs > 60 do table.remove(S.msgs, 1) end
  if role == "assistant" then S.jumpTo = #S.msgs else S.stick = true end
  saveChat()
  redraw()
  return S.msgs[#S.msgs]
end

-- ---------------------------------------------------------------------------
-- Drawing helpers
-- ---------------------------------------------------------------------------
local function rrect(gc, x, y, w, h, r)
  r = math.max(0, math.min(r, math.floor(h / 2), math.floor(w / 2)))
  if r == 0 then gc:fillRect(x, y, w, h) return end
  local d = 2 * r
  gc:fillRect(x + r, y, w - d, h)
  gc:fillRect(x, y + r, w, h - d)
  gc:fillArc(x, y, d, d, 0, 360)
  gc:fillArc(x + w - d, y, d, d, 0, 360)
  gc:fillArc(x, y + h - d, d, d, 0, 360)
  gc:fillArc(x + w - d, y + h - d, d, d, 0, 360)
end

local function rframe(gc, x, y, w, h, r)
  local d = 2 * r
  gc:drawLine(x + r, y, x + w - r, y)
  gc:drawLine(x + r, y + h, x + w - r, y + h)
  gc:drawLine(x, y + r, x, y + h - r)
  gc:drawLine(x + w, y + r, x + w, y + h - r)
  gc:drawArc(x, y, d, d, 90, 90)
  gc:drawArc(x + w - d, y, d, d, 0, 90)
  gc:drawArc(x, y + h - d, d, d, 180, 90)
  gc:drawArc(x + w - d, y + h - d, d, d, 270, 90)
end

-- otter logo: one of a few original marks, all drawn from lines and arcs so
-- they can spin while the AI works. Pick one with LOGO below.
local LOGO = "gearripple" -- "gearripple" (chosen), "orbit", "ripple", "gear", "hexnet", "comet"

local function pen(gc, size) pcall(function() gc:setPen(size, "smooth") end) end
local function deg(rad) return math.floor(rad * 180 / math.pi + 0.5) end
local function ring(gc, x, y, r) gc:drawArc(math.floor(x - r + 0.5), math.floor(y - r + 0.5), math.floor(2 * r + 0.5), math.floor(2 * r + 0.5), 0, 360) end
local function disc(gc, x, y, r) gc:fillArc(math.floor(x - r + 0.5), math.floor(y - r + 0.5), math.max(1, math.floor(2 * r + 0.5)), math.max(1, math.floor(2 * r + 0.5)), 0, 360) end
local function seg(gc, x1, y1, x2, y2) gc:drawLine(math.floor(x1 + 0.5), math.floor(y1 + 0.5), math.floor(x2 + 0.5), math.floor(y2 + 0.5)) end

local LOGOS = {}
-- A. Orbit: a core with two moons circling it
function LOGOS.orbit(gc, x, y, r, color, ph)
  rgb(gc, color); pen(gc, "thin")
  ring(gc, x, y, r)
  disc(gc, x, y, r * 0.38)
  for k = 0, 1 do
    local a = ph * 1.6 + k * math.pi
    disc(gc, x + math.cos(a) * r, y - math.sin(a) * r, math.max(1.2, r * 0.26))
  end
end
-- B. Ripple: two arcs turning opposite ways around a drop (an otter in the water)
function LOGOS.ripple(gc, x, y, r, color, ph)
  rgb(gc, color); pen(gc, "medium")
  local d = deg(ph * 1.4)
  gc:drawArc(math.floor(x - r + 0.5), math.floor(y - r + 0.5), math.floor(2 * r + 0.5), math.floor(2 * r + 0.5), d % 360, 250)
  local r2 = r * 0.55
  -- inner arc starts opposite the outer one, so at rest the two gaps face away
  -- from each other (outer open bottom right, inner open across the top)
  gc:drawArc(math.floor(x - r2 + 0.5), math.floor(y - r2 + 0.5), math.floor(2 * r2 + 0.5), math.floor(2 * r2 + 0.5), (180 - d * 1.5) % 360, 220)
  pen(gc, "thin")
  disc(gc, x, y, math.max(1, r * 0.2))
end
-- C. Gear: a CAD gear that turns while it thinks
function LOGOS.gear(gc, x, y, r, color, ph)
  rgb(gc, color); pen(gc, "medium")
  ring(gc, x, y, r * 0.62)
  for k = 0, 7 do
    local a = ph + k * math.pi / 4
    seg(gc, x + math.cos(a) * r * 0.62, y - math.sin(a) * r * 0.62, x + math.cos(a) * r, y - math.sin(a) * r)
  end
  pen(gc, "thin")
  disc(gc, x, y, math.max(1, r * 0.22))
end
-- D. Hex net: a hex nut (CAD) with a spinning three node network inside (AI)
function LOGOS.hexnet(gc, x, y, r, color, ph)
  rgb(gc, color); pen(gc, "thin")
  for k = 0, 5 do
    local a1, a2 = k * math.pi / 3 + math.pi / 6, (k + 1) * math.pi / 3 + math.pi / 6
    seg(gc, x + math.cos(a1) * r, y - math.sin(a1) * r, x + math.cos(a2) * r, y - math.sin(a2) * r)
  end
  local pts = {}
  for k = 0, 2 do
    local a = ph * 1.3 + k * 2 * math.pi / 3
    pts[k + 1] = { x + math.cos(a) * r * 0.5, y - math.sin(a) * r * 0.5 }
  end
  for k = 1, 3 do local p, q = pts[k], pts[k % 3 + 1]; seg(gc, p[1], p[2], q[1], q[2]) end
  for k = 1, 3 do disc(gc, pts[k][1], pts[k][2], math.max(1, r * 0.2)) end
end
-- E. Comet: a bright head with a fading tail sweeping round
function LOGOS.comet(gc, x, y, r, color, ph)
  pen(gc, "medium")
  local base = ph * 1.8
  for k = 0, 5 do
    local f = 1 - k / 6
    gc:setColorRGB(math.floor(color[1] * f + C.bg[1] * (1 - f)), math.floor(color[2] * f + C.bg[2] * (1 - f)),
                   math.floor(color[3] * f + C.bg[3] * (1 - f)))
    local a1, a2 = base - k * 0.42, base - (k + 1) * 0.42
    seg(gc, x + math.cos(a1) * r, y - math.sin(a1) * r, x + math.cos(a2) * r, y - math.sin(a2) * r)
  end
  pen(gc, "thin"); rgb(gc, color)
  disc(gc, x + math.cos(base) * r, y - math.sin(base) * r, math.max(1.2, r * 0.3))
  disc(gc, x, y, math.max(1, r * 0.22))
end

-- Chosen mark: a still CAD gear that morphs into the spinning ripple while the
-- AI works, then morphs back. m = 0 gear ... 1 ripple (driven by S.lv).
--   teeth retract into the rim, the rim opens into the inner ripple arc,
--   and the outer ripple arc sweeps out where the tooth tips were.
function LOGOS.gearripple(gc, x, y, r, color, ph, m)
  m = m or 0
  local e = m * m * (3 - 2 * m)                 -- smoothstep easing
  local d = deg(ph * 1.4)
  rgb(gc, color); pen(gc, r > 14 and "thick" or "medium")
  local rin = r * 0.62
  local tooth = (r - rin) * (1 - e)
  if tooth >= 0.6 then
    for k = 0, 7 do
      local a = ph + k * math.pi / 4
      local ca, sa = math.cos(a), math.sin(a)
      local drawn = false
      if r > 7 then
        -- bigger sizes (opening animation, welcome screen): solid tapered teeth
        local w1, w2 = r * 0.15, r * 0.10
        local px, py = -sa, -ca                  -- perpendicular (screen y points down)
        local b0x, b0y = x + ca * (rin - 1), y - sa * (rin - 1)
        local t0x, t0y = x + ca * (rin + tooth), y - sa * (rin + tooth)
        drawn = pcall(function()
          gc:fillPolygon({ b0x + px * w1, b0y + py * w1, t0x + px * w2, t0y + py * w2,
                           t0x - px * w2, t0y - py * w2, b0x - px * w1, b0y - py * w1,
                           b0x + px * w1, b0y + py * w1 })
        end)
      end
      if not drawn then
        seg(gc, x + ca * rin, y - sa * rin, x + ca * (rin + tooth), y - sa * (rin + tooth))
      end
    end
  end
  local r2 = r * (0.62 - 0.07 * e)              -- rim becomes the inner arc
  local sw2 = math.floor(360 - 140 * e + 0.5)
  gc:drawArc(math.floor(x - r2 + 0.5), math.floor(y - r2 + 0.5), math.floor(2 * r2 + 0.5), math.floor(2 * r2 + 0.5),
             (180 - d) % 360, sw2)
  local sw1 = math.floor(250 * e + 0.5)          -- outer arc grows in
  if sw1 >= 8 then
    gc:drawArc(math.floor(x - r + 0.5), math.floor(y - r + 0.5), math.floor(2 * r + 0.5), math.floor(2 * r + 0.5), d % 360, sw1)
  end
  pen(gc, "thin")
  disc(gc, x, y, math.max(1, r * (0.22 - 0.02 * e)))
end

-- The otter logo (resting state), drawn as pixel rectangles from LOGO_RECTS.
-- (Since OS 3.6 image.new only takes images inserted into the document as resources,
-- not image data from the script, so the logo is drawn this way; it also fades.)
-- Each size is unpacked once; other sizes are scaled from the next bigger stored one.
local LOGO_SIZES = { 16, 18, 24, 32, 48, 64 }
local logoCache = {}
local function logoRects(size)
  local r = logoCache[size]
  if r then return r end
  local str = LOGO_RECTS and LOGO_RECTS[size]
  if not str then return nil end
  r = {}
  for i = 1, #str - 4, 5 do
    r[#r + 1] = { str:byte(i), str:byte(i + 1), str:byte(i + 2), str:byte(i + 3), str:byte(i + 4) }
  end
  logoCache[size] = r
  return r
end

-- black and white (grey) copy of the logo colours, for the minimal look
local LOGO_PAL_BW = {}
for i, c in ipairs(LOGO_PAL or {}) do
  local g = math.floor(0.299 * c[1] + 0.587 * c[2] + 0.114 * c[3] + 0.5)
  LOGO_PAL_BW[i] = { g, g, g }
end

local function drawLogo(gc, x, y, size, bw)   -- centred at x, y; false if the logo data is missing
  local src = LOGO_SIZES[#LOGO_SIZES]
  for _, s in ipairs(LOGO_SIZES) do if s >= size then src = s break end end
  local rects = logoRects(src)
  if not rects then return false end
  if nlinkDebug then nlinkDebug.logoDraws = (nlinkDebug.logoDraws or 0) + 1 end   -- (PC tests)
  local k = size / src
  local x0, y0 = math.floor(x - size / 2 + 0.5), math.floor(y - size / 2 + 0.5)
  local cur
  for i = 1, #rects do
    local q = rects[i]
    if q[1] ~= cur then cur = q[1]; rgb(gc, (bw and LOGO_PAL_BW or LOGO_PAL)[cur]) end
    local px, py = math.floor(q[2] * k + 0.5), math.floor(q[3] * k + 0.5)
    local w = math.floor((q[2] + q[4]) * k + 0.5) - px
    local h = math.floor((q[3] + q[5]) * k + 0.5) - py
    if w > 0 and h > 0 then gc:fillRect(x0 + px, y0 + py, w, h) end
  end
  return true
end

local function logoSize(r) return r <= 7 and 18 or (r <= 11 and 24 or math.floor(r * 2.3 + 0.5)) end

-- The mark has one continuous state lv: 0 = otter logo, 1 = gear, 2 = ripple.
-- Between 0 and 1 the logo grows out of the gear's hub while the gear fades,
-- between 1 and 2 the gear morphs into the ripple. Nothing swaps in one frame.
local function evenSize(n) return math.max(0, math.floor(n / 2 + 0.5) * 2) end

local function drawMark(gc, x, y, r, color, lv, ph, grow, sizeOverride)
  grow = grow or 1
  if LOGO ~= "gearripple" then
    (LOGOS[LOGO] or LOGOS.orbit)(gc, x, y, r * grow, color, lv > 0 and ph or 0)
    pen(gc, "thin")
    return
  end
  if lv >= 1 then
    LOGOS.gearripple(gc, x, y, r * grow, color, ph, math.min(1, lv - 1))
    pen(gc, "thin")
    return
  end
  -- gear keeps its size and fades out while the logo grows out of its hub
  -- (and the reverse: the logo sinks into the hub while the gear lights up)
  local g = smoothstep((lv - 0.15) / 0.85)
  local k = smoothstep((1 - lv) / 0.85)
  if g > 0 then
    withFade(g, function() LOGOS.gearripple(gc, x, y, r * (0.86 + 0.14 * g) * grow, color, ph, 0) end)
    pen(gc, "thin")
  end
  if lv < 0.97 then
    local n = evenSize((sizeOverride or logoSize(r)) * (0.15 + 0.85 * k) * grow)
    if n >= 2 and not drawLogo(gc, x, y, n) and g == 0 then
      LOGOS.gearripple(gc, x, y, r * grow, color, ph, 0)   -- no logo data: plain gear
      pen(gc, "thin")
    end
  end
end

local function spark(gc, x, y, r, color)   -- (name kept: every logo call goes through here)
  if S.minimal then drawLogo(gc, x, y, logoSize(r), true) return end   -- minimal look: still, grey, no animation
  -- while the screen fades in, the logo grows in with it
  local grow = FADE < 1 and smoothstep((FADE - 0.15) / 0.85) or 1
  if grow <= 0 then return end
  drawMark(gc, x, y, r, color, S.lv or 0, S.phase, grow)
end

local function dot(gc, x, y, r, color)
  rgb(gc, color)
  gc:fillArc(x - r, y - r, 2 * r, 2 * r, 0, 360)
end

local function fit(gc, s, maxW)
  if gc:getStringWidth(s) <= maxW then return s end
  while #s > 1 and gc:getStringWidth(s .. "..") > maxW do s = s:sub(1, -2) end
  return s .. ".."
end

-- Word wrap; long words are broken. Returns a list of lines.
local function wrap(gc, text, maxW)
  local out = {}
  for para in (text .. "\n"):gmatch("(.-)\n") do
    if para == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        local try = line == "" and word or (line .. " " .. word)
        if gc:getStringWidth(try) <= maxW then
          line = try
        else
          if line ~= "" then out[#out + 1] = line end
          while gc:getStringWidth(word) > maxW and #word > 1 do
            local n = #word
            while n > 1 and gc:getStringWidth(word:sub(1, n)) > maxW do n = n - 1 end
            out[#out + 1] = word:sub(1, n)
            word = word:sub(n + 1)
          end
          line = word
        end
      end
      if line ~= "" then out[#out + 1] = line end
    end
  end
  return out
end

-- Character wrap for entry fields (keys and passwords have no spaces)
local function charWrap(gc, text, maxW)
  local out, line = {}, ""
  for i = 1, #text do
    local ch = text:sub(i, i)
    if gc:getStringWidth(line .. ch) > maxW then out[#out + 1] = line; line = ch
    else line = line .. ch end
  end
  out[#out + 1] = line
  return out
end

-- Prose with LaTeX formulas ($...$ inline, $$...$$ on its own line) laid out
-- in lines: { a, d, fa, items = { { x, s = word } or { x, box = formula } } }.
-- With pretty off (or a formula wider than the screen) the formula is written
-- as linear text instead. prefix (e.g. "A: ") goes in front of the first line.
local function richLines(gc, text, maxW, fam, sz, pretty, prefix)
  local lines = {}
  local fa, fd = TeX.ascent(gc, fam, sz)
  gc:setFont(fam, "r", sz)
  local sw = gc:getStringWidth(" ")
  local cur
  local function new() cur = { a = fa, d = fd, fa = fa, w = 0, items = {} } end
  local function push() lines[#lines + 1] = cur; new() end
  local function addWord(word, space)
    gc:setFont(fam, "r", sz)
    local ww = gc:getStringWidth(word)
    local gap = (space and cur.w > 0) and sw or 0
    if cur.w > 0 and cur.w + gap + ww > maxW then push(); gap = 0 end
    while ww > maxW - cur.w and #word > 1 do     -- a word longer than the line is broken
      local n = #word
      while n > 1 and gc:getStringWidth(word:sub(1, n)) > maxW - cur.w - gap do n = n - 1 end
      cur.items[#cur.items + 1] = { x = cur.w + gap, s = word:sub(1, n) }
      push(); gap = 0
      word = word:sub(n + 1)
      ww = gc:getStringWidth(word)
    end
    local last = cur.items[#cur.items]
    if last and last.s then                       -- words on a line join into one run (one drawString)
      last.s = last.s .. (gap > 0 and " " or "") .. word
      cur.w = last.x + gc:getStringWidth(last.s)
    else
      cur.items[#cur.items + 1] = { x = cur.w + gap, s = word }
      cur.w = cur.w + gap + ww
    end
  end
  local function addText(t, lead)
    local first = true
    for sp, word in t:gmatch("(%s*)(%S+)") do
      addWord(word, (not first) or sp ~= "" or lead)
      first = false
    end
  end
  local function addBox(bx, space)
    local gap = (space and cur.w > 0) and sw or 0
    if cur.w > 0 and cur.w + gap + bx.w > maxW then push(); gap = 0 end
    cur.items[#cur.items + 1] = { x = cur.w + gap, box = bx }
    cur.w = cur.w + gap + bx.w
    if bx.a > cur.a then cur.a = bx.a end
    if bx.d > cur.d then cur.d = bx.d end
  end
  local firstPara = true
  for para in (text .. "\n"):gmatch("(.-)\n") do
    new()
    local paraStart = #lines
    local spaceNext = false
    if firstPara and prefix then addWord(prefix, false); spaceNext = true end
    firstPara = false
    for _, seg in ipairs(TeX.split(para)) do
      if seg.kind == "text" then
        addText(seg.s, spaceNext)
        spaceNext = seg.s:match("%s$") ~= nil
      else
        local bx = pretty and TeX.box(gc, seg.s, fam, sz)
        if bx and seg.display and bx.w <= maxW then
          if #cur.items > 0 then push() end
          cur.items[1] = { x = math.floor((maxW - bx.w) / 2), box = bx }
          cur.a, cur.d, cur.w = math.max(bx.a, fa), math.max(bx.d, fd), maxW
          push()
        elseif bx and bx.w <= maxW then
          addBox(bx, spaceNext or seg.display)
        else
          if seg.display and #cur.items > 0 then push() end
          addText(TeX.plain(seg.s), spaceNext or seg.display)
          if seg.display then push() end
        end
        spaceNext = false
      end
    end
    if #cur.items > 0 or #lines == paraStart then push() end   -- (a blank paragraph keeps its empty line)
  end
  return lines
end
local function richHeight(lines)
  local h = 0
  for _, ln in ipairs(lines) do h = h + ln.a + ln.d + 1 end
  return h
end
local function drawRich(gc, lines, x, y, fam, sz, top, viewH)
  local ly = y
  for _, ln in ipairs(lines) do
    local h = ln.a + ln.d + 1
    if not top or (ly + h >= top and ly <= top + viewH) then
      local b = ly + ln.a
      for _, it in ipairs(ln.items) do
        if it.box then it.box.draw(gc, x + it.x, b)
        else gc:setFont(fam, "r", sz); gc:drawString(it.s, x + it.x, b - ln.fa, "top") end
      end
    end
    ly = ly + h
  end
end

-- ---------------------------------------------------------------------------
-- Header + tabs + status line (shared by all pages)
-- ---------------------------------------------------------------------------
local function drawHeader(gc)
  rgb(gc, C.bg); gc:fillRect(0, 0, W, HEADER)
  if not S.introT then spark(gc, 10, 10, 6, C.accent) end   -- (during the intro the big logo flies here)
  rgb(gc, C.text); gc:setFont(SERIF, "b", 10)
  local tx = 22
  gc:drawString("nternet-Link", tx, 3, "top")
  local x = tx + gc:getStringWidth("nternet-Link") + 12

  -- status on the far right
  local color, label
  local ai = activeAi()
  if not link.connected then color, label = C.err, "offline"
  elseif not S.ready then color, label = C.warn, "connecting"
  elseif S.thinking or S.scanning then color, label = C.warn, "busy"
  elseif S.wifi.sleep then color, label = C.faint, "wifi asleep"
  elseif not S.wifi.up then color, label = C.warn, "no wifi"
  elseif ai and not ai.haskey then color, label = C.warn, "no key"
  else color, label = C.ok, ai and ai.name or "ready" end
  gc:setFont("sansserif", "r", 8)
  local lw = gc:getStringWidth(label)
  if label ~= S.hdrLabel then S.hdrLabel, S.hdrLabelT = label, (S.hdrLabel and nowMs() or nil) end
  withFade(since(S.hdrLabelT, 260), function()
    rgb(gc, C.muted); gc:drawString(label, W - M - lw, 4, "top")
    dot(gc, W - M - lw - 6, 10, 2, color)
  end)
  local tabsEnd = W - M - lw - 14

  -- page tabs on the same row, right of the title (tab key cycles them)
  gc:setFont("sansserif", "b", 8)
  local gap = 10
  local names = PAGE_NAMES
  local function width(nm) local t = 0 for _, p in ipairs(PAGES) do t = t + gc:getStringWidth(nm[p] or PAGE_NAMES[p]) + gap end return t end
  local total = width(names)
  if x + total - gap > tabsEnd then gap = math.max(4, gap - math.ceil((x + total - gap - tabsEnd) / (#PAGES - 1))); total = width(names) end
  if x + total - gap > tabsEnd then names = PAGE_SHORT end
  local ux, uw
  for _, p in ipairs(PAGES) do
    local name = names[p] or PAGE_NAMES[p]
    local tw = gc:getStringWidth(name)
    if p == S.page then
      ux, uw = x, tw
      rgb(gc, C.text); gc:drawString(name, x, 4, "top")
    else
      rgb(gc, C.faint); gc:drawString(name, x, 4, "top")
    end
    x = x + tw + gap
  end
  if ux then   -- the underline slides to the new tab
    local sx, sw = smooth("tabx", ux, 70), smooth("tabw", uw, 70)
    rgb(gc, C.accent); gc:fillRect(math.floor(sx + 0.5), HEADER - 4, math.floor(sw + 0.5), 2)
  end
  rgb(gc, C.line); gc:fillRect(0, HEADER - 1, W, 1)
end

local function drawStatus(gc, y)
  if S.status == "" then return end
  local col = ({ ok = C.ok, err = C.err, warn = C.warn, info = C.muted })[S.statusKind] or C.muted
  withFade(since(S.statusT, 220), function()
    rgb(gc, col); gc:setFont("sansserif", "r", 8)
    gc:drawString(fit(gc, S.status, W - 2 * M), M + 2, y, "top")
  end)
end

local function drawScrollbar(gc, top, viewH, total, pos)
  if total <= viewH then return end
  local barH = math.max(14, math.floor(viewH * viewH / total))
  local y = top + math.floor((viewH - barH) * (pos / (total - viewH)))
  rgb(gc, C.line); gc:fillRect(W - 4, top + 2, 2, viewH - 4)
  rgb(gc, C.faint); gc:fillRect(W - 4, y, 2, barH)
end

-- ---------------------------------------------------------------------------
-- Chat page
-- ---------------------------------------------------------------------------
local function layoutChat(gc, maxW)
  local items, y = {}, 6
  for i, m in ipairs(S.msgs) do
    if m.w ~= maxW then   -- (re)wrap once per message per width
      m.rich = nil
      if m.role == "user" then
        gc:setFont(FONT_FAMILY, "r", FONT_USER)
        m.lines = wrap(gc, m.text, math.floor(maxW * 0.74) - 14)
        local bw = 0
        for _, l in ipairs(m.lines) do bw = math.max(bw, gc:getStringWidth(l)) end
        m.bw = bw + 14
        m.lh = gc:getStringHeight("Ag")
      elseif m.role == "assistant" then
        m.rich = richLines(gc, m.text, maxW - 4, FONT_FAMILY, FONT_AI, S.pretty)
        m.lines = {}
      else
        gc:setFont("sansserif", "r", 8)
        m.lines = wrap(gc, (m.role == "err" and "! " or "") .. m.text, maxW - 4)
        m.lh = gc:getStringHeight("Ag")
      end
      m.w = maxW
    end
    local h
    if m.rich then h = richHeight(m.rich)
    elseif m.role == "user" then h = #m.lines * m.lh + 8
    else h = #m.lines * m.lh end
    items[#items + 1] = { m = m, y = y, h = h, idx = i }
    y = y + h + (m.role == "user" and 7 or 6)
  end
  if S.thinking and not S.streamMsg then
    items[#items + 1] = { thinking = true, y = y, h = 16 }
    y = y + 20
  end
  return items, y
end

local function drawChat(gc)
  local top = HEADER + TABS
  local inputY = H - INPUT_H - 2
  local statusY = inputY - STATUS_H
  local viewH = statusY - top - 2
  local maxW = W - 2 * M

  local items, total = layoutChat(gc, maxW)
  local maxScroll = math.max(0, total - viewH)
  if S.jumpTo then
    for _, it in ipairs(items) do
      if it.idx == S.jumpTo then
        -- show the start of a new reply; if it fits, just stick to the bottom
        if it.h > viewH - 10 then S.scroll = math.max(0, it.y - 4); S.stick = false
        else S.stick = true end
      end
    end
    S.jumpTo = nil
  end
  if S.stick then S.scroll = maxScroll end
  if S.streamMsg and S.stick then
    for _, it in ipairs(items) do
      if it.m == S.streamMsg and it.y - 4 < S.scroll then
        S.scroll = math.max(0, it.y - 4); S.stick = false        -- stop following: read from the top
      end
    end
  end
  if S.scroll > maxScroll then S.scroll = maxScroll end
  if S.scroll < 0 then S.scroll = 0 end
  if S.scroll >= maxScroll then S.stick = true end

  local sc = smooth("chat", S.scroll, 75)          -- shown scroll glides to the target
  gc:clipRect("set", 0, top, W, viewH)
  local oy = top - sc
  if #S.msgs == 0 and not S.thinking then
    spark(gc, W / 2, top + 28, 9, C.accent)
    gc:setFont(SERIF, "r", 12); rgb(gc, C.muted)
    local g = "What can I solve for you?"
    gc:drawString(g, (W - gc:getStringWidth(g)) / 2, top + 42, "top")
    gc:setFont("sansserif", "r", 8); rgb(gc, C.faint)
    local h1 = link.connected and "Type a question below and press enter."
               or "Plug in the nternet-Link device."
    gc:drawString(h1, (W - gc:getStringWidth(h1)) / 2, top + 62, "top")
    local h2 = "tab: Wi-Fi, AI, Settings and Help pages"
    gc:drawString(h2, (W - gc:getStringWidth(h2)) / 2, top + 75, "top")
  end
  if S.thinking and not S.thinkT then S.thinkT = nowMs() elseif not S.thinking then S.thinkT = nil end
  for _, it in ipairs(items) do
    local y = oy + it.y
    local e = since(it.thinking and S.thinkT or (it.m and it.m.born), 260)   -- new items fade + rise in
    if e < 1 then y = y + math.floor((1 - e) * 8 + 0.5) end
    if y + it.h >= top and y <= top + viewH then withFade(e, function()
      if it.thinking then
        spark(gc, M + 7, y + 7, 6, C.accent)
        gc:setFont(SERIF, "i", 10); rgb(gc, C.muted)
        gc:drawString(S.receiving > 0 and ("Receiving " .. S.receiving .. " bytes") or "Thinking...", M + 16, y, "top")
      else
        local m = it.m
        if m.role == "user" then
          local x = W - M - m.bw
          rgb(gc, C.bubble); rrect(gc, x, y, m.bw, it.h, 7)
          rgb(gc, C.text); gc:setFont(FONT_FAMILY, "r", FONT_USER)
          for k, l in ipairs(m.lines) do gc:drawString(l, x + 7, y + 4 + (k - 1) * m.lh, "top") end
        elseif m.role == "assistant" then
          rgb(gc, C.text)
          drawRich(gc, m.rich, M + 2, y, FONT_FAMILY, FONT_AI, top, viewH)
        else
          rgb(gc, m.role == "err" and C.err or C.faint); gc:setFont("sansserif", "r", 8)
          for k, l in ipairs(m.lines) do gc:drawString(l, M + 2, y + (k - 1) * m.lh, "top") end
        end
      end
    end) end
  end
  gc:clipRect("reset")
  drawScrollbar(gc, top, viewH, total, sc)

  drawStatus(gc, statusY)

  -- input bar
  local bw = W - 2 * M
  rgb(gc, C.card); rrect(gc, M, inputY, bw, INPUT_H - 2, 9)
  rgb(gc, S.input ~= "" and C.accent or C.line); rframe(gc, M, inputY, bw, INPUT_H - 2, 9)
  gc:setFont(SERIF, "r", 10)
  if S.input == "" then
    rgb(gc, C.faint)
    local mode = S.prefs and S.prefs.mode or "solve"
    local ph = mode == "hint" and "Hint mode: ask, get a nudge..." or mode == "check" and "Check mode: problem + your answer..."
               or "Ask anything...   (help = commands)"
    gc:drawString(S.ready and ph or "Waiting for device...", M + 9, inputY + 3, "top")
  else
    rgb(gc, C.text)
    local t = S.input .. "_"
    while #t > 1 and gc:getStringWidth(t) > bw - 34 do t = t:sub(2) end
    gc:drawString(t, M + 9, inputY + 3, "top")
  end
  local cx, cy = W - M - 11, inputY + math.floor((INPUT_H - 2) / 2)
  rgb(gc, S.input ~= "" and C.accent or C.card2)
  gc:fillArc(cx - 7, cy - 7, 14, 14, 0, 360)
  -- up arrow from exact pixel rectangles (thick pen lines smear at this size)
  rgb(gc, C.dark)
  gc:fillRect(cx - 1, cy - 4, 2, 1)
  gc:fillRect(cx - 2, cy - 3, 4, 1)
  gc:fillRect(cx - 3, cy - 2, 6, 1)
  gc:fillRect(cx - 4, cy - 1, 8, 1)
  gc:fillRect(cx - 1, cy, 2, 5)
end

-- ---------------------------------------------------------------------------
-- List pages (Wi-Fi, AI): rows of { kind, text, sub, right, rightColor, act, ... }
-- ---------------------------------------------------------------------------
local function phoneRows(rows)
  if not S.phone then return end
  rows[#rows + 1] = { kind = "head", text = "PHONE SETUP IS ON" }
  rows[#rows + 1] = { kind = "info", text = "1. On your phone, join Wi-Fi:  " .. S.phone.name }
  rows[#rows + 1] = { kind = "info", text = "2. Wi-Fi password:  " .. S.phone.pass }
  rows[#rows + 1] = { kind = "info", text = "3. Open " .. S.phone.ip .. " (it often opens itself)" }
end

local function wifiRows()
  local rows = {}
  phoneRows(rows)
  local function head(t) rows[#rows + 1] = { kind = "head", text = t } end
  if #S.saved > 0 then
    head("SAVED NETWORKS   (del = forget)")
    for _, n in ipairs(S.saved) do
      rows[#rows + 1] = { kind = "saved", text = n.ssid, ssid = n.ssid,
        right = n.cur and "connected" or "saved", rightColor = n.cur and C.ok or C.faint }
    end
  end
  head(S.scanning and "NEARBY   (scanning...)" or "NEARBY")
  if #S.nearby == 0 then
    rows[#rows + 1] = { kind = "note", text = S.scanning and "Looking for networks..." or
      (S.scanned and "No networks found." or "Choose Scan below.") }
  end
  for _, n in ipairs(S.nearby) do
    local bars = n.rssi > -60 and 4 or n.rssi > -70 and 3 or n.rssi > -80 and 2 or 1
    rows[#rows + 1] = { kind = "near", text = n.ssid, ssid = n.ssid, secure = n.secure, saved = n.saved,
      bars = bars, right = (n.saved and "saved  " or "") .. (n.secure and "locked" or "open"),
      rightColor = C.faint }
  end
  if S.scanned and not S.scanning then
    rows[#rows + 1] = { kind = "note", text = "Phone hotspot missing? Open its settings screen, then Scan." }
  end
  head("ACTIONS")
  if S.phone then
    if S.phone.qr then rows[#rows + 1] = { kind = "act", act = "phoneqr", text = "Show the phone QR code" } end
    rows[#rows + 1] = { kind = "act", act = "phonestop", text = "Stop phone setup" }
  else
    rows[#rows + 1] = { kind = "act", act = "phone", text = "Set up from your phone..." }
  end
  if S.wifi.sleep then rows[#rows + 1] = { kind = "act", act = "wake", text = "Wake Wi-Fi now" } end
  rows[#rows + 1] = { kind = "act", act = "scan", text = "Scan for networks" }
  rows[#rows + 1] = { kind = "act", act = "hidden", text = "Join a hidden network..." }
  local sl = S.prefs and tonumber(S.prefs.sleep) or 10
  rows[#rows + 1] = { kind = "act", act = "sleep", text = "Wi-Fi sleep when idle",
                      right = sl == 0 and "never" or (sl .. " min"), rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "restore", text = "Wi-Fi restore: forget ALL networks", danger = true }
  return rows
end

local function aiRows()
  local rows = {}
  phoneRows(rows)
  rows[#rows + 1] = { kind = "head", text = "AI SERVICES   (enter = use / add key, del = delete key)" }
  if #S.ais == 0 then rows[#rows + 1] = { kind = "note", text = S.ready and "Loading..." or "Device not connected." } end
  for _, a in ipairs(S.ais) do
    rows[#rows + 1] = { kind = "ai", ai = a, text = a.name,
      sub = a.haskey and a.model or a.blurb,
      right = a.active and (a.haskey and "active" or "active, no key") or (a.haskey and "key saved" or "add key"),
      rightColor = a.active and (a.haskey and C.ok or C.warn) or (a.haskey and C.muted or C.faint), tall = true }
  end
  local p = S.prefs or {}
  rows[#rows + 1] = { kind = "head", text = "SETTINGS   (enter = change)" }
  local modeName = { solve = "Solve (full steps)", hint = "Hint (nudges only)", check = "Check (grades your answer)" }
  rows[#rows + 1] = { kind = "act", act = "mode", text = "Tutor mode", right = modeName[p.mode or "solve"] or "Solve", rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "stream", text = "Show answers as they type", right = (p.stream or "on"), rightColor = C.muted }
  rows[#rows + 1] = { kind = "act", act = "fallback", text = "Backup AI if one is busy", right = (p.fallback or "on"), rightColor = C.muted }
  rows[#rows + 1] = { kind = "head", text = "ACTIONS" }
  rows[#rows + 1] = { kind = "act", act = "phone", text = "Add keys from your phone..." }
  rows[#rows + 1] = { kind = "act", act = "model", text = "Change model of the active AI..." }
  rows[#rows + 1] = { kind = "act", act = "test", text = "Test the active AI" }
  rows[#rows + 1] = { kind = "act", act = "effort", text = "Reasoning effort", right = p.effort or "low", rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "reset", text = "API reset: delete ALL keys", danger = true }
  return rows
end

-- Settings page: everything that is not about Wi-Fi or the AI service
local function settingsRows()
  local rows = {}
  local onoff = function(b) return b and "on" or "off" end
  rows[#rows + 1] = { kind = "head", text = "DISPLAY   (saved in this document)" }
  rows[#rows + 1] = { kind = "act", act = "light", text = "Theme", right = S.light and "Light" or "Dark", rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "minimal", text = "Graphics", right = S.minimal and "Minimal (less lag)" or "Fancy (animated)", rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "sans", text = "Font", right = S.sans and "TI sans" or "Serif", rightColor = C.accent }
  rows[#rows + 1] = { kind = "act", act = "pretty", text = "Show math as formulas", right = onoff(S.pretty), rightColor = C.muted }
  rows[#rows + 1] = { kind = "act", act = "textsize", text = "Chat text size   (+ / -)",
                      right = tostring(FONT_AI) .. (sizeIdx == 3 and " (default)" or ""), rightColor = C.accent }
  rows[#rows + 1] = { kind = "sample", text = "Sample: $\\frac{d}{dx}x^3 = 3x^2$" }
  rows[#rows + 1] = { kind = "head", text = "CHAT" }
  local n = 0
  for _, m in ipairs(S.msgs) do if m.role == "user" or m.role == "assistant" then n = n + 1 end end
  rows[#rows + 1] = { kind = "act", act = "clear", text = "Clear chat history", danger = true,
                      right = n == 1 and "1 message" or (n .. " messages"), rightColor = C.muted }
  rows[#rows + 1] = { kind = "act", act = "copyall", text = "Copy the whole last answer" }
  rows[#rows + 1] = { kind = "head", text = "DEVICE" }
  rows[#rows + 1] = { kind = "act", act = "update", text = "Check for firmware update",
                      right = S.fw and ("device v" .. S.fw) or nil, rightColor = (S.fw and S.fw ~= APP_VERSION) and C.warn or C.muted }
  rows[#rows + 1] = { kind = "info", text = "Calculator app v" .. APP_VERSION .. (NLINK_LOADER and " (from the board)" or "") ..
                      ((S.fw and S.fw ~= APP_VERSION) and "  (does not match the device)" or "") }
  rows[#rows + 1] = { kind = "act", act = "stat", text = "Device status (shown in Chat)" }
  rows[#rows + 1] = { kind = "act", act = "reconnect", text = "Reconnect the device" }
  return rows
end

nlinkDebug = { S = S, wifiRows = wifiRows, aiRows = aiRows, settingsRows = settingsRows }   -- (used by the PC tests only)
-- (setMinimal / setPretty are added to nlinkDebug where they are defined)

local function selectable(r) return r.kind ~= "head" and r.kind ~= "note" and r.kind ~= "info" and r.kind ~= "sample" end

local function rowH(r) return r.h or (r.kind == "head" and 14 or (r.tall and 24 or 16)) end
local function rowId(r) return r.kind .. ":" .. (r.act or r.ssid or (r.ai and r.ai.id) or r.text or "") end

local function drawList(gc, rows, selKey, topKey, card)
  local top = HEADER + TABS + 2
  local bottom = H - STATUS_H - 2
  -- status card
  if card then
    rgb(gc, C.card); rrect(gc, M, top + 2, W - 2 * M, 20, 6)
    dot(gc, M + 9, top + 12, 3, card.color)
    gc:setFont("sansserif", "b", 9); rgb(gc, C.text)
    gc:drawString(fit(gc, card.text, W - 2 * M - 24), M + 17, top + 5, "top")
    top = top + 26
  end
  -- formula sample rows (Settings page): laid out now, they need the gc
  for _, r in ipairs(rows) do
    if r.kind == "sample" then
      r.rich = richLines(gc, r.text, W - 2 * M - 30, FONT_FAMILY, FONT_AI, S.pretty)
      r.h = richHeight(r.rich) + 6
    end
  end
  -- clamp selection to a selectable row
  if S[selKey] < 1 then S[selKey] = 1 end
  if S[selKey] > #rows then S[selKey] = #rows end
  local guard = 0
  while rows[S[selKey]] and not selectable(rows[S[selKey]]) and guard < #rows do
    S[selKey] = S[selKey] % #rows + 1; guard = guard + 1
  end
  -- keep the same row selected when rows are added or removed above it (scan results,
  -- phone setup lines...): the selection follows the row, not its position number
  local idKey, idxKey = selKey .. "Id", selKey .. "Idx"
  local relocated = false
  if S[selKey] == S[idxKey] and S[idKey] and rows[S[selKey]] and rowId(rows[S[selKey]]) ~= S[idKey] then
    for i, r in ipairs(rows) do
      if selectable(r) and rowId(r) == S[idKey] then S[selKey] = i; relocated = true break end
    end
  end
  -- scroll so the selection is visible
  local ys, y = {}, 0
  for i, r in ipairs(rows) do ys[i] = y; y = y + rowH(r) end
  local total, viewH = y, bottom - top
  local sel = S[selKey]
  if ys[sel] then
    if ys[sel] < S[topKey] then S[topKey] = ys[sel] - (sel > 1 and rows[sel - 1].kind == "head" and 14 or 0) end
    if ys[sel] + rowH(rows[sel]) > S[topKey] + viewH then S[topKey] = ys[sel] + rowH(rows[sel]) - viewH end
  end
  S[topKey] = math.max(0, math.min(S[topKey], math.max(0, total - viewH)))
  if rows[sel] then S[idKey], S[idxKey] = rowId(rows[sel]), sel end
  if relocated and ys[sel] then ANIM.v[selKey .. "y"] = ys[sel] end   -- the row moved, not the cursor
  -- rows and highlight glide with the same speed, so the highlight never runs ahead
  local GLIDE = 60
  local dTop = smooth(topKey, S[topKey], GLIDE)

  gc:clipRect("set", 0, top, W, viewH)
  if ys[sel] and selectable(rows[sel]) then   -- highlight glides between rows
    local hy = smooth(selKey .. "y", ys[sel], GLIDE)
    local hh = smooth(selKey .. "h", rowH(rows[sel]), GLIDE)
    local ry = math.floor(top + hy - dTop + 0.5)
    rgb(gc, C.card2); rrect(gc, M, ry, W - 2 * M - 4, math.floor(hh - 1 + 0.5), 5)
    rgb(gc, C.accent); gc:fillRect(M + 3, ry + 3, 2, math.max(1, math.floor(hh - 7 + 0.5)))
  end
  for i, r in ipairs(rows) do
    local ry = math.floor(top + ys[i] - dTop + 0.5)
    local h = rowH(r)
    if ry + h >= top and ry <= bottom then
      if r.kind == "head" then
        gc:setFont("sansserif", "b", 7); rgb(gc, C.faint)
        gc:drawString(r.text, M + 2, ry + 3, "top")
      elseif r.kind == "info" then
        gc:setFont("sansserif", "b", 8); rgb(gc, C.accent)
        gc:drawString(fit(gc, r.text, W - 2 * M - 20), M + 10, ry + 2, "top")
      elseif r.kind == "note" then
        gc:setFont("sansserif", "i", 8); rgb(gc, C.faint)
        gc:drawString(r.text, M + 10, ry + 2, "top")
      elseif r.kind == "sample" then
        rgb(gc, C.text)
        drawRich(gc, r.rich, M + 18, ry + 2, FONT_FAMILY, FONT_AI, top, viewH)
      else
        local isSel = (i == sel)
        local x = M + 10
        if r.bars then
          for b = 1, 4 do
            rgb(gc, b <= r.bars and (isSel and C.text or C.muted) or C.line)
            gc:fillRect(x + (b - 1) * 3, ry + 11 - b * 2, 2, b * 2)
          end
          x = x + 16
        end
        gc:setFont("sansserif", "r", 7)
        local rw = r.right and gc:getStringWidth(r.right) or 0
        if r.right then
          rgb(gc, r.rightColor or C.faint)
          gc:drawString(r.right, W - M - 8 - rw, ry + (r.tall and 7 or 3), "top")
        end
        gc:setFont("sansserif", r.kind == "act" and "r" or "b", 9)
        rgb(gc, r.danger and C.err or (isSel and C.text or (r.kind == "act" and C.muted or C.text)))
        gc:drawString(fit(gc, r.text, W - x - rw - 20), x, ry + 1, "top")
        if r.tall and r.sub then
          gc:setFont("sansserif", "r", 7); rgb(gc, C.faint)
          gc:drawString(fit(gc, r.sub, W - x - rw - 20), x, ry + 12, "top")
        end
      end
    end
  end
  gc:clipRect("reset")
  drawScrollbar(gc, top, viewH, total, dTop)
  drawStatus(gc, H - STATUS_H)
end

-- ---------------------------------------------------------------------------
-- Help page
-- ---------------------------------------------------------------------------
local HELP = {
  { "h", "Settings page" },
  { "theme", "Dark or Light (black on white, TI style)" },
  { "graphics", "Fancy (animated) or Minimal (less lag)" },
  { "font", "Serif or TI sans" },
  { "math", "formulas on or off" },
  { "+ / -", "on Settings: chat text size (also in menu)" },
  { "clear", "Clear chat history (also: clear key on Chat)" },
  { "h", "Answers" },
  { "ctrl c", "copy the final answer, paste in Calculator" },
  { "copy", "type copy + enter: same thing" },
  { "", "Answers type out live; a garbled one is" },
  { "", "fixed by itself (asks the device again)" },
  { "h", "Tutor modes (AI page)" },
  { "solve", "full worked steps, ends with Answer:" },
  { "hint", "only the next nudge, no final answer" },
  { "check", "type problem + your answer, it grades it" },
  { "h", "Pages" },
  { "tab", "next page (Chat, Wi-Fi, AI, Settings, Help)" },
  { "shift tab", "previous page" },
  { "menu", "pages and quick actions" },
  { "h", "Chat" },
  { "type", "your question goes in the box" },
  { "enter", "send" },
  { "up down", "scroll a line" },
  { "left right", "scroll a page" },
  { "esc", "clear the box, or jump to newest" },
  { "clear", "with an empty box: clear chat history" },
  { "del", "delete a letter" },
  { "help", "type help + enter: device command list" },
  { "new", "type new + enter: clear chat (AI forgets)" },
  { "status", "device status   settings: all settings" },
  { "cmd ...", "raw device command, e.g. cmd ai test" },
  { "h", "Wi-Fi, AI and Settings pages" },
  { "up down", "pick a row" },
  { "enter", "connect / use / open" },
  { "del", "forget network / delete key" },
  { "esc", "back to Chat" },
  { "hotspot", "iPhone: keep Personal Hotspot screen open" },
  { "", "while scanning; Maximize Compatibility on" },
  { "h", "Typing passwords and keys" },
  { "shift", "then a letter = capital" },
  { "ctrl ?!", "punctuation like _ - @ #" },
  { "up", "show / hide what you typed" },
  { "ctrl v", "paste (copy the key from a Notes page)" },
  { "h", "First time setup" },
  { "phone", "Wi-Fi page: Set up from your phone (easiest)" },
  { "1", "Wi-Fi page: pick your network, type the password" },
  { "2", "AI page: pick Groq (free), type the key" },
  { "3", "get a free key at console.groq.com > API Keys" },
  { "tip", "long keys are easier from a PC: plug the device" },
  { "", "into a PC, open Arduino Serial Monitor, type MENU" },
  { "h", "Power and updates" },
  { "sleep", "Wi-Fi turns off when idle, wakes on a question" },
  { "update", "Settings page: Check for firmware update" },
  { "phone", "phone setup closes after 45 s if no phone joins" },
  { "backup", "if one AI is busy, another with a key answers" },
  { "h", "Device light (amber)" },
  { "3 blinks", "calculator asleep, open this document" },
  { "2 blinks", "awake, no Wi-Fi" },
  { "1 blink", "ready" },
  { "solid", "working" },
  { "h", "Closing" },
  { "ctrl w", "close this document (esc cannot close it)" },
  { "home", "leave it open and go to the home screen" },
  { "h", "About" },
  { "", "nternet-Link V5, open source: github.com/nspired-Hackers" },
  { "", "AI can make mistakes. Check important answers." },
  { "screen", "@screen" },
}

local function setTextSize(i, save)
  sizeIdx = math.max(1, math.min(#SIZES, i))
  FONT_AI, FONT_USER = SIZES[sizeIdx][1], SIZES[sizeIdx][2]
  for _, m in ipairs(S.msgs) do m.w = nil end   -- re-wrap the chat
  if save then pcall(function() var.store("nlink_textsize", sizeIdx) end) end   -- kept in the document
  redraw()
end
local function changeTextSize(d)
  setTextSize(sizeIdx + d, true)
  setStatus("Chat text size " .. FONT_AI .. (sizeIdx == 3 and " (default)" or ""), "ok")
end

local function drawHelp(gc)
  local top = HEADER + TABS + 2
  local viewH = H - top - 2
  local hs = smooth("help", S.helpScroll, 75)
  local y0 = top + 4 - hs
  local y = y0
  gc:clipRect("set", 0, top, W, viewH)

  for _, row in ipairs(HELP) do
    if row[1] == "h" then
      y = y + 4
      gc:setFont(SERIF, "b", 10); rgb(gc, C.text)
      gc:drawString(row[2], M + 2, y, "top")
      y = y + 16
    else
      if row[1] ~= "" then
        gc:setFont("sansserif", "b", 7)
        local label = fit(gc, row[1], 46)
        rgb(gc, C.card2); rrect(gc, M + 2, y, 52, 12, 3)
        rgb(gc, C.muted)
        gc:drawString(label, M + 2 + math.floor((52 - gc:getStringWidth(label)) / 2), y + 1, "top")
      end
      gc:setFont("sansserif", "r", 8); rgb(gc, C.text)
      local txt = row[2]
      if txt == "@screen" then txt = string.format("%d x %d px (handheld page: 318 x 212)", W, H) end
      gc:drawString(fit(gc, txt, W - M - 66), M + 60, y, "top")
      y = y + 14
    end
  end
  gc:clipRect("reset")
  local total = y - y0 + 8
  S.helpMax = math.max(0, total - viewH)
  drawScrollbar(gc, top, viewH, total, hs)
end

-- ---------------------------------------------------------------------------
-- Modals
-- ---------------------------------------------------------------------------
local function drawModal(gc, md, f)
  local x, y, w = M + 4, HEADER + TABS + 8 + math.floor((1 - f) * 10 + 0.5), W - 2 * M - 8
  gc:setFont("sansserif", "r", 9)
  local shown = md.text
  if md.masked and not md.show then shown = string.rep("*", #md.text) end
  local lines = charWrap(gc, shown .. "_", w - 20)
  while #lines > 4 do table.remove(lines, 1) end
  local fh = #lines * 12 + 8
  local h = 58 + fh
  rgb(gc, C.card); rrect(gc, x, y, w, h, 8)
  rgb(gc, C.line); rframe(gc, x, y, w, h, 8)
  gc:setFont(SERIF, "b", 10); rgb(gc, C.text)
  gc:drawString(fit(gc, md.title, w - 16), x + 8, y + 5, "top")
  gc:setFont("sansserif", "r", 8); rgb(gc, C.muted)
  gc:drawString(fit(gc, md.prompt, w - 16), x + 8, y + 21, "top")
  rgb(gc, C.bg); rrect(gc, x + 6, y + 34, w - 12, fh, 6)
  rgb(gc, C.accent); rframe(gc, x + 6, y + 34, w - 12, fh, 6)
  gc:setFont("sansserif", "r", 9); rgb(gc, C.text)
  for i, l in ipairs(lines) do gc:drawString(l, x + 12, y + 37 + (i - 1) * 12, "top") end
  gc:setFont("sansserif", "r", 7); rgb(gc, C.faint)
  local hint = "enter: OK   esc: cancel   " .. (md.masked and "up: show/hide   " or "") .. #md.text .. " chars"
  gc:drawString(hint, x + 8, y + 40 + fh, "top")
end

local function drawConfirm(gc, cf, f)
  local x, y, w = M + 14, HEADER + TABS + 30 + math.floor((1 - f) * 10 + 0.5), W - 2 * M - 28
  gc:setFont("sansserif", "r", 8)
  local lines = wrap(gc, cf.msg, w - 16)
  local h = 44 + #lines * 11
  rgb(gc, C.card); rrect(gc, x, y, w, h, 8)
  rgb(gc, C.err); rframe(gc, x, y, w, h, 8)
  gc:setFont(SERIF, "b", 10); rgb(gc, C.text)
  gc:drawString(cf.title, x + 8, y + 5, "top")
  gc:setFont("sansserif", "r", 8); rgb(gc, C.muted)
  for i, l in ipairs(lines) do gc:drawString(l, x + 8, y + 21 + (i - 1) * 11, "top") end
  gc:setFont("sansserif", "b", 8); rgb(gc, C.err)
  gc:drawString("enter: yes      esc: no", x + 8, y + h - 14, "top")
end

-- Drop down list: pick one option with up / down and enter (no typing)
local function drawPicker(gc, pk, f)
  local n = #pk.opts
  local w = W - 2 * M - 60
  local h = 26 + n * 16 + 14
  local x = math.floor((W - w) / 2)
  local y = HEADER + 10 + math.floor((1 - f) * 10 + 0.5)
  if y + h > H - 4 then y = H - 4 - h end
  rgb(gc, C.card); rrect(gc, x, y, w, h, 8)
  rgb(gc, C.accent); rframe(gc, x, y, w, h, 8)
  gc:setFont(SERIF, "b", 10); rgb(gc, C.text)
  gc:drawString(fit(gc, pk.title, w - 16), x + 8, y + 5, "top")
  for i, o in ipairs(pk.opts) do
    local ry = y + 24 + (i - 1) * 16
    if i == pk.sel then
      rgb(gc, C.card2); rrect(gc, x + 4, ry, w - 8, 15, 4)
      rgb(gc, C.accent); gc:fillRect(x + 7, ry + 3, 2, 9)
    end
    gc:setFont("sansserif", i == pk.sel and "b" or "r", 9); rgb(gc, C.text)
    gc:drawString(fit(gc, o[1], w - 40), x + 14, ry + 1, "top")
    if o[2] == pk.cur then
      gc:setFont("sansserif", "r", 7); rgb(gc, C.ok)
      gc:drawString("now", x + w - 28, ry + 3, "top")
    end
  end
  gc:setFont("sansserif", "r", 7); rgb(gc, C.faint)
  gc:drawString("up / down, enter: choose   esc: cancel", x + 8, y + h - 12, "top")
end

-- Phone setup QR: the device sends the module grid ("EVT PHONE QR <n> <hex>"); a phone
-- camera reading it offers to join the setup network, and the setup page opens by itself.
local QR_WHITE, QR_BLACK = { 255, 255, 255 }, { 0, 0, 0 }
local function drawQr(gc, ph, f)
  local qr = ph.qr
  local mod, quiet = (qr.n <= 33) and 3 or 2, 4
  local side = (qr.n + 2 * quiet) * mod
  local x, w = M + 4, W - 2 * M - 8
  local h = side + 16
  local y = HEADER + 6 + math.floor((1 - f) * 10 + 0.5)
  if y + h > H - 4 then y = H - 4 - h end
  rgb(gc, C.card); rrect(gc, x, y, w, h, 8)
  rgb(gc, C.accent); rframe(gc, x, y, w, h, 8)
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
      else
        c = c + 1
      end
    end
  end
  local tx = qx + side + 10
  local tw = x + w - tx - 8
  gc:setFont(SERIF, "b", 10); rgb(gc, C.text)
  gc:drawString(fit(gc, "Scan with your phone", tw), tx, y + 8, "top")
  gc:setFont("sansserif", "r", 8)
  local ty = y + 26
  local function para(text, col)
    rgb(gc, col)
    for _, l in ipairs(wrap(gc, text, tw)) do gc:drawString(l, tx, ty, "top"); ty = ty + 11 end
    ty = ty + 5
  end
  para("Point the camera at the code and tap Join. The setup page opens by itself (or open " .. ph.ip .. ").", C.muted)
  para("No camera? Join " .. ph.name .. ", password " .. ph.pass .. ".", C.muted)
  para("Closes by itself if no phone joins within 45 s.", C.warn)
  gc:setFont("sansserif", "r", 7); rgb(gc, C.faint)
  gc:drawString("esc: hide this code", tx, y + h - 16, "top")
end

-- closing leaves a "ghost" that fades out instead of vanishing
local function closeModal() if S.modal then S.ghost = { kind = "modal", d = S.modal, t0 = nowMs() }; S.modal = nil end end
local function closeConfirm() if S.confirm then S.ghost = { kind = "confirm", d = S.confirm, t0 = nowMs() }; S.confirm = nil end end

local function openModal(title, prompt, text, masked, done)
  S.modal = { title = title, prompt = prompt, text = text or "", masked = masked, show = false, done = done, born = nowMs() }
  redraw()
end
-- opts = { { "label", value }, ... }; done(value) runs on enter
local function openPicker(title, opts, cur, done)
  local sel = 1
  for i, o in ipairs(opts) do if o[2] == cur then sel = i end end
  S.pick = { title = title, opts = opts, cur = cur, sel = sel, done = done, born = nowMs() }
  redraw()
end
local function askConfirm(title, msg, yes)
  S.confirm = { title = title, msg = msg, yes = yes, born = nowMs() }
  redraw()
end

-- ---------------------------------------------------------------------------
-- Paint
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- Opening animation (2.5 s):
--   0.0 to 1.5 s  big ripple spins in the centre, slows, and turns into the gear
--   1.5 to 2.5 s  the gear shrinks and flies to the header corner while the
--                 rest of the screen fades in
-- ---------------------------------------------------------------------------
local INTRO_SPIN = 1.5      -- seconds of spinning in the centre
local INTRO_MS = 2500       -- spin + 1 s fly to the corner while the GUI fades in
local function ease(t) t = math.max(0, math.min(1, t)); return t * t * (3 - 2 * t) end
local function easeOut(t) t = math.max(0, math.min(1, t)); return 1 - (1 - t) ^ 3 end

local function introLogo(gc, t)
  local cx, cy = W / 2, H / 2 - 6
  -- one turn that eases to a stop exactly on the gear's resting angle
  local ph = 2 * math.pi * easeOut(math.min(t / 1.55, 1))
  -- ripple (2) until 0.7 s, morph to the gear by 1.15 s, gear -> logo by 1.55 s
  local lv
  if t < 0.7 then lv = 2
  elseif t < 1.15 then lv = 2 - smoothstep((t - 0.7) / 0.45)
  elseif t < 1.55 then lv = 1 - (t - 1.15) / 0.4
  else lv = 0 end
  local p = ease((t - INTRO_SPIN) / 1.0)          -- then glide into the header corner
  local x = cx + (10 - cx) * p
  local y = cy + (10 - cy) * p
  local r = 28 + (6 - 28) * p
  local old = FADE
  FADE = 1
  drawMark(gc, x, y, r, C.accent, lv, ph, 1, 64 + (18 - 64) * p)
  pen(gc, "thin")
  FADE = old
end

-- a gc that draws everything dx pixels to the right (page slide). Clipping stays put.
local SHIFT_ARGS = { drawString = { 2 }, fillRect = { 1 }, drawRect = { 1 }, fillArc = { 1 }, drawArc = { 1 },
                     drawImage = { 2 }, drawLine = { 1, 3 } }
local function shiftedGc(gc, dx)
  return setmetatable({}, { __index = function(t, k)
    local idx, fn = SHIFT_ARGS[k], nil
    if k == "fillPolygon" or k == "drawPolyLine" then
      fn = function(_, pts)
        local q = {}
        for i = 1, #pts do q[i] = (i % 2 == 1) and pts[i] + dx or pts[i] end
        return gc[k](gc, q)
      end
    elseif idx then
      fn = function(_, ...)
        local a, n = { ... }, select("#", ...)
        for _, i in ipairs(idx) do if a[i] then a[i] = a[i] + dx end end
        return gc[k](gc, unpack(a, 1, n))
      end
    else
      fn = function(_, ...) return gc[k](gc, ...) end
    end
    rawset(t, k, fn)
    return fn
  end })
end

-- something started moving: switch to the fast tick right away (no wait for the slow one)
local function endFrame()
  ANIM.wasBusy = ANIM.busy
  S.lastPaint = nowMs()
end

function on.paint(gc)
  W, H = platform.window:width(), platform.window:height()
  -- frame bookkeeping: time since the last frame drives every animation
  local now = nowMs()
  -- after a still spell the first frame of a new movement uses one nominal step,
  -- so nothing jumps; a slow frame counts at most 100 ms
  ANIM.dt = (ANIM.last and ANIM.wasBusy) and math.max(0, math.min(100, now - ANIM.last)) or 20
  ANIM.last = now
  ANIM.busy = false
  -- logo state glides toward: ripple while working, logo when idle (0.7 s each way)
  local target = ((S.thinking or S.scanning) and not S.minimal) and 2 or 0   -- (the minimal logo never moves)
  local lv = S.lv or 0
  if lv ~= target then
    local step = ANIM.dt / 350
    lv = target > lv and math.min(target, lv + step) or math.max(target, lv - step)
    ANIM.busy = true
  end
  S.lv = lv
  if lv > 0 then
    S.phase = S.phase + ANIM.dt * 0.0015 * math.min(1, lv + 0.3)   -- spins up / down with it
    ANIM.busy = true
  else
    S.phase = 0
  end

  -- the intro runs on the frame clock (each frame counts at most 100 ms), not the wall
  -- clock, so a stall pauses it instead of skipping it to the end
  if S.introT then S.introMs = (S.introMs or 0) + ANIM.dt end
  local t = S.introT and S.introMs / 1000 or nil
  -- (never longer than 3x its length on the wall clock, however slow the frames)
  if t and (t >= INTRO_MS / 1000 or nowMs() - S.introT > 3 * INTRO_MS) then S.introT, t = nil, nil end
  if t and t < INTRO_SPIN then
    FADE = 1
    rgb(gc, C.bg); gc:fillRect(0, 0, W, H)
    introLogo(gc, t)
    ANIM.busy = true
    endFrame()
    return
  end
  local base = t and ease(t - INTRO_SPIN) or 1
  if t then ANIM.busy = true end
  -- page content slides + fades in on a page change (ease out: quick start, soft landing)
  local pp = 1
  if S.pageT and not S.minimal then
    local raw = (nowMs() - S.pageT) / 280
    if raw < 1 then ANIM.busy = true; pp = 1 - (1 - math.max(0, raw)) ^ 3 end
  end
  FADE = base * (0.25 + 0.75 * pp)
  rgb(gc, C.bg); gc:fillRect(0, 0, W, H)
  local hdrGc = gc
  local dx = math.floor((1 - pp) * 26 * (S.pageDir or 1) + 0.5)
  if dx ~= 0 then gc = shiftedGc(gc, dx) end
  if S.page == "chat" then drawChat(gc)
  elseif S.page == "wifi" then
    local card = S.wifi.up and { color = C.ok, text = "Connected: " .. S.wifi.ssid .. "  " .. S.wifi.rssi }
                 or S.wifi.sleep and { color = C.faint, text = "Asleep to save battery (wakes when you ask)" }
                 or { color = C.warn, text = link.connected and "Not connected to Wi-Fi" or "Device not connected" }
    drawList(gc, wifiRows(), "wifiSel", "wifiTop", card)
  elseif S.page == "ai" then
    local a = activeAi()
    local card = a and { color = a.haskey and C.ok or C.warn, text = "Active: " .. a.name .. "  " .. a.model }
                 or { color = C.warn, text = link.connected and "Loading..." or "Device not connected" }
    drawList(gc, aiRows(), "aiSel", "aiTop", card)
  elseif S.page == "settings" then
    drawList(gc, settingsRows(), "setSel", "setTop", nil)
  else drawHelp(gc) end
  gc = hdrGc
  FADE = base
  drawHeader(gc)
  if S.ghost then                               -- a closing popup fades out
    local p = since(S.ghost.t0, 150)
    if p >= 1 then S.ghost = nil
    else
      local g = S.ghost
      local f = 1 - 0.65 * p
      withFade(f, function()
        if g.kind == "modal" then drawModal(gc, g.d, f) else drawConfirm(gc, g.d, f) end
      end)
    end
  end
  -- popups start a third visible (a fully faded panel would just be a blank hole)
  if S.modal then local f = 0.35 + 0.65 * since(S.modal.born, 180); withFade(f, function() drawModal(gc, S.modal, f) end) end
  if S.confirm then local f = 0.35 + 0.65 * since(S.confirm.born, 180); withFade(f, function() drawConfirm(gc, S.confirm, f) end) end
  if S.pick then local f = 0.35 + 0.65 * since(S.pick.born, 180); withFade(f, function() drawPicker(gc, S.pick, f) end) end
  if S.qrShow and S.phone and S.phone.qr then
    local f = 0.35 + 0.65 * since(S.qrShow.born, 180)
    withFade(f, function() drawQr(gc, S.phone, f) end)
  end
  if t then introLogo(gc, t) end
  FADE = 1
  endFrame()
end

-- ---------------------------------------------------------------------------
-- Device traffic
-- ---------------------------------------------------------------------------
local function parseWifiLine(text)   -- "WIFI OK ssid ip -51dBm" / "WIFI DOWN reason"
  if text:sub(1, 8) == "WIFI OK " then
    local rest = text:sub(9)
    local ssid, ip, rssi = rest:match("^(.*) (%S+) (%S+)$")
    S.wifi = { up = true, ssid = ssid or rest, ip = ip or "", rssi = rssi or "" }
    for _, n in ipairs(S.saved) do n.cur = (n.ssid == S.wifi.ssid) end
    return true
  elseif text:sub(1, 10) == "WIFI SLEEP" then
    S.wifi = { up = false, sleep = true, ssid = "", ip = "", rssi = "" }
    for _, n in ipairs(S.saved) do n.cur = false end
    return true
  elseif text:sub(1, 9) == "WIFI DOWN" then
    S.wifi = { up = false, ssid = "", ip = "", rssi = "" }
    for _, n in ipairs(S.saved) do n.cur = false end
    return true
  end
  return false
end

local function refreshWifi(scan)
  link:command("NETS")
  if scan then S.scanning = true; link:command("SCANT") end
end
local function refreshAi() link:command("AI LIST"); link:command("PREFS") end

local function parsePrefs(text)   -- "PREFS mode=solve,stream=on,fallback=on,sleep=10,effort=low,fw=5.2.0"
  S.prefs = S.prefs or {}
  for k, v in text:sub(7):gmatch("(%w+)=([^,]*)") do S.prefs[k] = v end
  redraw()
end

-- "Answer: 3*x^2" (or the last line) of the newest answer, ready to paste
local function lastAnswer()
  for i = #S.msgs, 1, -1 do
    local m = S.msgs[i]
    if m.role == "assistant" then
      local final
      for line in (m.text .. "\n"):gmatch("(.-)\n") do
        local a = line:match("^%s*[Ff]inal [Aa]nswer%s*:%s*(.-)%s*$") or line:match("^%s*[Aa]nswer%s*:%s*(.-)%s*$")
        if a and a ~= "" then final = a end
      end
      if not final then
        for line in (m.text .. "\n"):gmatch("(.-)\n") do if trim(line) ~= "" then final = trim(line) end end
      end
      return final, m.text
    end
  end
end

local function copyAnswer(whole)
  local final, all = lastAnswer()
  if not final then setStatus("No answer to copy yet", "warn") return end
  final = TeX.plainText(final)
  local text = whole and TeX.plainText(all) or final
  local ok = pcall(function() clipboard.addText(text) end)
  if ok then
    setStatus(whole and "Copied the whole answer" or ("Copied: " .. final .. "   (ctrl v in a Calculator page)"), "ok")
  else
    setStatus("Copy is not available on this OS", "err")
  end
end

local function onResult(body, cmd)
  if not cmd then return end   -- late duplicate with nothing waiting for it: ignore
  if cmd:sub(1, 4) == "ASK " then
    S.thinking, S.receiving = false, 0
    if S.streamMsg then                          -- verified text replaces what streamed in
      S.streamMsg.text, S.streamMsg.w, S.streamMsg.streaming = body, nil, false
      S.streamMsg = nil
      saveChat()
    else
      addMsg("assistant", body)
    end
    if S.via then addMsg("sys", "answered by " .. S.via .. " (backup AI)"); S.via = nil end
    setStatus("")
  elseif cmd == "UPDATE INSTALL" or cmd == "UPDATE CHECK" then
    addMsg("sys", body)
  elseif cmd == "NETS" then
    S.saved = {}
    for line in (body .. "\n"):gmatch("(.-)\n") do
      local cur, ssid = line:match("^(%d)\t(.*)$")
      if ssid then S.saved[#S.saved + 1] = { ssid = ssid, cur = cur == "1" } end
    end
    for _, n in ipairs(S.nearby) do   -- keep the nearby list's "saved" tags in sync
      n.saved = false
      for _, sv in ipairs(S.saved) do if sv.ssid == n.ssid then n.saved = true end end
    end
    redraw()
  elseif cmd == "SCANT" then
    S.scanning, S.scanned, S.nearby = false, true, {}
    for line in (body .. "\n"):gmatch("(.-)\n") do
      local rssi, sec, sav, ssid = line:match("^(%-?%d+)\t(%d)\t(%d)\t(.*)$")
      if ssid then
        S.nearby[#S.nearby + 1] = { ssid = ssid, rssi = tonumber(rssi), secure = sec == "1", saved = sav == "1" }
      end
    end
    setStatus("Found " .. #S.nearby .. " networks", "ok")
  elseif cmd == "AI LIST" then
    S.ais = {}
    for line in (body .. "\n"):gmatch("(.-)\n") do
      local id, name, hk, act, model, blurb = line:match("^([^\t]*)\t([^\t]*)\t(%d)\t(%d)\t([^\t]*)\t(.*)$")
      if id then
        S.ais[#S.ais + 1] = { id = id, name = name, haskey = hk == "1", active = act == "1", model = model, blurb = blurb }
      end
    end
    redraw()
  else
    S.thinking = false
    addMsg("sys", body)   -- HELP, CFG LIST, INFO ... shown in the chat
  end
end

local function phoneOn(rest)
  local name, pw, ip = rest:match("^([^\t]*)\t([^\t]*)\t(.*)$")
  local qr = S.phone and S.phone.qr
  S.phone = { name = name or "nternet-Setup", pass = pw or "", ip = ip or "192.168.4.1", qr = qr }
  S.wifiSel, S.aiSel, S.wifiTop, S.aiTop = 1, 1, 0, 0     -- scroll up so the instructions show
  setStatus("Phone setup is on", "ok")
end

-- "PHONE QR 29 FE0B..." -> { n = 29, bits = { [1] = true, ... } } (row by row, 1 = dark)
local function parseQr(rest)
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

local function closeQr()
  if S.qrShow then S.qrShow = nil; redraw(); return true end
end

local function onStatus(text, cmd, progress)
  cmd = cmd or ""
  if progress then
    if text == "THINKING" then S.thinking = true; setStatus("")
    elseif text == "SCANNING" then S.scanning = true; setStatus("Scanning for Wi-Fi...", "info")
    elseif text == "WAITING FOR WIFI" then S.thinking = true; setStatus("Waiting for Wi-Fi...", "warn")
    elseif text == "WAKING WIFI" then S.thinking = true; S.wifi.sleep = false; setStatus("Waking Wi-Fi...", "info")
    elseif text:sub(1, 8) == "FALLBACK" then
      S.via = text:sub(10)
      local a = activeAi()
      setStatus((a and a.name or "AI") .. " is busy, trying " .. S.via .. "...", "warn")
    elseif text:sub(1, 8) == "UPDATING" then setStatus("Updating firmware: " .. text:sub(10) .. "  (keep it plugged in)", "warn")
    elseif text == "REPAIRING" then setStatus("Fixing a garbled reply...", "warn")
    else setStatus(text:sub(1, 1) .. text:sub(2):lower() .. "...", "info") end
    redraw()
    return
  end
  if parseWifiLine(text) then
    setStatus("Wi-Fi connected: " .. S.wifi.ssid, "ok")
    refreshWifi(false)
  elseif text:sub(1, 9) == "WIFI FAIL" then
    setStatus("Could not connect: wrong password or out of range", "err")
    refreshWifi(false)
  elseif text:sub(1, 7) == "FORGOT " or text:sub(1, 14) == "WIFI RESTORED" then
    setStatus(text:sub(1, 7) == "FORGOT " and ("Forgot " .. text:sub(8)) or "All saved networks erased", "ok")
    refreshWifi(false)
  elseif text:sub(1, 3) == "AI " or text == "API KEYS ERASED" then
    local pretty = text
    if text:sub(1, 6) == "AI NOW" then pretty = "Now using " .. text:sub(8)
    elseif text:sub(1, 5) == "AI OK" then pretty = "Works! " .. text:sub(7) end
    setStatus(pretty, (text:find("warning") and "warn") or "ok")
    refreshAi()
  elseif text == "CLEARED" then
    S.msgs = {}; S.scroll = 0; S.stick = true; saveChat()
    setStatus("New chat", "ok")
  elseif text == "PONG" then
    setStatus("Pong: device link OK", "ok")
  elseif text:sub(1, 6) == "PREFS " then
    parsePrefs(text)
  elseif text:sub(1, 5) == "MODE " then
    S.prefs = S.prefs or {}; S.prefs.mode = text:sub(6)
    setStatus("Tutor mode: " .. S.prefs.mode, "ok")
  elseif text:sub(1, 7) == "OK llm." or text:sub(1, 13) == "OK wifi.sleep" then
    link:command("PREFS")
    setStatus(text:sub(4), "ok")
  elseif text:sub(1, 9) == "PHONE ON " then
    phoneOn(text:sub(10))
  elseif text == "PHONE OFF" then
    S.phone, S.qrShow = nil, nil; setStatus("Phone setup closed", "info")
  elseif text:sub(1, 16) == "UPDATE AVAILABLE" then
    local v = text:match("AVAILABLE (%S+)") or "?"
    setStatus("Firmware " .. v .. " is available", "ok")
    askConfirm("Firmware " .. v .. " available", NLINK_LOADER and
      ("Install it now? About a minute; keep it plugged in. The calculator app updates itself after.")
      or ("Install it on the device now? About a minute; keep it plugged in. Then load calculator app " .. v .. " too (the update cannot change this document)."), function()
      link:command("UPDATE INSTALL")
    end)
  elseif text:sub(1, 10) == "UP TO DATE" then
    setStatus("Firmware is up to date (" .. text:sub(12) .. ")", "ok")
  elseif text:sub(1, 11) == "UPDATE DONE" then
    setStatus("Updated! The device is restarting...", "ok")
    local v = text:match("DONE (%S+)") or "?"
    v = v:gsub(",$", "")
    if NLINK_LOADER then
      addMsg("sys", "Device updated to " .. v .. ". When it is back, the calculator app " .. v ..
             " loads from it by itself.")
    else
      addMsg("sys", "Device updated to " .. v .. ". Now load the matching calculator app (nlink_v5_calc " .. v ..
             ") into this document; the update only changes the device.")
    end
  else
    if cmd:sub(1, 3) == "CFG" or cmd == "STAT" then addMsg("sys", text) end
    setStatus(text, "info")
  end
  S.thinking = false
  redraw()
end

local function onError(text, cmd)
  cmd = cmd or ""
  S.thinking, S.receiving = false, 0
  if cmd == "SCANT" then S.scanning = false end
  if cmd:sub(1, 4) == "ASK " then
    if S.streamMsg then S.streamMsg.streaming = false; S.streamMsg = nil end   -- keep what arrived
    S.via = nil
    addMsg("err", text)
  end
  setStatus(text, "err")
end

local linkHandlers = {
  onConn = function(up, why)
    if up then setStatus("Device found, saying hello...", "info")
    else
      S.ready, S.thinking, S.scanning = false, false, false
      S.wifi = { up = false, ssid = "", ip = "", rssi = "" }
      S.ais, S.saved = {}, {}
      setStatus("Device disconnected (" .. tostring(why) .. ")", "err")
    end
  end,
  onReady = function(ver, caps)
    -- caps: "wifi,chat,multi,boot=brownout,up=3"; a fresh boot mid chat means the AI forgot it
    local boot = (caps or ""):match("boot=([%w]+)")
    local up = tonumber((caps or ""):match("up=(%d+)") or "")
    if S.everReady and up and up < 120 and #S.msgs > 0 then
      local why = (boot == "brownout") and "power dipped (brownout)" or ("reason: " .. tostring(boot))
      addMsg("err", "The device restarted, " .. why .. ". The AI no longer remembers this chat.")
    end
    local hist = tonumber((caps or ""):match("hist=(%d+)") or "")
    if S.restored and S.restored > 0 and hist == 0 and not S.toldForgot then
      S.toldForgot = true
      addMsg("sys", "Earlier messages are shown, but the AI does not remember them. Type new to start fresh.")
    end
    S.prefs = S.prefs or {}
    S.prefs.mode = (caps or ""):match("mode=(%a+)") or S.prefs.mode
    S.everReady = true
    S.ready, S.fw = true, ver
    if ver ~= APP_VERSION and S.warnedVer ~= ver then   -- the pair must match
      S.warnedVer = ver
      if NLINK_LOADER and NLINK_LOADER.reload and S.reloadedFor ~= ver then
        -- the board has a different app (it updated itself): fetch it and restart with it
        S.reloadedFor = ver
        saveChat()
        NLINK_LOADER.reload()
        return
      end
      addMsg("err", "Version mismatch: this calculator app is " .. APP_VERSION .. ", the device has " .. ver ..
             ". Use the firmware and calculator app with the same number.")
    end
    setStatus("Connected to nternet-Link " .. ver, "ok")
    refreshAi()
    refreshWifi(false)
  end,
  onEvent = function(text)
    if text == "PHONE SAVED" then
      setStatus("Saved from your phone", "ok"); refreshAi(); refreshWifi(false); return
    elseif text == "PHONE OFF" or text:sub(1, 10) == "PHONE OFF " then
      local why = text:sub(11)
      S.phone, S.qrShow = nil, nil
      setStatus(why == "no phone" and "Phone setup closed: no phone joined in 45 s (Wi-Fi page to retry)"
                or why == "done" and "Phone setup finished and closed" or "Phone setup closed", "info")
      redraw(); return
    elseif text:sub(1, 9) == "PHONE ON " then
      phoneOn(text:sub(10)); redraw(); return
    elseif text:sub(1, 9) == "PHONE QR " then
      local qr = parseQr(text:sub(10))
      if qr then
        S.phone = S.phone or { name = "nternet-Setup", pass = "", ip = "192.168.4.1" }
        S.phone.qr = qr
        S.qrShow = { born = nowMs() }
      end
      redraw(); return
    end
    if parseWifiLine(text) then
      for _, n in ipairs(S.saved) do n.cur = (S.wifi.up and n.ssid == S.wifi.ssid) end
      redraw()
    end
  end,
  onStatus = onStatus,
  onProgress = function(got, cmd, body)
    if not (cmd and cmd:sub(1, 4) == "ASK ") then return end
    S.thinking, S.receiving = true, got
    if body and body ~= "" then                  -- show the answer as it types out
      if not S.streamMsg then
        S.streamMsg = addMsg("assistant", body)
        S.streamMsg.streaming = true
      else
        S.streamMsg.text, S.streamMsg.w = body, nil
      end
    end
    redraw()
  end,
  onResult = onResult,
  onError = onError,
  onLog = function(text) end,
}
-- Started from the loader (nlink_v5.tns): take over its link to the board instead of
-- opening a second one. Standalone script: open our own.
if NLINK_HANDOFF then
  link = NLINK_HANDOFF
  link.handlers = linkHandlers
else
  link = NLink.new(linkHandlers)
end

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------
local function goPage(p)
  if p ~= S.page then                            -- new page slides + fades in from the side it is on
    local from, to = 1, 1
    for i, q in ipairs(PAGES) do if q == S.page then from = i end; if q == p then to = i end end
    S.pageT, S.pageDir = nowMs(), (to >= from) and 1 or -1
    if math.abs(to - from) == #PAGES - 1 then S.pageDir = -S.pageDir end   -- wrapping round
  end
  S.page = p
  S.modal, S.confirm, S.ghost, S.pick = nil, nil, nil, nil
  if p == "wifi" and link.connected and S.ready and not S.scanning then
    refreshWifi(not S.scanned)
  elseif p == "ai" and link.connected and S.ready then
    refreshAi()
  end
  redraw()
end

local function cyclePage(dir)
  for i, p in ipairs(PAGES) do
    if p == S.page then goPage(PAGES[(i - 1 + dir) % #PAGES + 1]) return end
  end
end

local function newChat()
  S.msgs = {}; S.scroll = 0; S.stick = true; S.restored = 0
  saveChat()
  link:command("NEWCHAT")
  setStatus("Chat history cleared", "ok")
  redraw()
end
-- the easy way in (Settings row, menu, clear key): asks first, nothing typed needed
local function askClearChat()
  if #S.msgs == 0 then setStatus("The chat is already empty", "info") return end
  askConfirm("Clear chat history", "Delete every message from this document? The AI also forgets the conversation.", newChat)
end

-- Words that run commands instead of asking the AI (the keypad has no "/").
-- Whole message only, so "help me with this integral" still goes to the AI.
local WORDS = {
  ["help"] = "HELP", ["commands"] = "HELP", ["status"] = "STAT", ["stat"] = "STAT",
  ["settings"] = "CFG LIST", ["ping"] = "PING",
  ["hint mode"] = "MODE hint", ["solve mode"] = "MODE solve", ["check mode"] = "MODE check",
  ["update"] = "UPDATE CHECK", ["phone"] = "PHONE", ["wake"] = "WAKE",
}

local function sendChat()
  local text = trim(S.input)
  if text == "" then return end
  local lowAll = text:lower()
  if lowAll == "new" or lowAll == "new chat" or lowAll == "newchat" or lowAll == "clear" then
    S.input = ""; newChat(); return
  end
  if lowAll == "copy" then S.input = ""; copyAnswer(false); redraw() return end
  if WORDS[lowAll] then
    S.input = ""
    addMsg("sys", "> " .. lowAll)
    link:command(WORDS[lowAll])
    redraw()
    return
  end
  -- raw device command: "cmd cfg list" (or "/cfg list" if you can type a slash)
  if lowAll:sub(1, 4) == "cmd " then text = "/" .. trim(text:sub(5)) end
  if text:sub(1, 1) == "/" then
    local cmd = text:sub(2)
    local low = cmd:lower()
    if low == "new" or low == "newchat" then S.input = ""; newChat(); return end
    if low == "reconnect" then S.input = ""; link:reconnect(); return end
    if low == "wifi" then S.input = ""; goPage("wifi"); return end
    if low == "ai" then S.input = ""; goPage("ai"); return end
    addMsg("sys", "> " .. cmd)
    if link:command(cmd) then S.input = "" end
  else
    if not link.connected then setStatus("Device not connected", "err") return end
    local a = activeAi()
    if a and not a.haskey then setStatus("No key for " .. a.name .. ": tab to the AI page", "warn") end
    addMsg("user", text)
    if link:ask(text) then S.input = ""; S.thinking = true; setStatus("") end
  end
  redraw()
end

local function joinNetwork(ssid, secure, saved)
  if saved then
    setStatus("Connecting to " .. ssid .. "...", "info")
    link:command("NET JOIN " .. ssid)
  elseif not secure then
    setStatus("Connecting to " .. ssid .. "...", "info")
    link:command("WIFI " .. ssid .. "\t")
  else
    openModal("Join " .. ssid, "Type the Wi-Fi password", "", true, function(pw)
      setStatus("Connecting to " .. ssid .. "...", "info")
      link:command("WIFI " .. ssid .. "\t" .. pw)
    end)
  end
end

local function addKeyFlow(a)
  local function askKey()
    openModal(a.name .. " API key", "Type or paste (ctrl v) your " .. a.name .. " key", "", true, function(k)
      k = trim(k)
      if k == "" and a.id ~= "custom" then setStatus("No key entered", "warn") return end
      if k ~= "" then link:command("AI KEY " .. a.id .. " " .. k) end
      link:command("AI USE " .. a.id)
    end)
  end
  if a.id == "custom" then
    openModal("Custom server", "Base URL, e.g. http://192.168.1.50:11434/v1", "http://", false, function(url)
      link:command("AI BASE custom " .. trim(url))
      openModal("Custom server", "Model name (as the server calls it)", a.model or "", false, function(m)
        if trim(m) ~= "" then link:command("AI MODEL custom " .. trim(m)) end
        askKey()
      end)
    end)
  else
    askKey()
  end
end

-- Display settings, kept in the document (var.store), like the text size
-- Three separate choices: graphics (fancy / minimal), theme (dark / light), font (serif / TI sans)
local function setMinimal(on, save)
  S.minimal = on and true or false
  if S.minimal then S.introT = nil; S.pageT = nil; ANIM.v = {} end
  if save then
    pcall(function() var.store("nlink_minimal", S.minimal and 1 or 0) end)
    setStatus(S.minimal and "Graphics: minimal (no animations)" or "Graphics: fancy", "ok")
  end
  redraw()
end
local function setLight(on, save)
  S.light = on and true or false
  for k, v in pairs(S.light and THEMES.ti or THEMES.otter) do C[k] = v end
  if save then
    pcall(function() var.store("nlink_theme", S.light and 1 or 0) end)
    setStatus(S.light and "Theme: light" or "Theme: dark", "ok")
  end
  redraw()
end
local function setSans(on, save)
  S.sans = on and true or false
  SERIF = S.sans and "sansserif" or "serif"
  FONT_FAMILY = SERIF
  for _, m in ipairs(S.msgs) do m.w = nil end
  if save then
    pcall(function() var.store("nlink_font", S.sans and 1 or 0) end)
    setStatus(S.sans and "Font: TI sans" or "Font: serif", "ok")
  end
  redraw()
end
local function setPretty(on, save)
  S.pretty = on and true or false
  for _, m in ipairs(S.msgs) do m.w = nil end
  if save then
    pcall(function() var.store("nlink_math", S.pretty and 1 or 0) end)
    setStatus(S.pretty and "Math shown as formulas" or "Math shown as plain text", "ok")
  end
  redraw()
end

nlinkDebug.setMinimal, nlinkDebug.setPretty = setMinimal, setPretty
nlinkDebug.setLight, nlinkDebug.setSans = setLight, setSans

local function activateRow()
  if S.page == "wifi" then
    local r = wifiRows()[S.wifiSel]
    if not r then return end
    if r.kind == "saved" then joinNetwork(r.ssid, true, true)
    elseif r.kind == "near" then joinNetwork(r.ssid, r.secure, r.saved)
    elseif r.act == "scan" then S.scanning = true; S.nearby = {}; link:command("SCANT")
    elseif r.act == "phone" then link:command("PHONE")
    elseif r.act == "phonestop" then link:command("PHONE STOP")
    elseif r.act == "phoneqr" then S.qrShow = { born = nowMs() }; redraw()
    elseif r.act == "wake" then link:command("WAKE")
    elseif r.act == "sleep" then
      openPicker("Wi-Fi sleep when idle", { { "after 5 min", 5 }, { "after 10 min", 10 }, { "after 30 min", 30 },
                 { "after 60 min", 60 }, { "never (uses more battery)", 0 } },
                 S.prefs and tonumber(S.prefs.sleep) or 10,
                 function(v) link:command("CFG SET wifi.sleep " .. v) end)
    elseif r.act == "hidden" then
      openModal("Hidden network", "Type the exact network name", "", false, function(ssid)
        ssid = trim(ssid)
        if ssid ~= "" then joinNetwork(ssid, true, false) end
      end)
    elseif r.act == "restore" then
      askConfirm("Wi-Fi restore", "Forget ALL saved networks and passwords on the device?", function()
        link:command("NET CLEAR")
      end)
    end
  elseif S.page == "settings" then
    local r = settingsRows()[S.setSel]
    if not r then return end
    if r.act == "minimal" then setMinimal(not S.minimal, true)
    elseif r.act == "light" then setLight(not S.light, true)
    elseif r.act == "sans" then setSans(not S.sans, true)
    elseif r.act == "pretty" then setPretty(not S.pretty, true)
    elseif r.act == "textsize" then changeTextSize(sizeIdx >= #SIZES and (1 - sizeIdx) or 1)
    elseif r.act == "clear" then askClearChat()
    elseif r.act == "copyall" then copyAnswer(true)
    elseif r.act == "update" then setStatus("Checking for updates...", "info"); link:command("UPDATE CHECK")
    elseif r.act == "stat" then goPage("chat"); addMsg("sys", "> status"); link:command("STAT")
    elseif r.act == "reconnect" then link:reconnect(); setStatus("Searching...", "info")
    end
  elseif S.page == "ai" then
    local r = aiRows()[S.aiSel]
    if not r then return end
    if r.kind == "ai" then
      local a = r.ai
      if not a.haskey then addKeyFlow(a)
      elseif a.active then setStatus(a.name .. " is already active. del deletes its key.", "info")
      else link:command("AI USE " .. a.id) end
    elseif r.act == "model" then
      local a = activeAi()
      if not a then return end
      openModal("Model for " .. a.name, "Model name (empty = default)", a.model, false, function(m)
        link:command("AI MODEL " .. a.id .. " " .. (trim(m) == "" and "-" or trim(m)))
      end)
    elseif r.act == "phone" then link:command("PHONE")
    elseif r.act == "mode" then
      local nxt = { solve = "hint", hint = "check", check = "solve" }
      link:command("MODE " .. (nxt[(S.prefs or {}).mode or "solve"] or "solve"))
    elseif r.act == "stream" then
      link:command("CFG SET llm.stream " .. (((S.prefs or {}).stream == "off") and "on" or "off"))
    elseif r.act == "fallback" then
      link:command("CFG SET llm.fallback " .. (((S.prefs or {}).fallback == "off") and "on" or "off"))
    elseif r.act == "test" then
      setStatus("Testing...", "info")
      link:command("AI TEST")
    elseif r.act == "effort" then
      openPicker("Reasoning effort", { { "low (fastest)", "low" }, { "medium", "medium" },
                 { "high (slower, smarter)", "high" }, { "off (models without reasoning)", "off" } },
                 (S.prefs or {}).effort or "low",
                 function(v) link:command("CFG SET llm.effort " .. v) end)
    elseif r.act == "reset" then
      askConfirm("API reset", "Delete ALL saved API keys from the device?", function()
        link:command("AI CLEAR")
      end)
    end
  end
end

local function deleteRow()
  if S.page == "wifi" then
    local r = wifiRows()[S.wifiSel]
    if r and (r.kind == "saved" or (r.kind == "near" and r.saved)) then
      askConfirm("Forget network", "Forget " .. r.ssid .. " and its password?", function()
        link:command("NET FORGET " .. r.ssid)
      end)
    end
  elseif S.page == "ai" then
    local r = aiRows()[S.aiSel]
    if r and r.kind == "ai" and r.ai.haskey then
      askConfirm("Delete key", "Delete the saved " .. r.ai.name .. " key?", function()
        link:command("AI FORGET " .. r.ai.id)
      end)
    end
  end
end

local function moveSel(dir)
  local rows = S.page == "wifi" and wifiRows() or S.page == "settings" and settingsRows() or aiRows()
  local key = S.page == "wifi" and "wifiSel" or S.page == "settings" and "setSel" or "aiSel"
  local i = S[key]
  if not rows[i] or not selectable(rows[i]) then
    -- selection sits on a heading (fresh page): first press lands on the first real row
    for j = 1, #rows do if selectable(rows[j]) then S[key] = j; redraw() return end end
    return
  end
  for _ = 1, #rows do
    i = i + dir
    if i < 1 or i > #rows then return end
    if selectable(rows[i]) then S[key] = i; redraw() return end
  end
end

-- ---------------------------------------------------------------------------
-- Keys
-- ---------------------------------------------------------------------------
local function chatLines() return 14 end

local function skipIntro()
  if S.introT then
    S.introT = nil
    redraw()
    return true
  end
end

-- an open drop down list takes every key; true = handled
local function pickerKey(k)
  local pk = S.pick
  if not pk then return false end
  if k == "up" then pk.sel = (pk.sel - 2) % #pk.opts + 1
  elseif k == "down" then pk.sel = pk.sel % #pk.opts + 1
  elseif k == "enter" then S.pick = nil; pk.done(pk.opts[pk.sel][2])
  elseif k == "esc" then S.pick = nil; setStatus("Cancelled", "info") end
  redraw()
  return true
end

function on.charIn(ch)
  if skipIntro() then return end
  if pickerKey("char") then return end
  if closeQr() then return end
  if S.confirm then return end
  if S.modal then
    if #S.modal.text < 200 then S.modal.text = S.modal.text .. ch end
    redraw() return
  end
  if S.page == "chat" then
    if #S.input < 900 then S.input = S.input .. ch end
    redraw()
  elseif S.page == "settings" and (ch == "+" or ch == "-" or ch == "\226\136\146" or ch == "\226\128\147") then
    -- + and - (also the (-) negative key) change the chat text size
    changeTextSize(ch == "+" and 1 or -1)
  elseif S.page == "help" then
    return
  else
    -- typing on a list page starts a chat message
    S.page = "chat"; S.input = S.input .. ch; redraw()
  end
end

function on.backspaceKey()
  if pickerKey("del") then return end
  if closeQr() then return end
  if S.confirm then return end
  if S.modal then S.modal.text = S.modal.text:sub(1, -2); redraw() return end
  if S.page == "chat" then S.input = S.input:sub(1, -2); redraw()
  else deleteRow() end
end

function on.clearKey()
  if pickerKey("clear") then return end
  if closeQr() then return end
  if S.confirm then return end
  if S.modal then S.modal.text = ""; redraw() return end
  if S.page == "chat" then
    if S.input ~= "" then S.input = ""; redraw() else askClearChat() end   -- empty box: clear the chat
  end
end

local function enter()
  if skipIntro() then return end
  if pickerKey("enter") then return end
  if closeQr() then return end
  if S.confirm then local f = S.confirm.yes; closeConfirm(); f(); redraw() return end
  if S.modal then local md = S.modal; closeModal(); md.done(md.text); redraw() return end
  if S.page == "chat" then sendChat()
  elseif S.page == "help" then goPage("chat")
  else activateRow() end
end
function on.enterKey() enter() end
function on.returnKey() enter() end

function on.escapeKey()
  if pickerKey("esc") then return end
  if closeQr() then return end
  if S.confirm then closeConfirm(); setStatus("Cancelled", "info") return end
  if S.modal then closeModal(); setStatus("Cancelled", "info") return end
  if S.page == "chat" then
    -- A script cannot close its own document (the OS gives no way to), so esc clears the
    -- box, then jumps to the newest message, then says how to leave.
    if S.input ~= "" then S.input = ""
    elseif not S.stick then S.stick = true
    else setStatus("To close: ctrl W.  To leave it open: home key.", "info") end
  else
    goPage("chat")
  end
  redraw()
end

function on.arrowUp()
  if pickerKey("up") then return end
  if closeQr() then return end
  if S.modal then S.modal.show = not S.modal.show; redraw() return end
  if S.confirm then return end
  if S.page == "chat" then S.stick = false; S.scroll = S.scroll - chatLines()
  elseif S.page == "help" then S.helpScroll = math.max(0, S.helpScroll - 14)
  else moveSel(-1) end
  redraw()
end

function on.arrowDown()
  if pickerKey("down") then return end
  if closeQr() then return end
  if S.modal or S.confirm then return end
  if S.page == "chat" then S.scroll = S.scroll + chatLines()   -- paint clamps and re-sticks at the bottom
  elseif S.page == "help" then S.helpScroll = math.min(S.helpMax or 0, S.helpScroll + 14)
  else moveSel(1) end
  redraw()
end

local function pageScroll(dir)
  local px = H - 80
  if S.page == "chat" then
    if dir < 0 then S.stick = false end
    S.scroll = S.scroll + dir * px
  elseif S.page == "help" then
    S.helpScroll = math.max(0, math.min(S.helpMax or 0, S.helpScroll + dir * px))
  end
  redraw()
end
function on.arrowLeft() if pickerKey("left") then return end if closeQr() then return end if not (S.modal or S.confirm) then pageScroll(-1) end end
function on.arrowRight() if pickerKey("right") then return end if closeQr() then return end if not (S.modal or S.confirm) then pageScroll(1) end end

function on.tabKey() if pickerKey("tab") then return end if closeQr() then return end if not (S.modal or S.confirm) then cyclePage(1) end end
function on.backtabKey() if pickerKey("tab") then return end if closeQr() then return end if not (S.modal or S.confirm) then cyclePage(-1) end end

function on.copy() if not S.modal then copyAnswer(false) end end

function on.paste()
  local t = ""
  pcall(function() t = clipboard.getText() or "" end)
  t = t:gsub("[\r\n]", "")
  if S.modal then S.modal.text = S.modal.text .. t
  elseif S.page == "chat" then S.input = S.input .. t end
  redraw()
end

function on.resize() for _, m in ipairs(S.msgs) do m.w = nil end; redraw() end

-- ---------------------------------------------------------------------------
-- Menu
-- ---------------------------------------------------------------------------
pcall(function()
  toolpalette.register({
    { "Go to",
      { "Chat", function() goPage("chat") end },
      { "Wi-Fi", function() goPage("wifi") end },
      { "AI", function() goPage("ai") end },
      { "Settings", function() goPage("settings") end },
      { "Help", function() goPage("help") end },
    },
    { "Actions",
      { "Clear chat history", function() askClearChat() end },
      { "Scan Wi-Fi", function() goPage("wifi"); S.scanning = true; link:command("SCANT") end },
      { "Test AI", function() link:command("AI TEST") end },
      { "Device status", function() goPage("chat"); link:command("STAT") end },
      { "Copy final answer", function() copyAnswer(false) end },
      { "Copy whole answer", function() copyAnswer(true) end },
      { "Set up from phone", function() goPage("wifi"); link:command("PHONE") end },
      { "Check for update", function() link:command("UPDATE CHECK") end },
      { "Theme light/dark", function() setLight(not S.light, true) end },
      { "Graphics fancy/minimal", function() setMinimal(not S.minimal, true) end },
      { "Font serif/TI sans", function() setSans(not S.sans, true) end },
      { "Formulas on/off", function() setPretty(not S.pretty, true) end },
      { "Bigger text", function() changeTextSize(1) end },
      { "Smaller text", function() changeTextSize(-1) end },
      { "Reconnect device", function() link:reconnect(); setStatus("Searching...", "info") end },
    },
  })
end)

-- ---------------------------------------------------------------------------
-- Life cycle
-- ---------------------------------------------------------------------------
-- One steady timer, started once and never changed (restarting it from inside a
-- paint could leave it stopped on the handheld, freezing a half drawn transition).
-- Each tick redraws only while something moves, plus once a second as a safety net.
local FRAME_S = 0.06      -- about 16 frames a second; every animation runs on real time anyway

-- The device link starts only once the intro is over (or skipped). Finding and
-- connecting the port blocks the calculator for a moment; doing it mid intro froze
-- the animation and then jumped straight to the chat page.
local linkStarted = false
local function startLink()
  if linkStarted then return end
  linkStarted = true
  if NLINK_HANDOFF then                          -- the loader already opened the link
    if link.ready then linkHandlers.onReady(link.fw or "?", link.caps or "")
    elseif link.connected then linkHandlers.onConn(true) end
    return
  end
  if not link:start() then setStatus("ASI not available on this OS", "err") end
end

function on.timer()
  -- (5 s wall clock fallback, in case the intro never gets painted)
  if S.introT == nil or nowMs() - S.introT > 5000 then startLink() end
  if linkStarted then link:tick() end
  if ANIM.busy or S.introT ~= nil or nowMs() - (S.lastPaint or 0) > 1000 then redraw() end
end

local started = false
local function startOnce()
  if started then return end
  started = true
  local saved
  pcall(function() saved = var.recall("nlink_textsize") end)
  if tonumber(saved) then setTextSize(tonumber(saved), false) end
  local mini, math_ = nil, nil
  local theme, font = nil, nil
  pcall(function() mini = var.recall("nlink_minimal"); math_ = var.recall("nlink_math") end)
  pcall(function() theme = var.recall("nlink_theme"); font = var.recall("nlink_font") end)
  if tonumber(mini) == 1 then setMinimal(true, false) end
  -- (5.4 had one "minimal look" switch that also meant light + TI font)
  if tonumber(theme) == 1 or (theme == nil and tonumber(mini) == 1) then setLight(true, false) end
  if tonumber(font) == 1 or (font == nil and tonumber(mini) == 1) then setSans(true, false) end
  if tonumber(math_) == 0 then setPretty(false, false) end
  loadChat()
  setStatus("Looking for the device...", "info")
  if NLINK_LOADER and NLINK_LOADER.fresh then
    addMsg("sys", "Calculator app " .. APP_VERSION .. " loaded from the board." ..
           (NLINK_LOADER.fresh == "saved" and " Save this document (ctrl S) so it opens instantly next time."
            or " (It could not be saved in this document, so it loads from the board each time.)"))
  end
  if not S.minimal then S.introT, S.introMs = timer.getMilliSecCounter(), 0 end   -- (no intro in the minimal look)
  timer.start(FRAME_S)
end
function on.construction() startOnce() end
function on.activate() startOnce() end
