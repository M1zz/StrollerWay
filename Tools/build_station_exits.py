#!/usr/bin/env python3
"""
Pull Seoul's subway entrances out of OpenStreetMap as anchors for reports.

Why anchor at all: a blockage reported at a free coordinate is a pin nobody can
search for, and the same twelve steps get reported five times at five slightly
different spots. Subway entrances are the opposite — there are 2,207 of them in
Seoul, they are numbered, they don't move, and they are where a stroller
actually gets stuck. Anchoring to them makes duplicate reports collapse and
gives every report a name a person would say out loud: "삼성역 5번 출구".

The station name is not on the entrance node, so it's taken from the nearest
named station. `wheelchair` is carried through where OSM has it, but 77% of
entrances have no such tag — which is the whole reason this app collects
reports rather than trusting the map.

Input : data/osm/south-korea-latest.osm.pbf (geofabrik.de, ODbL)
Output: StrollerWay/Resources/seoul_station_exits.json

Run:  .venv/bin/python Tools/build_station_exits.py
"""

import json
import math
import os
import sys

import osmium

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PBF = os.path.join(ROOT, "data", "osm", "south-korea-latest.osm.pbf")
OUT = os.path.join(ROOT, "StrollerWay", "Resources", "seoul_station_exits.json")

# Matches GeoUtils.seoulBounds.
BOUNDS = (37.413, 37.715, 126.734, 127.269)

# Beyond this an entrance is closer to nothing than to its station, and a wrong
# station name is worse than none — people search by it.
MAX_STATION_M = 600.0


class Collector(osmium.SimpleHandler):
    def __init__(self):
        super().__init__()
        self.exits = []
        self.stations = []
        self.elevators = []

    def _inside(self, lat, lon):
        return BOUNDS[0] <= lat <= BOUNDS[1] and BOUNDS[2] <= lon <= BOUNDS[3]

    def node(self, n):
        lat, lon = n.location.lat, n.location.lon
        if not self._inside(lat, lon):
            return
        tags = dict(n.tags)

        if tags.get("railway") == "subway_entrance":
            self.exits.append({
                "lat": round(lat, 6),
                "lon": round(lon, 6),
                "ref": (tags.get("ref") or "").strip(),
                "wheelchair": tags.get("wheelchair", ""),
            })
        elif tags.get("railway") == "station" or tags.get("public_transport") == "station":
            name = tags.get("name:ko") or tags.get("name") or ""
            if name:
                self.stations.append((lat, lon, name.strip()))
        elif tags.get("highway") == "elevator":
            self.elevators.append((lat, lon))


def metres(a_lat, a_lon, b_lat, b_lon):
    dy = (a_lat - b_lat) * 111_132.0
    dx = (a_lon - b_lon) * 111_320.0 * math.cos(math.radians((a_lat + b_lat) / 2))
    return math.hypot(dx, dy)


def main():
    if not os.path.exists(PBF):
        sys.exit(f"OSM 추출본이 없습니다: {PBF}")

    print("OSM 읽는 중 (몇 분 걸립니다)…")
    c = Collector()
    c.apply_file(PBF, locations=True)
    print(f"출입구 {len(c.exits):,} · 역 {len(c.stations):,} · 엘리베이터 {len(c.elevators):,}")

    named = 0
    for e in c.exits:
        best, best_d = "", MAX_STATION_M
        for lat, lon, name in c.stations:
            d = metres(e["lat"], e["lon"], lat, lon)
            if d < best_d:
                best, best_d = name, d
        e["station"] = best
        if best:
            named += 1

        # "There is a lift within 80 m" is the single strongest hint that an
        # entrance is usable, and its absence is the strongest hint that it
        # deserves checking. Neither is proof, so it's stored as a hint only.
        e["liftNearby"] = any(
            metres(e["lat"], e["lon"], lat, lon) <= 80.0 for lat, lon in c.elevators
        )

    # Ones we can't name are dropped: an anchor whose whole job is to be
    # searchable is useless without a name, and an unnamed pin invites reports
    # that can never be merged with the named ones next to them.
    kept = [e for e in c.exits if e["station"]]
    kept.sort(key=lambda e: (e["station"], e["ref"]))

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    # JSON rather than the packed binaries the slope layers use: 2,207 rows is
    # two hundred kilobytes either way, and the names make a binary format
    # fiddly for no gain.
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(kept, f, ensure_ascii=False, separators=(",", ":"))

    with_lift = sum(1 for e in kept if e["liftNearby"])
    tagged = sum(1 for e in kept if e["wheelchair"])
    print(f"\n이름 붙은 출입구 {named:,} / {len(c.exits):,}  →  저장 {len(kept):,}개")
    print(f"  근처 엘리베이터 있음: {with_lift:,}  ({len(kept) - with_lift:,}곳은 확인 필요)")
    print(f"  wheelchair 태그 있음: {tagged:,}")
    print(f"출력: {OUT} ({os.path.getsize(OUT):,} bytes)")


if __name__ == "__main__":
    main()
