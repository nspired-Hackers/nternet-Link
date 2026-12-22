"""Nspire Lua simulator + fake nternet-Link device for testing the apps on a PC.
   Needs: pip install lupa pillow qrcode.   Used by run_tests.py."""
import base64, math, os, re
from lupa import lua51
from PIL import Image, ImageDraw, ImageFont

FONTS = "/usr/share/fonts/truetype/dejavu/"
def _font(family, style, px):
    name = {"serif": "DejaVuSerif", "sansserif": "DejaVuSans"}.get(family, "DejaVuSans")
    suf = {"b": "-Bold", "i": "-Oblique" if name == "DejaVuSans" else "-Italic", "bi": "-BoldOblique" if name == "DejaVuSans" else "-BoldItalic"}.get(style, "")
    try: return ImageFont.truetype(FONTS + name + suf + ".ttf", px)
    except OSError: return ImageFont.load_default(px)      # no DejaVu fonts here (Windows, macOS): widths differ a little
_fc = {}
def font(family, style, size, scale=1):
    k = (family, style, size, scale)
    if k not in _fc: _fc[k] = _font(family, style, max(4, round(size * 1.18 * scale)))
    return _fc[k]

def crc16(b):
    c = 0xFFFF
    for x in b:
        c ^= x << 8
        for _ in range(8): c = ((c << 1) ^ 0x1021) & 0xFFFF if c & 0x8000 else (c << 1) & 0xFFFF
    return c

PRELUDE = r'''
on = {}
platform = { apilevel = "2.7", window = {} }
function platform.window:width() return 318 end
function platform.window:height() return 212 end
function platform.window:invalidate() SIM_DIRTY = true end
function platform.isDeviceModeRendering() return true end
timer = {}
function timer.start(s) SIM_TIMER = s end
function timer.stop() SIM_TIMER = nil end
function timer.getMilliSecCounter() return py_now() end
var = {}
local store = {}
function var.store(k, v) store[k] = v end
function var.recall(k) return store[k] end
SIM_STORE = store
toolpalette = {}
function toolpalette.register(m) SIM_MENU = m end
cursor = { set = function() end, show = function() end, hide = function() end }
clipboard = { addText = function(t) SIM_CLIP = t end, getText = function() return SIM_CLIP end }
asi = { ON = 1, CONNECTED = 2, DISCONNECTED = 3 }
package.preload["asi"] = function() return asi end
local port = {}
SIM_PORT = port
function asi.addStateListener(f) end
function asi.startScanning(cb) asi._scan = cb end
function asi.stopScanning() asi._scan = nil end
function asi.isScanning() return asi._scan ~= nil end
function port:connect(cb) self.cb = cb; self.pendingConnect = true end
function port:disconnect() end
function port:setBaudRate() end
function port:setReadListener(f) self.rl = f end
function port:setWriteListener(f) end
function port:setReadTimeout() end
function port:read() self.armed = true end
function port:write(s) dev_write(s) end
function port:getValue() local v = self.val; self.val = nil; return v end
function sim_step()
  if asi._scan then local cb = asi._scan; asi._scan = nil; cb(port) end
  if port.pendingConnect then port.pendingConnect = nil; port.cb(port, asi.CONNECTED) end
  if port.armed then
    local d = dev_poll()
    if d ~= "" then port.armed = false; port.val = d; port.rl(port, nil) end
  end
end
local gc = {}
SIM_GC = gc
local fam, sty, siz = "sansserif", "r", 9
function gc:setColorRGB(r, g, b) py_draw("color", r, g, b) end
function gc:setFont(f, s, z) local of, os_, oz = fam, sty, siz; fam, sty, siz = f, s, z; py_draw("font", f, s, z); return of, os_, oz end
function gc:getStringWidth(s) return py_strw(tostring(s), fam, sty, siz) end
function gc:getStringHeight(s) return math.floor(siz * 1.45 + 0.5) end
function gc:drawString(s, x, y, v) py_draw("text", tostring(s), x, y, v or "top") end
function gc:fillRect(x, y, w, h) py_draw("frect", x, y, w, h) end
function gc:drawRect(x, y, w, h) py_draw("rect", x, y, w, h) end
function gc:drawLine(a, b, c, d) py_draw("line", a, b, c, d) end
function gc:fillArc(x, y, w, h, s, e) py_draw("farc", x, y, w, h, s, e) end
function gc:drawArc(x, y, w, h, s, e) py_draw("arc", x, y, w, h, s, e) end
function gc:setPen(t, s) py_draw("pen", t or "thin", s or "smooth") end
function gc:clipRect(op, x, y, w, h) py_draw("clip", op, x or 0, y or 0, w or 0, h or 0) end
function gc:fillPolygon(t) py_draw("fpoly", unpack(t)) end
function gc:drawPolyLine(t) py_draw("poly", unpack(t)) end
function sim_paint() SIM_DIRTY = false; fam, sty, siz = "sansserif", "r", 9; on.paint(gc) end
function sim_key(name, ...) local f = on[name]; if f then f(...) end end
'''

def jpick(doc, paths):
    """The JGET path rules of the firmware (jpick.h): one line per path, '*' joins with commas."""
    import json
    def value(v):
        if v is None: return ""
        if isinstance(v, str): return v
        return json.dumps(v, separators=(",", ":"), ensure_ascii=False)
    def pick(v, path):
        for i, key in enumerate(path):
            if key == "*": return ",".join(pick(e, path[i + 1:]) for e in (v if isinstance(v, list) else []))
            if key.isdigit() and isinstance(v, list): v = v[int(key)] if int(key) < len(v) else None
            else: v = v.get(key) if isinstance(v, dict) else None
        return value(v)
    return "\n".join(pick(doc, p.strip().split(".")) for p in paths.split(","))

def pic_code(img, w, h, colors=15, cap=12000, zoom=100, ax=50, ay=50):
    """The picture format of the firmware's PIC service, made the simple way (no smoothing, exact runs)."""
    sw, sh = img.size
    s = min(w / sw, h / sh) * zoom / 100
    vw, vh = min(sw, w / s), min(sh, h / s)
    x, y = (sw - vw) * ax / 100, (sh - vh) * ay / 100
    img = img.crop((int(x), int(y), int(x + vw), int(y + vh)))
    s = min(1, s); W, H = max(1, round(vw * s)), max(1, round(vh * s))
    q = img.convert("RGB").resize((W, H)).quantize(colors, dither=0)
    px = q.tobytes(); n = max(px) + 1
    out = bytearray(b"P1 %d %d %d %d %d\n" % (W, H, n, sw, sh)) + bytes(q.getpalette()[:n * 3])
    def run(what, n):
        out.extend([what << 4 | n - 1] if n <= 15 else [what << 4 | 15, n - 16])
    for r in range(H):
        i = 0
        while i < W:
            a = b = 0
            while r and i + a < W and a < 271 and px[(r - 1) * W + i + a] == px[r * W + i + a]: a += 1
            while i + b < W and b < 271 and px[r * W + i + b] == px[r * W + i]: b += 1
            if a >= b: run(15, a); i += a
            else: run(px[r * W + i], b); i += b
    return bytes(out) if len(out) <= cap else pic_code(img, w, h, max(2, colors - 4), cap if colors > 2 else 1 << 30)

class Device:
    """Fake nternet-Link firmware: speaks the wire protocol and the app commands."""
    def __init__(self):
        self.out = b""; self.seq = 0; self.sent = []; self.posts = []; self.rx = b""
        self.nets = ["Home"]; self.cur = "Home"; self.caps = "wifi,chat,multi,fetch,bus,hid,tcp,ssh,post,store,http,sock,kv,time,hash,pin,pic"
        self.phone = False; self.handlers = []; self.bus = set(); self.hid = False; self.term = None
        self.id = "a1b2"; self.fetch = {}; self.delay_frames = 0
    # --- wire ---
    def frame(self, t, payload=""):
        if isinstance(payload, str): payload = payload.encode("latin-1")
        body = t.encode() + b"%02X" % (self.seq % 256) + b"|" + base64.b64encode(payload)
        self.seq += 1
        return b"~1" + body + b"|" + b"%04X" % crc16(body) + b"\n"
    def push(self, t, payload=""): self.out += self.frame(t, payload)
    def event(self, text): self.push("S", "EVT " + text)
    def body(self, text):
        if isinstance(text, str): text = text.encode("latin-1")
        for i in range(0, len(text), 360): self.push("D", text[i:i + 360])
        self.push("E", "%d,%x" % (len(text), crc16(text)))
    def wifi_line(self): return ("WIFI OK %s 192.168.1.42 -51dBm" % self.cur) if self.cur else "WIFI DOWN no saved network in range"
    def write(self, data):
        self.rx += data
        while b"\n" in self.rx:
            line, self.rx = self.rx.split(b"\n", 1)
            m = re.match(rb"~1(.)(..)\|([^|]*)\|(....)$", line.strip())
            if not m: continue
            t, payload = m.group(1).decode(), base64.b64decode(m.group(3)).decode("latin-1")
            assert crc16(line.strip()[2:-5]) == int(m.group(4), 16), "bad crc from app"
            if t == "H":
                self.push("h", "NLINK,5.7.0," + self.caps + ",boot=poweron,up=12,hist=0,mode=solve")
                self.event(self.wifi_line())
            elif t == "C": self.sent.append(payload); self.command(payload)
            elif t == "P": self.posts.append(payload); self.post(payload)
    def poll(self):
        d, self.out = self.out, b""
        return d
    # --- commands ---
    def command(self, cmd):
        for h in self.handlers:
            if h(self, cmd): return
        up = cmd.upper()
        if cmd == "NETS":
            self.push("A"); self.body("\n".join(("1" if n == self.cur else "0") + "\t" + n for n in self.nets))
        elif cmd == "SCANT":
            self.push("A"); self.push("S", "SCANNING"); self.body("-48\t1\t0\tCoffee Shop WiFi\n-55\t1\t1\tHome\n-71\t0\t0\tGuest")
        elif cmd.startswith("WIFI "):
            ssid, pw = cmd[5:].split("\t")
            self.push("S", "CONNECTING " + ssid)
            if pw in ("hunter2", ""):
                self.cur = ssid
                if ssid not in self.nets: self.nets.insert(0, ssid)
                self.push("S", self.wifi_line())
            else: self.push("S", "WIFI FAIL " + ssid + " (wrong password, 5 GHz only, or out of range)")
        elif cmd.startswith("NET JOIN "): self.cur = cmd[9:]; self.push("S", "CONNECTING " + self.cur); self.push("S", self.wifi_line())
        elif cmd.startswith("NET FORGET "):
            s = cmd[11:]; self.nets = [n for n in self.nets if n != s]
            if self.cur == s: self.cur = None
            self.push("S", "FORGOT " + s)
        elif cmd == "NET CLEAR": self.nets, self.cur = [], None; self.push("S", "WIFI RESTORED (all saved networks erased)")
        elif cmd == "PHONE":
            import qrcode
            q = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L, border=0)
            q.add_data("WIFI:T:WPA;S:nternet-Setup;P:48213377;;"); q.make()
            m = q.get_matrix(); n = len(m)
            bits = "".join("1" if c else "0" for row in m for c in row)
            bits += "0" * (-len(bits) % 4)
            hexs = "".join("%X" % int(bits[i:i + 4], 2) for i in range(0, len(bits), 4))
            self.phone = True
            self.push("S", "PHONE ON nternet-Setup\t48213377\t192.168.4.1"); self.event("PHONE QR %d %s" % (n, hexs))
        elif cmd == "PHONE STOP": self.phone = False; self.push("S", "PHONE OFF")
        elif cmd == "WAKE": self.push("S", "CONNECTING"); self.push("S", self.wifi_line())
        elif up.startswith("APPS"): self.apps_cmd(cmd)
        elif up == "PING": self.push("S", "PONG")
        elif up == "TIME": self.push("S", "TIME 1797751500 -360")
        elif up == "CAPS": self.push("S", "CAPS http=1,sock=1,kv=1,time=1,hash=1,pin=1")
        elif up.startswith("KV SET "): k, v = cmd[7:].split(" ", 1); self.__dict__.setdefault("kv", {})[k] = v; self.push("S", "KV SAVED " + k)
        elif up.startswith("KV GET "): self.push("S", "KV %s=%s" % (cmd[7:], self.__dict__.setdefault("kv", {}).get(cmd[7:], "")))
        elif up.startswith("HTTP BODY"): self.hbody = (getattr(self, "hbody", "") + cmd[10:]) if len(cmd) > 9 else ""; self.push("S", "HTTP BODY %d" % len(self.hbody))
        elif up.startswith("HTTP "): self.http_req = (cmd[5:].split("\t"), getattr(self, "hbody", "")); self.hbody = ""; self.push("A"); self.push("S", "CONNECTING"); self.body("200\nhello\n42")
        elif up.startswith("FETCH ") or up.startswith("JGET "):
            key = cmd.split(" ", 1)[1]
            for pat, fn in self.fetch.items():
                if pat in key:
                    r = fn(key) if callable(fn) else fn
                    if r is None: self.push("A"); self.push("X", "FETCH HTTP 404"); return
                    self.push("A"); self.push("S", "CONNECTING"); self.body(r); return
            self.push("A"); self.push("X", "FETCH NET no route in the simulator: " + key[:60])
        elif up.startswith("PIC "):
            f = cmd[4:].split("\t"); self.push("A"); self.push("S", "CONNECTING")
            r = self.pics(f[0], *[int(v) for v in f[1:]]) if getattr(self, "pics", None) else "NET no route in the simulator"
            self.push("X", "PIC " + r) if isinstance(r, str) else self.body(r)
        elif up.startswith("BUS JOIN "): self.bus.add(cmd[9:]); self.push("S", "BUS OK " + cmd[9:])
        elif up.startswith("BUS LEAVE "): self.bus.discard(cmd[10:]); self.push("S", "BUS LEFT " + cmd[10:])
        elif up.startswith("BUS SEND "): self.push("S", "BUS SENT"); self.on_bus(*cmd[9:].split("\t", 1))
        elif up == "BUS ID": self.push("S", "BUS ID " + self.id)
        elif up == "HID ON": self.hid = True; self.push("S", "HID ON nternet Deskpad")
        elif up == "HID OFF": self.hid = False; self.push("S", "HID OFF")
        elif up.startswith("HID "): self.push("S", "OK")
        elif up.startswith("TERM OPEN "):
            self.term = cmd[10:].split("\t"); self.push("A"); self.push("S", "CONNECTING " + self.term[1]); self.push("S", "TERM OPEN")
            self.event("TERM D " + "Linux greenhouse 6.1.0 aarch64\r\nLast login: Sat Dec 19 20:01:12 2026\r\n\x1b[32mpi@greenhouse\x1b[0m:~ $ ")
        elif up.startswith("TERM W "): self.push("S", "OK"); self.on_term(cmd[7:])
        elif up == "TERM CLOSE": self.term = None; self.push("S", "TERM CLOSED")
        else: self.push("X", "UNKNOWN_CMD")
    def apps_cmd(self, cmd):
        """App storage on the board. self.catalog_dir = the built catalog folder; self.store = installed files."""
        store = self.__dict__.setdefault("store", {})
        cat = getattr(self, "catalog_dir", None)
        def line(n, data):
            head = data.split(b"\n", 1)[0].decode()
            return "%s\t%d\t%04X\t%s" % (n, len(data), crc16(data), head[7:] if head.startswith("--@app ") else "")
        w = cmd.split(" ")
        if cmd == "APPS LIST": self.push("A"); self.body("\n".join(line(n, d) for n, d in sorted(store.items())))
        elif cmd == "APPS CATALOG":
            self.push("A"); self.push("S", "CONNECTING")
            if not cat or not self.cur: self.push("X", "CATALOG NET no route"); return
            self.body(open(os.path.join(cat, "catalog.txt"), "rb").read())
        elif w[1] == "INSTALL":
            self.push("A"); self.push("S", "UPDATING installing " + w[2])
            p = os.path.join(cat or "", w[2] + ".lua")
            if not os.path.exists(p): self.push("X", "INSTALL HTTP 404"); return
            store[w[2]] = open(p, "rb").read(); self.push("S", "APPS INSTALLED " + w[2])
        elif w[1] == "REMOVE":
            if store.pop(w[2], None) is None: self.push("X", "NOT INSTALLED " + w[2])
            else: self.push("S", "APPS REMOVED " + w[2])
        elif w[1] == "INFO" and w[2] in store: self.push("S", "APP %s %d %04X" % (w[2], len(store[w[2]]), crc16(store[w[2]])))
        elif w[1] == "GET" and w[2] in store:
            off, n = int(w[3]), int(w[4]); self.push("A"); self.body(store[w[2]][off:off + n])
        else: self.push("X", "NOT INSTALLED")
    def post(self, text):
        if text.upper().startswith("BUS SEND "): self.on_bus(*text[9:].split("\t", 1))
        elif text.upper().startswith("TERM W "): self.on_term(text[7:])
    def on_bus(self, chan, text=""): pass
    def on_term(self, data):
        self.tbuf = getattr(self, "tbuf", "") + data
        self.event("TERM D " + data.replace("\r", "\r\n"))
        if "\r" in self.tbuf:
            line = self.tbuf.split("\r")[0].strip(); self.tbuf = ""
            outp = {"uptime": " 20:14:02 up 12 days,  3:41,  1 user,  load average: 0.08, 0.03, 0.01\r\n",
                    "ls": "blink.py  \x1b[34mlogs\x1b[0m  water.sh\r\n", "./water.sh": "pump on for 30 s\r\n"}.get(line, ("bash: %s: command not found\r\n" % line) if line else "")
            self.event("TERM D " + outp + "\x1b[32mpi@greenhouse\x1b[0m:~ $ ")

class Sim:
    def __init__(self, script_path, device=None, scale=3):
        self.t = 1000; self.scale = scale; self.dev = device or Device(); self.ops = []; self.frames = 0
        self.lua = lua51.LuaRuntime(unpack_returned_tuples=True, encoding="latin-1")
        g = self.lua.globals()
        g.py_now = lambda: self.t
        g.py_draw = lambda *a: self.ops.append(a)
        g.py_strw = lambda s, f, st, z: font(f, st, z).getlength(s)
        g.dev_write = lambda s: self.dev.write(s.encode("latin-1"))
        g.dev_poll = lambda: self.dev.poll().decode("latin-1")
        self.lua.execute(PRELUDE)
        src = open(script_path, encoding="latin-1").read()
        self.lua.execute(src)
        self.lua.eval("on.construction")()
        self.step(3)
    def step(self, n=1, dt=60):
        g = self.lua.globals()
        for _ in range(n):
            self.t += dt
            g.sim_step()
            if g.SIM_TIMER and g.on.timer: g.on.timer()
            if g.SIM_DIRTY: self.paint()
    def run(self, ms): self.step(max(1, ms // 60))
    def paint(self):
        self.ops = []; self.lua.globals().sim_paint(); self.frames += 1
    def key(self, name, *a):
        self.lua.globals().sim_key(name, *a); self.step(2)
    def type(self, text):
        for ch in text: self.lua.globals().sim_key("charIn", ch)
        self.step(2)
    def ev(self, code): return self.lua.eval(code)
    def texts(self):
        return [o[1] for o in self.ops if o[0] == "text"]
    def has(self, s): return any(s in t for t in self.texts())
    def render(self, path=None):
        if self.lua.globals().SIM_DIRTY or not self.ops: self.paint()
        k = self.scale
        img = Image.new("RGB", (318 * k, 212 * k), "white"); d = ImageDraw.Draw(img)
        col = (0, 0, 0); f = ("sansserif", "r", 9); pen = 1; saved = None; clip = None
        def P(v): return int(round(v * k))
        for o in self.ops:
            op = o[0]
            if op == "color": col = tuple(int(max(0, min(255, c))) for c in o[1:4])
            elif op == "font": f = (o[1], o[2], o[3])
            elif op == "pen": pen = {"thin": 1, "medium": 2, "thick": 3}.get(o[1], 1)
            elif op == "text": d.text((P(o[2]), P(o[3]) + k), o[1], fill=col, font=font(f[0], f[1], f[2], k))
            elif op == "frect":
                if o[3] > 0 and o[4] > 0: d.rectangle([P(o[1]), P(o[2]), P(o[1] + o[3]) - 1, P(o[2] + o[4]) - 1], fill=col)
            elif op == "rect": d.rectangle([P(o[1]), P(o[2]), P(o[1] + o[3]), P(o[2] + o[4])], outline=col, width=max(1, k * pen // 2))
            elif op == "line": d.line([P(o[1]), P(o[2]), P(o[3]), P(o[4])], fill=col, width=max(1, k * pen * 2 // 3))
            elif op in ("farc", "arc"):
                x, y, w, h, s, e = o[1:7]
                if w <= 0 or h <= 0: continue
                box = [P(x), P(y), P(x + w), P(y + h)]
                if op == "farc": d.pieslice(box, -(s + e), -s, fill=col) if e < 360 else d.ellipse(box, fill=col)
                else: d.arc(box, -(s + e), -s, fill=col, width=max(1, k * pen * 2 // 3))
            elif op in ("fpoly", "poly"):
                pts = [(P(o[i]), P(o[i + 1])) for i in range(1, len(o) - 1, 2)]
                if op == "fpoly": d.polygon(pts, fill=col)
                else: d.line(pts, fill=col, width=max(1, k * pen * 2 // 3))
            elif op == "clip":
                if o[1] == "set":
                    saved = img.copy(); clip = (P(o[2]), P(o[3]), P(o[2] + o[4]), P(o[3] + o[5]))
                elif saved is not None:
                    region = img.crop(clip); saved.paste(region, clip[:2]); img = saved; d = ImageDraw.Draw(img); saved = None
        if path: img.save(path)
        return img
