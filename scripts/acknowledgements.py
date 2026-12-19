#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes Sources/Nightkite/Settings/Acknowledgements.json: every crate built into nightd (normal dependencies, not dev or
build ones), with its licence and home, for Settings → About → Acknowledgements. build.sh runs it, so it stays true."""
import json, subprocess, sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
meta = json.loads(subprocess.check_output(["cargo", "metadata", "--format-version", "1", "--locked", "--offline", "--filter-platform", "aarch64-apple-darwin"], cwd=root))
pkgs = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
ours = {p["id"] for p in meta["packages"] if p["source"] is None}

nightd = next(i for i in ours if pkgs[i]["name"] == "nightd")
direct = {d["pkg"] for d in nodes[nightd]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])}
crates = []
macros = {i for i, p in pkgs.items() if any("proc-macro" in t["kind"] for t in p["targets"])}

def shipped(start):  # proc macros are left out: they run in the compiler, not in nightd
    seen, todo = set(), [start]
    while todo:
        n = nodes[todo.pop()]
        for d in n["deps"]:
            if any(k["kind"] is None for k in d["dep_kinds"]) and d["pkg"] not in seen and d["pkg"] not in macros:
                seen.add(d["pkg"]); todo.append(d["pkg"])
    return seen

for i in sorted(shipped(nightd) - ours, key=lambda i: (pkgs[i]["name"], pkgs[i]["version"])):
    p = pkgs[i]
    crates.append({"name": p["name"], "version": p["version"], "license": p.get("license") or "See its repository",
                   "url": p.get("repository") or p.get("homepage") or f"https://crates.io/crates/{p['name']}", "direct": i in direct})
out = root / "Sources/Nightkite/Settings/Acknowledgements.json"
text = json.dumps({"crates": crates}, indent=1, ensure_ascii=False) + "\n"
if "--check" in sys.argv:
    sys.exit(0 if out.exists() and out.read_text() == text else "Acknowledgements.json is stale: run scripts/acknowledgements.py")
out.write_text(text)
print(f"{len(crates)} crates")
