#!/usr/bin/env python3
"""
scrape.py - refresh the ipxe/ snapshot from https://boot.netboot.xyz/

usage: scrape.py <dest_dir> [base_url]
  dest_dir  e.g. ipxe/  (existing *.ipxe + boot.cfg are re-fetched)
  base_url  default https://boot.netboot.xyz/

Seeds: menu.ipxe, boot.cfg and every *.ipxe already in dest_dir.
Discovery: item ids from menus that dispatch with `chain ${menu}.ipxe`
(main + section menus), plus literal `chain <name>.ipxe` targets.
Files are written byte-for-byte; 404s are reported and the old copy kept.
Then: python3 tools/make-standalone.py ipxe standalone
"""
import os
import re
import sys
import urllib.error
import urllib.request

DEST = sys.argv[1]
BASE = (sys.argv[2] if len(sys.argv) > 2 else "https://boot.netboot.xyz/").rstrip("/") + "/"
UA = {"User-Agent": "netbootxyz-standalone-ipxe-scraper/1.0"}

ITEM_RE = re.compile(r"\bitem\s+(?:--key\s+\S+\s+)?([A-Za-z0-9_.-]+)\s")
LABEL_RE = re.compile(r"^\s*:([A-Za-z0-9_.-]+)\s*$", re.M)
CHAIN_RE = re.compile(r"\bchain\s+(?:--\S+\s+)*([A-Za-z0-9_.-]+)\.ipxe\b")


def fetch(name):
    req = urllib.request.Request(BASE + name, headers=UA)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        return e.code
    except Exception as e:  # network error
        return str(e)


queue = ["menu.ipxe", "boot.cfg"] + sorted(
    f for f in os.listdir(DEST) if f.endswith(".ipxe"))
seen, changed, new, missing, same = set(), [], [], [], 0

while queue:
    name = queue.pop(0)
    if name in seen:
        continue
    seen.add(name)
    data = fetch(name)
    path = os.path.join(DEST, name)
    if not isinstance(data, bytes):
        missing.append(f"{name} ({data})")
        continue
    text = data.decode("utf-8", "replace")
    if name.endswith(".ipxe"):
        if "${menu}.ipxe" in text:      # dispatcher menu: item ids are file names,
            labels = set(LABEL_RE.findall(text))   # except ids handled by a local label
            queue += [f"{i}.ipxe" for i in ITEM_RE.findall(text)
                      if not i.startswith("-") and i not in labels]
        queue += [f"{c}.ipxe" for c in CHAIN_RE.findall(text)]
    old = open(path, "rb").read() if os.path.exists(path) else None
    if old == data:
        same += 1
        continue
    with open(path, "wb") as fh:
        fh.write(data)
    (changed if old is not None else new).append(name)

print(f"base: {BASE}")
print(f"unchanged: {same}")
print(f"updated ({len(changed)}): {' '.join(changed)}")
print(f"new ({len(new)}): {' '.join(new)}")
print(f"not found / failed ({len(missing)}): {' '.join(missing)}")
