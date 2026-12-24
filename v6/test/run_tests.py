#!/usr/bin/env python3
"""Drives every nternet-Link app in the simulator against the fake device and saves screenshots.
   Run from this folder after  python3 ../calculator/build_apps.py :   python3 run_tests.py"""
import math, os, sys
from sim import Sim, Device, Image, jpick, pic_code
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "shots"); os.makedirs(OUT, exist_ok=True)
CALC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "calculator", "out")
fails = passes = 0
def check(c, m):
    global fails, passes
    if c: passes += 1; print("ok:   " + m)
    else: fails += 1; print("FAIL: " + m)
shots = []
def shot(s, name): p = os.path.join(OUT, name + ".png"); shots.append((name, s.render(p)))

def iss(dev):
    dev.k = getattr(dev, "k", 0) + 1
    t = dev.k * 15
    u = 0.6 + 2 * math.pi * t / 5570
    lat = math.degrees(math.asin(math.sin(math.radians(51.64)) * math.sin(u)))
    lon = (-60 + math.degrees(math.atan2(math.cos(math.radians(51.64)) * math.sin(u), math.cos(u))) - 360 / 86164 * t + 180) % 360 - 180
    return "%.4f\n%.4f\n418.6\n27580.2\ndaylight\n%d" % (lat, lon, 1797750000 + t)
def quote(key):
    sym = key.split("/chart/")[1].split("?")[0]
    base = {"%5EGSPC": 5210.4, "AAPL": 184.2, "BTC-USD": 61930.0, "EURUSD%3DX": 0.9214}.get(sym)
    if base is None: return None
    n = 78 if "range=1d" in key else 30
    pts = [base * (1 + 0.012 * math.sin(i / 6.0) + 0.0006 * i * (1 if sym != "BTC-USD" else -1)) for i in range(n)]
    name = {"%5EGSPC": "S&P 500", "AAPL": "Apple Inc.", "BTC-USD": "Bitcoin USD", "EURUSD%3DX": "EUR/USD"}[sym]
    return "%.4f\n%.4f\nUSD\n%s\n%s" % (pts[-1], base, name, ",".join("%.4f" % p for p in pts))
def device():
    d = Device()
    d.fetch = {"wheretheiss": lambda k: iss(d), "ip-api": "30.2672\n-97.7431\nAustin", "finance.yahoo": quote}
    return d

# ---------------------------------------------------------------- suite: home + Wi-Fi + QR
d = device(); s = Sim(os.path.join(CALC, "nlink_apps.lua"), d); s.run(500)
check(s.ev("Kit.S.ready") and s.ev("#Kit.apps") == 10, "suite loads, says hello, 10 apps on the home screen")
shot(s, "00_home")
for _ in range(3): s.key("arrowDown")
shot(s, "00_home_more"); check(s.has("Weather") and s.has("nScroll"), "the home screen scrolls to the last row")
for _ in range(3): s.key("arrowUp")
s.key("enterKey"); s.key("backtabKey"); s.run(500)
check(s.has("SAVED NETWORKS") and "SCANT" in d.sent, "every app has the Wi-Fi page; it scans on first open")
s.key("enterKey"); s.run(500)
check(s.ev("Kit.S.qrShow") and "PHONE" in d.sent, "phone setup shows the QR code sent by the device")
shot(s, "01_wifi_qr")
s.key("escapeKey"); shot(s, "02_wifi_page")
for _ in range(3): s.key("arrowDown")
s.key("enterKey"); s.type("badpass"); s.key("enterKey"); s.run(400)
check("Could not connect" in s.ev("Kit.S.status"), "wrong Wi-Fi password is reported")
s.key("enterKey"); s.type("hunter2"); s.key("enterKey"); s.run(400)
check(s.ev("Kit.S.wifi.ssid") == "Coffee Shop WiFi", "joins a network with the right password")

# ---------------------------------------------------------------- messenger
d = device(); s = Sim(os.path.join(CALC, "nlink_messenger.lua"), d); s.run(400)
s.key("enterKey"); s.type("Physics P3"); s.key("enterKey"); s.type("will"); s.key("enterKey"); s.run(500)
check("BUS JOIN m.physicsp3" in d.sent and "BUS SEND m.physicsp3\tJwill" in d.sent, "messenger joins the room on the bus and announces itself")
d.event("BUS m.physicsp3\tc3d4\tJmaya"); d.event("BUS m.physicsp3\tc3d4\tMmaya\x1fanyone get 3b? i keep getting a negative under the root")
d.event("BUS m.physicsp3\te5f6\tMjt\x1fx = 4, check your sign"); s.run(300)
s.type("ohh. thanks"); s.key("enterKey"); s.run(300)
check(d.sent[-1] == "BUS SEND m.physicsp3\tMwill\x1fohh. thanks", "messenger sends a chat line")
check(s.has("anyone get 3b?") and s.has("3 online"), "incoming messages and the online count show")
shot(s, "10_messenger_chat"); s.key("tabKey"); shot(s, "11_messenger_rooms")
d.event("BUS m.physicsp3\tc3d4\tW"); s.run(300)
check(d.sent[-1] == "BUS SEND m.physicsp3\tHwill", "answers a who is here request")

# ---------------------------------------------------------------- arcade
d = device(); s = Sim(os.path.join(CALC, "nlink_arcade.lua"), d); s.run(300); shot(s, "20_arcade_lobby")
s.key("enterKey"); s.run(3000); shot(s, "21_arcade_pong"); check(s.has("CALCULATOR"), "pong against the calculator runs")
s.key("escapeKey")
for _ in range(3): s.key("arrowDown")
s.key("enterKey"); s.run(300)                                   # host tic tac toe
code = [t for t in s.texts() if len(t) == 4 and t.isupper()][0]
check(("BUS JOIN g." + code) in d.sent, "hosting makes a 4 letter code and joins its channel")
shot(s, "22_arcade_host")
d.event("BUS g.%s\tffff\tj" % code); s.run(300)
check(d.sent[-1] == "BUS SEND g.%s\tsttt" % code, "host starts the match when the guest arrives")
s.key("enterKey"); s.run(200); check(d.sent[-1].endswith("\tm5"), "my move is sent to the other calculator")
d.event("BUS g.%s\tffff\tm1" % code); s.run(200); s.key("arrowLeft"); s.key("enterKey")
d.event("BUS g.%s\tffff\tm2" % code); s.run(200); s.key("arrowRight"); s.key("arrowRight"); s.key("enterKey"); s.run(300)
check(s.has("You win!"), "three in a row wins the online game")
shot(s, "23_arcade_ttt_online")
s.key("escapeKey"); s.key("arrowDown"); s.key("enterKey")        # connect 4 vs cpu
for c in range(5): s.key("enterKey"); s.run(900); s.key("arrowRight")
shot(s, "24_arcade_connect4")
s.key("escapeKey"); s.key("arrowDown"); s.key("arrowDown"); s.key("enterKey"); s.key("enterKey")
for i in range(10): s.key("enterKey"); s.run(900); s.key("arrowRight"); s.key("arrowDown")
shot(s, "25_arcade_battleship"); check(s.has("THEIR WATERS"), "battleship against the calculator runs")

# ---------------------------------------------------------------- shell
d = device(); s = Sim(os.path.join(CALC, "nlink_shell.lua"), d); s.run(300); shot(s, "30_shell_start")
s.key("enterKey"); s.key("arrowDown"); s.key("enterKey"); s.key("enterKey")            # new connection, SSH
s.type("greenhouse.local"); s.key("enterKey"); s.key("enterKey"); s.key("enterKey")    # host, port 22, user pi
s.type("raspberry"); s.key("enterKey"); s.run(500)
check(d.sent[-1] == "TERM OPEN ssh\tgreenhouse.local\t22\tpi\traspberry", "shell opens an SSH session with the typed details")
s.type("uptime"); s.key("enterKey"); s.run(300); s.type("ls"); s.key("enterKey"); s.run(300); s.type("./water.sh"); s.key("enterKey"); s.run(300)
check(s.has("load average") and s.has("pump on for 30 s"), "typed commands reach the host and output is shown")
check(not any("\x1b" in t for t in s.texts()), "colour escape codes are stripped")
check("raspberry" not in str(s.ev("SIM_STORE.nl_sh_hosts")), "the password is not saved with the host")
shot(s, "31_shell_session"); s.key("escapeKey"); shot(s, "32_shell_menu")

# ---------------------------------------------------------------- orbit
d = device(); s = Sim(os.path.join(CALC, "nlink_orbit.lua"), d); s.run(12000)
check(s.ev("SIM_STORE.isslat") is not None and s.has("km up"), "orbit shows the live position and stores it in variables")
shot(s, "40_orbit_map")
s.key("tabKey"); s.key("enterKey"); s.run(8000)
check(s.has("up to") or s.has("No passes"), "orbit finds your location and works out passes")
shot(s, "41_orbit_passes")

# ---------------------------------------------------------------- ticker
d = device(); s = Sim(os.path.join(CALC, "nlink_ticker.lua"), d); s.run(2500)
check(s.has("Apple Inc.") and s.has("S&P 500") and s.has("%"), "ticker loads quotes for the watchlist")
shot(s, "50_ticker_watch")
s.key("arrowDown"); s.key("enterKey"); s.run(1500); shot(s, "51_ticker_chart")
s.key("arrowRight"); s.run(1500); s.key("enterKey"); s.run(200)
check(s.ev("SIM_STORE.tkprice") is not None, "chart sends the price history to a list variable")
check(sum(1 for c in d.sent if c.startswith("JGET")) >= 5, "data comes through JGET on the device")

# ---------------------------------------------------------------- deskpad
d = device(); s = Sim(os.path.join(CALC, "nlink_deskpad.lua"), d); s.run(300); shot(s, "60_deskpad_off")
s.key("enterKey"); s.run(300); check(d.hid, "deskpad turns Bluetooth on")
d.event("HID UP Desk PC"); s.run(200)
s.key("mouseMove", 100, 100); s.key("mouseMove", 112, 95); s.run(200)
check(any(p.startswith("HID M 24 -10") for p in d.posts), "touchpad movement is posted as mouse movement (2x speed)")
s.key("mouseDown", 112, 95); s.type("hi"); s.key("enterKey"); s.run(200)
check("HID C 1" in d.posts and "HID T h" in d.posts and "HID K 0 40" in d.posts, "click, typing and enter are sent")
shot(s, "61_deskpad_pad"); s.key("backtabKey"); s.key("backtabKey"); shot(s, "62_deskpad_keys")
s.key("arrowDown"); s.key("arrowDown"); s.key("arrowDown"); s.key("arrowDown"); s.key("enterKey"); s.run(200)
check("HID CC 205" in d.posts, "media keys are sent")

# ---------------------------------------------------------------- launcher + app store
d = device(); d.catalog_dir = os.path.join(CALC, "..", "catalog")
s = Sim(os.path.join(CALC, "nlink_launcher.lua"), d); s.run(500)
check("APPS LIST" in d.sent and s.has("No apps installed yet."), "launcher asks the board for its apps (none yet)")
shot(s, "70_launcher_empty")
s.key("tabKey"); s.run(600)
check("APPS CATALOG" in d.sent and s.has("Messenger") and s.has("Putt Online"), "the Store lists the catalog")
shot(s, "71_store")
s.key("arrowDown"); s.key("arrowDown"); s.key("enterKey"); s.run(600)          # Messenger
while s.ev("Kit.S.toast") is not None: s.run(300)
for _ in range(5): s.key("arrowDown")
s.key("enterKey"); s.run(600)                                                  # Ticker
check(sorted(d.store) == ["messenger", "ticker"], "installing from the Store puts the app files on the board")
shot(s, "72_store_installed")
s.key("backtabKey"); s.run(500); s.key("arrowUp"); shot(s, "73_launcher_apps")
s.key("enterKey"); s.run(1500)
check(any(c.startswith("APPS GET messenger 0") for c in d.sent) and s.ev("Kit.S.app.name") == "Messenger", "picking an app downloads it over the link, checks it and runs it")
check(s.ev("SIM_STORE.nl_crc_messenger") is not None, "the app is cached in the document")
shot(s, "74_launcher_runs_app")
s.key("escapeKey"); s.run(300)
check(s.ev("Kit.S.app.name") == "nternet-Link", "esc in an app returns to the launcher")
n = sum(1 for c in d.sent if c.startswith("APPS GET"))
s.key("enterKey"); s.run(500)
check(sum(1 for c in d.sent if c.startswith("APPS GET")) == n and s.ev("Kit.S.app.name") == "Messenger", "opening it again uses the copy already loaded")
s.key("escapeKey"); s.key("arrowDown"); s.key("enterKey"); s.run(3000)
check(s.ev("Kit.S.app.name") == "Ticker" and s.has("Apple Inc."), "a second app loads and works alongside the first")
s.key("escapeKey"); s.key("deleteKey"); s.key("enterKey"); s.run(600)
check(sorted(d.store) == ["messenger"] and "APPS REMOVE ticker" in d.sent, "del removes an app from the board")
d2 = device(); d2.catalog_dir = d.catalog_dir; d2.store = {"messenger": open(os.path.join(d.catalog_dir, "messenger.lua"), "rb").read()[:-40] + b"x" * 40}
d2.apps_cmd_orig = d2.apps_cmd
s2 = Sim(os.path.join(CALC, "nlink_launcher.lua"), d2); s2.run(500)
good = open(os.path.join(d.catalog_dir, "messenger.lua"), "rb").read()
import sim as _sim
real = "%04X" % _sim.crc16(good)
d2.apps_cmd = lambda cmd: (d2.push("A"), d2.body("messenger\t%d\t%s\ttitle=Messenger;ver=1.0.0;needs=bus;blurb=x" % (len(good), real))) if cmd == "APPS LIST" else d2.apps_cmd_orig(cmd)
s2.lua.eval("Kit.page().open")(); s2.run(400); s2.key("enterKey"); s2.run(1500)
check(s2.ev("Kit.S.app.name") == "nternet-Link" and "did not check out" in s2.ev("Kit.S.status"), "a download that fails its check is refused, not run")

# ---------------------------------------------------------------- example app + service helpers
d = device(); d.fetch["open-meteo"] = "21.4\n12.0\n2\n24.1,25.0,22.3,19.8,21.0\n12.2,13.1,11.0,9.4,10.2\n-21600"
s = Sim(os.path.join(CALC, "nlink_weather.lua"), d); s.run(400); s.key("enterKey"); s.run(1200)
check(s.has("Austin") and s.has("Partly cloudy") and s.has("updated 01:25"), "the example weather app gets a forecast and the time through the nternet-Link")
shot(s, "80_example_weather")
s.lua.execute('Kit.http{ method = "POST", url = "https://example.com/api", paths = "a,b", headers = { "X-Key: abc" }, body = string.rep("z", 1500), done = function(st, txt) HT = { st, txt } end }')
s.run(800)
check(s.ev("HT[1]") == 200 and s.ev("HT[2]") == "hello\n42" and d.http_req[0][:2] == ["POST", "https://example.com/api"] and d.http_req[0][3] == "X-Key: abc" and len(d.http_req[1]) == 1500,
      "Kit.http sends method, headers and a long body in pieces and returns status + reply")
s.lua.execute('Kit.kvSet("wx.city", "Austin"); Kit.kvGet("wx.city", function(v) KV = v end)'); s.run(400)
check(s.ev("KV") == "Austin", "Kit.kvSet / Kit.kvGet keep a value on the device")

# ---------------------------------------------------------------- nScroll
class Sky:
    """A pretend Bluesky: pages of invented posts in the shape the real address returns."""
    def __init__(self, n=400, grow=0, per=None): self.n, self.grow, self.asked, self.longest, self.size = n, grow, [], 0, per or {}; self.odd = {}; self.fail = {}
    def post(self, feed, i):
        words = ["Finally fixed the squeaky door. It was the other door.", "Tip off in ten minutes, who else is nervous?",
                 "Three things I learned today:\n\n1. measure twice\n2. cut once\n3. buy more wood", "Saw a heron stare at a pond for an hour, and honestly, same.",
                 "New build is up! The boss fight no longer deletes your save file, sorry about that."]
        p = {"text": words[i % 5] + " #%d" % i, "handle": ["otterly.bsky.social", "maya-builds.example.com", "pondwatch.bsky.social"][i % 3], "labels": [], "alabels": [], "embed": None}
        p.update(self.odd.get((feed, i), {}))
        d = {"uri": "at://did:plc:x/app.bsky.feed.post/%s%d" % (feed, i), "cid": ("bafy" + feed.lower().replace("-", "") + "%d" % i).ljust(59, "q"),
             "author": {"handle": p["handle"], "labels": [{"val": v} for v in p["alabels"]]}, "record": {"text": p["text"]},
             "likeCount": 7 * i * i, "repostCount": i, "replyCount": 3, "indexedAt": "2026-12-20T%02d:10:00.000Z" % (i % 7), "labels": [{"val": v} for v in p["labels"]]}
        if p["embed"]: d["embed"] = p["embed"]
        return {"post": d}
    def __call__(self, key):
        import re as _re, urllib.parse as up
        url, paths = key.split("\t"); self.longest = max(self.longest, len("JGET " + key))
        q = up.parse_qs(url.split("?", 1)[1]); feed = q["feed"][0].split("/")[-1]; lim = int(q["limit"][0]); cur = q.get("cursor", ["0"])[0]
        at = int(cur.split(":")[0]); self.asked.append((feed, at, lim))
        if self.fail.get(feed): return None
        n = self.size.get(feed, self.n)
        doc = {"feed": [self.post(feed, i) for i in range(at, min(n, at + lim))]}
        if at + lim < n: doc["cursor"] = "%d:" % (at + lim) + "+" * (self.grow * (at + lim))
        return jpick(doc, paths).encode()[:6000]
def scroll(sky, script="nlink_scroll.lua"):
    d = device(); d.fetch = {"app.bsky.feed.getFeed": sky}; s = Sim(os.path.join(CALC, script), d); s.lua.execute('Kit.goPageId("feed")'); s.run(1500); return d, s
def body(s): return " ".join(s.texts())
sky = Sky()
I = lambda alt: {"$type": "app.bsky.embed.images#view", "images": [{"alt": alt}]}
sky.odd[("whats-hot", 1)] = {"text": "It\u2019s \u201cquoted\u201d \U0001F602 caf\u00e9, ok\u2026"}
sky.odd[("whats-hot", 2)] = {"text": "ADULTPOST", "labels": ["porn"]}
sky.odd[("whats-hot", 3)] = {"text": "HIDEME", "alabels": ["!no-unauthenticated"]}
sky.odd[("whats-hot", 4)] = {"text": "BOTOK beep", "alabels": ["bot"]}
sky.odd[("whats-hot", 5)] = {"text": "", "embed": I("A very round otter, floating on its back,\nholding a calculator")}
sky.odd[("whats-hot", 6)] = {"text": "", "embed": I("")}
sky.odd[("whats-hot", 7)] = {"text": "\u4eca\u65e5\u306f\u3068\u3066\u3082\u5bd2\u3044\u3067\u3059\u306d NOJA"}
sky.odd[("whats-hot", 8)] = {"text": "The long read", "embed": {"$type": "app.bsky.embed.external#view", "external": {"title": "Why otters hold hands, explained"}}}
for i in range(12, 16): sky.odd[("whats-hot", i)] = {"text": "BIGALT%d" % i, "embed": I("long words here " * 125)}
d, s = scroll(sky)
check("squeaky door" in body(s) and s.has("otterly") and s.has("Discover"), "nScroll shows the first post by itself, with its author and feed")
shot(s, "90_scroll_first")
seen = []
def nxt(k=1):
    for _ in range(k): s.key("arrowDown"); s.run(700); seen.append(body(s))
nxt(); check("It's \"quoted\" caf\u00e9, ok..." in body(s).encode("latin-1", "replace").decode("utf-8", "replace"), "smart quotes and accents survive, emoji are dropped"); 
nxt(); check("BOTOK" in body(s), "posts with a content label, or by authors who opt out, are skipped")
nxt(); check(s.has("round otter") and s.has("PHOTO"), "a photo without text shows its description"); shot(s, "91_scroll_photo")
nxt(); check(s.has("otters hold hands") and s.has("LINK"), "wordless photos and unreadable scripts are skipped, link titles show"); shot(s, "92_scroll_link")
nxt(4); check("BIGALT12" in body(s) and s.has("down: read on"), "a post that is too long for the screen says so")
a0 = s.ev("Kit.S.app") ; before = body(s); s.key("arrowDown"); s.run(400); check("BIGALT12" not in body(s) and "long words" in body(s), "down reads on before it moves on")
while "BIGALT12" in seen[-1] or "long words" in body(s) and len(seen) < 60: nxt()
check(all(any("BIGALT%d" % i in t for t in seen) for i in range(12, 16)), "huge photo descriptions never cost a post its text")
check(not any(w in t for t in seen for w in ("ADULTPOST", "HIDEME", "NOJA")), "nothing hidden ever reached the screen")
s.key("arrowUp"); s.run(400); s.key("arrowUp"); s.run(400); check(s.ev("Kit.S.app.name") == "nScroll", "up goes back")
nxt(150); check(s.has("m") and len(d.sent) > 30 and sky.longest <= 1080, "150 more posts load as you go (longest command %d bytes)" % sky.longest)
s.key("arrowDown", ); s.step(1); shot(s, "93_scroll_slide"); s.run(500)
s.key("arrowRight"); s.run(900); check(s.has("News") and sky.asked[-1][0] == "verified-news", "right changes the feed")
s.key("tabKey"); shot(s, "94_scroll_feeds")
for _ in range(17): s.key("arrowDown")
s.key("enterKey"); s.run(900)
check(sky.asked[-1][0] == "cats" and s.has("Cats"), "picking a feed from the list opens it")
s = None
d2 = device(); sky2 = Sky(per={"whats-hot": 9, "verified-news": 6}); sky2.fail["cats"] = True
d2.fetch = {"getFeed": sky2}; s = Sim(os.path.join(CALC, "nlink_scroll.lua"), d2); s.lua.execute('Kit.goPageId("feed")'); s.run(1500); seen = []; nxt(22)
check(s.has("NBA") and {"whats-hot", "verified-news", "nba-convo"} <= {f for f, _, _ in sky2.asked}, "when a feed runs out the next one follows, and a broken feed is passed over")
d3 = device(); sky3 = Sky(grow=11); d3.fetch = {"getFeed": sky3}; s = Sim(os.path.join(CALC, "nlink_scroll.lua"), d3); s.lua.execute('Kit.goPageId("feed")'); s.run(1500); seen = []; nxt(90)
check(sky3.longest <= 1080 and len({f for f, _, _ in sky3.asked}) >= 2 and len(set(seen)) >= 85, "a page marker that keeps growing never overruns the link (longest command %d bytes)" % sky3.longest)
sky4 = Sky(); sky4.fail["whats-hot"] = True; d, s = scroll(sky4)
check(s.has("This feed is gone") and s.has("right: next feed"), "a dead feed says so"); s.key("arrowRight"); s.run(900); check(s.has("News"), "and the next one still opens")

# ---------------------------------------------------------------- nScroll: memes
from PIL import ImageDraw
from sim import font as _font
def drawn(i):                               # an invented picture with a caption
    sz = [(256, 192), (192, 256), (256, 256), (320, 120)][i % 4]
    im = Image.new("RGB", sz, [(250, 240, 220), (30, 60, 110), (255, 255, 255), (90, 160, 90)][i % 4]); g = ImageDraw.Draw(im)
    cx, cy, r = sz[0] // 2, sz[1] // 2 + 10, min(sz) // 4
    g.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(150, 95, 50)); g.ellipse([cx - r // 2, cy - r // 3, cx - r // 4, cy], fill="black"); g.ellipse([cx + r // 4, cy - r // 3, cx + r // 2, cy], fill="black")
    g.arc([cx - r // 2, cy - r // 4, cx + r // 2, cy + r // 2], 20, 160, fill="black", width=3)
    g.text((8, 6), "otter number %d" % i, fill="black" if i % 4 != 1 else "white", font=_font("sansserif", "b", 13)); return im
PIC_HOOK = globals().get("PIC_HOOK")        # a stand in for the firmware's own picture code
class Memes:
    """A pretend Lemmy: pages of posts, plus the pictures."""
    def __init__(self, n=500): self.n, self.asked, self.sizes, self.odd, self.pic, self.longest = n, [], [], {}, {}, 0
    def __call__(self, key):
        import re as _re
        self.longest = max(self.longest, len(key) + 5); url, paths = key.split("\t")
        at = int((_re.search(r"page_cursor=P(\w+)", url) or [0, "0"])[1], 16); lim = int(_re.search(r"limit=(\d+)", url)[1]); ch = url.split("community_name=")[1].split("&")[0]
        self.asked.append((ch, at, lim)); posts = []
        for i in range(at, min(self.n, at + lim)):
            o = self.odd.get(i, {})
            posts.append({"post": {"id": 9000 + i, "nsfw": o.get("nsfw", False), "url_content_type": o.get("type", "image/jpeg"), "name": o.get("title", "When the otter, number %d, does the thing" % i),
                "thumbnail_url": o.get("thumb", "https://lemmy.world/pictrs/image/aa-%d.jpeg?format=webp" % i), "published": "2026-12-20T03:10:00.000000Z"},
                "community": {"nsfw": o.get("cnsfw", False)}, "counts": {"score": 100 + 37 * i, "comments": i}})
        doc = {"posts": posts}
        if at + lim < self.n: doc["next_page"] = "P%x" % (at + lim)
        return jpick(doc, paths).encode()[:6000]
    def pics(self, url, w, h, colors=15, cap=12000, zoom=100, ax=50, ay=50):
        i = int(url.split("aa-")[1].split(".")[0]); side = int(url.split("thumbnail=")[1]); self.sizes.append((i, side, w, h, zoom, ax, ay))
        r = self.pic.get(i)
        if callable(r): r = r(side)
        if r is not None: return r
        im = drawn(i); return (PIC_HOOK or pic_code)(im, w, h, colors, cap, zoom, ax, ay)
def memes(m, **kw):
    d = device(); d.fetch["api/v3/post/list"] = m; d.fetch["getFeed"] = Sky(); d.pics = m.pics
    for k, v in kw.items(): setattr(d, k, v)
    s = Sim(os.path.join(CALC, "nlink_scroll.lua"), d); s.run(2000); return d, s
def blocks(s): return sum(1 for o in s.ops if o[0] == "frect")
def area(s, want):                          # the painted picture, back out of the drawing commands, against the original
    img = s.render().resize((318, 212), Image.NEAREST); w = pic_code(want, 318, 184); W, H = [int(v) for v in w.split(b"\n")[0].split()[1:3]]
    a = img.crop(((318 - W) // 2, (184 - H) // 2, (318 - W) // 2 + W, (184 - H) // 2 + H)); b = want.resize((W, H)).convert("RGB")
    from PIL import ImageChops, ImageStat
    return sum(ImageStat.Stat(ImageChops.difference(a, b)).mean) / 3
m = Memes(); m.odd = {1: {"nsfw": True, "title": "NSFWPOST"}, 2: {"cnsfw": True, "title": "NSFWROOM"}, 3: {"type": "video/mp4", "title": "VIDEOPOST"}, 4: {"thumb": "https://example.com/x.jpg", "title": "FOREIGN"}}
m.pic = {6: b"P1 20 20 3 9 9\nabc", 7: lambda side: "OUT OF MEMORY" if side > 256 else None, 8: "NOT A JPEG THIS CAN READ"}
d, s = memes(m)
check(s.ev("Kit.page().id") == "memes" and s.has("number 0, does") and blocks(s) > 100, "nScroll opens on a meme"); shot(s, "85_meme_first")
e = area(s, drawn(0)); check(e < 14, "what is painted matches the original picture (average error %.1f of 255)" % e)
p0 = s.frames; s.run(5000); check(s.frames == p0, "a picture on screen is painted once, not every second")
check({5, 6} <= {x[0] for x in m.sizes}, "the next pictures are loaded ahead")
titles = []
def go(k=1):
    for _ in range(k): s.key("arrowDown"); s.run(1500); titles.append(body(s))
go(); check(s.has("number 5, does"), "NSFW posts, videos and pictures from unknown servers are skipped")
go(); check(s.has("number 7, does") and (7, 256) in [x[:2] for x in m.sizes], "damaged data is skipped, and a picture too big for the memory is asked for smaller"); shot(s, "86_meme_tall")
go(); check(s.has("number 9, does"), "a picture that cannot be read is skipped")
s.key("arrowUp"); s.run(1500); check(s.has("number 7, does") and blocks(s) > 100, "up goes back")
go(60); check(all("Loading" not in t for t in titles) and m.longest < 1080 and s.ev("collectgarbage('count')") < 6000, "60 more memes in a row (longest command %d bytes, %d KB of memory)" % (m.longest, s.ev("collectgarbage('count')")))
check(not any(w in t for t in titles for w in ("NSFWPOST", "NSFWROOM", "VIDEOPOST", "FOREIGN")), "nothing hidden ever reached the screen")
s.key("enterKey"); s.run(1500); check(m.sizes[-1][4:] == (200, 50, 0) or (200, 50, 0) in [x[4:] for x in m.sizes[-3:]], "enter zooms in"); shot(s, "87_meme_zoom")
s.key("arrowDown"); s.run(1500); s.key("arrowRight"); s.run(1500); check((200, 100, 50) in [x[4:] for x in m.sizes[-4:]], "the arrows look around while zoomed")
t = body(s); s.key("escapeKey"); s.run(600); check(s.ev("Kit.page().id") == "memes" and s.has("comments") and s.has("Memes"), "esc leaves the zoom, not the app")
s.type("i"); s.run(300); check(s.has("blocks drawn in"), "i shows the load times"); shot(s, "88_meme_info"); s.type("i")
s.type("q"); s.run(4000); check(m.sizes[-1][2] == 212, "q changes the sharpness"); s.type("q"); s.run(4000); check(m.sizes[-1][2] == 159, "and again"); shot(s, "89_meme_fast")
s.key("arrowRight"); s.run(1500); check(m.asked[-1][0].startswith("funny") and s.has("Funny"), "right changes the channel")
s.key("tabKey"); s.run(1500); check(s.has("squeaky door") or "squeaky" in body(s), "tab opens the text posts")
s.key("tabKey"); s.key("arrowDown"); s.key("enterKey"); s.run(1500); check(m.asked[-1][0].startswith("me_irl"), "a channel can be picked from the list")
d, s = memes(Memes(7)); go(9); check(s.has("every meme"), "the end of a channel says so"); s.key("arrowRight"); s.run(1500); check(s.has("number 0, does"), "and the next channel opens")
d, s = memes(Memes(), caps="wifi,chat,multi,fetch,post,time"); check(s.has("firmware 5.8"), "older firmware gets a clear message"); s.key("tabKey"); s.run(1500); check("squeaky" in body(s), "and text posts still work")
m = Memes(); m.pic = {0: "NET connection refused"}; d, s = memes(m); check(s.has("did not arrive"), "a lost connection is reported"); m.pic = {}; s.run(10000); check(blocks(s) > 100, "and tried again by itself")

# ---------------------------------------------------------------- speed test
d = device(); d.catalog_dir = os.path.join(CALC, "..", "catalog"); d.store = {"ticker": open(os.path.join(CALC, "..", "catalog", "ticker.lua"), "rb").read()}
s = Sim(os.path.join(CALC, "nlink_speed.lua"), d); s.run(400); s.key("enterKey"); s.run(12000)
check(s.has("bytes/s") and d.sent.count("PING") == 10 and sum(1 for t in s.texts() if t.endswith(" ms")) == 3, "speed test measures round trips, bulk data and drawing")
shot(s, "95_speed_test")

# ---------------------------------------------------------------- cable pulled out in the middle of a request
class Yank(Device):
    hold = ""                                  # a command starting with this never gets an answer
    def command(self, cmd):
        if not (self.hold and cmd.startswith(self.hold)): super().command(cmd)
def yank(s, d):
    s.run(300); s.lua.execute("SIM_PORT.cb(SIM_PORT, 3)"); s.run(200); d.sent.clear(); d.hold = ""; s.run(12000)
def yankable(script, **kw):
    d = Yank(); d.fetch = device().fetch; d.fetch["open-meteo"] = "21\n5\n2\n25,26\n15,16\n-21600"
    for k, v in kw.items(): setattr(d, k, v)
    return d, Sim(os.path.join(CALC, script), d)
d, s = yankable("nlink_orbit.lua", hold="JGET"); s.run(3000); yank(s, d)
check(any("wheretheiss" in c for c in d.sent), "orbit asks again after the cable was pulled during a request")
d, s = yankable("nlink_weather.lua"); s.run(400); s.key("enterKey"); s.run(900); d.hold = "JGET"; s.key("enterKey"); yank(s, d)
s.key("enterKey"); s.run(500)
check(any("open-meteo" in c for c in d.sent), "weather asks again after the cable was pulled during a request")
d, s = yankable("nlink_scroll.lua"); d.fetch = {"getFeed": Sky()}; s.lua.execute('Kit.goPageId("feed")'); d.hold = "JGET"; s.run(1200); yank(s, d)
check(s.has("squeaky door") or "squeaky" in body(s), "nScroll loads after the cable was pulled during its first request")
d, s = yankable("nlink_launcher.lua", catalog_dir=os.path.join(CALC, "..", "catalog")); s.run(600)
s.lua.execute('Kit.goPageId("store")'); s.run(600); d.hold = "APPS INSTALL"; s.key("enterKey"); yank(s, d)
s.lua.execute('Kit.goPageId("store")'); s.run(600); s.key("enterKey"); s.run(500)
check(any(c.startswith("APPS INSTALL") for c in d.sent), "the Store can install after the cable was pulled during an install")

# ---------------------------------------------------------------- arcade: the guest missed the start message
d = device(); s = Sim(os.path.join(CALC, "nlink_arcade.lua"), d); s.run(400)
s.key("arrowDown"); s.key("enterKey"); s.run(300)                       # host an online match
ch = [c for c in d.sent if c.startswith("BUS JOIN g.")][-1][9:]
d.event("BUS %s\tc3d4\tj" % ch); s.run(4000); d.sent.clear(); d.event("BUS %s\tc3d4\tj" % ch); s.run(300)
check(any(c.startswith("BUS SEND %s\ts" % ch) for c in d.sent), "arcade host repeats the start for a guest who missed it")

# ---------------------------------------------------------------- keys the CX keypad does not have
d = device(); s = Sim(os.path.join(CALC, "nlink_shell.lua"), d); s.run(400)
s.lua.execute('Kit.goPageId("hosts")'); s.run(200)
for ch in ("\xc3\xb7", "\xc3\x97", "\xe2\x88\x92"): s.lua.execute("Kit.prompt('t','p','',false,function(v) KEYT=(KEYT or '')..v end)"); s.lua.globals().sim_key("charIn", ch); s.key("enterKey")
check(s.ev("KEYT") == "/*-", "the divide, multiply and (-) keys type / * -")
s.key("escapeKey"); s.lua.execute('Kit.goPageId("term")'); s.key("enterKey")
# ---------------------------------------------------------------- putt online: three calculators (putt_net.py tests it properly)
import random, putt_net; random.seed(12)
net, ps = putt_net.gather(["Otis", "Maya", "Jt"]); shot(ps[0].s, "60_putt_lobby"); ps[0].key("enterKey"); putt_net.run(net, ps, 1500)
check(all(p.g("state") == "play" for p in ps), "putt online starts on three calculators")
putt_net.play(net, ps, limit=3600); shot(ps[1].s, "61_putt_online")

cols = 4; rows = (len(shots) + cols - 1) // cols
sheet = Image.new("RGB", (cols * 480, rows * 320), "black")
for i, (name, img) in enumerate(shots): sheet.paste(img.resize((480, 320)), ((i % cols) * 480, (i // cols) * 320))
sheet.save(os.path.join(OUT, "_all.png"))
print("\n%d passed, %d failed" % (passes, fails)); sys.exit(1 if fails else 0)
