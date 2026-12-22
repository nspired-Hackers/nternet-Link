#!/usr/bin/env python3
"""Drives every nLink app in the simulator against the fake device and saves screenshots.
   Run from this folder after  python3 ../calculator/build_apps.py :   python3 run_tests.py"""
import math, os, sys
from sim import Sim, Device, Image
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
check(s.ev("Kit.S.ready") and s.ev("#Kit.apps") == 7, "suite loads, says hello, 7 apps on the home screen")
shot(s, "00_home")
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
check("APPS CATALOG" in d.sent and s.has("Messenger") and s.has("Ticker"), "the Store lists the catalog")
shot(s, "71_store")
s.key("arrowDown"); s.key("arrowDown"); s.key("enterKey"); s.run(600)          # Messenger
s.key("arrowDown"); s.key("arrowDown"); s.key("arrowDown"); s.key("enterKey"); s.run(600)   # Ticker
check(sorted(d.store) == ["messenger", "ticker"], "installing from the Store puts the app files on the board")
shot(s, "72_store_installed")
s.key("backtabKey"); s.run(500); s.key("arrowUp"); shot(s, "73_launcher_apps")
s.key("enterKey"); s.run(1500)
check(any(c.startswith("APPS GET messenger 0") for c in d.sent) and s.ev("Kit.S.app.name") == "Messenger", "picking an app downloads it over the link, checks it and runs it")
check(s.ev("SIM_STORE.nl_crc_messenger") is not None, "the app is cached in the document")
shot(s, "74_launcher_runs_app")
s.key("escapeKey"); s.run(300)
check(s.ev("Kit.S.app.name") == "nLink", "esc in an app returns to the launcher")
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
check(s2.ev("Kit.S.app.name") == "nLink" and "did not check out" in s2.ev("Kit.S.status"), "a download that fails its check is refused, not run")

# ---------------------------------------------------------------- example app + service helpers
d = device(); d.fetch["open-meteo"] = "21.4\n12.0\n2\n24.1,25.0,22.3,19.8,21.0\n12.2,13.1,11.0,9.4,10.2\n-21600"
s = Sim(os.path.join(CALC, "nlink_weather.lua"), d); s.run(400); s.key("enterKey"); s.run(1200)
check(s.has("Austin") and s.has("Partly cloudy") and s.has("updated 01:25"), "the example weather app gets a forecast and the time through the nLink")
shot(s, "80_example_weather")
s.lua.execute('Kit.http{ method = "POST", url = "https://example.com/api", paths = "a,b", headers = { "X-Key: abc" }, body = string.rep("z", 1500), done = function(st, txt) HT = { st, txt } end }')
s.run(800)
check(s.ev("HT[1]") == 200 and s.ev("HT[2]") == "hello\n42" and d.http_req[0][:2] == ["POST", "https://example.com/api"] and d.http_req[0][3] == "X-Key: abc" and len(d.http_req[1]) == 1500,
      "Kit.http sends method, headers and a long body in pieces and returns status + reply")
s.lua.execute('Kit.kvSet("wx.city", "Austin"); Kit.kvGet("wx.city", function(v) KV = v end)'); s.run(400)
check(s.ev("KV") == "Austin", "Kit.kvSet / Kit.kvGet keep a value on the device")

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

cols = 4; rows = (len(shots) + cols - 1) // cols
sheet = Image.new("RGB", (cols * 480, rows * 320), "black")
for i, (name, img) in enumerate(shots): sheet.paste(img.resize((480, 320)), ((i % cols) * 480, (i // cols) * 320))
sheet.save(os.path.join(OUT, "_all.png"))
print("\n%d passed, %d failed" % (passes, fails)); sys.exit(1 if fails else 0)
