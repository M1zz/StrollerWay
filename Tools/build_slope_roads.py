#!/usr/bin/env python3
"""
Grade every walkable road in Seoul, and ship the steep ones as road-shaped lines.

This replaces the blocky terrain layer with the thing people actually asked
about: *this street* is steep. The 110 m cell grid could only say "the ground
around here rises"; a road that contours around a hill was painted the same
colour as the staircase street next to it.

How it works:

  1. Contours (5 m interval) and spot heights give us elevation samples.
  2. Fitting a plane to the samples around a point gives the *gradient* of the
     ground there — which way it falls and how fast. See `Terrain` for why this
     is measured directly rather than by subtracting two interpolated heights.
  3. Roads come from OpenStreetMap, filtered to what a stroller is actually
     pushed along and resampled to a fixed step, so a grade is always measured
     over the same distance regardless of how the way happened to be drawn.
  4. The grade of a road is the ground's gradient *projected onto the road's own
     direction*. This is the step that separates the street climbing the hill
     from the street contouring around it — without it the map just colours in
     the high ground. Anything at or above 8% is kept, which is most of nothing:
     the rest of the city is dropped.

Inputs :  data/seoul/seoul_contour.zip        (see data/seoul/README.md)
          data/osm/south-korea-latest.osm.pbf (geofabrik.de, ODbL)
Output :  StrollerWay/Resources/seoul_slope_roads.bin

Run:  .venv/bin/python Tools/build_slope_roads.py
      (pyproj, numpy, scipy, osmium)
"""

import math
import os
import struct
import sys
import zipfile

import numpy as np
import osmium
from pyproj import Transformer
from scipy.spatial import cKDTree

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONTOUR_ZIP = os.path.join(ROOT, "data", "seoul", "seoul_contour.zip")
PBF = os.path.join(ROOT, "data", "osm", "south-korea-latest.osm.pbf")
CACHE = os.path.join(ROOT, "data", "cache")
OUT_PATH = os.path.join(ROOT, "StrollerWay", "Resources", "seoul_slope_roads.bin")

# Matches GeoUtils.seoulBounds.
BOUNDS = (37.413, 37.715, 126.734, 127.269)   # minLat, maxLat, minLon, maxLon

STEP_M = 25.0        # resample spacing along a road
STEEP_PERCENT = 8.0  # matches GeoUtils.gradeIsSteep

# Two steps. A shorter run is one sample's worth of wobble rather than a hill,
# and dropping these cuts the map's line count by more than half without losing
# a single real climb.
MIN_RUN_M = 50.0

MAGIC = b"SWSR"      # StrollerWay Slope Roads
VERSION = 1

# Pulled out of the extract and cached with their type, so the filter below can
# change without re-reading a 285 MB file.
WALKABLE = {
    "residential", "living_street", "pedestrian", "footway", "path", "steps",
    "service", "unclassified", "tertiary", "tertiary_link",
    "secondary", "secondary_link", "primary", "primary_link", "track",
}

# What a stroller is actually pushed along. The exclusions matter as much as the
# inclusions: `steps` is not a gradient problem but a wall, and giving a
# staircase a percentage implies you could take a run at it. `path` and `track`
# are Seoul's 등산로 and 임도 — grading them paints every mountain in the city,
# which is exactly the "high ground is coloured in" look this is meant to avoid.
STROLLER = {
    "residential", "living_street", "pedestrian", "footway",
    "service", "unclassified", "tertiary", "tertiary_link",
    "secondary", "secondary_link", "primary", "primary_link",
}


# --------------------------------------------------------------------------
# Shapefile reading — same minimal reader as build_slope_grid.py.

def read_dbf_column(raw, column):
    """Values of one column, in record order."""
    nrec, hlen, rlen = struct.unpack("<IHH", raw[4:12])
    pos, fields = 32, []
    while raw[pos] != 0x0D:
        fd = raw[pos:pos + 32]
        fields.append((fd[:11].split(b"\x00")[0].decode("cp949", "replace"),
                       fd[16]))
        pos += 32

    offset, width = 1, None
    for name, flen in fields:
        if name == column:
            width = flen
            break
        offset += flen
    if width is None:
        sys.exit(f"{column} 필드가 없습니다: {[f[0] for f in fields]}")

    out = np.empty(nrec, dtype=np.float64)
    for i in range(nrec):
        at = hlen + i * rlen + offset
        try:
            out[i] = float(raw[at:at + width])
        except ValueError:
            out[i] = np.nan
    return out


def read_shapes(raw):
    """Yield (record_index, shape_type, parts) — parts are lists of (x, y)."""
    total = struct.unpack(">i", raw[24:28])[0] * 2
    pos, index = 100, 0
    while pos < total:
        content_len = struct.unpack(">i", raw[pos + 4:pos + 8])[0] * 2
        rec = raw[pos + 8: pos + 8 + content_len]
        pos += 8 + content_len

        shape_type = struct.unpack("<i", rec[0:4])[0]
        if shape_type == 1:                                   # Point
            yield index, 1, [[struct.unpack("<dd", rec[4:20])]]
        elif shape_type == 3:                                 # PolyLine
            n_parts, n_points = struct.unpack("<ii", rec[36:44])
            parts = struct.unpack(f"<{n_parts}i", rec[44:44 + 4 * n_parts])
            off = 44 + 4 * n_parts
            xy = struct.unpack(f"<{2 * n_points}d", rec[off: off + 16 * n_points])
            out = []
            for i, start in enumerate(parts):
                end = parts[i + 1] if i + 1 < n_parts else n_points
                out.append([(xy[2 * j], xy[2 * j + 1]) for j in range(start, end)])
            yield index, 3, out
        index += 1


def zip_member(z, suffix):
    for info in z.infolist():
        try:
            name = info.filename.encode("cp437").decode("cp949")
        except Exception:
            name = info.filename
        if name.endswith(suffix):
            return info.filename
    sys.exit(f"{suffix}을 찾지 못했습니다.")


# --------------------------------------------------------------------------
# Step 1 — elevation samples, in EPSG:5174 metres (already a metric CRS, so
# distances need no further projection).

def load_elevation_samples():
    cache = os.path.join(CACHE, "elevation_5174.npz")
    if os.path.exists(cache):
        d = np.load(cache)
        print(f"표고 샘플 캐시 사용: {len(d['z']):,}점")
        return d["xy"], d["z"]

    if not os.path.exists(CONTOUR_ZIP):
        sys.exit(f"원본이 없습니다: {CONTOUR_ZIP}\ndata/seoul/README.md 참고")

    xs, ys, zs = [], [], []
    with zipfile.ZipFile(CONTOUR_ZIP) as z:
        # Contours: every vertex carries its line's HEIGHT. Decimated to ~10 m,
        # which is well under the 25 m road step and keeps the tree small.
        heights = read_dbf_column(z.read(zip_member(z, "N3L_F001.dbf")), "HEIGHT")
        shp = z.read(zip_member(z, "N3L_F001.shp"))
        for index, _, parts in read_shapes(shp):
            h = heights[index]
            if not np.isfinite(h):
                continue
            for part in parts:
                last = None
                for x, y in part:
                    if last is None or math.hypot(x - last[0], y - last[1]) >= 10.0:
                        xs.append(x); ys.append(y); zs.append(h)
                        last = (x, y)
        print(f"등고선 정점 {len(zs):,}점")

        # Spot heights: sparse, but they pin down hilltops and flat ground that
        # sits between two contours with nothing in between.
        n_contour = len(zs)
        spot = read_dbf_column(z.read(zip_member(z, "N3P_F002.dbf")), "HEIGHT")
        shp = z.read(zip_member(z, "N3P_F002.shp"))
        for index, _, parts in read_shapes(shp):
            h = spot[index]
            if not np.isfinite(h):
                continue
            x, y = parts[0][0]
            xs.append(x); ys.append(y); zs.append(h)
        print(f"표고점 {len(zs) - n_contour:,}점")

    xy = np.column_stack([np.asarray(xs), np.asarray(ys)])
    zv = np.asarray(zs)
    os.makedirs(CACHE, exist_ok=True)
    np.savez_compressed(cache, xy=xy, z=zv)
    return xy, zv


# --------------------------------------------------------------------------
# Step 2 — walkable ways inside the Seoul box.

class RoadCollector(osmium.SimpleHandler):
    def __init__(self):
        super().__init__()
        self.ways = []
        self.kinds = []

    def way(self, w):
        tag = w.tags.get("highway")
        if tag not in WALKABLE:
            return
        if w.tags.get("area") == "yes":
            return
        pts = []
        for n in w.nodes:
            try:
                lat, lon = n.lat, n.lon
            except osmium.InvalidLocationError:
                return
            pts.append((lon, lat))
        if len(pts) < 2:
            return
        lats = [p[1] for p in pts]
        lons = [p[0] for p in pts]
        if (max(lats) < BOUNDS[0] or min(lats) > BOUNDS[1] or
                max(lons) < BOUNDS[2] or min(lons) > BOUNDS[3]):
            return
        self.ways.append(np.asarray(pts, dtype=np.float64))
        self.kinds.append(tag)


def chain_ways(ways):
    """Join ways that simply continue one another into whole streets.

    OSM splits a street at every junction, and at a tag change, so one alley
    arrives as a dozen 40 m ways. Grading each piece on its own breaks a hill
    into confetti — short stubs that get dropped by the minimum length, leaving
    gaps in the middle of a climb. Only ends where exactly two way-ends meet are
    joined: a T-junction or a crossroads is a real break and stays one.
    """
    from collections import defaultdict

    def key(p):
        return (round(float(p[0]), 7), round(float(p[1]), 7))

    ends = defaultdict(list)
    for i, w in enumerate(ways):
        ends[key(w[0])].append(i)
        ends[key(w[-1])].append(i)

    used = [False] * len(ways)
    chains = []
    for i in range(len(ways)):
        if used[i]:
            continue
        used[i] = True
        pts = [tuple(p) for p in ways[i]]

        # Grow the tail, flip, grow the other tail, flip back.
        for _ in range(2):
            while True:
                k = key(pts[-1])
                if len(ends[k]) != 2:
                    break
                nxt = [j for j in ends[k] if not used[j]]
                if not nxt:
                    break
                j = nxt[0]
                w = [tuple(p) for p in ways[j]]
                if key(w[0]) == k:
                    pts.extend(w[1:])
                elif key(w[-1]) == k:
                    pts.extend(reversed(w[:-1]))
                else:
                    break
                used[j] = True
            pts.reverse()

        chains.append(np.asarray(pts, dtype=np.float64))
    return chains


def load_roads():
    """Every walkable way in the Seoul box, with its highway type.

    The type is cached alongside the geometry so the STROLLER filter can be
    changed without re-reading a 285 MB extract.
    """
    cache = os.path.join(CACHE, "roads_seoul_v2.npz")
    if os.path.exists(cache):
        d = np.load(cache)
        flat, offsets, kinds = d["flat"], d["offsets"], d["kinds"]
        ways = [flat[offsets[i]:offsets[i + 1]] for i in range(len(offsets) - 1)]
        print(f"도로 캐시 사용: {len(ways):,}개")
        return ways, [str(k) for k in kinds]

    if not os.path.exists(PBF):
        sys.exit(f"OSM 추출본이 없습니다: {PBF}")

    print("OSM 읽는 중 (몇 분 걸립니다)…")
    handler = RoadCollector()
    handler.apply_file(PBF, locations=True, idx="flex_mem")
    ways, kinds = handler.ways, handler.kinds
    print(f"서울 보행 가능 도로 {len(ways):,}개")

    offsets = np.zeros(len(ways) + 1, dtype=np.int64)
    for i, w in enumerate(ways):
        offsets[i + 1] = offsets[i] + len(w)
    os.makedirs(CACHE, exist_ok=True)
    np.savez_compressed(cache, flat=np.vstack(ways), offsets=offsets,
                        kinds=np.array(kinds))
    return ways, kinds


# --------------------------------------------------------------------------
# Step 3 — the slope of the ground, as a vector.

class Terrain:
    """Which way the ground falls, and how fast, anywhere in the city.

    This returns a *gradient*, not an elevation, and that distinction is the
    whole point. Interpolating elevation and subtracting two samples 50 m apart
    buries the answer in noise: the interpolation is good to about 2 m, and 2 m
    over 50 m is 4% of fake grade. On a hillside that noise scales with the local
    relief, so every road on the slope — including the ones that contour along it
    at walking pace — comes out steep, and the map just paints the high ground.

    Fitting a plane to the contour samples around a point measures the slope
    directly instead of differencing two noisy heights. Projecting that plane's
    gradient onto the direction the road actually runs is what separates the
    street that climbs the hill from the street that goes around it.

    Benchmarked against 6,000 pairs of surveyed spot heights 40–60 m apart:
    bias −0.9 %p (elevation differencing: −2.5 %p), and at the 8% threshold
    75% precision at 60% recall (differencing: 74% at 50%).
    """

    K = 24               # tighter than the elevation fit — 48 over-smooths the slope
    MAX_DIST_M = 400.0   # past this we are off the surveyed sheet, not on flat ground
    RIDGE = 1e-6         # keeps the fit solvable where every sample sits on one contour

    def __init__(self, xy, z):
        self.tree = cKDTree(xy)
        self.xy = xy
        self.z = z

    def gradient(self, points, chunk=20000):
        """(dz/dx, dz/dy) at each row. NaN where nothing is near enough."""
        gx = np.full(len(points), np.nan)
        gy = np.full(len(points), np.nan)

        for lo in range(0, len(points), chunk):
            hi = min(lo + chunk, len(points))
            q = points[lo:hi]
            dist, idx = self.tree.query(q, k=self.K, workers=-1)
            dist = np.maximum(dist, 0.5)     # standing on a vertex is not weight ∞

            dx = self.xy[idx, 0] - q[:, 0, None]
            dy = self.xy[idx, 1] - q[:, 1, None]
            one = np.ones_like(dx)
            v = self.z[idx]
            w = np.where(dist <= self.MAX_DIST_M, 1.0 / (dist * dist), 0.0)

            # Weighted least squares for v ≈ a·dx + b·dy + c.
            cols = (dx, dy, one)
            m = np.empty((len(q), 3, 3))
            rhs = np.empty((len(q), 3))
            for i, a in enumerate(cols):
                for j, b in enumerate(cols):
                    m[:, i, j] = (w * a * b).sum(axis=1)
                rhs[:, i] = (w * a * v).sum(axis=1)
            for i in range(3):
                m[:, i, i] += self.RIDGE

            ok = w.sum(axis=1) > 0
            if ok.any():
                sol = np.linalg.solve(m[ok], rhs[ok][:, :, None])[:, :, 0]
                out_gx = np.full(len(q), np.nan)
                out_gy = np.full(len(q), np.nan)
                out_gx[ok] = sol[:, 0]
                out_gy[ok] = sol[:, 1]
                gx[lo:hi] = out_gx
                gy[lo:hi] = out_gy
        return gx, gy


# --------------------------------------------------------------------------
# Step 4 — resample, grade, keep the steep parts.

def resample(points_m, step):
    """Points every `step` metres along a polyline, plus the final vertex."""
    seg = np.diff(points_m, axis=0)
    seg_len = np.hypot(seg[:, 0], seg[:, 1])
    total = seg_len.sum()
    if total < step:
        return None, None
    cum = np.concatenate([[0.0], np.cumsum(seg_len)])
    want = np.arange(0.0, total, step)
    want = np.concatenate([want, [total]])
    x = np.interp(want, cum, points_m[:, 0])
    y = np.interp(want, cum, points_m[:, 1])
    return np.column_stack([x, y]), want


def main():
    xy, z = load_elevation_samples()
    ways, kinds = load_roads()

    keep = [i for i, k in enumerate(kinds) if k in STROLLER]
    dropped = {}
    for k in kinds:
        if k not in STROLLER:
            dropped[k] = dropped.get(k, 0) + 1
    print(f"유모차가 다닐 수 있는 길 {len(keep):,}개 "
          f"(제외 {sum(dropped.values()):,}: "
          + ", ".join(f"{k} {v:,}" for k, v in sorted(dropped.items(), key=lambda x: -x[1]))
          + ")")
    ways = chain_ways([ways[i] for i in keep])
    print(f"이어붙인 뒤 {len(ways):,}개 길")

    to_5174 = Transformer.from_crs("EPSG:4326", "EPSG:5174", always_xy=True)
    to_wgs = Transformer.from_crs("EPSG:5174", "EPSG:4326", always_xy=True)

    # Everything below is batched across all roads at once. Per-way transforms
    # and per-way tree queries are the same work split into 150,000 pieces, and
    # the overhead of that dwarfs the work itself.
    print("좌표 변환 중…")
    lengths = np.fromiter((len(w) for w in ways), dtype=np.int64, count=len(ways))
    bounds = np.concatenate([[0], np.cumsum(lengths)])
    allpts = np.vstack(ways)
    mx, my = to_5174.transform(allpts[:, 0], allpts[:, 1])
    metres = np.column_stack([mx, my])

    print("도로 리샘플링 중…")
    sampled, alongs, owners = [], [], []
    for i in range(len(ways)):
        pts, along = resample(metres[bounds[i]:bounds[i + 1]], STEP_M)
        if pts is None:
            continue
        sampled.append(pts)
        alongs.append(along)
        owners.append(i)
    counts = np.fromiter((len(s) for s in sampled), dtype=np.int64, count=len(sampled))
    edges = np.concatenate([[0], np.cumsum(counts)])
    flat = np.vstack(sampled)
    print(f"  {len(owners):,}개 도로 → 경사를 볼 지점 {len(flat):,}곳")

    print("경사 계산 중…")
    gx, gy = Terrain(xy, z).gradient(flat)
    lon_all, lat_all = to_wgs.transform(flat[:, 0], flat[:, 1])

    runs = []           # (band, [(lon, lat), …])
    graded = 0
    for j in range(len(owners)):
        a, b = edges[j], edges[j + 1]
        gxr, gyr = gx[a:b], gy[a:b]
        if np.isnan(gxr).all():
            continue
        graded += 1

        # Which way the road runs at each step — a central difference, so a
        # corner is the average of what comes in and what goes out.
        p = sampled[j]
        nxt = np.clip(np.arange(len(p)) + 1, 0, len(p) - 1)
        prv = np.clip(np.arange(len(p)) - 1, 0, len(p) - 1)
        d = p[nxt] - p[prv]
        norm = np.hypot(d[:, 0], d[:, 1])
        with np.errstate(invalid="ignore", divide="ignore"):
            ux = np.where(norm > 0, d[:, 0] / norm, 0.0)
            uy = np.where(norm > 0, d[:, 1] / norm, 0.0)

        # The slope you actually push against: the ground's gradient projected
        # onto the road. A street contouring around a hill projects to nearly
        # nothing however steep the hillside above it is.
        grade = np.nan_to_num(np.abs(gxr * ux + gyr * uy) * 100.0, nan=0.0)

        # Each step inherits the grade at its start; merge neighbours that land
        # in the same band so the map draws one line per hill, not per 25 m.
        bands = np.where(grade >= STEEP_PERCENT,
                         np.digitize(grade, [15.0, 25.0]), -1)
        # Median of three: a single 25 m step that pops one band above or below
        # its neighbours is measurement wobble, not a change in the street, and
        # left alone it would split one climb into three lines.
        if len(bands) >= 3:
            mid = bands[1:-1]
            flip = (bands[:-2] == bands[2:]) & (mid != bands[:-2])
            mid[flip] = bands[:-2][flip]

        along = alongs[j]
        lon, lat = lon_all[a:b], lat_all[a:b]

        def emit(band, first, last):
            if band < 0 or last <= first:
                return
            if along[last] - along[first] < MIN_RUN_M:
                return
            runs.append((band, list(zip(lon[first:last + 1], lat[first:last + 1]))))

        start, cur = 0, -1
        for i in range(len(grade) - 1):
            band = int(bands[i])
            if band != cur:
                emit(cur, start, i)
                start, cur = i, band
        emit(cur, start, len(grade) - 1)

    write(runs)
    tally = [0, 0, 0]
    for band, _ in runs:
        tally[band] += 1
    print(f"\n경사를 얻은 도로 {graded:,}개 → 급경사 구간 {len(runs):,}개")
    print(f"  8–15%: {tally[0]:,}   15–25%: {tally[1]:,}   25%+: {tally[2]:,}")
    print(f"출력: {OUT_PATH} ({os.path.getsize(OUT_PATH):,} bytes)")


def write(runs):
    """SWSR: header, then per run — band, point count, first point absolute
    (1e-7°, int32), the rest as int16 deltas. Roads are resampled to 25 m so a
    delta never comes close to the ±0.0033° the int16 can hold."""
    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    with open(OUT_PATH, "wb") as f:
        f.write(MAGIC)
        f.write(struct.pack("<BI", VERSION, len(runs)))
        for band, pts in runs:
            f.write(struct.pack("<BH", band, len(pts)))
            plat = plon = None
            for lon, lat in pts:
                ilat = int(round(lat * 1e7))
                ilon = int(round(lon * 1e7))
                if plat is None:
                    f.write(struct.pack("<ii", ilat, ilon))
                else:
                    f.write(struct.pack("<hh",
                                        max(-32768, min(32767, ilat - plat)),
                                        max(-32768, min(32767, ilon - plon))))
                plat, plon = ilat, ilon


if __name__ == "__main__":
    main()
