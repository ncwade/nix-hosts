{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.personal.contingencies;
  gcfg = cfg.geo;
  valhallaLibPath = lib.makeLibraryPath [ pkgs.libsodium ];

  photonJar = pkgs.fetchurl {
    url = "https://github.com/komoot/photon/releases/download/1.3.0/photon-1.3.0.jar";
    sha256 = "a89707c0045e4807b2a1180e132e68e108d998709f48b6c94b98a6e281f571a5";
  };

  planetilerJar = pkgs.fetchurl {
    url = "https://github.com/onthegomap/planetiler/releases/download/v0.10.2/planetiler.jar";
    sha256 = "f310bd0413e2e4512b27f4046d418664e8e1d3bf31603c2a70e23de06c167e4d";
  };

  geoBuild = pkgs.writeShellApplication {
    name = "contingencies-geo-build";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.gnutar
      pkgs.jdk21_headless
      pkgs.lbzip2
      pkgs.osmium-tool
      pkgs.pmtiles
      pkgs.python3
      pkgs.sqlite
      pkgs.systemd
      pkgs.util-linux
      pkgs.valhalla
    ];
    text = ''
      set -euo pipefail

      DATA_DIR=${lib.escapeShellArg gcfg.dataDir}
      VALHALLA_PORT=${toString gcfg.valhallaPort}
      POI_SCRIPT=${lib.escapeShellArg "${./build-poi-sqlite.py}"}
      PLANETILER_JAR=${lib.escapeShellArg "${planetilerJar}"}
      export LD_LIBRARY_PATH=${lib.escapeShellArg valhallaLibPath}"''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

      CONUS_BBOX="-125,24,-66,50"
      PHOTON_URL="https://download1.graphhopper.com/public/north-america/photon-db-north-america-1.0-latest.tar.bz2"
      OSM_FR_BASE="https://download.openstreetmap.fr/extracts/north-america"
      TERRARIUM_URL="https://download.mapterhorn.com/planet.pmtiles"
      TERRARIUM_MANIFEST_URL="https://download.mapterhorn.com/download_urls.json"
      TERRARIUM_MANIFEST_FALLBACK_URL="https://s3.us-west-2.amazonaws.com/us-west-2.opendata.source.coop/mapterhorn/mapterhorn/download_urls.json"
      GLYPHS_BASE="https://tiles.openfreemap.org/fonts/Noto%20Sans%20Regular"

      mkdir -p "$DATA_DIR/src" "$DATA_DIR/tmp" "$DATA_DIR/public/fonts/Noto Sans Regular" "$DATA_DIR/photon" "$DATA_DIR/valhalla"

      log() {
        printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
      }

      fetch_glyphs_into() {
        local dir="$1"
        local cfg_file="$2"
        mkdir -p "$dir"
        find "$dir" -maxdepth 1 -type f \( -name '.*.tmp.*' -o -empty \) -delete
        local existing
        existing=$(find "$dir" -maxdepth 1 -type f -name '*.pbf' | wc -l)
        if [ "$existing" -eq 256 ]; then
          chmod -R a+rX "$dir"
          log "Glyphs already present ($existing files), skipping"
          return 0
        fi
        log "Fetching missing Noto Sans Regular glyph PBF ranges into $dir ($existing/256 present)"
        python3 - "$dir" "$GLYPHS_BASE" "$cfg_file" <<'PY'
import sys
from pathlib import Path

out_dir = Path(sys.argv[1])
base_url = sys.argv[2].rstrip("/")
cfg_path = Path(sys.argv[3])

lines = []
for start in range(0, 65536, 256):
    name = f"{start}-{start + 255}.pbf"
    target = out_dir / name
    if target.exists() and target.stat().st_size > 0:
        continue
    lines.append(f'url = "{base_url}/{name}"')
    lines.append(f'output = "{target}"')

cfg_path.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
PY
        if [ -s "$cfg_file" ]; then
          curl --http2 --fail --silent --show-error --location \
            --retry 6 --retry-delay 2 --retry-all-errors \
            --parallel --parallel-max 2 \
            -A "contingencies-geo-build/1.0" \
            --config "$cfg_file"
        fi
        rm -f "$cfg_file"
        find "$dir" -maxdepth 1 -type f -empty -delete
        local count
        count=$(find "$dir" -maxdepth 1 -type f -name '*.pbf' | wc -l)
        if [ "$count" -ne 256 ]; then
          log "ERROR: expected 256 glyph files in $dir, found $count"
          return 1
        fi
        chmod -R a+rX "$dir"
        log "Glyphs complete: $count files"
      }

      run_glyphs() {
        fetch_glyphs_into "$DATA_DIR/public/fonts/Noto Sans Regular" "$DATA_DIR/tmp/glyphs.curl"
        chmod -R a+rX "$DATA_DIR/public/fonts"
      }

      build_dem_into() {
        local tmp="$1"
        log "Extracting CONUS Terrarium DEM (z0-12, bbox=$CONUS_BBOX) from Mapterhorn"
        rm -f "$tmp"
        nice -n 10 ionice -c 3 pmtiles extract \
          --bbox="$CONUS_BBOX" \
          --maxzoom=12 \
          "$TERRARIUM_URL" \
          "$tmp"
        if [ ! -s "$tmp" ] || ! pmtiles show "$tmp" 2>/dev/null | grep -q '^max zoom: 12$'; then
          rm -f "$tmp"
          log "ERROR: Terrarium DEM candidate failed validation ($tmp)"
          return 1
        fi
        chmod 0644 "$tmp"
      }

      run_dem() {
        local out="$DATA_DIR/public/us-terrarium.pmtiles"
        local tmp="$DATA_DIR/public/us-terrarium.tmp.pmtiles"
        if [ -s "$out" ] && pmtiles show "$out" 2>/dev/null | grep -q '^max zoom: 12$'; then
          log "Terrarium DEM (z0-12) already present ($out), skipping"
          return 0
        fi
        build_dem_into "$tmp"
        mv -f "$tmp" "$out"
        pmtiles show "$out"
      }

      aoi_dem_usage() {
        echo "Usage: contingencies-geo-build aoi-dem --bbox minLng,minLat,maxLng,maxLat [--maxzoom 14] [--output <path>]" >&2
      }

      AOI_DEM_WORK=""
      AOI_DEM_STAGE=""

      cleanup_aoi_dem_tmp() {
        if [ -n "$AOI_DEM_WORK" ]; then
          rm -rf "$AOI_DEM_WORK"
        fi
        if [ -n "$AOI_DEM_STAGE" ]; then
          rm -f "$AOI_DEM_STAGE"
        fi
      }

      run_aoi_dem() {
        local bbox=""
        local maxzoom="14"
        local out=""

        while [ "$#" -gt 0 ]; do
          case "$1" in
            --bbox)
              [ "$#" -ge 2 ] || { aoi_dem_usage; return 2; }
              bbox="$2"
              shift 2
              ;;
            --bbox=*)
              bbox="''${1#--bbox=}"
              shift
              ;;
            --maxzoom)
              [ "$#" -ge 2 ] || { aoi_dem_usage; return 2; }
              maxzoom="$2"
              shift 2
              ;;
            --maxzoom=*)
              maxzoom="''${1#--maxzoom=}"
              shift
              ;;
            --output)
              [ "$#" -ge 2 ] || { aoi_dem_usage; return 2; }
              out="$2"
              shift 2
              ;;
            --output=*)
              out="''${1#--output=}"
              shift
              ;;
            -h|--help)
              aoi_dem_usage
              return 0
              ;;
            *)
              log "ERROR: unknown aoi-dem option: $1"
              aoi_dem_usage
              return 2
              ;;
          esac
        done

        if [ -z "$bbox" ]; then
          log "ERROR: aoi-dem requires --bbox minLng,minLat,maxLng,maxLat"
          aoi_dem_usage
          return 2
        fi

        if ! [[ "$maxzoom" =~ ^[0-9]+$ ]] || [ "$maxzoom" -lt 0 ] || [ "$maxzoom" -gt 17 ]; then
          log "ERROR: --maxzoom must be an integer between 0 and 17 (got '$maxzoom')"
          return 2
        fi

        local bbox_meta
        if ! bbox_meta=$(python3 - "$bbox" <<'PY'
import re
import sys

parts = [p.strip() for p in sys.argv[1].split(",")]
if len(parts) != 4:
    raise SystemExit("bbox must have 4 comma-separated numbers")
try:
    min_lng, min_lat, max_lng, max_lat = (float(p) for p in parts)
except ValueError as exc:
    raise SystemExit("bbox values must be numeric") from exc

if not (-180.0 <= min_lng < max_lng <= 180.0):
    raise SystemExit("bbox longitude must satisfy -180 <= minLng < maxLng <= 180")
if not (-85.051129 <= min_lat < max_lat <= 85.051129):
    raise SystemExit("bbox latitude must satisfy -85.051129 <= minLat < maxLat <= 85.051129")

inside_conus = (-125.0 <= min_lng and max_lng <= -66.0 and 24.0 <= min_lat and max_lat <= 50.0)
slug = "_".join(re.sub(r"[^0-9A-Za-z._-]", "", f"{v:.4f}") for v in (min_lng, min_lat, max_lng, max_lat))
print(f"{min_lng},{min_lat},{max_lng},{max_lat}\t{1 if inside_conus else 0}\t{slug}")
PY
        ); then
          log "ERROR: invalid --bbox '$bbox' (expected minLng,minLat,maxLng,maxLat)"
          return 2
        fi

        local norm_bbox inside_conus bbox_slug
        IFS=$'\t' read -r norm_bbox inside_conus bbox_slug <<< "$bbox_meta"

        if [ -z "$out" ]; then
          out="$DATA_DIR/public/aoi-dem-''${bbox_slug}-z''${maxzoom}.pmtiles"
        fi

        local out_dir
        out_dir=$(dirname "$out")
        mkdir -p "$out_dir"

        local work="$DATA_DIR/tmp/aoi-dem.$$"
        local stage_out="''${out}.tmp.$$"
        rm -rf "$work" "$stage_out"
        mkdir -p "$work"
        AOI_DEM_WORK="$work"
        AOI_DEM_STAGE="$stage_out"
        trap cleanup_aoi_dem_tmp EXIT

        local base_maxzoom="$maxzoom"
        if [ "$base_maxzoom" -gt 12 ]; then
          base_maxzoom=12
        fi

        local local_dem="$DATA_DIR/public/us-terrarium.pmtiles"
        local base_src="$TERRARIUM_URL"
        if [ "$inside_conus" -eq 1 ] && [ -s "$local_dem" ] && pmtiles show "$local_dem" 2>/dev/null | grep -q '^max zoom: 12$'; then
          base_src="$local_dem"
        fi

        local base_pmtiles="$work/base.pmtiles"
        log "Extracting AOI base DEM (z0-$base_maxzoom, bbox=$norm_bbox) from $base_src"
        nice -n 10 ionice -c 3 pmtiles extract \
          --bbox="$norm_bbox" \
          --maxzoom="$base_maxzoom" \
          "$base_src" \
          "$base_pmtiles"

        if [ ! -s "$base_pmtiles" ] || ! pmtiles verify "$base_pmtiles" >/dev/null 2>&1; then
          log "ERROR: AOI base DEM extraction failed verification"
          return 1
        fi

        local -a merge_inputs=("$base_pmtiles")

        if [ "$maxzoom" -ge 13 ]; then
          local manifest="$work/download_urls.json"
          log "Fetching Mapterhorn regional z13+ archive index"
          if ! curl --retry 4 --retry-delay 2 -fsSL -o "$manifest" "$TERRARIUM_MANIFEST_URL"; then
            log "Primary Mapterhorn manifest failed, trying Source Cooperative fallback"
            curl --retry 4 --retry-delay 2 -fsSL -o "$manifest" "$TERRARIUM_MANIFEST_FALLBACK_URL"
          fi

          local regions_list="$work/regions.tsv"
          python3 - "$manifest" "$norm_bbox" <<'PY' > "$regions_list"
import json
import sys

manifest_path = sys.argv[1]
min_lng, min_lat, max_lng, max_lat = (float(x) for x in sys.argv[2].split(","))

with open(manifest_path, encoding="utf-8") as fh:
    data = json.load(fh)

for item in data.get("items", []):
    name = item.get("name", "")
    if not name.startswith("6-") or not name.endswith(".pmtiles"):
        continue
    if int(item.get("size", 0)) <= 1024 or int(item.get("max_zoom", 0)) < 13:
        continue
    if (
        float(item["max_lon"]) > min_lng
        and float(item["min_lon"]) < max_lng
        and float(item["max_lat"]) > min_lat
        and float(item["min_lat"]) < max_lat
    ):
        print(f"{name}\t{item['url']}\t{int(item['max_zoom'])}")
PY

          if [ ! -s "$regions_list" ]; then
            log "No Mapterhorn z13+ regional archives intersect bbox=$norm_bbox; output will use z0-$base_maxzoom"
          else
            local idx=0
            local reg_name reg_url reg_maxzoom
            while IFS=$'\t' read -r reg_name reg_url reg_maxzoom; do
              idx=$((idx + 1))
              local part_maxzoom="$maxzoom"
              if [ "$reg_maxzoom" -lt "$part_maxzoom" ]; then
                part_maxzoom="$reg_maxzoom"
              fi
              local part_file="$work/region-''${idx}.pmtiles"
              log "Extracting z13-$part_maxzoom from $reg_name ($reg_url)"
              if nice -n 10 ionice -c 3 pmtiles extract \
                --bbox="$norm_bbox" \
                --minzoom=13 \
                --maxzoom="$part_maxzoom" \
                "$reg_url" \
                "$part_file"; then
                local tile_count
                tile_count=$(pmtiles show "$part_file" 2>/dev/null | awk -F': ' '/^addressed tiles count:/ {print $2}')
                if [ -s "$part_file" ] && [ -n "$tile_count" ] && [ "$tile_count" -gt 0 ]; then
                  merge_inputs+=("$part_file")
                else
                  log "Skipping $reg_name (0 tiles inside AOI)"
                  rm -f "$part_file"
                fi
              else
                log "WARN: failed to extract $reg_name, continuing"
                rm -f "$part_file"
              fi
            done < "$regions_list"
          fi
        fi

        if [ "''${#merge_inputs[@]}" -eq 1 ]; then
          cp -f "$base_pmtiles" "$stage_out"
        else
          log "Merging ''${#merge_inputs[@]} Terrarium DEM archives into $out"
          nice -n 10 ionice -c 3 pmtiles merge "''${merge_inputs[@]}" "$stage_out"
        fi

        if [ ! -s "$stage_out" ] || ! pmtiles verify "$stage_out" >/dev/null 2>&1; then
          log "ERROR: AOI DEM candidate failed pmtiles verify ($stage_out)"
          return 1
        fi

        chmod 0644 "$stage_out"
        mv -f "$stage_out" "$out"
        rm -rf "$work"
        AOI_DEM_WORK=""
        AOI_DEM_STAGE=""
        trap - EXIT
        log "AOI DEM written to $out"
        pmtiles show "$out"
      }

      fetch_photon_archive() {
        local archive="$1"
        local md5file="$2"
        log "Fetching Photon North America 1.0 archive (resumable)"
        curl --retry 6 --retry-delay 5 --retry-all-errors -fL -C - -o "$archive" "$PHOTON_URL" || true
        curl --retry 6 --retry-delay 2 -fsSL -o "$md5file" "$PHOTON_URL.md5"
        local expected
        expected=$(awk '{print $1}' "$md5file")
        if [ -z "$expected" ]; then
          log "ERROR: empty Photon md5 file ($md5file)"
          return 1
        fi
        echo "$expected  $archive" | md5sum -c -
      }

      run_photon() {
        local archive="$DATA_DIR/src/photon-db-north-america-1.0-latest.tar.bz2"
        local md5file="$archive.md5"
        if [ -d "$DATA_DIR/photon/photon_data" ] && [ -n "$(find "$DATA_DIR/photon/photon_data" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
          log "Photon index already present, ensuring contingencies-photon.service is active"
          chown -R contingencies-geo:contingencies-geo "$DATA_DIR/photon"
          systemctl start contingencies-photon.service
          return 0
        fi
        fetch_photon_archive "$archive" "$md5file"
        log "Stopping contingencies-photon before unpacking"
        systemctl stop contingencies-photon.service || true
        rm -rf "$DATA_DIR/photon/photon_data"
        log "Unpacking Photon archive (parallel lbzip2)"
        nice -n 10 ionice -c 3 tar --use-compress-program=lbzip2 -xf "$archive" -C "$DATA_DIR/photon"
        chown -R contingencies-geo:contingencies-geo "$DATA_DIR/photon"
        rm -f "$archive" "$md5file"
        log "Starting contingencies-photon.service"
        systemctl start contingencies-photon.service
      }

      fetch_region_pbf_to() {
        local region="$1"
        local dest="$2"
        local url="$OSM_FR_BASE/''${region}-latest.osm.pbf"
        local expected_size
        expected_size=$(curl --retry 4 --retry-delay 2 -fsSIL "$url" | awk '/^[Cc]ontent-[Ll]ength:/ {len=$2} END {gsub(/\r/, "", len); print len}')
        if [ -z "$expected_size" ]; then
          log "ERROR: failed to read Content-Length for $url"
          return 1
        fi
        local local_size=0
        if [ -f "$dest" ]; then
          local_size=$(stat -c %s "$dest")
        fi
        if [ "$local_size" -lt "$expected_size" ]; then
          log "Downloading $region ($local_size / $expected_size bytes)"
          curl --retry 6 --retry-delay 5 --retry-all-errors -fL -C - -o "$dest" "$url" || true
          local_size=$(stat -c %s "$dest")
        fi
        if [ "$local_size" -ne "$expected_size" ]; then
          log "ERROR: $region size mismatch ($local_size != $expected_size)"
          return 1
        fi
        osmium fileinfo "$dest" >/dev/null
        log "Verified $region ($local_size bytes)"
      }

      fetch_region_pbf() {
        local region="$1"
        fetch_region_pbf_to "$region" "$DATA_DIR/src/''${region}-latest.osm.pbf"
      }

      merge_dedup_pbfs() {
        local out_pbf="$1"
        shift
        local merged_pbf="''${out_pbf}.merged.osm.pbf"
        local tmp_pbf="''${out_pbf}.tmp.osm.pbf"
        log "Merging & deduplicating CONUS regional PBFs into $out_pbf"
        rm -f "$merged_pbf" "$tmp_pbf"
        nice -n 10 ionice -c 3 osmium merge --with-history --overwrite \
          -o "$merged_pbf" \
          "$@"
        nice -n 10 ionice -c 3 osmium time-filter --overwrite \
          --output-header="generator=contingencies-dedup" \
          "$merged_pbf" 2099-01-01T00:00:00Z \
          -o "$tmp_pbf"
        rm -f "$merged_pbf"
        if [ ! -s "$tmp_pbf" ] || ! osmium fileinfo "$tmp_pbf" >/dev/null; then
          rm -f "$tmp_pbf"
          log "ERROR: merged & deduplicated PBF failed validation ($tmp_pbf)"
          return 1
        fi
        mv -f "$tmp_pbf" "$out_pbf"
        log "Merged & deduplicated CONUS PBF ready: $(stat -c %s "$out_pbf") bytes"
      }

      run_fetch() {
        local pbf="$DATA_DIR/src/us-latest.osm.pbf"
        if [ -s "$pbf" ] && [ "$(stat -c %s "$pbf")" -gt 10000000000 ] && osmium fileinfo "$pbf" >/dev/null 2>&1; then
          local gen
          gen=$(osmium fileinfo -g header.option.generator "$pbf" 2>/dev/null || true)
          if [ "$gen" = "contingencies-dedup" ]; then
            log "Merged $pbf already verified & deduplicated, skipping download"
            return 0
          fi
          local dedup_pbf="$DATA_DIR/src/us-latest.dedup.osm.pbf"
          log "Deduplicating regional seam versions in $pbf"
          rm -f "$dedup_pbf"
          nice -n 10 ionice -c 3 osmium time-filter --overwrite \
            --output-header="generator=contingencies-dedup" \
            "$pbf" 2099-01-01T00:00:00Z \
            -o "$dedup_pbf"
          osmium fileinfo "$dedup_pbf" >/dev/null
          mv "$dedup_pbf" "$pbf"
          log "Deduplicated CONUS PBF ready: $(stat -c %s "$pbf") bytes"
          return 0
        fi
        log "Fetching CONUS regional extracts from openstreetmap.fr (2 concurrent streams)"
        local rc=0
        fetch_region_pbf us-midwest &
        local pid_a=$!
        fetch_region_pbf us-northeast &
        local pid_b=$!
        wait "$pid_a" || rc=$?
        wait "$pid_b" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"

        fetch_region_pbf us-south &
        local pid_c=$!
        fetch_region_pbf us-west &
        local pid_d=$!
        wait "$pid_c" || rc=$?
        wait "$pid_d" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"

        merge_dedup_pbfs "$pbf" \
          "$DATA_DIR/src/us-midwest-latest.osm.pbf" \
          "$DATA_DIR/src/us-northeast-latest.osm.pbf" \
          "$DATA_DIR/src/us-south-latest.osm.pbf" \
          "$DATA_DIR/src/us-west-latest.osm.pbf"
        rm -f \
          "$DATA_DIR/src/us-midwest-latest.osm.pbf" \
          "$DATA_DIR/src/us-northeast-latest.osm.pbf" \
          "$DATA_DIR/src/us-south-latest.osm.pbf" \
          "$DATA_DIR/src/us-west-latest.osm.pbf"
      }

      build_poi_into() {
        local pbf="$1"
        local filtered="$2"
        local out="$3"
        log "Filtering US shelter/hospital/clinic/fuel POIs with osmium"
        nice -n 10 ionice -c 3 osmium tags-filter "$pbf" \
          nwr/amenity=shelter,hospital,clinic,fuel \
          nwr/emergency=assembly_point \
          nwr/social_facility=shelter \
          -o "$filtered" --overwrite
        log "Building $out"
        nice -n 10 ionice -c 3 osmium export --add-unique-id=type_id -f geojsonseq "$filtered" \
          | nice -n 10 python3 "$POI_SCRIPT" --output "$out"
        rm -f "$filtered"
        local poi_rows rtree_rows
        poi_rows=$(sqlite3 -readonly "$out" "SELECT COUNT(*) FROM pois;" 2>/dev/null || echo 0)
        rtree_rows=$(sqlite3 -readonly "$out" "SELECT COUNT(*) FROM pois_rtree;" 2>/dev/null || echo 0)
        if [ ! -s "$out" ] || [ "$poi_rows" -le 0 ] || [ "$rtree_rows" -ne "$poi_rows" ]; then
          rm -f "$out"
          log "ERROR: POI SQLite validation failed ($out: pois=$poi_rows, rtree=$rtree_rows)"
          return 1
        fi
        chmod 0644 "$out"
        sqlite3 -readonly "$out" "SELECT kind, COUNT(*) FROM pois GROUP BY kind;"
      }

      run_poi() {
        local pbf="$DATA_DIR/src/us-latest.osm.pbf"
        local filtered="$DATA_DIR/tmp/us-pois.osm.pbf"
        local out="$DATA_DIR/poi.sqlite"
        if [ -s "$out" ]; then
          local existing_rows
          existing_rows=$(sqlite3 -readonly "$out" "SELECT COUNT(*) FROM pois;" 2>/dev/null || echo 0)
          if [ "$existing_rows" -gt 0 ]; then
            log "POI SQLite already present ($existing_rows rows), skipping"
            return 0
          fi
        fi
        run_fetch
        build_poi_into "$pbf" "$filtered" "$out"
      }

      build_pmtiles_into() {
        local pbf="$1"
        local tmp="$2"
        local sources="$3"
        local workdir="$4"
        mkdir -p "$sources" "$workdir"
        rm -f "$tmp"
        log "Building Full-US vector PMTiles via Planetiler (-Xmx8g, sparsearray, mmap, 8 threads)"
        nice -n 10 ionice -c 3 java -Xmx8g -jar "$PLANETILER_JAR" \
          --osm-path="$pbf" \
          --output="$tmp" \
          --download \
          --download-dir="$sources" \
          --tmpdir="$workdir" \
          --storage=mmap \
          --nodemap-type=sparsearray \
          --threads=8 \
          --force
        rm -rf "$workdir"
        if [ ! -s "$tmp" ] || ! pmtiles show "$tmp" >/dev/null 2>&1; then
          rm -f "$tmp"
          log "ERROR: vector PMTiles candidate failed validation ($tmp)"
          return 1
        fi
        chmod 0644 "$tmp"
      }

      run_pmtiles() {
        local pbf="$DATA_DIR/src/us-latest.osm.pbf"
        local out="$DATA_DIR/public/us.pmtiles"
        local tmp="$DATA_DIR/public/us.tmp.pmtiles"
        local sources="$DATA_DIR/tmp/planetiler-sources"
        local workdir="$DATA_DIR/tmp/planetiler-tmp"
        if [ -s "$out" ] && pmtiles show "$out" >/dev/null 2>&1; then
          log "Vector PMTiles already present ($out), skipping"
          return 0
        fi
        run_fetch
        build_pmtiles_into "$pbf" "$tmp" "$sources" "$workdir"
        mv -f "$tmp" "$out"
        pmtiles show "$out"
      }

      write_valhalla_config() {
        local tile_dir="$1"
        local cfg_json="$2"
        mkdir -p "$tile_dir" "$DATA_DIR/valhalla/elevation"
        log "Writing $cfg_json (tile_dir=$tile_dir)"
        valhalla_build_config \
          --mjolnir-tile-dir "$tile_dir" \
          --mjolnir-concurrency 4 \
          --mjolnir-max-cache-size 1073741824 \
          --additional-data-elevation "$DATA_DIR/valhalla/elevation" \
          --httpd-service-listen "tcp://127.0.0.1:$VALHALLA_PORT" \
          > "$cfg_json"
        if [ ! -s "$cfg_json" ]; then
          log "ERROR: generated empty Valhalla config ($cfg_json)"
          return 1
        fi
      }

      ensure_valhalla_config() {
        write_valhalla_config "$DATA_DIR/valhalla/tiles" "$DATA_DIR/valhalla/valhalla.json"
      }

      ensure_valhalla_dem_with_cfg() {
        local cfg_json="$1"
        mkdir -p "$DATA_DIR/valhalla/elevation"
        local existing_hgt
        existing_hgt=$(find "$DATA_DIR/valhalla/elevation" -name '*.hgt*' | wc -l)
        if [ "$existing_hgt" -ge 500 ]; then
          log "Valhalla elevation tiles already present ($existing_hgt), skipping download"
          return 0
        fi
        log "Downloading CONUS Skadi DEM tiles for Valhalla /height"
        nice -n 10 ionice -c 3 valhalla_build_elevation \
          -c "$cfg_json" \
          -b "$CONUS_BBOX" \
          -p 4
        local count
        count=$(find "$DATA_DIR/valhalla/elevation" -name '*.hgt*' | wc -l)
        if [ "$count" -eq 0 ]; then
          log "ERROR: no Skadi .hgt files downloaded into $DATA_DIR/valhalla/elevation"
          return 1
        fi
        log "Valhalla elevation tiles present: $count"
      }

      run_valhalla_dem() {
        ensure_valhalla_config
        ensure_valhalla_dem_with_cfg "$DATA_DIR/valhalla/valhalla.json"
      }

      run_valhalla() {
        local pbf="$DATA_DIR/src/us-latest.osm.pbf"
        if [ -s "$DATA_DIR/valhalla/valhalla.json" ] && [ -n "$(find "$DATA_DIR/valhalla/tiles" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
          log "Valhalla tiles already present, ensuring contingencies-valhalla.service is active"
          chmod -R a+rX "$DATA_DIR/valhalla"
          systemctl start contingencies-valhalla.service
          return 0
        fi
        run_fetch
        ensure_valhalla_config
        local cfg_json="$DATA_DIR/valhalla/valhalla.json"
        log "Stopping contingencies-valhalla before building routing tiles"
        systemctl stop contingencies-valhalla.service || true
        rm -rf "$DATA_DIR/valhalla/tiles"
        mkdir -p "$DATA_DIR/valhalla/tiles"
        log "Building Full-US Valhalla routing tiles (-j 4)"
        nice -n 10 ionice -c 3 valhalla_build_tiles -c "$cfg_json" -j 4 "$pbf"
        chmod -R a+rX "$DATA_DIR/valhalla"
        log "Starting contingencies-valhalla.service"
        systemctl start contingencies-valhalla.service
      }

      swap_dir_safely() {
        local tmp_dir="$1"
        local live_dir="$2"
        local old_dir="''${live_dir}.old"
        if [ ! -d "$tmp_dir" ]; then
          log "ERROR: candidate directory missing ($tmp_dir)"
          return 1
        fi
        rm -rf "$old_dir"
        if [ -e "$live_dir" ]; then
          mv "$live_dir" "$old_dir"
        fi
        if ! mv "$tmp_dir" "$live_dir"; then
          log "ERROR: failed to swap $tmp_dir -> $live_dir, rolling back"
          if [ -e "$old_dir" ] && [ ! -e "$live_dir" ]; then
            mv "$old_dir" "$live_dir" || true
          fi
          return 1
        fi
        rm -rf "$old_dir"
      }

      REFRESH_DIR="$DATA_DIR/tmp/refresh"
      REFRESH_POI_TMP="$DATA_DIR/poi.tmp.sqlite"
      REFRESH_PMTILES_TMP="$DATA_DIR/public/us.tmp.pmtiles"
      REFRESH_VALHALLA_TILES_TMP="$DATA_DIR/valhalla/tiles.tmp"
      REFRESH_VALHALLA_CFG_TMP="$DATA_DIR/valhalla/valhalla.tmp.json"
      REFRESH_VALHALLA_CFG_NEW="$DATA_DIR/valhalla/valhalla.new.json"
      REFRESH_PHOTON_UNPACK_TMP="$DATA_DIR/photon/.tmp-unpack"
      REFRESH_DEM_TMP="$DATA_DIR/public/us-terrarium.tmp.pmtiles"
      REFRESH_GLYPHS_TMP="$DATA_DIR/public/fonts/.Noto Sans Regular.tmp"

      cleanup_refresh_tmp() {
        rm -rf \
          "$REFRESH_DIR" \
          "$REFRESH_POI_TMP" \
          "$DATA_DIR/.poi.tmp.sqlite.tmp."* \
          "$REFRESH_PMTILES_TMP" \
          "$REFRESH_VALHALLA_TILES_TMP" \
          "$REFRESH_VALHALLA_CFG_TMP" \
          "$REFRESH_VALHALLA_CFG_NEW" \
          "$REFRESH_PHOTON_UNPACK_TMP" \
          "$REFRESH_DEM_TMP" \
          "$REFRESH_GLYPHS_TMP"
      }

      run_refresh() {
        local include_all="''${1:-false}"
        local src_dir="$REFRESH_DIR/src"
        local pbf_tmp="$REFRESH_DIR/us-latest.tmp.osm.pbf"
        local poi_filtered="$REFRESH_DIR/us-pois.osm.pbf"
        local planetiler_sources="$DATA_DIR/tmp/planetiler-sources"
        local planetiler_work="$REFRESH_DIR/planetiler-tmp"
        local photon_archive="$REFRESH_DIR/photon-db-north-america-1.0-latest.tar.bz2"
        local photon_md5="$photon_archive.md5"
        local glyphs_cfg="$REFRESH_DIR/glyphs.curl"

        exec 9>"$DATA_DIR/.geo-build.lock"
        if ! flock -n 9; then
          log "ERROR: another contingencies-geo-build process holds $DATA_DIR/.geo-build.lock"
          return 1
        fi

        trap cleanup_refresh_tmp EXIT
        cleanup_refresh_tmp
        mkdir -p "$src_dir" "$REFRESH_PHOTON_UNPACK_TMP"

        local rc=0
        log "Starting staged geo dataset refresh (include_all=$include_all)"
        fetch_region_pbf_to us-midwest "$src_dir/us-midwest-latest.osm.pbf.tmp" &
        local pid_a=$!
        fetch_region_pbf_to us-northeast "$src_dir/us-northeast-latest.osm.pbf.tmp" &
        local pid_b=$!
        wait "$pid_a" || rc=$?
        wait "$pid_b" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"

        fetch_region_pbf_to us-south "$src_dir/us-south-latest.osm.pbf.tmp" &
        local pid_c=$!
        fetch_region_pbf_to us-west "$src_dir/us-west-latest.osm.pbf.tmp" &
        local pid_d=$!
        wait "$pid_c" || rc=$?
        wait "$pid_d" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"

        merge_dedup_pbfs "$pbf_tmp" \
          "$src_dir/us-midwest-latest.osm.pbf.tmp" \
          "$src_dir/us-northeast-latest.osm.pbf.tmp" \
          "$src_dir/us-south-latest.osm.pbf.tmp" \
          "$src_dir/us-west-latest.osm.pbf.tmp"
        rm -f "$src_dir"/*-latest.osm.pbf.tmp

        build_poi_into "$pbf_tmp" "$poi_filtered" "$REFRESH_POI_TMP"
        build_pmtiles_into "$pbf_tmp" "$REFRESH_PMTILES_TMP" "$planetiler_sources" "$planetiler_work"

        rm -rf "$REFRESH_VALHALLA_TILES_TMP"
        write_valhalla_config "$REFRESH_VALHALLA_TILES_TMP" "$REFRESH_VALHALLA_CFG_TMP"
        ensure_valhalla_dem_with_cfg "$REFRESH_VALHALLA_CFG_TMP"
        log "Building candidate Full-US Valhalla routing tiles into $REFRESH_VALHALLA_TILES_TMP (-j 4)"
        nice -n 10 ionice -c 3 valhalla_build_tiles -c "$REFRESH_VALHALLA_CFG_TMP" -j 4 "$pbf_tmp"
        if [ -z "$(find "$REFRESH_VALHALLA_TILES_TMP" -type f -name '*.gph' -print -quit 2>/dev/null)" ]; then
          log "ERROR: Valhalla candidate build produced no .gph tiles in $REFRESH_VALHALLA_TILES_TMP"
          return 1
        fi
        write_valhalla_config "$DATA_DIR/valhalla/tiles" "$REFRESH_VALHALLA_CFG_NEW"
        rm -f "$REFRESH_VALHALLA_CFG_TMP"
        chmod -R a+rX "$REFRESH_VALHALLA_TILES_TMP" "$REFRESH_VALHALLA_CFG_NEW"

        rm -f "$pbf_tmp"

        fetch_photon_archive "$photon_archive" "$photon_md5"
        log "Unpacking candidate Photon archive into $REFRESH_PHOTON_UNPACK_TMP (parallel lbzip2)"
        nice -n 10 ionice -c 3 tar --use-compress-program=lbzip2 -xf "$photon_archive" -C "$REFRESH_PHOTON_UNPACK_TMP"
        rm -f "$photon_archive" "$photon_md5"
        if [ ! -d "$REFRESH_PHOTON_UNPACK_TMP/photon_data" ] || [ -z "$(find "$REFRESH_PHOTON_UNPACK_TMP/photon_data" -mindepth 1 -type f -print -quit 2>/dev/null)" ]; then
          log "ERROR: Photon candidate unpack missing non-empty photon_data in $REFRESH_PHOTON_UNPACK_TMP"
          return 1
        fi
        chown -R contingencies-geo:contingencies-geo "$REFRESH_PHOTON_UNPACK_TMP/photon_data"

        if [ "$include_all" = "true" ]; then
          build_dem_into "$REFRESH_DEM_TMP"
          fetch_glyphs_into "$REFRESH_GLYPHS_TMP" "$glyphs_cfg"
        else
          log "Skipping us-terrarium.pmtiles and Noto glyphs during refresh (pass --all to include)"
        fi

        log "All candidate geo datasets built and validated; swapping onto live paths"
        mv -f "$REFRESH_POI_TMP" "$DATA_DIR/poi.sqlite"
        mv -f "$REFRESH_PMTILES_TMP" "$DATA_DIR/public/us.pmtiles"
        pmtiles show "$DATA_DIR/public/us.pmtiles"

        if [ "$include_all" = "true" ]; then
          mv -f "$REFRESH_DEM_TMP" "$DATA_DIR/public/us-terrarium.pmtiles"
          pmtiles show "$DATA_DIR/public/us-terrarium.pmtiles"
          swap_dir_safely "$REFRESH_GLYPHS_TMP" "$DATA_DIR/public/fonts/Noto Sans Regular"
          chmod -R a+rX "$DATA_DIR/public/fonts"
        fi

        log "Swapping Valhalla routing tiles and restarting contingencies-valhalla.service"
        systemctl stop contingencies-valhalla.service || true
        swap_dir_safely "$REFRESH_VALHALLA_TILES_TMP" "$DATA_DIR/valhalla/tiles"
        mv -f "$REFRESH_VALHALLA_CFG_NEW" "$DATA_DIR/valhalla/valhalla.json"
        chmod -R a+rX "$DATA_DIR/valhalla"
        systemctl restart contingencies-valhalla.service

        log "Swapping Photon geocoding index and restarting contingencies-photon.service"
        systemctl stop contingencies-photon.service || true
        swap_dir_safely "$REFRESH_PHOTON_UNPACK_TMP/photon_data" "$DATA_DIR/photon/photon_data"
        chown -R contingencies-geo:contingencies-geo "$DATA_DIR/photon"
        systemctl restart contingencies-photon.service

        cleanup_refresh_tmp
        trap - EXIT
        df -h "$DATA_DIR"
        log "Geo dataset refresh complete"
      }

      run_cleanup() {
        if [ -s "$DATA_DIR/poi.sqlite" ] && [ -s "$DATA_DIR/public/us.pmtiles" ] && [ -n "$(find "$DATA_DIR/valhalla/tiles" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
          log "Removing raw OSM PBF and temporary build artifacts"
          rm -f "$DATA_DIR/src/us-latest.osm.pbf" "$DATA_DIR/src/us-latest.osm.pbf.md5"
          rm -rf "$DATA_DIR/tmp"
          df -h "$DATA_DIR"
        else
          log "Skipping cleanup because one or more built artifacts are missing"
          exit 1
        fi
      }

      stage="''${1:-core}"
      case "$stage" in
        glyphs) run_glyphs ;;
        dem) run_dem ;;
        aoi-dem)
          shift
          run_aoi_dem "$@"
          ;;
        photon) run_photon ;;
        fetch) run_fetch ;;
        poi) run_poi ;;
        pmtiles) run_pmtiles ;;
        valhalla-dem) run_valhalla_dem ;;
        valhalla) run_valhalla ;;
        cleanup) run_cleanup ;;
        refresh|--refresh)
          include_all="false"
          if [ "$#" -gt 2 ]; then
            echo "Usage: contingencies-geo-build [glyphs|dem|aoi-dem|photon|fetch|poi|pmtiles|valhalla-dem|valhalla|cleanup|core|all|refresh [--all]]" >&2
            exit 2
          fi
          if [ "$#" -eq 2 ]; then
            case "$2" in
              --all) include_all="true" ;;
              *)
                echo "Usage: contingencies-geo-build [glyphs|dem|aoi-dem|photon|fetch|poi|pmtiles|valhalla-dem|valhalla|cleanup|core|all|refresh [--all]]" >&2
                exit 2
                ;;
            esac
          fi
          run_refresh "$include_all"
          ;;
        core)
          run_glyphs
          run_dem
          run_fetch
          run_poi
          run_pmtiles
          run_valhalla_dem
          run_valhalla
          run_cleanup
          ;;
        all)
          run_glyphs
          run_dem
          run_photon
          run_fetch
          run_poi
          run_pmtiles
          run_valhalla_dem
          run_valhalla
          run_cleanup
          ;;
        *)
          echo "Usage: contingencies-geo-build [glyphs|dem|aoi-dem|photon|fetch|poi|pmtiles|valhalla-dem|valhalla|cleanup|core|all|refresh [--all]]" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  options.personal.contingencies.geo = {
    enable = lib.mkEnableOption "self-hosted geo services and static assets for Contingencies";

    cutover = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Switch Contingencies Valhalla/POI/PMTiles/DEM/glyphs providers to local Tycho backends.";
    };

    photonCutover = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Switch Contingencies geocoding provider to local Tycho Photon once index is unpacked.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/contingencies-geo";
      description = "Root directory for self-hosted geo data, indexes, and public PMTiles/glyphs.";
    };

    photonPort = lib.mkOption {
      type = lib.types.port;
      default = 2322;
      description = "Loopback port for local Photon geocoding service.";
    };

    valhallaPort = lib.mkOption {
      type = lib.types.port;
      default = 8002;
      description = "Loopback port for local Valhalla routing and /height service.";
    };

    refresh = {
      enable = lib.mkEnableOption "automated periodic refresh of self-hosted Contingencies geo datasets";

      calendar = lib.mkOption {
        type = lib.types.str;
        default = "monthly";
        description = "systemd OnCalendar schedule for automated geo dataset refresh.";
      };

      randomizedDelaySec = lib.mkOption {
        type = lib.types.str;
        default = "6h";
        description = "Maximum randomized delay before starting scheduled geo dataset refresh.";
      };
    };
  };

  config = lib.mkIf gcfg.enable {
    users.users.contingencies-geo = {
      isSystemUser = true;
      group = "contingencies-geo";
      home = gcfg.dataDir;
    };
    users.groups.contingencies-geo = { };

    systemd.tmpfiles.rules = [
      "d ${gcfg.dataDir} 0755 root root -"
      "d ${gcfg.dataDir}/src 0755 root root -"
      "d ${gcfg.dataDir}/tmp 0755 root root -"
      "d ${gcfg.dataDir}/public 0755 root root -"
      "d ${gcfg.dataDir}/valhalla 0755 root root -"
      "d ${gcfg.dataDir}/photon 0750 contingencies-geo contingencies-geo -"
    ];

    environment.systemPackages = [
      geoBuild
      pkgs.osmium-tool
      pkgs.pmtiles
      pkgs.sqlite
    ];

    systemd.services.contingencies-photon = {
      description = "Local Photon geocoding server for Contingencies";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "${gcfg.dataDir}/photon/photon_data";
      serviceConfig = {
        Type = "simple";
        User = "contingencies-geo";
        Group = "contingencies-geo";
        WorkingDirectory = "${gcfg.dataDir}/photon";
        ExecStart = "${pkgs.jdk21_headless}/bin/java -Xms1g -Xmx3g -jar ${photonJar} serve -data-dir ${gcfg.dataDir}/photon -listen-ip 127.0.0.1 -listen-port ${toString gcfg.photonPort}";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ "${gcfg.dataDir}/photon" ];
        PrivateTmp = true;
        MemoryHigh = "6G";
        MemoryMax = "12G";
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };

    systemd.services.contingencies-valhalla = {
      description = "Local Valhalla routing and elevation server for Contingencies";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig.ConditionPathExists = [
        "${gcfg.dataDir}/valhalla/valhalla.json"
        "${gcfg.dataDir}/valhalla/tiles"
      ];
      environment.LD_LIBRARY_PATH = valhallaLibPath;
      serviceConfig = {
        Type = "simple";
        User = "contingencies-geo";
        Group = "contingencies-geo";
        ExecStart = "${pkgs.valhalla}/bin/valhalla_service ${gcfg.dataDir}/valhalla/valhalla.json 2";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadOnlyPaths = [ "${gcfg.dataDir}/valhalla" ];
        PrivateTmp = true;
        MemoryHigh = "4G";
        MemoryMax = "10G";
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };

    services.contingencies.providers = lib.mkIf gcfg.cutover (
      {
        route = "valhalla";
        valhallaUrl = "http://127.0.0.1:${toString gcfg.valhallaPort}";

        poi = "live";
        poiSqlitePath = "${gcfg.dataDir}/poi.sqlite";
        overpassUrl = "https://overpass-api.de/api/interpreter";

        pmtilesUrl = "${cfg.url}/geo/us.pmtiles";
        terrainDemUrl = "${cfg.url}/geo/us-terrarium.pmtiles";
        glyphsUrl = "${cfg.url}/geo/fonts/{fontstack}/{range}.pbf";

        weather = "open-meteo";
        hazard = "live";
      }
      // lib.optionalAttrs gcfg.photonCutover {
        geocode = "photon";
        photonUrl = "http://127.0.0.1:${toString gcfg.photonPort}";
      }
    );

    systemd.services.contingencies = lib.mkIf gcfg.cutover {
      wants =
        [ "contingencies-valhalla.service" ]
        ++ lib.optional gcfg.photonCutover "contingencies-photon.service";
      after =
        [ "contingencies-valhalla.service" ]
        ++ lib.optional gcfg.photonCutover "contingencies-photon.service";
      serviceConfig.ReadOnlyPaths = [ gcfg.dataDir ];
    };

    systemd.services.contingencies-geo-refresh = lib.mkIf gcfg.refresh.enable {
      description = "Refresh self-hosted Contingencies geo datasets";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        ExecStart = "${lib.getExe geoBuild} refresh";
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };

    systemd.timers.contingencies-geo-refresh = lib.mkIf gcfg.refresh.enable {
      description = "Periodic refresh of self-hosted Contingencies geo datasets";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = gcfg.refresh.calendar;
        RandomizedDelaySec = gcfg.refresh.randomizedDelaySec;
        Persistent = true;
      };
    };
  };
}
