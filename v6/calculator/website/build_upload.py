#!/usr/bin/env python3
"""Turns the apps in approved_apps.json into .tns files for https://ottercadgh.github.io/upload/

To propose an app, add a line to approved_apps.json in your pull request:
  title         the name people see
  script        your finished .lua, from the calculator folder
  blurb         one short sentence
  works_alone   true if it is useful without the nternet-Link module
  author        your name, shown under the app
  author_link   where your name links to (GitHub, or leave it "")

Needs Luna (https://github.com/ndless-nspire/Luna).
Run: python3 build_upload.py <path to luna> <the website's upload folder>
"""
import hashlib, json, os, re, subprocess, sys
here = os.path.dirname(os.path.abspath(__file__)); luna, out = map(os.path.abspath, sys.argv[1:3])
os.makedirs(out + "/apps", exist_ok=True); rows, seen = [], set()
for a in json.load(open(here + "/approved_apps.json", encoding="utf-8")):
    name = re.sub(r"[^A-Za-z0-9]+", "_", a["title"]).strip("_") + ".tns"
    assert name not in seen, "two apps are called " + name
    assert a["author"].strip() and (not a["author_link"] or a["author_link"].startswith("https://")), a["title"]
    seen.add(name); dst = out + "/apps/" + name
    subprocess.run([luna, os.path.join(here, "..", a["script"]), dst], check=True, stdout=subprocess.DEVNULL)
    b = open(dst, "rb").read(); assert b[:7] == b"*TIMLP0", a["title"]
    rows.append(dict(title=a["title"], file=name, size=len(b), sha256=hashlib.sha256(b).hexdigest(), blurb=a["blurb"], solo=a["works_alone"], author=a["author"], link=a["author_link"]))
json.dump(rows, open(out + "/apps.json", "w"), indent=1); print(len(rows), "apps,", sum(r["size"] for r in rows), "bytes")
