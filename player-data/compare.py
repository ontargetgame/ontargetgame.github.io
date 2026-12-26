#!/usr/bin/env python3
"""Safety check for the weekly refresh: compares a new players.json with the old one.

  python3 compare.py OLD.json NEW.json

Fails (exit 1) if any player disappeared, any goal or appearance total went down,
or the list got shorter. Prints a short summary of what changed either way.
"""
import json
import sys

old = {p["id"]: p for p in json.load(open(sys.argv[1]))["players"]}
new = {p["id"]: p for p in json.load(open(sys.argv[2]))["players"]}

problems = []
gone = [p["name"] for i, p in old.items() if i not in new]
if gone:
    problems.append(f"{len(gone)} player(s) missing from the new data: {', '.join(gone[:10])}")
for i, p in new.items():
    o = old.get(i)
    if not o:
        continue
    for k in ("goals", "apps"):
        if (p.get(k) or 0) < (o.get(k) or 0):
            problems.append(f"{p['name']}: {k} went down {o.get(k)} -> {p.get(k)}")
no_clubs = sum(1 for p in new.values() if not p.get("clubs"))
if no_clubs > 50:
    problems.append(f"{no_clubs} players have no clubs (clubs step probably failed)")

added = [p for i, p in new.items() if i not in old]
goals = sorted(((p["name"], old[i]["goals"], p["goals"]) for i, p in new.items()
                if i in old and p["goals"] != old[i]["goals"]), key=lambda x: x[1] - x[2])
apps = sum(1 for i, p in new.items() if i in old and p.get("apps") != old[i].get("apps"))
print(f"{len(new)} players ({len(added)} new), {len(goals)} goal totals and {apps} appearance counts changed")
for name, a, b in goals[:10]:
    print(f"  {name}: {a} -> {b}")
for p in added:
    print(f"  new: {p['name']} ({p['goals']} goals, {p.get('apps')} apps)")
for msg in problems:
    print("PROBLEM", msg)
sys.exit(1 if problems else 0)
