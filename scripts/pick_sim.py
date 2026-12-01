#!/usr/bin/env python3
"""Print the UDID of the best available simulator.

usage: pick_sim.py <runtime-substring> <preferred name prefix>...
"""
import json, subprocess, sys

runtime, prefs = sys.argv[1], sys.argv[2:]
devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
candidates = [(rt, d) for rt, ds in devices.items() if f".{runtime}-" in rt for d in ds]
candidates.sort(key=lambda c: [int(p) if p.isdigit() else p for p in c[0].split("-")[1:]], reverse=True)  # newest runtime first
for pref in prefs:
    for _, d in candidates:
        if d["name"].startswith(pref):
            print(d["udid"]); sys.exit(0)
if candidates:
    print(candidates[0][1]["udid"]); sys.exit(0)
sys.exit(f"no {runtime} simulator available")
