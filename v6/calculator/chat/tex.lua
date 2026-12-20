-- ===========================================================================
-- tex.lua: draws a subset of LaTeX math on the TI-Nspire (Lua, no Ndless).
--   TeX.split(text)              -> { {kind="text", s=}, {kind="math", s=, display=} }
--   TeX.box(gc, src, fam, size)  -> box { w, a, d, draw(gc, x, baseline) } (nil if unsupported)
--   TeX.plain(src)               -> linear text, e.g. "(x+1)/(2)" ; used for copy and fallback
-- Supported: \frac \dfrac \tfrac \sqrt[n]{} ^ _ \lim \sum \prod \int \oint, function names,
-- Greek letters and common symbols, \left \right with ( ) [ ] \{ \} | . , \begin{cases}
-- pmatrix bmatrix vmatrix matrix array aligned, \text \mathrm \operatorname \mathbb,
-- \vec \bar \overline \hat, spacing commands. Unknown commands show their name.
-- ===========================================================================
TeX = {}

local SYM = {
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ε", varepsilon = "ε", zeta = "ζ",
  eta = "η", theta = "θ", vartheta = "θ", iota = "ι", kappa = "κ", lambda = "λ", mu = "μ", nu = "ν",
  xi = "ξ", pi = "π", rho = "ρ", sigma = "σ", tau = "τ", upsilon = "υ", phi = "φ", varphi = "φ",
  chi = "χ", psi = "ψ", omega = "ω", Gamma = "Γ", Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ",
  Pi = "Π", Sigma = "Σ", Phi = "Φ", Psi = "Ψ", Omega = "Ω",
  cdot = "·", times = "×", div = "÷", pm = "±", mp = "∓", le = "≤", leq = "≤", ge = "≥", geq = "≥",
  ne = "≠", neq = "≠", approx = "≈", equiv = "≡", sim = "~", to = "→", rightarrow = "→",
  leftarrow = "←", Rightarrow = "⇒", implies = "⇒", Leftarrow = "⇐", Leftrightarrow = "⇔", iff = "⇔",
  infty = "∞", partial = "∂", nabla = "∇", degree = "°", circ = "°", prime = "'", ["in"] = "∈",
  notin = "∉", subset = "⊂", subseteq = "⊆", cup = "∪", cap = "∩", emptyset = "∅", forall = "∀",
  exists = "∃", angle = "∠", perp = "⊥", therefore = "∴", ldots = "...", dots = "...", cdots = "···",
  lbrace = "{", rbrace = "}", langle = "<", rangle = ">", vert = "|", mid = "|", ast = "*", star = "*",
  ["{"] = "{", ["}"] = "}", ["%"] = "%", ["$"] = "$", ["&"] = "&", ["#"] = "#", ["_"] = "_",
  backslash = "\\", ["|"] = "||", lt = "<", gt = ">",
  -- checked on a real CX II (glyph test): these draw fine
  cong = "≅", propto = "∝", leftrightarrow = "↔", uparrow = "↑", downarrow = "↓", mapsto = "↦",
  wedge = "∧", land = "∧", vee = "∨", lor = "∨", neg = "¬", lnot = "¬", parallel = "∥",
  -- these have no glyph in the calculator font, so they are written out
  ll = "<<", gg = ">>", supset = " supset ", supseteq = " supseteq ", setminus = "\\",
  oplus = "(+)", otimes = "(x)", lfloor = "floor(", rfloor = ")", lceil = "ceil(", rceil = ")",
  hbar = "h-bar", ell = "l", varsigma = "s", iiint = "∫∫∫",
}
local SPACE = { [","] = 2, [":"] = 3, [";"] = 4, [" "] = 3, quad = 10, qquad = 20, ["!"] = 0 }
local FUNC = {}
for f in ("sin cos tan sec csc cot arcsin arccos arctan sinh cosh tanh ln log exp lim max min det gcd sup inf arg deg mod"):gmatch("%a+") do FUNC[f] = true end
local BIG = { sum = "∑", prod = "∏", int = "∫", oint = "∮", iint = "∫∫", bigcup = "∪", bigcap = "∩" }
local LIMITS = { sum = true, prod = true, lim = true, max = true, min = true, bigcup = true, bigcap = true, sup = true, inf = true }
local REL = { ["="] = true, ["+"] = true, ["-"] = true, ["<"] = true, [">"] = true, ["≤"] = true, ["≥"] = true,
  ["≠"] = true, ["≈"] = true, ["→"] = true, ["⇒"] = true, ["⇔"] = true, ["±"] = true, ["×"] = true,
  ["÷"] = true, ["·"] = true, ["≡"] = true, ["∈"] = true }
local BB = { R = "ℝ", N = "ℕ", Z = "ℤ", Q = "ℚ", C = "ℂ" }
local SMALLER = { [24] = 16, [16] = 12, [12] = 10, [11] = 9, [10] = 9, [9] = 7, [7] = 7 }
local BIGGER = { [7] = 10, [9] = 12, [10] = 12, [11] = 16, [12] = 16, [16] = 24, [24] = 24 }
local function smaller(s) return SMALLER[s] or math.max(7, s - 2) end
local function bigger(s) return BIGGER[s] or s + 4 end

-- ---------------------------------------------------------------------------
-- Splitting text into prose and math. $...$ inline, $$...$$ display.
-- Pandoc rule for inline: no space just inside the $, and the closing $ is not
-- followed by a digit (so "$5 and $10" stays text). Unclosed $ stays text.
-- ---------------------------------------------------------------------------
function TeX.split(text)
  local out, buf, i, n = {}, {}, 1, #text
  local function flush() if #buf > 0 then out[#out + 1] = { kind = "text", s = table.concat(buf) }; buf = {} end end
  while i <= n do
    local c = text:sub(i, i)
    if c == "\\" and text:sub(i + 1, i + 1) == "$" then
      buf[#buf + 1] = "$"; i = i + 2
    elseif c == "$" and text:sub(i + 1, i + 1) == "$" then
      local j = text:find("$$", i + 2, true)
      if j and j > i + 2 then
        flush(); out[#out + 1] = { kind = "math", s = text:sub(i + 2, j - 1), display = true }; i = j + 2
      else buf[#buf + 1] = "$$"; i = i + 2 end
    elseif c == "$" then
      local j, found = i + 1, nil
      if not text:sub(i + 1, i + 1):match("[%s%$]") and i < n then
        while j <= n do
          local cj = text:sub(j, j)
          if cj == "\\" then j = j + 2
          elseif cj == "\n" then break
          elseif cj == "$" then
            if not text:sub(j - 1, j - 1):match("%s") and not text:sub(j + 1, j + 1):match("%d") then found = j end
            break
          else j = j + 1 end
        end
      end
      if found then
        flush(); out[#out + 1] = { kind = "math", s = text:sub(i + 1, found - 1) }; i = found + 1
      else buf[#buf + 1] = "$"; i = i + 1 end
    else
      buf[#buf + 1] = c; i = i + 1
    end
  end
  flush()
  return out
end

-- ---------------------------------------------------------------------------
-- Parser: tokens -> tree
-- ---------------------------------------------------------------------------
local function tokenize(s)
  local t, i, n = {}, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" then
      local name = s:match("^%a+", i + 1)
      if name then t[#t + 1] = { "cmd", name }; i = i + 1 + #name
      else t[#t + 1] = { "cmd", s:sub(i + 1, i + 1) }; i = i + 2 end
    elseif c == "{" or c == "}" or c == "^" or c == "_" or c == "&" then t[#t + 1] = { c }; i = i + 1
    elseif c:match("%s") then t[#t + 1] = { "sp" }; i = i + 1
    else
      local b = c:byte()
      local len = (b >= 240 and 4) or (b >= 224 and 3) or (b >= 192 and 2) or 1
      t[#t + 1] = { "ch", s:sub(i, i + len - 1) }; i = i + len
    end
  end
  return t
end

local parseList, parseAtom, parseArg

local function skipSp(tk, p) while tk[p] and tk[p][1] == "sp" do p = p + 1 end return p end

-- raw text of a {...} argument (keeps spaces; for \text and environment names)
local function rawArg(tk, p)
  p = skipSp(tk, p)
  if not tk[p] or tk[p][1] ~= "{" then
    if tk[p] then return (tk[p][2] or tk[p][1]), p + 1 end
    return "", p
  end
  local depth, parts = 1, {}
  p = p + 1
  while tk[p] do
    local k = tk[p]
    if k[1] == "{" then depth = depth + 1; parts[#parts + 1] = "{"
    elseif k[1] == "}" then depth = depth - 1; if depth == 0 then return table.concat(parts), p + 1 end; parts[#parts + 1] = "}"
    elseif k[1] == "sp" then parts[#parts + 1] = " "
    elseif k[1] == "cmd" then parts[#parts + 1] = SYM[k[2]] or ((SPACE[k[2]] and " ") or k[2])
    else parts[#parts + 1] = k[2] or k[1] end
    p = p + 1
  end
  return table.concat(parts), p
end

local function isStop(k)
  if not k then return true end
  if k[1] == "}" or k[1] == "&" then return true end
  if k[1] == "cmd" and (k[2] == "\\" or k[2] == "right" or k[2] == "end" or k[2] == "cr") then return true end
  return false
end

function parseList(tk, p)
  local items = {}
  while tk[p] and not isStop(tk[p]) do
    local k = tk[p]
    if k[1] == "sp" then
      p = p + 1
    elseif k[1] == "^" or k[1] == "_" then
      local base = table.remove(items) or { t = "txt", s = "" }
      local sc
      sc, p = parseArg(tk, p + 1)
      if base.t ~= "scr" then base = { t = "scr", base = base } end
      if k[1] == "^" then base.sup = sc else base.sub = sc end
      items[#items + 1] = base
    else
      local a
      a, p = parseAtom(tk, p)
      if a then items[#items + 1] = a end
    end
  end
  return { t = "row", items = items }, p
end

function parseArg(tk, p)
  p = skipSp(tk, p)
  local k = tk[p]
  if not k then return { t = "row", items = {} }, p end
  if k[1] == "{" then
    local r
    r, p = parseList(tk, p + 1)
    if tk[p] and tk[p][1] == "}" then p = p + 1 end
    return r, p
  end
  local a
  a, p = parseAtom(tk, p)
  return a or { t = "row", items = {} }, p
end

local function delimTok(tk, p)
  p = skipSp(tk, p)
  local k = tk[p]
  if not k then return ".", p end
  if k[1] == "ch" then return k[2], p + 1 end
  if k[1] == "cmd" then
    local m = { ["{"] = "{", ["}"] = "}", lbrace = "{", rbrace = "}", langle = "<", rangle = ">", vert = "|",
                ["|"] = "||", lfloor = "[", rfloor = "]", lceil = "[", rceil = "]" }
    return m[k[2]] or ".", p + 1
  end
  return ".", p + 1
end

local ENV = { cases = { "{", ".", "l" }, pmatrix = { "(", ")", "c" }, bmatrix = { "[", "]", "c" },
  vmatrix = { "|", "|", "c" }, Bmatrix = { "{", "}", "c" }, matrix = { ".", ".", "c" },
  array = { ".", ".", "c" }, aligned = { ".", ".", "r" }, align = { ".", ".", "r" }, ["align*"] = { ".", ".", "r" },
  smallmatrix = { ".", ".", "c" }, gathered = { ".", ".", "c" } }

function parseAtom(tk, p)
  local k = tk[p]
  if k[1] == "{" then return parseArg(tk, p) end
  if k[1] == "ch" then
    if k[2] == "'" then return { t = "txt", s = "'" }, p + 1 end
    return { t = "txt", s = k[2] }, p + 1
  end
  if k[1] ~= "cmd" then return nil, p + 1 end
  local c = k[2]
  p = p + 1
  if c == "frac" or c == "dfrac" or c == "tfrac" or c == "cfrac" then
    local n, d
    n, p = parseArg(tk, p); d, p = parseArg(tk, p)
    return { t = "frac", n = n, d = d }, p
  elseif c == "binom" then
    local n, d
    n, p = parseArg(tk, p); d, p = parseArg(tk, p)
    return { t = "delim", l = "(", r = ")", x = { t = "frac", n = n, d = d, nobar = true } }, p
  elseif c == "sqrt" then
    local idx
    local q = skipSp(tk, p)
    if tk[q] and tk[q][1] == "ch" and tk[q][2] == "[" then
      local items = {}
      q = q + 1
      while tk[q] and not (tk[q][1] == "ch" and tk[q][2] == "]") do
        local a
        a, q = parseAtom(tk, q)
        if a then items[#items + 1] = a end
      end
      idx = { t = "row", items = items }
      p = q + 1
    end
    local x
    x, p = parseArg(tk, p)
    return { t = "sqrt", x = x, idx = idx }, p
  elseif c == "left" then
    local l, r, x
    l, p = delimTok(tk, p)
    x, p = parseList(tk, p)
    if tk[p] and tk[p][1] == "cmd" and tk[p][2] == "right" then r, p = delimTok(tk, p + 1) else r = "." end
    return { t = "delim", l = l, r = r, x = x }, p
  elseif c == "begin" then
    local name
    name, p = rawArg(tk, p)
    local env = ENV[name] or { ".", ".", "c" }
    if name == "array" then local _; _, p = rawArg(tk, p) end   -- column spec, ignored
    local rows, row = {}, {}
    while tk[p] do
      local cell
      cell, p = parseList(tk, p)
      row[#row + 1] = cell
      local s = tk[p]
      if not s then break end
      if s[1] == "&" then p = p + 1
      elseif s[1] == "cmd" and (s[2] == "\\" or s[2] == "cr") then rows[#rows + 1] = row; row = {}; p = p + 1
      elseif s[1] == "cmd" and s[2] == "end" then local _; _, p = rawArg(tk, p + 1); break
      else p = p + 1 end   -- stray }
    end
    if #row > 1 or (row[1] and #row[1].items > 0) then rows[#rows + 1] = row end
    return { t = "array", rows = rows, l = env[1], r = env[2], align = env[3] }, p
  elseif c == "text" or c == "textrm" or c == "mathrm" or c == "operatorname" or c == "textbf" or c == "mathbf"
      or c == "mathit" or c == "textit" or c == "mbox" or c == "mathsf" then
    local s
    s, p = rawArg(tk, p)
    return { t = "txt", s = s, text = true }, p
  elseif c == "mathbb" then
    local s
    s, p = rawArg(tk, p)
    return { t = "txt", s = BB[s] or s }, p
  elseif c == "vec" or c == "bar" or c == "overline" or c == "hat" or c == "widehat" or c == "tilde" or c == "dot" then
    local x
    x, p = parseArg(tk, p)
    return { t = "acc", x = x, kind = c }, p
  elseif BIG[c] then
    return { t = "op", s = BIG[c], big = true, limits = LIMITS[c] }, p
  elseif FUNC[c] then
    return { t = "op", s = c, limits = LIMITS[c] }, p
  elseif SPACE[c] then
    return { t = "space", w = SPACE[c] }, p
  elseif c == "displaystyle" or c == "textstyle" or c == "limits" or c == "nolimits" or c == "big" or c == "Big"
      or c == "bigl" or c == "bigr" or c == "Bigl" or c == "Bigr" or c == "bigg" or c == "Bigg" or c == "middle" then
    return nil, p
  elseif SYM[c] then
    return { t = "txt", s = SYM[c] }, p
  end
  return { t = "txt", s = c }, p
end

function TeX.parse(src)
  local tk = tokenize(src)
  local p, items = 1, {}
  while p <= #tk do                       -- stray } or & at top level are skipped
    local r
    r, p = parseList(tk, p)
    for _, a in ipairs(r.items) do items[#items + 1] = a end
    if tk[p] then p = p + 1 end
  end
  return { t = "row", items = items }
end

-- ---------------------------------------------------------------------------
-- Linear text (for copy, and when a formula is too wide to draw)
-- ---------------------------------------------------------------------------
local plainOf
local function wrapP(s)
  -- no brackets only for one number, one letter, or something already in brackets
  if #s <= 1 or s:match("^%d+%.?%d*$") or s:match("^%a$") or s:match("^d%a$") or s:match("^%b()$") then return s end
  return "(" .. s .. ")"
end
function plainOf(nd)
  if not nd then return "" end
  local t = nd.t
  if t == "row" then
    local parts, items = {}, nd.items
    for i, a in ipairs(items) do
      local prev = items[i - 1]
      if a.t == "txt" and REL[a.s] and not a.text then
        local binary = prev and not (prev.t == "txt" and REL[prev.s])     -- a leading sign stays tight
        parts[#parts + 1] = binary and (" " .. a.s .. " ") or a.s
      else
        local s2 = plainOf(a)
        -- d/dx x^n, not d/dxx^n: a fraction followed by a letter or digit gets a space
        if prev and prev.t == "frac" and s2:match("^[%w%(]") then s2 = " " .. s2 end
        parts[#parts + 1] = s2
      end
    end
    return table.concat(parts)
  elseif t == "txt" then
    return nd.s
  elseif t == "frac" then
    return wrapP(plainOf(nd.n)) .. "/" .. wrapP(plainOf(nd.d))
  elseif t == "sqrt" then
    return (nd.idx and ("root" .. plainOf(nd.idx)) or "√") .. "(" .. plainOf(nd.x) .. ")"
  elseif t == "scr" then
    local b = plainOf(nd.base)
    if nd.base.t == "op" and nd.base.limits then
      return b .. (nd.sub and ("(" .. plainOf(nd.sub) .. ")") or "") .. (nd.sup and ("^" .. wrapP(plainOf(nd.sup))) or "") .. " "
    end
    return b .. (nd.sub and ("_" .. wrapP(plainOf(nd.sub))) or "") .. (nd.sup and ("^" .. wrapP(plainOf(nd.sup))) or "")
  elseif t == "op" then
    return nd.big and nd.s or (nd.s .. (nd.limits and "" or " "))
  elseif t == "delim" then
    local l = nd.l == "." and "" or nd.l
    local r = nd.r == "." and "" or nd.r
    return l .. plainOf(nd.x) .. r
  elseif t == "array" then
    local rows = {}
    for _, row in ipairs(nd.rows) do
      local cells = {}
      for _, cell in ipairs(row) do cells[#cells + 1] = plainOf(cell) end
      rows[#rows + 1] = table.concat(cells, nd.align == "l" and " " or ", ")
    end
    local l = nd.l == "." and "" or nd.l
    local r = nd.r == "." and "" or nd.r
    if nd.l == "{" and nd.r == "." then return "{ " .. table.concat(rows, "; ") .. " }" end
    return l .. table.concat(rows, "; ") .. r
  elseif t == "acc" then
    return (nd.kind == "vec" and "vec" or nd.kind) .. "(" .. plainOf(nd.x) .. ")"
  elseif t == "space" then
    return nd.w > 0 and " " or ""
  end
  return ""
end
function TeX.plain(src)
  local ok, r = pcall(function()
    local s = plainOf(TeX.parse(src))
    return (s:gsub("  +", " "):gsub("^ ", ""):gsub(" $", ""))
  end)
  return ok and r or src
end
-- every $...$ in a text replaced by its linear form
function TeX.plainText(text)
  local out = {}
  for _, seg in ipairs(TeX.split(text)) do out[#out + 1] = seg.kind == "math" and TeX.plain(seg.s) or seg.s end
  return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- Layout: tree -> box { w, a (above baseline), d (below), draw(gc, x, b) }
-- ---------------------------------------------------------------------------
local FAM = "sansserif"
local function rnd(v) return math.floor(v + 0.5) end
local function metrics(gc, s, sz, st)
  gc:setFont(FAM, st or "r", sz)
  local h = gc:getStringHeight("Ag")
  local a = rnd(h * 0.76)
  return gc:getStringWidth(s), a, h - a
end
local function line(gc, x1, y1, x2, y2) gc:drawLine(rnd(x1), rnd(y1), rnd(x2), rnd(y2)) end

local layout

local function textBox(gc, s, sz, st)
  local w, a, d = metrics(gc, s, sz, st)
  return { w = w, a = a, d = d, draw = function(g, x, b)
    g:setFont(FAM, st or "r", sz)
    g:drawString(s, rnd(x), rnd(b - a), "top")
  end }
end

local function axisOf(gc, sz) local _, a = metrics(gc, "1", sz); return rnd(a * 0.36) end

local function rowBox(gc, nd, sz, lvl)
  local kids, w, a, d = {}, 0, 0, 0
  local _, fa, fd = metrics(gc, "1", sz)
  local pad = sz >= 10 and 2 or 1
  for i, it in ipairs(nd.items) do
    local bx = layout(gc, it, sz, lvl)
    local lp, rp = 0, 0
    if it.t == "txt" and REL[it.s] and not it.text then
      local prev = nd.items[i - 1]
      -- a leading sign (-x, or after another operator) is unary: no spacing
      if i > 1 and not (prev.t == "txt" and REL[prev.s]) then lp, rp = pad, pad end
    elseif it.t == "op" and not it.big and i < #nd.items then rp = 2
    end
    kids[#kids + 1] = { b = bx, x = w + lp }
    w = w + lp + bx.w + rp
    if bx.a > a then a = bx.a end
    if bx.d > d then d = bx.d end
  end
  if #kids == 0 then a, d = fa, fd end
  return { w = w, a = a, d = d, draw = function(g, x, b)
    for _, k in ipairs(kids) do k.b.draw(g, x + k.x, b) end
  end }
end

local function fracBox(gc, nd, sz, lvl)
  local s2 = lvl >= 1 and smaller(sz) or sz
  local n, dn = layout(gc, nd.n, s2, lvl + 1), layout(gc, nd.d, s2, lvl + 1)
  local ax = axisOf(gc, sz)
  local w = math.max(n.w, dn.w) + 4
  local a = ax + 2 + n.d + n.a
  local d = 3 + dn.a + dn.d - ax
  return { w = w, a = a, d = d, draw = function(g, x, b)
    local by = b - ax
    n.draw(g, x + (w - n.w) / 2, by - 2 - n.d)
    dn.draw(g, x + (w - dn.w) / 2, by + 3 + dn.a)
    if not nd.nobar then g:fillRect(rnd(x + 1), rnd(by), rnd(w - 2), 1) end
  end }
end

local function sqrtBox(gc, nd, sz, lvl)
  local c = layout(gc, nd.x, sz, lvl)
  local idx = nd.idx and layout(gc, nd.idx, smaller(smaller(sz)), lvl + 1)
  local h = c.a + c.d + 3
  local rw = 7
  local off = idx and math.max(0, idx.w - 3) or 0
  local w = off + rw + c.w + 2
  return { w = w, a = c.a + 3, d = c.d + 1, draw = function(g, x, b)
    local top, bot = b - c.a - 2, b + c.d + 1
    local yA = bot - rnd(h * 0.45)
    local x0 = x + off
    line(g, x0, yA + 1, x0 + 1, yA)
    line(g, x0 + 1, yA, x0 + 3, bot)
    line(g, x0 + 3, bot, x0 + rw - 1, top)
    line(g, x0 + rw - 1, top, x0 + rw + c.w + 1, top)
    c.draw(g, x0 + rw, b)
    if idx then idx.draw(g, x, yA - 1 - idx.d) end
  end }
end

-- integral signs are drawn (font glyphs are too small): a tall stroke with a hook at each end
local function integralBox(gc, nd, sz)
  local _, fa, fd = metrics(gc, "1", sz)
  local h = rnd((fa + fd) * 1.9)
  local ax = axisOf(gc, sz)
  local a = rnd(h / 2 + ax)
  local n = (nd.s == "∫∫") and 2 or 1
  local one = 8
  return { w = one * n + 2, a = a, d = h - a, draw = function(g, x, b)
    local t, bt = b - a, b - a + h
    for k = 0, n - 1 do
      local x0 = x + k * one
      line(g, x0 + 7, t + 1, x0 + 6, t); line(g, x0 + 6, t, x0 + 5, t); line(g, x0 + 5, t, x0 + 4, t + 2)
      line(g, x0 + 4, t + 2, x0 + 3, bt - 2); line(g, x0 + 5, t + 2, x0 + 4, bt - 2)
      line(g, x0 + 3, bt - 2, x0 + 2, bt); line(g, x0 + 2, bt, x0 + 1, bt); line(g, x0 + 1, bt, x0, bt - 1)
    end
    if nd.s == "∮" then g:drawArc(rnd(x + 1), rnd(b - ax - 3), 6, 6, 0, 360) end
  end }
end

local function opBox(gc, nd, sz)
  if nd.big and (nd.s == "∫" or nd.s == "∫∫" or nd.s == "∮") then return integralBox(gc, nd, sz) end
  if nd.big then
    local bs = bigger(sz)
    local w, a, d = metrics(gc, nd.s, bs)
    local ax = axisOf(gc, sz)
    local h = a + d
    local na, nd2 = rnd(h / 2 + ax), h - rnd(h / 2 + ax)    -- centred on the math axis
    return { w = w + 1, a = na, d = nd2, draw = function(g, x, b)
      g:setFont(FAM, "r", bs)
      g:drawString(nd.s, rnd(x), rnd(b - na), "top")
    end }
  end
  return textBox(gc, nd.s, sz)
end

local function scrBox(gc, nd, sz, lvl)
  local B = layout(gc, nd.base, sz, lvl)
  local s2 = smaller(sz)
  local S = nd.sup and layout(gc, nd.sup, s2, lvl + 1)
  local U = nd.sub and layout(gc, nd.sub, s2, lvl + 1)
  if nd.base.t == "op" and nd.base.limits then             -- limits under and over (lim, sum, prod)
    local w = math.max(B.w, S and S.w or 0, U and U.w or 0)
    local a = B.a + (S and (S.a + S.d + 1) or 0)
    local d = B.d + (U and (U.a + U.d + 1) or 0)
    return { w = w + 2, a = a, d = d, draw = function(g, x, b)
      B.draw(g, x + (w - B.w) / 2, b)
      if S then S.draw(g, x + (w - S.w) / 2, b - B.a - 1 - S.d) end
      if U then U.draw(g, x + (w - U.w) / 2, b + B.d + 1 + U.a) end
    end }
  end
  local up = S and math.max(rnd(B.a * 0.5), S.d + 2) or 0
  if nd.base.t == "op" and nd.base.big and S then up = B.a - rnd(S.a * 0.6) end
  local dn = U and math.max(rnd(U.a * 0.45), B.d + 1) or 0
  if nd.base.t == "op" and nd.base.big and U then dn = B.d - rnd(U.d * 0.5) end
  if S and U then                                          -- keep a gap between the two
    local gap = (dn - U.a) - (-up + S.d)
    if gap < 1 then dn = dn + (1 - gap) end
  end
  local sw = math.max(S and S.w or 0, U and U.w or 0)
  local a = math.max(B.a, S and (up + S.a) or 0)
  local d = math.max(B.d, U and (dn + U.d) or 0)
  return { w = B.w + sw + 1, a = a, d = d, draw = function(g, x, b)
    B.draw(g, x, b)
    if S then S.draw(g, x + B.w + 1, b - up) end
    if U then U.draw(g, x + B.w + 1, b + dn) end
  end }
end

-- vector delimiters, as tall as the content
local function delimW(ch, h)
  if ch == "." then return 0 end
  if ch == "(" or ch == ")" then return math.max(4, math.min(7, rnd(h / 5))) end
  if ch == "{" or ch == "}" then return 6 end
  if ch == "||" then return 6 end
  if ch == "|" then return 3 end
  return 4
end
local function drawDelim(g, ch, x, top, bot, w, left)
  local h = bot - top
  if ch == "." then return end
  if ch == "(" or ch == ")" then
    local rx = w - 1
    if ch == "(" then g:drawArc(rnd(x + 1), rnd(top), rnd(2 * rx), rnd(h), 90, 180)
    else g:drawArc(rnd(x - rx), rnd(top), rnd(2 * rx), rnd(h), 270, 180) end
  elseif ch == "[" then
    line(g, x + 1, top, x + 1, bot); line(g, x + 1, top, x + w - 1, top); line(g, x + 1, bot, x + w - 1, bot)
  elseif ch == "]" then
    line(g, x + w - 2, top, x + w - 2, bot); line(g, x, top, x + w - 2, top); line(g, x, bot, x + w - 2, bot)
  elseif ch == "|" then
    line(g, x + 1, top, x + 1, bot)
  elseif ch == "||" then
    line(g, x + 1, top, x + 1, bot); line(g, x + 4, top, x + 4, bot)
  elseif ch == "{" or ch == "}" then
    local m = rnd((top + bot) / 2)
    local o, s, t = x + 5, x + 3, x + 1                     -- outer, stem, tip
    if ch == "}" then o, s, t = x, x + 2, x + 4 end
    line(g, o, top, s, top + 2); line(g, s, top + 2, s, m - 2); line(g, s, m - 2, t, m)
    line(g, t, m, s, m + 2); line(g, s, m + 2, s, bot - 2); line(g, s, bot - 2, o, bot)
  elseif ch == "<" then
    local m = rnd((top + bot) / 2)
    line(g, x + w - 1, top, x, m); line(g, x, m, x + w - 1, bot)
  elseif ch == ">" then
    local m = rnd((top + bot) / 2)
    line(g, x, top, x + w - 1, m); line(g, x + w - 1, m, x, bot)
  else
    g:drawString(ch, rnd(x), rnd(top), "top")
  end
end

local function delimBox(gc, inner, l, r, sz)
  local _, fa, fd = metrics(gc, "1", sz)
  local a, d = math.max(inner.a, fa) + 1, math.max(inner.d, fd) + 1
  local h = a + d
  local lw, rw = delimW(l, h), delimW(r, h)
  return { w = lw + inner.w + rw + 2, a = a, d = d, draw = function(g, x, b)
    drawDelim(g, l, x, b - a, b + d, lw, true)
    inner.draw(g, x + lw + 1, b)
    drawDelim(g, r, x + lw + inner.w + 2, b - a, b + d, rw, false)
  end }
end

local function arrayBox(gc, nd, sz, lvl)
  local cells, colW, rowA, rowD = {}, {}, {}, {}
  for i, row in ipairs(nd.rows) do
    cells[i], rowA[i], rowD[i] = {}, 0, 0
    for j, c in ipairs(row) do
      local bx = layout(gc, c, sz, lvl)
      cells[i][j] = bx
      colW[j] = math.max(colW[j] or 0, bx.w)
      rowA[i] = math.max(rowA[i], bx.a); rowD[i] = math.max(rowD[i], bx.d)
    end
  end
  local cg, rg = 8, 3
  local w = 0
  for j, cw in ipairs(colW) do w = w + cw + (j > 1 and cg or 0) end
  local h = 0
  for i = 1, #cells do h = h + rowA[i] + rowD[i] + (i > 1 and rg or 0) end
  local ax = axisOf(gc, sz)
  local a = rnd(h / 2) + ax
  local inner = { w = w, a = a, d = h - a, draw = function(g, x, b)
    local y = b - a
    for i, row in ipairs(cells) do
      local base = y + rowA[i]
      local cx = x
      for j, bx in ipairs(row) do
        local off = 0
        if nd.align == "c" then off = (colW[j] - bx.w) / 2
        elseif nd.align == "r" and j == 1 then off = colW[j] - bx.w end
        bx.draw(g, cx + off, base)
        cx = cx + colW[j] + cg
      end
      y = base + rowD[i] + rg
    end
  end }
  if nd.l == "." and nd.r == "." then return inner end
  return delimBox(gc, inner, nd.l, nd.r, sz)
end

local function accBox(gc, nd, sz, lvl)
  local c = layout(gc, nd.x, sz, lvl)
  return { w = c.w, a = c.a + 4, d = c.d, draw = function(g, x, b)
    c.draw(g, x, b)
    local y = b - c.a - 2
    if nd.kind == "vec" then
      line(g, x, y, x + c.w, y); line(g, x + c.w - 3, y - 2, x + c.w, y); line(g, x + c.w - 3, y + 2, x + c.w, y)
    elseif nd.kind == "hat" or nd.kind == "widehat" then
      local m = x + c.w / 2
      line(g, m - 3, y + 1, m, y - 2); line(g, m, y - 2, m + 3, y + 1)
    elseif nd.kind == "dot" then
      g:fillRect(rnd(x + c.w / 2), rnd(y - 1), 2, 2)
    else
      line(g, x, y, x + c.w, y)
    end
  end }
end

function layout(gc, nd, sz, lvl)
  local t = nd.t
  if t == "row" then return rowBox(gc, nd, sz, lvl)
  elseif t == "txt" then return textBox(gc, nd.s, sz)
  elseif t == "frac" then return fracBox(gc, nd, sz, lvl)
  elseif t == "sqrt" then return sqrtBox(gc, nd, sz, lvl)
  elseif t == "scr" then return scrBox(gc, nd, sz, lvl)
  elseif t == "op" then return opBox(gc, nd, sz)
  elseif t == "delim" then return delimBox(gc, layout(gc, nd.x, sz, lvl), nd.l, nd.r, sz)
  elseif t == "array" then return arrayBox(gc, nd, sz, lvl)
  elseif t == "acc" then return accBox(gc, nd, sz, lvl)
  elseif t == "space" then local _, a, d = metrics(gc, "1", sz); return { w = nd.w, a = a, d = d, draw = function() end }
  end
  return textBox(gc, "?", sz)
end

-- family: the chat font family ("serif" or "sansserif"); size: Nspire font size
function TeX.box(gc, src, family, size)
  FAM = family or "sansserif"
  local ok, bx = pcall(function() return layout(gc, TeX.parse(src), size, 0) end)
  if ok then return bx end
  return nil
end

-- text ascent used by the chat so prose and formulas share one baseline
function TeX.ascent(gc, family, size)
  FAM = family or "sansserif"
  local _, a, d = metrics(gc, "1", size)
  return a, d
end
