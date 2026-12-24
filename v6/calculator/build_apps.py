#!/usr/bin/env python3
"""Builds the calculator scripts from the sources in this folder.

  out/nlink_launcher.lua    THE script for the calculator: lists the apps stored on the nternet-Link,
                            loads and runs them, and has the Store page (install / update / remove)
  catalog/                  what the Store downloads: catalog.txt + one <name>.lua per app.
                            Put this folder where NLINK_APPS_SOURCE (appstore.h) points.
  out/nlink_apps.lua        every app in one script with a home screen (no app storage needed)
  out/nlink_<app>.lua       each app on its own

To add an app: write app_<name>.lua (it must call Kit.register), add a line to APPS below, run
this script, and publish the new catalog folder.   Run:  python3 build_apps.py
"""
import os, re
HERE = os.path.dirname(os.path.abspath(__file__))
# name: (title, version, firmware capabilities it needs, one line blurb)
APPS = {
    "messenger": ("Messenger", "1.0.0", "bus", "Chat rooms between calculators"),
    "arcade":    ("Arcade", "1.0.1", "", "Pong, Connect 4, Battleship and more"),
    "putt":      ("Putt Online", "1.0.0", "bus", "Minigolf with 1 to 3 friends"),
    "shell":     ("Shell", "1.0.2", "tcp", "SSH and telnet terminal"),
    "orbit":     ("Orbit", "1.0.0", "fetch", "Track the space station live"),
    "ticker":    ("Ticker", "1.0.0", "fetch", "Live markets watchlist and charts"),
    "deskpad":   ("Deskpad", "1.0.0", "hid", "Bluetooth mouse and keyboard"),
    "scroll":    ("nScroll", "1.0.0", "fetch", "Memes, forever"),
    "speed":     ("Speed test", "1.0.0", "", "How fast is this calculator's link?"),
    "weather":   ("Weather", "1.0.1", "fetch,time", "Example app: the weather where you are"),
}
def rd(n): return open(os.path.join(HERE, n), encoding="utf-8").read()
def crc16(b):
    c = 0xFFFF
    for x in b:
        c ^= x << 8
        for _ in range(8): c = ((c << 1) ^ 0x1021) & 0xFFFF if c & 0x8000 else (c << 1) & 0xFFFF
    return c
def minify(src):
    """Drops comments, indentation and blank lines. Strings and long brackets are kept as is."""
    out, i, n = [], 0, len(src)
    while i < n:
        c = src[i]
        if c == '-' and src.startswith('--', i):
            m = re.match(r'--\[(=*)\[', src[i:])
            if m:
                end = src.find(']' + m.group(1) + ']', i); i = end + len(m.group(1)) + 2
            else:
                while i < n and src[i] != '\n': i += 1
            continue
        if c in '"\'':
            j = i + 1
            while j < n and src[j] != c: j += 2 if src[j] == '\\' else 1
            out.append(src[i:j + 1]); i = j + 1; continue
        m = re.match(r'\[(=*)\[', src[i:]) if c == '[' else None
        if m:
            end = src.find(']' + m.group(1) + ']', i)
            out.append(src[i:end + len(m.group(1)) + 2]); i = end + len(m.group(1)) + 2; continue
        out.append(c); i += 1
    lines = [l.strip() for l in ''.join(out).split('\n')]
    return '\n'.join(l for l in lines if l) + '\n'

HEAD = 'platform.apilevel = "2.7"\n'
base = rd("nlink.lua") + "\n" + rd("kit.lua") + "\n"
for d in ("out", "catalog"): os.makedirs(os.path.join(HERE, d), exist_ok=True)
def wr(folder, name, body):
    data = body.encode("utf-8")
    open(os.path.join(HERE, folder, name), "wb").write(data)
    print("%-8s %-24s %7d bytes" % (folder, name, len(data)))
    return data

wr("out", "nlink_launcher.lua", HEAD + "-- nternet-Link launcher. Put THIS in the calculator document. Built by build_apps.py\n\n" + base + rd("launcher.lua"))
wr("out", "nlink_apps.lua", HEAD + "-- nternet-Link apps: all apps in one script (home screen). Built by build_apps.py\n\n" + base
   + "\n".join(rd("app_%s.lua" % a) for a in APPS))
lines = []
for a, (title, ver, needs, blurb) in APPS.items():
    wr("out", "nlink_%s.lua" % a, HEAD + "-- nternet-Link %s, standalone. Built by build_apps.py\n\n" % a + base + rd("app_%s.lua" % a))
    header = "title=%s;ver=%s;needs=%s;blurb=%s" % (title, ver, needs, blurb)
    data = wr("catalog", a + ".lua", "--@app " + header + "\n" + minify(rd("app_%s.lua" % a)))
    lines.append("%s\t%d\t%04X\t%s" % (a, len(data), crc16(data), header))
wr("catalog", "catalog.txt", "\n".join(lines) + "\n")
