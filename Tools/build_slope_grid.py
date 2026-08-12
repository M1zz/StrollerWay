#!/usr/bin/env python3
"""
Turn Seoul's 1/5,000 contour lines into a grid of "too steep for a stroller" cells.

Why contour density instead of a DEM: we have contours (open, no login) and not
the 1m DEM (국토정보플랫폼 login). Where contours crowd together, the ground is
steep — and that relationship is exact enough to be useful:

    tan(slope) ≈ (total contour length in a cell × contour interval) / cell area

This is the standard Wentworth average-slope estimate. With a 5 m interval it
resolves hills and steep streets well; it cannot see a curb, and is not meant to.

Input : data/seoul/seoul_contour.zip  (see data/seoul/README.md)
Output: StrollerWay/Resources/seoul_slope_grid.bin

Run:  python3 Tools/build_slope_grid.py
      (needs pyproj — EPSG:5174 → WGS84 is a datum change, not just a projection)
"""

import math
import os
import struct
import sys
import zipfile
from collections import defaultdict

try:
    from pyproj import Transformer
except ImportError:
    sys.exit("pyproj가 필요합니다:  pip install pyproj")

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIP_PATH = os.path.join(ROOT, "data", "seoul", "seoul_contour.zip")
OUT_PATH = os.path.join(ROOT, "StrollerWay", "Resources", "seoul_slope_grid.bin")

CONTOUR_INTERVAL_M = 5.0

# ~110 m cells, and the size is not a free choice: this estimate cannot resolve a
# slope below (contour interval / cell width). At 55 m cells that floor is 9%, so
# a single contour touching a cell would already clear an 8% threshold and half
# of Seoul would light up. At 110 m the floor is 4.5%, so 8% means roughly two
# contour crossings — genuinely steep ground rather than a quantisation artefact.
CELL_LAT = 0.0010
CELL_LON = 0.00125

# Matches GeoUtils.gradeIsSteep — 8% is where a stroller stops being a stroll.
STEEP_PERCENT = 8.0

# Origin of the grid. Fixed constants so the binary is reproducible and the app
# can map a cell index back to coordinates without a header lookup table.
ORIGIN_LAT = 37.40
ORIGIN_LON = 126.75

MAGIC = b"SWSG"          # StrollerWay Slope Grid
VERSION = 1


def read_polylines(shp_bytes):
    """Yield each PolyLine's parts as lists of (x, y) in the source CRS."""
    total = struct.unpack(">i", shp_bytes[24:28])[0] * 2
    pos = 100
    while pos < total:
        content_len = struct.unpack(">i", shp_bytes[pos + 4:pos + 8])[0] * 2
        rec = shp_bytes[pos + 8: pos + 8 + content_len]
        pos += 8 + content_len

        if struct.unpack("<i", rec[0:4])[0] != 3:      # 3 = PolyLine
            continue
        n_parts, n_points = struct.unpack("<ii", rec[36:44])
        parts = struct.unpack(f"<{n_parts}i", rec[44:44 + 4 * n_parts])
        pt_off = 44 + 4 * n_parts
        coords = struct.unpack(f"<{2 * n_points}d", rec[pt_off: pt_off + 16 * n_points])

        for i, start in enumerate(parts):
            end = parts[i + 1] if i + 1 < n_parts else n_points
            yield [(coords[2 * j], coords[2 * j + 1]) for j in range(start, end)]


def main():
    if not os.path.exists(ZIP_PATH):
        sys.exit(f"원본이 없습니다: {ZIP_PATH}\ndata/seoul/README.md 참고")

    # Filenames inside the archive are CP949; macOS unzip mangles them.
    with zipfile.ZipFile(ZIP_PATH) as z:
        shp_name = None
        for info in z.infolist():
            try:
                name = info.filename.encode("cp437").decode("cp949")
            except Exception:
                name = info.filename
            if name.endswith("N3L_F001.shp"):
                shp_name = info.filename
        if shp_name is None:
            sys.exit("등고선 shp(N3L_F001.shp)을 찾지 못했습니다.")
        print(f"읽는 중: {shp_name}")
        shp_bytes = z.read(shp_name)

    to_wgs84 = Transformer.from_crs("EPSG:5174", "EPSG:4326", always_xy=True)

    # Sum contour length per cell. Length is measured in the projected CRS,
    # where units are already metres; only the cell assignment needs WGS84.
    length_by_cell = defaultdict(float)
    lines = 0
    for part in read_polylines(shp_bytes):
        lines += 1
        for (x1, y1), (x2, y2) in zip(part, part[1:]):
            seg = math.hypot(x2 - x1, y2 - y1)
            if seg == 0:
                continue
            lon, lat = to_wgs84.transform((x1 + x2) / 2, (y1 + y2) / 2)
            row = int((lat - ORIGIN_LAT) / CELL_LAT)
            col = int((lon - ORIGIN_LON) / CELL_LON)
            if 0 <= row < 65535 and 0 <= col < 65535:
                length_by_cell[(row, col)] += seg
        if lines % 1000 == 0:
            print(f"  {lines}개 처리, 셀 {len(length_by_cell):,}개")

    # Cell area in m². Latitude spacing is constant; longitude shrinks with
    # latitude, so it is computed per row rather than assumed.
    m_per_deg_lat = 111_132.0
    cell_h = CELL_LAT * m_per_deg_lat

    steep = []
    for (row, col), length in length_by_cell.items():
        lat = ORIGIN_LAT + (row + 0.5) * CELL_LAT
        cell_w = CELL_LON * 111_320.0 * math.cos(math.radians(lat))
        area = cell_w * cell_h
        percent = (length * CONTOUR_INTERVAL_M / area) * 100.0
        if percent >= STEEP_PERCENT:
            steep.append((row, col, min(255, int(round(percent)))))

    steep.sort()
    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    with open(OUT_PATH, "wb") as f:
        f.write(MAGIC)
        f.write(struct.pack("<B", VERSION))
        f.write(struct.pack("<dddd", ORIGIN_LAT, ORIGIN_LON, CELL_LAT, CELL_LON))
        f.write(struct.pack("<I", len(steep)))
        for row, col, percent in steep:
            f.write(struct.pack("<HHB", row, col, percent))

    grades = [s[2] for s in steep]
    print(f"\n등고선 {lines:,}개 → 격자 {len(length_by_cell):,}칸")
    print(f"급경사({STEEP_PERCENT}% 이상) 셀: {len(steep):,}칸")
    if grades:
        print(f"경사 범위: {min(grades)}% ~ {max(grades)}%")
    print(f"출력: {OUT_PATH} ({os.path.getsize(OUT_PATH):,} bytes)")


if __name__ == "__main__":
    main()
