-- ===========================================================================
-- nScroll: an endless scroller. The main page is memes and photos, one per screen,
-- painted at the calculator's own resolution. A second page has text posts.
--   Memes: down / click next, up back, left / right channel, enter zoom (arrows look around)
--          q sharper or faster, i load times, r newest
--   Posts: the same keys, no zoom
--   Memes come from Lemmy, posts from Bluesky: public addresses, no account, no key.
--   Needs firmware capabilities: fetch (JGET) and, for pictures, pic (firmware 5.8). Uses time for "3h".
--
-- What is hidden: anything marked NSFW, every post or author that carries a content label,
-- and authors who ask not to be shown to apps without a sign-in.
-- ===========================================================================
do
local T = {
  bg = { 10, 12, 18 }, card = { 24, 28, 38 }, card2 = { 44, 52, 70 }, line = { 58, 66, 86 },
  text = { 255, 255, 255 }, muted = { 200, 208, 224 }, faint = { 140, 150, 172 },
  accent = { 0, 220, 200 }, accentText = { 0, 34, 32 }, ok = { 0, 220, 200 }, warn = { 255, 200, 70 }, err = { 255, 90, 110 },
  headBg = { 10, 12, 18 }, headText = { 255, 255, 255 }, headFaint = { 140, 150, 172 }, font = "sansserif",
}
local HEART, REPOST, REPLY = { 255, 80, 120 }, { 90, 220, 120 }, { 110, 170, 255 }

-- name, what it is, who made the feed, the feed's own name.   To add one, copy a line.
local FEEDS = {
  { "Discover", "What is popular right now", "z72i7hdynmk6r22z27h6tvur", "whats-hot" },
  { "News", "Verified news outlets", "kkf4naxqmweop7dv4l2iqqf5", "verified-news" },
  { "Cats", "It is cats", "jfhpnnst6flqway4eaeqzj2a", "cats" },
  { "NBA", "Basketball talk", "25zp6dqvuu53muwi6fy7ln3u", "nba-convo" },
  { "College hoops", "College basketball", "wdsx45erphqsmuag3w2fq3k7", "CollegeBball" },
  { "Formula 1", "Races, teams and arguments", "gkvpokm7ec5j5yxls6xk4e3z", "formula-one" },
  { "Game dev", "People making games", "4jrld6fwpnwqehtce56qshzv", "game-dev" },
  { "Star Wars", "A long time ago", "oio4hkxaop4ao4wz2pp3f4cr", "starwars" },
  { "Tech", "Technology headlines", "cndfx4udwgvpjaakvxvh7wm5", "flipboard-tech" },
  { "Space", "Posts by astronomers", "jcoy7v3a2t4rcfdh6i4kza25", "astro" },
  { "Books", "What people are reading", "geoqe3qls5mwezckxxsewys2", "aaaexopfwwyk6" },
  { "Cooking", "Dinner ideas", "geoqe3qls5mwezckxxsewys2", "aaai43yetqshu" },
  { "Indie music", "New finds", "o7h5luxtujwgu62w5am7j2tj", "indie-music" },
  { "Birds", "Bird photos, described", "ffkgesg3jsv2j7aagkzrtcvt", "aaagllxbcbsje" },
  { "Animals", "Mammals of every size", "ffkgesg3jsv2j7aagkzrtcvt", "aaan2gurxv3kk" },
}
local URL = "https://public.api.bsky.app/xrpc/app.bsky.feed.getFeed?feed=at://did:plc:%s/app.bsky.feed.generator/%s&limit=%d"
-- "*" paths come back as one comma separated line. None of these values can hold a comma.
local HEADS = { "cursor", "feed.*.post.cid", "feed.*.post.author.handle", "feed.*.post.likeCount", "feed.*.post.repostCount",
                "feed.*.post.replyCount", "feed.*.post.indexedAt", "feed.*.post.embed.$type" }
-- Free text can hold anything, line breaks too, so each block ends with the post's cid as an end mark.
local EACH = { "feed.%d.post.labels.*.val", "feed.%d.post.author.labels.*.val", "feed.%d.post.embed.external.title",
               "feed.%d.post.record.text", "feed.%d.post.cid" }
-- Photo descriptions can be long and a reply stops at 6000 bytes, so they go last.
local LAST = { "feed.%d.post.embed.images.0.alt", "feed.%d.post.cid" }
local MAX_CMD = 1080            -- the nternet-Link drops longer command lines
local PER_PAGE = 4              -- posts per request, when the command has room for them
local AHEAD = 4                 -- load more when fewer than this many posts are left
local KEEP = 60                 -- posts kept to scroll back through
local METERS = 0.049            -- one calculator screen is 49 mm tall
local HARMLESS = { bot = true, ["vip-protection"] = true }

local S = { feed = 1, posts = {}, at = 1, seen = {}, cursor = "", gen = 0, busy = false, want = false, ended = false,
            err = nil, errT = 0, cap = PER_PAGE, dry = 0, empty = 0, off = 0, count = 0, total = 0, clock = nil, clockT = 0, anim = nil }

-- ---- text -----------------------------------------------------------------
local SWAP = { ["\226\128\152"] = "'", ["\226\128\153"] = "'", ["\226\128\156"] = '"', ["\226\128\157"] = '"',
  ["\226\128\147"] = "-", ["\226\128\148"] = "-", ["\226\128\166"] = "...", ["\226\128\162"] = "*", ["\226\134\146"] = "->",
  ["\226\128\168"] = "\n", ["\226\128\169"] = "\n", ["\194\160"] = " ", ["\194\173"] = "" }
-- keeps Latin, Greek and Cyrillic, drops emoji. Second value: true if most of it cannot be shown.
local function clean(s)
  local lost = 0
  s = s:gsub("[\192-\255][\128-\191]*", function(c)
    if SWAP[c] then return SWAP[c] end
    local b = c:byte()
    if #c == 2 and b >= 194 and b <= 211 and b ~= 204 and b ~= 205 then return c end
    if b >= 212 and b <= 237 and b ~= 226 then lost = lost + 1 end      -- a letter from a script the calculator has no font for
    return ""
  end)
  s = s:gsub("\r", ""):gsub("\t", " "):gsub("[%z\1-\9\11-\31]", "")
  s = s:gsub("[ ]+", " "):gsub(" ?\n ?", "\n"):gsub("\n\n+", "\n")
  s = Kit.trim(s)
  return s, lost * 2 > #s
end
local function encode(s)
  return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function short(n)
  n = tonumber(n) or 0
  if n >= 1e6 then return string.format("%.1fM", n / 1e6) end
  if n >= 1e4 then return string.format("%.0fK", n / 1e3) end
  if n >= 1e3 then return string.format("%.1fK", n / 1e3) end
  return string.format("%d", n)
end
local function unixOf(iso)
  local y, m, d, h, mi = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+)")
  if not y then return nil end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y = y - 1; m = m + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * (m - 3) + 2) / 5) + d - 719469
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60
end
local function age(post)
  if not S.clock or not post.unix then return "" end
  local s = math.max(0, S.clock + (Kit.now() - S.clockT) / 1000 - post.unix)
  if s < 3600 then return math.max(1, math.floor(s / 60)) .. "m" end
  if s < 86400 then return math.floor(s / 3600) .. "h" end
  if s < 86400 * 365 then return math.floor(s / 86400) .. "d" end
  return math.floor(s / 86400 / 365) .. "y"
end
local function distance(n) return string.format("%.1f m", n * METERS) end

-- ---- loading --------------------------------------------------------------
local load
local function request(n)                 -- the JGET command for n posts from S.cursor
  local f = FEEDS[S.feed]
  local url = string.format(URL, f[3], f[4], n)
  if S.cursor ~= "" then url = url .. "&cursor=" .. encode(S.cursor) end
  local p = {}
  for _, h in ipairs(HEADS) do p[#p + 1] = h end
  for _, part in ipairs({ EACH, LAST }) do
    for i = 0, n - 1 do for _, e in ipairs(part) do p[#p + 1] = string.format(e, i) end end
  end
  return "JGET " .. url .. "\t" .. table.concat(p, ",")
end
local function blocked(labels)
  for l in labels:gmatch("[^,]+") do if not HARMLESS[l] then return true end end
  return false
end
local function parse(data)                -- reply -> list of posts, next cursor, number of posts sent
  local l = Kit.split(data, "\n")
  local cids = (l[2] or "") ~= "" and Kit.split(l[2], ",") or {}
  local col = {}
  for i = 3, 8 do col[i] = Kit.split(l[i] or "", ",") end
  local out, k = {}, 9
  local function upTo(mark)               -- the lines before the end mark, or nil if the reply was cut short
    local part = {}
    while l[k] do
      if l[k] == mark then k = k + 1 return table.concat(part, "\n") end
      part[#part + 1] = l[k]; k = k + 1
    end
    return nil, table.concat(part, "\n")
  end
  local found = {}
  for i, cid in ipairs(cids) do
    local labels, title = (l[k] or "") .. "," .. (l[k + 1] or ""), l[k + 2] or ""
    k = k + 3
    local raw = upTo(cid)
    if not raw then break end
    found[i] = { labels = labels, title = title, raw = raw }
  end
  for i, f in ipairs(found) do
    local cid = cids[i]
    local alt, cut = upTo(cid)
    local text, odd = clean(f.raw)
    local kind = (col[8][i] or ""):match("embed%.(%a+)") or ""
    local tag = (kind == "images" or kind == "gallery") and "PHOTO" or kind == "video" and "VIDEO" or kind == "external" and "LINK"
                or kind == "recordWithMedia" and "PHOTO + QUOTE" or kind == "record" and "QUOTE" or nil
    local extra = clean(tag == "LINK" and f.title or alt or cut or "")
    if not S.seen[cid] then
      S.seen[cid] = true
      if not blocked(f.labels) and not odd and (text ~= "" or extra ~= "") then
        out[#out + 1] = { who = (col[3][i] or "?"):gsub("%.bsky%.social$", ""), text = text, tag = tag, extra = extra, feed = S.feed,
                          likes = short(col[4][i]), reposts = short(col[5][i]), replies = short(col[6][i]), unix = unixOf(col[7][i]) }
      end
    end
  end
  return out, l[1] or "", #cids
end
local function step(d)                    -- move one post and start the slide
  S.at = S.at + d; S.off = 0
  S.anim = { from = d, t0 = Kit.now() }
  if d > 0 and S.at > (S.far or 1) then
    S.far = S.at; S.count = S.count + 1; S.total = S.total + 1
    if S.count % 50 == 0 then Kit.toast(S.count .. " posts, " .. distance(S.count) .. " of scrolling") end
  end
  while #S.posts > KEEP and S.at > KEEP / 2 do table.remove(S.posts, 1); S.at = S.at - 1; S.far = S.far - 1 end
  load()
end
local function flow()                     -- this feed has run out: carry on with the next one
  S.feed = S.feed % #FEEDS + 1
  S.cursor, S.dry, S.cap, S.empty = "", 0, PER_PAGE, S.empty + 1
  if S.empty > #FEEDS then S.ended = true end
end
function load(force)
  if S.busy or S.ended or not Kit.S.ready then return end
  if not force and #S.posts - S.at >= AHEAD then return end
  if S.err and not force and Kit.now() - S.errT < 15000 then return end
  if #request(1) > MAX_CMD then flow() end   -- some feeds grow their page marker until it no longer fits
  local n = S.cap
  while n > 1 and #request(n) > MAX_CMD do n = n - 1 end
  S.busy = true
  local gen = S.gen
  local sent = Kit.send(request(n), function(kind, data)
    if gen ~= S.gen then return end       -- the feed was changed while this was on its way
    S.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if S.cap > 1 and (data:find("TOO BIG", 1, true) or data:find("NOT JSON", 1, true)) then S.cap = math.floor(S.cap / 2) return load(true) end
      if data:find("HTTP [45]") and not data:find("HTTP 429", 1, true) and #S.posts > 0 then flow() return load() end
      S.errT = Kit.now()
      S.err = data:find("HTTP 5", 1, true) and "This feed is not answering right now" or data:find("HTTP 429", 1, true) and "Slow down: too many requests"
              or data:find("HTTP 4", 1, true) and "This feed is gone" or data:find("NO WIFI", 1, true) and "No Wi-Fi" or data
      return
    end
    local first = #S.posts == 0
    local got, cursor, count = parse(data)
    S.err = nil
    for _, p in ipairs(got) do S.posts[#S.posts + 1] = p end
    if #got > 0 then S.dry, S.empty = 0, 0 else S.dry = S.dry + 1 end
    if cursor == "" or (count == 0 and cursor == S.cursor) or S.dry >= 8 then flow() else S.cursor = cursor end
    if first and #got > 0 then S.at, S.far = 1, 1; S.count = S.count + 1; S.total = S.total + 1; S.want = false
    elseif S.want and S.posts[S.at + 1] then S.want = false; step(1) end
    load()
  end)
  if not sent then S.busy = false end
end
local function restart()                  -- newest posts of the current feed
  S.gen = S.gen + 1
  S.posts, S.seen, S.at, S.far, S.off, S.cursor, S.dry = {}, {}, 1, 1, 0, "", 0
  S.busy, S.want, S.ended, S.err, S.anim, S.cap, S.empty = false, false, false, nil, nil, PER_PAGE, 0
  load(true)
end
local function pickFeed(i)
  S.feed = (i - 1) % #FEEDS + 1
  Kit.save("ns_feed", S.feed); Kit.save("ns_total", S.total)
  restart()
end

-- ---- drawing --------------------------------------------------------------
local TOP, SIDE = 48, 36                  -- where the text starts, width of the column with the counts
local function heart(gc, x, y)
  gc:fillArc(x, y, 8, 8, 0, 360); gc:fillArc(x + 6, y, 8, 8, 0, 360)
  gc:fillPolygon({ x, y + 5, x + 14, y + 5, x + 7, y + 13, x, y + 5 })
end
local function loop(gc, x, y)
  gc:fillRect(x + 1, y + 2, 9, 2); gc:fillRect(x + 1, y + 2, 2, 7)
  gc:fillRect(x + 4, y + 10, 9, 2); gc:fillRect(x + 11, y + 5, 2, 7)
  gc:fillPolygon({ x + 9, y - 1, x + 14, y + 3, x + 9, y + 7, x + 9, y - 1 })
  gc:fillPolygon({ x + 5, y + 7, x, y + 11, x + 5, y + 15, x + 5, y + 7 })
end
local function bubble(gc, x, y)
  Kit.rrect(gc, x, y, 14, 10, 4); gc:fillPolygon({ x + 3, y + 8, x + 9, y + 8, x + 3, y + 14, x + 3, y + 8 })
end
local function layout(gc, p)              -- wraps once per post: measuring text is slow on the calculator
  if p.lines then return end
  local w, room = Kit.W - SIDE - 22, Kit.H - TOP - 20
  for _, size in ipairs({ 14, 12, 10, 9 }) do
    gc:setFont("sansserif", "r", size)
    local lh, rows = math.floor(size * 1.5), {}
    if p.text ~= "" then for _, s in ipairs(Kit.wrap(gc, p.text, w)) do rows[#rows + 1] = { s = s, size = size, h = lh } end end
    if p.tag then
      if #rows > 0 then rows[#rows + 1] = { h = 5 } end
      rows[#rows + 1] = { tag = p.tag, h = 15 }
      if p.extra ~= "" then
        gc:setFont("sansserif", "i", 9)
        for _, s in ipairs(Kit.wrap(gc, p.extra, w - 8)) do rows[#rows + 1] = { s = s, size = 9, alt = true, h = 13 } end
      end
    end
    local h = 0
    for _, r in ipairs(rows) do h = h + r.h end
    p.lines, p.height = rows, h
    if h <= room then break end
  end
  p.room = room
end
local FACES = { { 0, 150, 140 }, { 200, 80, 110 }, { 90, 110, 220 }, { 200, 130, 30 }, { 130, 80, 190 }, { 60, 140, 70 } }
local function drawPost(gc, p, dy, off)
  layout(gc, p)
  local W, H = Kit.W, Kit.H
  local top = Kit.HEADER + 3 + dy
  Kit.rgb(gc, T.card); Kit.rrect(gc, 4, top, W - 8, H - Kit.HEADER - 18, 8)
  local sum = 0
  for i = 1, #p.who do sum = sum + p.who:byte(i) end
  Kit.rgb(gc, FACES[sum % #FACES + 1]); gc:fillArc(10, top + 4, 17, 17, 0, 360)
  Kit.textC(gc, p.who:sub(1, 1):upper(), 18.5, top + 6, T.text, 9, "b")
  Kit.textR(gc, age(p), W - 12, top + 6, T.faint, 8)
  gc:setFont("sansserif", "b", 9)
  Kit.text(gc, Kit.fit(gc, p.who, W - 78), 32, top + 5, T.muted, 9, "b")
  local y0 = TOP + dy
  local ct, cb = math.max(Kit.HEADER, y0), math.min(H - 16, y0 + p.room)
  if cb > ct then
    gc:clipRect("set", 0, ct, W - SIDE - 4, cb - ct)
    local y = y0 - off
    for _, r in ipairs(p.lines) do
      if y + r.h > ct and y < cb then
        if r.tag then
          gc:setFont("sansserif", "b", 7)
          Kit.rgb(gc, T.card2); Kit.rrect(gc, 10, y + 1, gc:getStringWidth(r.tag) + 10, 12, 4)
          Kit.text(gc, r.tag, 15, y + 2, T.accent, 7, "b")
        elseif r.s then
          if r.alt then Kit.rgb(gc, T.line); gc:fillRect(11, y, 2, r.h) end
          Kit.text(gc, r.s, r.alt and 18 or 12, y, r.alt and T.muted or T.text, r.size, r.alt and "i" or "r")
        end
      end
      y = y + r.h
    end
    gc:clipRect("reset")
  end
  local cx = W - 8 - SIDE / 2
  local y = top + 38
  if y > Kit.HEADER - 14 and y < H then
    Kit.rgb(gc, HEART); heart(gc, cx - 7, y); Kit.textC(gc, p.likes, cx, y + 16, T.muted, 7, "b")
    Kit.rgb(gc, REPOST); loop(gc, cx - 7, y + 40); Kit.textC(gc, p.reposts, cx, y + 57, T.muted, 7, "b")
    Kit.rgb(gc, REPLY); bubble(gc, cx - 7, y + 82); Kit.textC(gc, p.replies, cx, y + 98, T.muted, 7, "b")
  end
end
local function overflow(p) return p.lines and math.max(0, p.height - p.room) or 0 end
local SLIDE = 180

local Feed = { id = "feed", name = "Posts" }
function Feed.paint(gc)
  local W, H = Kit.W, Kit.H
  local p = S.posts[S.at]
  if not p then
    local msg = S.err or (not Kit.S.ready and "Plug in your nternet-Link") or (S.ended and "Nothing to show in this feed right now") or "Loading " .. FEEDS[S.feed][1] .. "..."
    local hint = (S.err or S.ended) and "enter: try again     right: next feed" or (Kit.S.ready and not Kit.S.wifi.up and "Not on Wi-Fi yet? Press shift + tab") or ""
    gc:setFont("sansserif", "b", 11)
    Kit.textC(gc, Kit.fit(gc, msg, W - 20), W / 2, 90, S.err and T.err or T.muted, 11, "b")
    Kit.textC(gc, hint, W / 2, 112, T.faint, 8)
    return
  end
  local a, dy = S.anim, 0
  if a then
    local f = (Kit.now() - a.t0) / SLIDE
    if f >= 1 then S.anim = nil else dy = math.floor(a.from * (1 - f) * (1 - f) * (H - Kit.HEADER)) end
  end
  if dy ~= 0 then
    local other = S.posts[S.at - S.anim.from]
    if other then drawPost(gc, other, dy - S.anim.from * (H - Kit.HEADER), 0) end
  end
  drawPost(gc, p, dy, S.off)
  Kit.rgb(gc, T.bg); gc:fillRect(0, H - 14, W, 14)
  Kit.text(gc, FEEDS[p.feed][1], 6, H - 13, T.accent, 7, "b")
  local note = (S.off < overflow(p) and "down: read on") or (S.posts[S.at + 1] and "down: next") or (S.ended and "You reached the end of everything")
               or S.err or "loading more..."
  Kit.textC(gc, note, W / 2, H - 13, S.err and not S.posts[S.at + 1] and T.err or T.faint, 7)
  Kit.textR(gc, S.count .. "  |  " .. distance(S.count), W - 6, H - 13, T.faint, 7)
end
function Feed.open() if #S.posts == 0 then load() end end
function Feed.down()
  local p = S.posts[S.at]
  if not p then return Feed.enter() end
  local more = overflow(p)
  if S.off < more then S.off = math.min(more, S.off + p.room - 26) return end
  if S.posts[S.at + 1] then step(1)
  elseif not S.ended then S.want = true; load(true) end
end
function Feed.up()
  if S.off > 0 then S.off = math.max(0, S.off - (S.posts[S.at].room - 26)) return end
  S.want = false
  if S.at > 1 then step(-1) end
end
function Feed.enter()
  if S.posts[S.at] then return Feed.down() end
  if not S.busy then restart() end
end
function Feed.mouseDown() Feed.enter() end
local function here() local p = S.posts[S.at]; return p and p.feed or S.feed end
function Feed.left() pickFeed(here() - 1) end
function Feed.right() pickFeed(here() + 1) end
function Feed.charIn(ch) if ch == "r" or ch == "R" then restart() end end

-- ===========================================================================
-- memes and photos
-- ===========================================================================
-- name, what it is, Lemmy community.   To add one, copy a line.
local CHANNELS = {
  { "Memes", "The main event", "memes@lemmy.world" },
  { "Funny", "Funny pictures", "funny@sh.itjust.works" },
  { "me_irl", "Same", "me_irl@lemmy.world" },
  { "Programmer humor", "It works on my calculator", "programmer_humor@programming.dev" },
  { "Science memes", "Peer reviewed", "science_memes@mander.xyz" },
  { "History memes", "Old news", "historymemes@piefed.social" },
  { "Star Wars memes", "Hello there", "starwarsmemes@lemmy.world" },
  { "Star Trek memes", "Set phasers to funny", "tenforward@lemmy.world" },
  { "RPG memes", "Roll for humor", "rpgmemes@ttrpg.network" },
  { "Linux memes", "Btw", "linuxmemes@lemmy.world" },
  { "Comics", "Comic strips", "comicstrips@lemmy.world" },
  { "Cats", "Cat photos", "cat@lemmy.world" },
  { "Dogs", "Dog photos", "dogs@lemmy.world" },
  { "Owls", "Superb owls", "superbowl@lemmy.world" },
  { "Photos", "Interesting pictures", "pics@lemmy.world" },
}
local LIST = "https://lemmy.world/api/v3/post/list?type_=All&sort=Hot&limit=%d&community_name=%s"
local COLS = { "next_page", "posts.*.post.id", "posts.*.post.nsfw", "posts.*.community.nsfw", "posts.*.post.url_content_type",
               "posts.*.post.thumbnail_url", "posts.*.post.published", "posts.*.counts.score", "posts.*.counts.comments" }
local BAR = 28                            -- title and channel under the picture
-- name, screen pixels per picture pixel, most bytes to send
local QUALITY = { { "sharp", 1, 9000 }, { "medium", 1.5, 6000 }, { "fast", 2, 4000 } }
local M = { ch = 1, list = {}, at = 1, far = 0, seen = {}, cursor = "", gen = 0, busy = false, ended = false, cap = 5, dry = 0,
            err = nil, errT = 0, q = 1, zoom = nil, info = false, job = nil, paintMs = nil }

-- ---- picture code -> rectangles (format: see the PIC service) ----------------
-- Works in slices so the calculator stays responsive. out.cols[i] = { x, y, w, h, x, y, w, h, ... } for colour i
local function decoder(data)
  local nl = data:find("\n", 1, true)
  local W, H, n, sw, sh = (nl and data:sub(1, nl - 1) or ""):match("^P1 (%d+) (%d+) (%d+) (%d+) (%d+)$")
  if not W then return nil end
  W, H, n = tonumber(W), tonumber(H), tonumber(n)
  local byte = data.byte
  local pal, cols, area = {}, {}, {}
  for c = 0, n - 1 do pal[c] = { byte(data, nl + 1 + c * 3, nl + 3 + c * 3) }; cols[c] = {}; area[c] = 0 end
  local out = { W = W, H = H, pal = pal, cols = cols, n = n, rects = 0, sw = tonumber(sw), sh = tonumber(sh) }
  local i, y = nl + 1 + n * 3, 0
  local xs, cs, k = { 0 }, { -1 }, 1      -- the row above as runs: start and colour of each
  local open = {}                         -- start x -> { place in its colour's list, width, colour } of rectangles that may grow
  return function(ms)                     -- true when finished, nil on damaged data
    local t0 = Kit.now()
    while y < H do
      local nx, nc, m = {}, {}, 0         -- this row as runs
      local x, a, last = 0, 1, -1
      while x < W do
        local b = byte(data, i)
        if not b then return nil end
        i = i + 1
        local what, len = math.floor(b / 16), b % 16 + 1
        if len == 16 then
          local e = byte(data, i)
          if not e then return nil end
          len = 16 + e; i = i + 1
        end
        local stop = x + len
        if stop > W then return nil end
        if what < 15 then
          if what >= n then return nil end
          if what ~= last then m = m + 1; nx[m] = x; nc[m] = what; last = what end
        else                              -- copy the runs above between x and stop
          if y == 0 then return nil end
          while a < k and xs[a + 1] <= x do a = a + 1 end
          local p = a
          while p <= k and xs[p] < stop do
            local c = cs[p]
            if c ~= last then m = m + 1; nx[m] = xs[p] > x and xs[p] or x; nc[m] = c; last = c end
            p = p + 1
          end
        end
        x = stop
      end
      local now = {}
      for j = 1, m do
        local x0, c = nx[j], nc[j]
        local w = (nx[j + 1] or W) - x0
        local o = open[x0]
        area[c] = area[c] + w
        if o and o[2] == w and o[3] == c then local l = cols[c]; l[o[1] + 3] = l[o[1] + 3] + 1
        else
          local l = cols[c]
          local at = #l + 1
          l[at] = x0; l[at + 1] = y; l[at + 2] = w; l[at + 3] = 1
          o = { at, w, c }; out.rects = out.rects + 1
        end
        now[x0] = o
      end
      open = now; xs, cs, k = nx, nc, m
      y = y + 1
      if y < H and Kit.now() - t0 > ms then return false end
    end
    local base = 0                        -- the most common colour is painted once, as the background
    for c = 1, n - 1 do if area[c] > area[base] then base = c end end
    out.rects = out.rects - #cols[base] / 4
    cols[base] = {}; out.base = base
    return true, out
  end
end
local function paintPic(gc, p, x0, y0, w, h)
  local s = math.min(w / p.W, h / p.H)
  if s < 1.5 and s > 1 then s = 1 end     -- whole pixels keep small lettering readable
  local pw, ph = math.floor(p.W * s), math.floor(p.H * s)
  x0 = x0 + math.floor((w - pw) / 2); y0 = y0 + math.floor((h - ph) / 2)
  local c = p.pal[p.base]
  gc:setColorRGB(c[1], c[2], c[3]); gc:fillRect(x0, y0, pw, ph)
  local floor = math.floor
  for i = 0, p.n - 1 do
    local l = p.cols[i]
    if #l > 0 then
      c = p.pal[i]; gc:setColorRGB(c[1], c[2], c[3])
      if s == 1 then
        for j = 1, #l, 4 do gc:fillRect(x0 + l[j], y0 + l[j + 1], l[j + 2], l[j + 3]) end
      else
        for j = 1, #l, 4 do
          local xa, ya = floor(l[j] * s), floor(l[j + 1] * s)
          gc:fillRect(x0 + xa, y0 + ya, floor((l[j] + l[j + 2]) * s) - xa, floor((l[j + 1] + l[j + 3]) * s) - ya)
        end
      end
    end
  end
end

-- ---- loading ----------------------------------------------------------------
local pump
local function picCmd(p, zoom)
  local q = QUALITY[M.q]
  local side = zoom and (p.small and 256 or 384) or (p.small and 256 or 320)
  local z = zoom or { 100, 50, 50 }
  return string.format("PIC %s?format=jpg&thumbnail=%d\t%d\t%d\t15\t%d\t%d\t%d\t%d", p.url, side,
                       math.floor(Kit.W / q[2]), math.floor((Kit.H - BAR) / q[2]), q[3], z[1], z[2], z[3])
end
local function getPic(p, zoom)
  M.busy = true
  local gen, q, t0 = M.gen, M.q, Kit.now()
  local sent = Kit.send(picCmd(p, zoom), function(kind, data)
    if gen ~= M.gen then return end
    M.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if data:find("UNPLUGGED", 1, true) or data:find("TIMED OUT", 1, true) or data:find("NO RESPONSE", 1, true) or data:find("PIC NET", 1, true) then
        M.err, M.errT = "The picture did not arrive", Kit.now()          -- worth another try in a moment
      elseif not p.small then p.small = true                             -- too big for the nternet-Link's memory: ask for a smaller original
      else p.bad = true; if zoom then M.zoom = nil; p.bad = nil; p.noZoom = true end end
    elseif q == M.q then
      M.err = nil
      local d = { data = data, ms = Kit.now() - t0, bytes = #data }
      if zoom then if M.zoom == zoom then zoom.pic = d end else p.pic = d end
    end
    pump()
  end)
  if not sent then M.busy = false end
end
local function getPage()
  M.busy = true
  local gen, n = M.gen, M.cap
  local cols = {}
  for i, c in ipairs(COLS) do cols[i] = c end
  for i = 0, n - 1 do cols[#cols + 1] = "posts." .. i .. ".post.name" end
  local url = string.format(LIST, n, CHANNELS[M.ch][3]) .. (M.cursor ~= "" and "&page_cursor=" .. encode(M.cursor) or "")
  local sent = Kit.send("JGET " .. url .. "\t" .. table.concat(cols, ","), function(kind, data)
    if gen ~= M.gen then return end
    M.busy = false
    if kind ~= "result" then
      data = tostring(data)
      if M.cap > 1 and (data:find("TOO BIG", 1, true) or data:find("NOT JSON", 1, true)) then M.cap = math.floor(M.cap / 2) return pump() end
      M.errT = Kit.now()
      M.err = data:find("HTTP 429", 1, true) and "Slow down: too many requests" or data:find("HTTP", 1, true) and "The meme server is not answering right now"
              or data:find("NO WIFI", 1, true) and "No Wi-Fi" or data
      return
    end
    M.err = nil
    local l = Kit.split(data, "\n")
    local col = {}
    for i = 2, #COLS do col[i] = Kit.split(l[i] or "", ",") end
    local new = 0
    for i, id in ipairs(col[2]) do
      local url = (col[6][i] or ""):match("^(https://[%w%.%-]+/pictrs/image/[%w%.%-]+)")
      if id ~= "" and not M.seen[id] then
        M.seen[id] = true
        if url and col[3][i] == "false" and col[4][i] == "false" and (col[5][i] or ""):sub(1, 6) == "image/" then
          M.list[#M.list + 1] = { url = url, title = clean(l[#COLS + i] or ""), unix = unixOf(col[7][i]), score = short(col[8][i]), comments = short(col[9][i]) }
          new = new + 1
        end
      end
    end
    M.dry = new > 0 and 0 or M.dry + 1
    if (l[1] or "") == "" or l[1] == M.cursor or M.dry >= 10 then M.ended = true end
    M.cursor = l[1] or ""
    pump()
  end)
  if not sent then M.busy = false end
end
-- One request at a time, most wanted first: the picture on screen, more posts, then the next two pictures.
function pump()
  local p = M.list[M.at]
  if p and p.bad then                     -- cannot be shown: drop it
    table.remove(M.list, M.at)
    if M.at > #M.list and M.at > 1 and M.ended then M.at = #M.list end
    return pump()
  end
  local z = M.zoom
  local want = z or p
  if want and not want.rects and want.pic and not M.job then
    local d = decoder(want.pic.data)
    if d then M.job = { run = d, to = want } elseif z then M.zoom = nil else p.bad = true return pump() end
  end
  if p and p.title and M.at > M.far then M.far = M.at; S.count = S.count + 1; S.total = S.total + 1 end
  if M.busy or not Kit.S.ready or not Kit.has("pic") then return end
  if M.err and Kit.now() - M.errT < 8000 then return end
  if z and not z.pic then return getPic(p, z) end
  if p and not p.pic then return getPic(p) end
  if not M.ended and #M.list - M.at < 3 then return getPage() end
  for i = M.at + 1, M.at + 2 do
    local q = M.list[i]
    if q and not q.pic and not q.bad then return getPic(q) end
  end
end
local function tickJob()                  -- turn picture code into rectangles, a slice at a time
  local j = M.job
  if not j then return end
  local ok, out = j.run(45)
  if ok == false then return end
  M.job = nil
  if ok then
    j.to.rects = out
    local shownNow = j.to == (M.zoom or M.list[M.at])
    if shownNow then Kit.redraw(true) end
  elseif j.to == M.zoom then M.zoom = nil; Kit.redraw(true)
  else j.to.bad = true end
  pump()
  local n = M.list[M.at + 1]              -- have the next one ready before it is asked for
  if not M.job and n and n.pic and not n.rects and not n.bad then
    local d = decoder(n.pic.data)
    if d then M.job = { run = d, to = n } else n.bad = true end
  end
end
local function moveTo(i)
  M.at = i; M.zoom = nil
  if M.job and M.job.to ~= M.list[i] then M.job = nil end
  for k, p in ipairs(M.list) do           -- keep memory small: rectangles for 3 pictures, code for 7
    if k < i - 1 or k > i + 1 then p.rects = nil end
    if k < i - 3 or k > i + 3 then p.pic = nil end
  end
  while M.at > 40 do table.remove(M.list, 1); M.at = M.at - 1; M.far = M.far - 1 end
  pump()
end
local function memes()                    -- newest of the current channel
  M.gen = M.gen + 1
  M.list, M.seen, M.at, M.far, M.cursor, M.dry, M.cap = {}, {}, 1, 0, "", 0, 5
  M.busy, M.ended, M.err, M.zoom, M.job = false, false, nil, nil, nil
  pump()
end
local function pickChannel(i)
  M.ch = (i - 1) % #CHANNELS + 1
  Kit.save("ns_ch", M.ch); Kit.save("ns_total", S.total)
  memes()
end

-- ---- the page -----------------------------------------------------------------
local Memes = { id = "memes", name = "Memes", full = true }
function Memes.quiet() local p = M.list[M.at]; return p ~= nil and p.rects ~= nil end
function Memes.open() pump() end
function Memes.paint(gc)
  local W, H = Kit.W, Kit.H
  local p = M.list[M.at]
  local r = (M.zoom and M.zoom.rects) or (p and p.rects)
  Kit.rgb(gc, T.bg); gc:fillRect(0, 0, W, H)
  if r then
    local t0 = Kit.now()
    paintPic(gc, r, 0, 0, W, H - BAR)
    M.paintMs = Kit.now() - t0
  else
    local old = Kit.S.ready and not Kit.has("pic")
    local msg = not Kit.S.ready and "Plug in your nternet-Link" or old and "Pictures need firmware 5.8 or newer" or M.err
                or (M.ended and not p and "That was every meme. Nice work.") or "Loading " .. CHANNELS[M.ch][1] .. "..."
    gc:setFont("sansserif", "b", 11)
    Kit.textC(gc, Kit.fit(gc, msg, W - 20), W / 2, 78, M.err and T.err or T.muted, 11, "b")
    Kit.textC(gc, old and "tab: text posts work without it" or M.ended and not p and "right: next channel" or (Kit.S.ready and not Kit.S.wifi.up and "Not on Wi-Fi yet? Press shift + tab")
              or "tab: posts and channels", W / 2, 98, T.faint, 8)
  end
  Kit.rgb(gc, T.card); gc:fillRect(0, H - BAR, W, BAR)
  if p then
    gc:setFont("sansserif", "b", 9)
    Kit.text(gc, Kit.fit(gc, p.title, W - 12), 6, H - BAR + 1, T.text, 9, "b")
    Kit.rgb(gc, HEART); heart(gc, 6, H - 13)
    local left = p.score .. "   " .. p.comments .. (p.comments == "1" and " comment   " or " comments   ") .. age(p)
    if M.info and r then
      local d = (M.zoom or p).pic
      left = string.format("%s   sent %.1f KB in %.1f s   %d blocks drawn in %d ms", p.score, d.bytes / 1000, d.ms / 1000, r.rects, M.paintMs)
    end
    Kit.text(gc, left, 24, H - 14, T.muted, 7)
  end
  if not M.info or not r then
    Kit.textR(gc, M.zoom and (M.zoom.rects and "arrows: look around   enter: back" or "zooming in...") or CHANNELS[M.ch][1] .. "   " .. S.count, W - 6, H - 14, T.accent, 7, "b")
  end
end
local function look(dx, dy)
  local z = M.zoom
  if not z then return false end
  local x, y = Kit.clamp(z[2] + dx * 50, 0, 100), Kit.clamp(z[3] + dy * 50, 0, 100)
  if x ~= z[2] or y ~= z[3] then M.zoom = { z[1], x, y }; M.job = nil; pump() end
  return true
end
function Memes.down()
  if look(0, 1) then return end
  if M.list[M.at + 1] then moveTo(M.at + 1) elseif M.list[M.at] and not M.ended then moveTo(M.at + 1) elseif not M.list[M.at] and M.err then M.err = nil; pump()
  elseif M.ended then moveTo(#M.list + 1) end
end
function Memes.up() if look(0, -1) then return end if M.at > 1 then moveTo(M.at - 1) end end
function Memes.left() if not look(-1, 0) then pickChannel(M.ch - 1) end end
function Memes.right() if not look(1, 0) then pickChannel(M.ch + 1) end end
function Memes.enter()
  local p = M.list[M.at]
  if M.zoom then M.zoom = nil; pump()
  elseif p and p.rects and not p.noZoom then M.zoom = { 200, 50, 0 }; M.job = nil; pump()
  else Memes.down() end
end
function Memes.mouseDown() if M.zoom then M.zoom = nil; pump() else Memes.down() end end
function Memes.back() if M.zoom then M.zoom = nil; pump() return true end return false end
function Memes.charIn(ch)
  ch = ch:lower()
  if ch == "r" then memes()
  elseif ch == "i" then M.info = not M.info
  elseif ch == "q" then
    M.q = M.q % #QUALITY + 1; M.zoom, M.job = nil, nil
    Kit.save("ns_q", M.q)
    for _, p in ipairs(M.list) do p.pic, p.rects = nil, nil end
    M.gen = M.gen + 1; M.busy = false
    Kit.toast("Pictures: " .. QUALITY[M.q][1]); pump()
  end
end

-- ===========================================================================
-- the list of channels and feeds
-- ===========================================================================
local Feeds = { id = "feeds", name = "Channels" }
local function rows()
  local r = { { kind = "head", text = "SCROLLED  " .. S.count .. " (" .. distance(S.count) .. ")     ALL TIME  " .. S.total .. " (" .. distance(S.total) .. ")" },
              { kind = "head", text = "MEMES AND PHOTOS" } }
  for i, c in ipairs(CHANNELS) do r[#r + 1] = { kind = "item", text = c[1], sub = c[2], right = i == M.ch and "on" or nil, rightColor = T.ok, ch = i } end
  r[#r + 1] = { kind = "head", text = "TEXT POSTS" }
  for i, f in ipairs(FEEDS) do r[#r + 1] = { kind = "item", text = f[1], sub = f[2], right = i == S.feed and "on" or nil, rightColor = T.ok, feed = i } end
  return r
end
local st = { sel = 3, top = 0 }
function Feeds.open() st.sel = M.ch + 2 end
function Feeds.paint(gc) Kit.list(gc, rows(), st, nil, Kit.H - 4) end
function Feeds.up() Kit.moveSel(rows(), st, -1) end
function Feeds.down() Kit.moveSel(rows(), st, 1) end
function Feeds.enter()
  local r = rows()[st.sel]
  if r and r.ch then pickChannel(r.ch); Kit.goPageId("memes")
  elseif r and r.feed then pickFeed(r.feed); Kit.goPageId("feed") end
end

local App = { id = "scroll", name = "nScroll", blurb = "Memes, forever", theme = T, pages = { Memes, Feed, Feeds }, noStatus = true }
local function on(id) local p = Kit.page(); return p and p.id == id end
function App.open()
  local function saved(key, hi) return Kit.clamp(math.floor(tonumber(Kit.load(key, 1)) or 1), 1, hi) end
  S.feed, M.ch, M.q = saved("ns_feed", #FEEDS), saved("ns_ch", #CHANNELS), saved("ns_q", #QUALITY)
  S.total = math.floor(tonumber(Kit.load("ns_total", 0)) or 0)
end
function App.close() Kit.save("ns_total", S.total) end
function App.onLink(up)
  if not up then S.busy = false; M.busy = false return end
  if Kit.has("time") and not S.clock then Kit.time(function(u) if u then S.clock, S.clockT = u, Kit.now() end end) end
  S.err, M.err = nil, nil
  if on("feed") then load() else pump() end
end
function App.onWifi(up) if up then S.err, M.err = nil, nil; if on("feed") then load() else pump() end end end
function App.tick()
  if on("feed") then if S.want and not S.busy then load(true) elseif S.err then load() end
  elseif on("memes") then tickJob(); if M.err and not M.busy then pump() end end
end
function App.animating() return S.anim ~= nil end
App.menu = {
  { "Memes", function() Kit.goPageId("memes") end },
  { "Text posts", function() Kit.goPageId("feed") end },
  { "Channels", function() Kit.goPageId("feeds") end },
  { "Reset my scroll count", function() S.count, S.total = 0, 0; Kit.save("ns_total", 0); Kit.redraw() end },
}
function App.icon(gc, x, y, w, h)
  Kit.rgb(gc, T.card2); Kit.rrect(gc, x + 14, y - 3, 40, 13, 3)
  Kit.rgb(gc, T.card); Kit.rrect(gc, x + 8, y + 5, 52, 26, 5)
  Kit.rgb(gc, T.text); gc:fillRect(x + 14, y + 12, 26, 2); gc:fillRect(x + 14, y + 17, 20, 2)
  Kit.rgb(gc, HEART); heart(gc, x + 43, y + 12)
end
Kit.register(App)
end
