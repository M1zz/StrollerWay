#!/usr/bin/env python3
"""
Build the walking graph Seoul's stroller routing runs on.

Apple's walking directions will send you down twelve steps without a word, so
routing has to be ours. This turns the OSM walkable network into a graph whose
edges each carry the worst grade you will meet on them; the app then pays for
slope in the cost function instead of pretending the city is flat.

Two things make this different from `build_slope_roads.py`:

  * Ways are split at every *shared vertex*, not just at their endpoints. OSM
    junctions are usually mid-way vertices, and a graph joined only at way ends
    is a set of dead ends that no router can cross.
  * Every edge is kept, not just the steep ones. You cannot route around a hill
    without knowing about the flat street next to it.

Input : data/cache/roads_seoul_v2.npz  (written by build_slope_roads.py)
        data/cache/elevation_5174.npz  (same)
Output: StrollerWay/Resources/seoul_route_graph.bin

Run:  .venv/bin/python Tools/build_route_graph.py
"""

import math
import os
import struct
import sys
from collections import Counter

import numpy as np
from pyproj import Transformer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from build_slope_roads import (STROLLER, Terrain, load_elevation_samples,
                               load_roads, resample)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "StrollerWay", "Resources", "seoul_route_graph.bin")

STEP_M = 25.0        # grade sampling along an edge
MAGIC = b"SWRG"      # StrollerWay Route Graph
VERSION = 1


def key(lon, lat):
    return (round(float(lon), 7), round(float(lat), 7))


def main():
    xy, z = load_elevation_samples()
    ways, kinds = load_roads()
    ways = [w for w, k in zip(ways, kinds) if k in STROLLER]
    print(f"유모차 통행 가능 way {len(ways):,}개")

    # ---- 1. Which vertices are junctions -------------------------------------
    # A coordinate touched by more than one way — or twice by the same way — is
    # somewhere you can turn. Everything else is just shape.
    seen = Counter()
    for w in ways:
        for lon, lat in w:
            seen[key(lon, lat)] += 1
    print(f"정점 {sum(seen.values()):,}개 → 서로 다른 좌표 {len(seen):,}개")

    # ---- 2. Split ways into edges at junctions --------------------------------
    node_id = {}
    node_pts = []

    def node_of(k):
        if k not in node_id:
            node_id[k] = len(node_pts)
            node_pts.append(k)
        return node_id[k]

    edges = []            # (a, b, [(lon, lat), …])
    for w in ways:
        ks = [key(lon, lat) for lon, lat in w]
        # Way ends are always nodes; so is anything shared.
        cut = [0]
        for i in range(1, len(ks) - 1):
            if seen[ks[i]] > 1:
                cut.append(i)
        cut.append(len(ks) - 1)

        for start, end in zip(cut, cut[1:]):
            if end <= start:
                continue
            piece = ks[start:end + 1]
            a, b = node_of(piece[0]), node_of(piece[-1])
            if a == b:
                continue          # a loop back to the same junction — useless here
            edges.append((a, b, piece))
    print(f"노드 {len(node_pts):,}개, 엣지 {len(edges):,}개")

    # ---- 3. Worst grade on each edge -----------------------------------------
    to_5174 = Transformer.from_crs("EPSG:4326", "EPSG:5174", always_xy=True)

    print("좌표 변환 중…")
    flat_lonlat = np.array([p for _, _, piece in edges for p in piece], dtype=np.float64)
    counts = np.fromiter((len(piece) for _, _, piece in edges),
                         dtype=np.int64, count=len(edges))
    bounds = np.concatenate([[0], np.cumsum(counts)])
    mx, my = to_5174.transform(flat_lonlat[:, 0], flat_lonlat[:, 1])
    metres = np.column_stack([mx, my])

    print("경사 표본 위치 계산 중…")
    samples, dirs, owner = [], [], []
    lengths = np.zeros(len(edges))
    for i in range(len(edges)):
        pts = metres[bounds[i]:bounds[i + 1]]
        seg = np.diff(pts, axis=0)
        lengths[i] = float(np.hypot(seg[:, 0], seg[:, 1]).sum())

        got, _ = resample(pts, STEP_M)
        if got is None:
            # Shorter than one step: one sample at the middle, direction end to end.
            got = pts[[0, -1]].mean(axis=0)[None, :]
        d = pts[-1] - pts[0]
        n = math.hypot(d[0], d[1])
        u = (d[0] / n, d[1] / n) if n > 0 else (0.0, 0.0)
        for p in got:
            samples.append(p)
            dirs.append(u)
            owner.append(i)
    samples = np.asarray(samples)
    dirs = np.asarray(dirs)
    owner = np.asarray(owner)
    print(f"  표본 {len(samples):,}곳")

    print("경사 계산 중…")
    gx, gy = Terrain(xy, z).gradient(samples)
    grade = np.nan_to_num(np.abs(gx * dirs[:, 0] + gy * dirs[:, 1]) * 100.0, nan=0.0)

    # The *worst* metre decides, not the average: a 40 m street that is flat for
    # 30 m and 20% for 10 m is a street you cannot push a stroller up.
    worst = np.zeros(len(edges))
    np.maximum.at(worst, owner, grade)
    worst = np.clip(np.round(worst), 0, 255).astype(np.uint8)

    # ---- 4. Write -------------------------------------------------------------
    # Geometry as first-point-absolute plus int16 deltas at 1e-7°, the same
    # encoding the slope layer uses. Edges are short, so a delta never gets near
    # the ±0.0033° an int16 holds.
    geom = bytearray()
    offsets, npoints = [], []
    for _, _, piece in edges:
        offsets.append(len(geom))
        npoints.append(len(piece))
        plat = plon = None
        for lon, lat in piece:
            ilat, ilon = int(round(lat * 1e7)), int(round(lon * 1e7))
            if plat is None:
                geom += struct.pack("<ii", ilat, ilon)
            else:
                geom += struct.pack("<hh",
                                    max(-32768, min(32767, ilat - plat)),
                                    max(-32768, min(32767, ilon - plon)))
            plat, plon = ilat, ilon

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "wb") as f:
        f.write(MAGIC)
        f.write(struct.pack("<BIII", VERSION, len(node_pts), len(edges), len(geom)))
        for lon, lat in node_pts:
            f.write(struct.pack("<ii", int(round(lat * 1e7)), int(round(lon * 1e7))))
        for i, (a, b, _) in enumerate(edges):
            f.write(struct.pack("<IIHBIH", a, b,
                                min(65535, int(round(lengths[i]))),
                                int(worst[i]), offsets[i], npoints[i]))
        f.write(bytes(geom))

    steep = int((worst >= 8).sum())
    print(f"\n노드 {len(node_pts):,} · 엣지 {len(edges):,} · 총 연장 {lengths.sum()/1000:,.0f} km")
    print(f"  8% 이상 엣지 {steep:,} ({steep/len(edges)*100:.0f}%)")
    print(f"  25% 이상 엣지 {(worst >= 25).sum():,}")
    print(f"출력: {OUT} ({os.path.getsize(OUT):,} bytes)")


if __name__ == "__main__":
    main()
