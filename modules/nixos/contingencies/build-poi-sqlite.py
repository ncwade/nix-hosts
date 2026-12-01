"""Build a read-only SQLite R-Tree POI database from osmium geojsonseq output.

Reads newline-delimited GeoJSON features on stdin (piped from
`osmium export --add-unique-id=type_id -f geojsonseq`) and populates
`pois` + `pois_rtree` matching apps/api/src/overpass.ts (`POI_SQLITE_SCHEMA`).
"""

import argparse
import json
import os
import sqlite3
import sys
from pathlib import Path
from typing import Any


def classify_kind(props: dict[str, Any]) -> str | None:
    amenity = str(props.get("amenity") or "").strip().lower()
    emergency = str(props.get("emergency") or "").strip().lower()
    social = str(props.get("social_facility") or "").strip().lower()

    if amenity == "fuel":
        return "fuel"
    if amenity in ("hospital", "clinic"):
        return "hospital"
    if amenity == "shelter" or emergency == "assembly_point" or social == "shelter":
        return "shelter"
    return None


def ring_centroid(ring: list[list[float]]) -> tuple[float, float] | None:
    if not ring:
        return None
    pts = ring[:-1] if len(ring) > 1 and ring[0] == ring[-1] else ring
    if not pts:
        return None
    lng = sum(float(p[0]) for p in pts) / len(pts)
    lat = sum(float(p[1]) for p in pts) / len(pts)
    return lat, lng


def geometry_centroid(geom: dict[str, Any] | None) -> tuple[float, float] | None:
    if not geom:
        return None
    gtype = geom.get("type")
    coords = geom.get("coordinates")
    if not coords:
        return None

    if gtype == "Point":
        return float(coords[1]), float(coords[0])
    if gtype == "MultiPoint":
        return ring_centroid(coords)
    if gtype == "LineString":
        return ring_centroid(coords)
    if gtype == "MultiLineString":
        return ring_centroid(coords[0]) if coords[0] else None
    if gtype == "Polygon":
        return ring_centroid(coords[0]) if coords[0] else None
    if gtype == "MultiPolygon":
        if coords[0] and coords[0][0]:
            return ring_centroid(coords[0][0])
        return None
    return None


def parse_osm_id(feature: dict[str, Any]) -> int | None:
    fid = feature.get("id")
    if isinstance(fid, int):
        return fid
    if isinstance(fid, str):
        # osmium --add-unique-id=type_id produces e.g. "n12345", "w67890", "r111"
        digits = fid[1:] if fid[:1] in ("n", "w", "r") else fid
        if digits.isdigit():
            return int(digits)
    return None


KEPT_TAGS = (
    "amenity",
    "emergency",
    "social_facility",
    "brand",
    "operator",
    "phone",
    "opening_hours",
    "addr:street",
    "addr:city",
    "addr:state",
    "addr:postcode",
)


def main() -> None:
    parser = argparse.ArgumentParser(description="Build Contingencies poi.sqlite from osmium geojsonseq")
    parser.add_argument("--output", required=True, help="Target sqlite path")
    args = parser.parse_args()

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_name(f".{out_path.name}.tmp.{os.getpid()}")
    if tmp_path.exists():
        tmp_path.unlink()

    con = sqlite3.connect(str(tmp_path))
    con.execute("PRAGMA journal_mode = OFF")
    con.execute("PRAGMA synchronous = OFF")
    con.execute("PRAGMA temp_store = MEMORY")
    con.executescript(
        """
        CREATE TABLE IF NOT EXISTS pois (
          id INTEGER PRIMARY KEY,
          osm_id INTEGER,
          kind TEXT NOT NULL,
          name TEXT NOT NULL,
          lat REAL NOT NULL,
          lng REAL NOT NULL,
          tags_json TEXT
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS pois_rtree USING rtree(
          id,
          min_lat, max_lat,
          min_lng, max_lng
        );
        """
    )

    counts = {"fuel": 0, "hospital": 0, "shelter": 0}
    pois_batch: list[tuple[int, int | None, str, str, float, float, str | None]] = []
    rtree_batch: list[tuple[int, float, float, float, float]] = []
    next_id = 1

    def flush() -> None:
        if not pois_batch:
            return
        con.executemany(
            "INSERT INTO pois (id, osm_id, kind, name, lat, lng, tags_json) VALUES (?, ?, ?, ?, ?, ?, ?)",
            pois_batch,
        )
        con.executemany(
            "INSERT INTO pois_rtree (id, min_lat, max_lat, min_lng, max_lng) VALUES (?, ?, ?, ?, ?)",
            rtree_batch,
        )
        pois_batch.clear()
        rtree_batch.clear()

    for raw_line in sys.stdin:
        line = raw_line.lstrip("\x1e").strip()
        if not line:
            continue
        feature = json.loads(line)
        props = feature.get("properties")
        if not isinstance(props, dict):
            continue
        kind = classify_kind(props)
        if not kind:
            continue
        coords = geometry_centroid(feature.get("geometry"))
        if not coords:
            continue
        lat, lng = coords
        if not (-90.0 <= lat <= 90.0 and -180.0 <= lng <= 180.0):
            continue

        name = (
            str(props.get("name") or "").strip()
            or str(props.get("operator") or "").strip()
            or str(props.get("brand") or "").strip()
            or kind.capitalize()
        )
        extra_tags = {k: props[k] for k in KEPT_TAGS if k in props and props[k] not in (None, "")}
        tags_json = json.dumps(extra_tags, separators=(",", ":")) if extra_tags else None
        osm_id = parse_osm_id(feature)

        pois_batch.append((next_id, osm_id, kind, name, lat, lng, tags_json))
        rtree_batch.append((next_id, lat, lat, lng, lng))
        counts[kind] += 1
        next_id += 1

        if len(pois_batch) >= 5000:
            flush()

    flush()
    con.execute("CREATE INDEX IF NOT EXISTS idx_pois_kind ON pois (kind)")
    con.commit()
    con.close()

    os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, out_path)
    print(json.dumps({"output": str(out_path), "total": sum(counts.values()), "counts": counts}))


if __name__ == "__main__":
    main()
