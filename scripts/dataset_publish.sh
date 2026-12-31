#!/bin/bash
# Publish ODM-processed projects to the STAC — run AFTER visual QC of the ortho
# and after scripts/dataset_align-lidarbc.py has written the dataset's row (#41).
#
# Per project: COG convert + validate → prod tree → create items (flight
# datetimes, registry and alignment fields) → S3 upload; then once per
# invocation: refresh the collection temporal extent, final sync, register +
# verify with stacs (#35).
# Orchestrates the existing tools (item_create.py, scripts/stacs.sh with
# stacs.toml); see scripts/config/README.md for the recipe.
#
# The closing stacs verify covers the WHOLE catalogue, not just these datasets:
# an orphan or stale body anywhere (an old id not yet unregistered after a
# rename) fails the publish. Resolve it there, then re-run; nothing is lost.
#
# item_create.py refuses while the prod tree still holds items with the pre-#38
# nge: field names, so the first publish after #38 waits for one full release
# (catalogue_release.sh). The refusal comes after the COG copy, before any upload.
#
# Idempotent: existing COGs, items, uploads, and registrations are skipped or
# upserted, so re-running after an interruption is safe and cheap.
#
# Usage:
#   scripts/dataset_publish.sh <project-dir> [<project-dir>...]
# project-dir is a dataset dir under the imagery root, e.g.
#   /Users/airvine/Projects/gis/uav_imagery/mackenzie/pine/2026/6971_pine_oxbox_hwy97S
set -euo pipefail

ROOT=/Users/airvine/Projects/gis/uav_imagery
COG_TREE=$ROOT/imagery_uav_bc
PROD=$ROOT/stac/prod/imagery_uav_bc
BUCKET=s3://imagery-uav-bc
PROFILE=airvine
REPO="$(cd "$(dirname "$0")/.." && pwd)"
STACS="$REPO/scripts/stacs.sh"
CONFIG="$REPO/stacs.toml"

TIFS="odm_orthophoto/odm_orthophoto.tif odm_dem/dtm.tif odm_dem/dsm.tif"

[ $# -ge 1 ] || { echo "usage: $(basename "$0") project-dir [project-dir ...]" >&2; exit 1; }

# stacs needs the STAC host only at register, after the upload; ask for it before anything is
# written, so a machine with none set does not leave the bucket ahead of the API.
"$REPO/scripts/config/stac_host.sh" "$CONFIG" > /dev/null || exit 1

# The alignment table must match the trees before anything is built from it (#41):
# a cloud re-stitched since its fit, or a published or COG-tree raster that is not
# the raw tree's (the COG step below reuses a COG that exists), would otherwise publish alignment:
# fields that describe another cloud, with every gate below green. Reads the laz
# headers and samples each raster pair (seconds); laspy lives under uv, so this cannot
# be the python3 block below.
uv run "$REPO/scripts/dataset_align-lidarbc.py" --check || exit 1

# The collection id has one source, stacs.toml (#48). item_create.py refuses a prod tree
# whose collection.json names another id, but only after the COG conversion below has
# spent its minutes; ask first. Only a full release renames.
python3 - "$CONFIG" "$PROD/collection.json" <<'PYEOF'
import json, sys, tomllib
want = tomllib.load(open(sys.argv[1], "rb"))["catalogue"]["collection_id"]
have = json.load(open(sys.argv[2])).get("id")
if have != want:
    sys.exit(f"ERROR: {sys.argv[2]} is collection {have!r} but {sys.argv[1]} names {want!r}: "
             "only a full release renames; run scripts/catalogue_release.sh <version> first "
             "(scripts/config/README.md, 'Renaming the collection')")
PYEOF

rels=()
new_tifs=()
for proj in "$@"; do
  proj=${proj%/}
  case "$proj" in
    "$ROOT"/*) ;;
    *) echo "ERROR: $proj is not under $ROOT" >&2; exit 1 ;;
  esac
  rel=${proj#"$ROOT"/}
  for t in $TIFS; do
    [ -f "$proj/$t" ] || { echo "ERROR: missing $proj/$t — run ODM first" >&2; exit 1; }
  done
  # The dataset's alignment row (#41). item_create.py refuses without one, but
  # only after the COG conversion below; ask before the minutes are spent.
  python3 -c '
import csv, sys
rows = {(r["region"], r["watershed"], r["year"], r["item"]) for r in csv.DictReader(open(sys.argv[1]))}
if tuple(sys.argv[2].split("/")) not in rows:
    sys.exit(f"ERROR: no row for {sys.argv[2]} in {sys.argv[1]}: run  uv run scripts/dataset_align-lidarbc.py {sys.argv[3]}")
' "$REPO/data/alignment_lidarbc.csv" "$rel" "$proj" || exit 1

  echo "=== COG: $rel"
  for t in $TIFS; do
    out="$COG_TREE/$rel/$t"
    if [ ! -f "$out" ]; then
      mkdir -p "$(dirname "$out")"
      conda run -n dff rio cogeo create "$proj/$t" "$out"
    fi
    # This gate was `conda run … validate "$out" | tail -1` and was inert two ways
    # over (#27). `conda run` captures its child's output and does not pass it
    # through a pipe, so nothing was ever printed; and `rio cogeo validate` exits
    # 0 whether the file is valid or not, so testing the status would not have
    # worked either. Every publish ran an unvalidated COG step that looked gated.
    #
    # --no-capture-output restores the text, and the verdict IS the text, so match
    # it — on the positive marker, since an unreadable file or a changed message
    # must not read as a pass.
    valid=$(conda run --no-capture-output -n dff rio cogeo validate "$out" 2>&1)
    case "$valid" in
      *"is a valid cloud optimized GeoTIFF"*) echo "    COG valid: $t" ;;
      *) printf '%s\n' "$valid" >&2
         echo "ERROR: $out is not a valid COG — not publishing" >&2; exit 1 ;;
    esac
    mkdir -p "$PROD/$rel/$(dirname "$t")"
    cp -np "$out" "$PROD/$rel/$t"
    new_tifs+=("$rel/$t")
  done
  rels+=("$rel")
done

echo "=== create items"
conda run -n titiler python "$REPO/scripts/item_create.py" "${new_tifs[@]}"

# item_create.py SKIPs a dataset whose sites.csv row is published=false, and
# stacs verify checks only what collection.json links, so without this a
# retracted dataset would end in PUBLISH COMPLETE with no item. Before upload.
python3 - "$PROD/collection.json" "${rels[@]}" <<'PYEOF'
import json, sys
c = json.load(open(sys.argv[1]))
hrefs = [l["href"] for l in c["links"] if l["rel"] == "item"]
unlinked = [r for r in sys.argv[2:] if not any(f"/{r}/" in h for h in hrefs)]
if unlinked:
    print("ERROR: no item in collection.json for: " + ", ".join(unlinked)
          + " (published=false in data/sites.csv?) -- not publishing", file=sys.stderr)
    sys.exit(1)
PYEOF

echo "=== validate + audit the whole prod tree (gate before any upload)"
# The final sync pushes the WHOLE tree, not just these datasets, and the uploads
# below push these datasets' JSONs as they stand. A release that rebuilt the tree
# and then failed its own gate leaves exactly such a tree behind, so check it as
# catalogue_release.sh does rather than publish what that refused.
find "$PROD" -name "*.json" | sort | "$STACS" validate
n_links=$(python3 -c 'import json,sys; print(sum(l["rel"] == "item" for l in json.load(open(sys.argv[1]))["links"]))' "$PROD/collection.json")
find "$PROD" -name "*.json" -not -name "collection.json" | sort \
  | "$STACS" audit --config "$CONFIG" --expect "$n_links"

echo "=== upload (per-dataset sync: durable + skips what is already up)"
for rel in "${rels[@]}"; do
  aws s3 sync "$PROD/$rel" "$BUCKET/$rel" --profile "$PROFILE" --only-show-errors
  echo "  synced: $rel"
done

echo "=== refresh collection extent (spatial + temporal)"
python3 - "$PROD" <<'PYEOF'
import json, pathlib, sys
base = pathlib.Path(sys.argv[1])
dts, bboxes = [], []
for p in base.rglob("*.json"):
    if p.name == "collection.json":
        continue
    d = json.loads(p.read_text())
    if d.get("type") == "Feature":
        dts.append(d["properties"]["datetime"])
        if d.get("bbox"):
            bboxes.append(d["bbox"])
pc = base / "collection.json"
c = json.loads(pc.read_text())
changed = []

interval = [[min(dts), max(dts)]]
if c["extent"]["temporal"]["interval"] != interval:
    c["extent"]["temporal"]["interval"] = interval
    changed.append(f"temporal -> {interval}")

# Spatial was never recomputed, so the collection could advertise an extent that
# excluded its own items — a bbox-filtered search then silently misses them (#22).
if bboxes:
    bbox = [min(b[0] for b in bboxes), min(b[1] for b in bboxes),
            max(b[2] for b in bboxes), max(b[3] for b in bboxes)]
    if c["extent"]["spatial"]["bbox"] != [bbox]:
        c["extent"]["spatial"]["bbox"] = [bbox]
        changed.append(f"spatial -> {bbox}")

if changed:
    pc.write_text(json.dumps(c, indent=2))
    for line in changed:
        print("extent", line)
else:
    print("extent unchanged")
PYEOF

echo "=== final sync (item JSONs + collection.json)"
aws s3 sync "$PROD" "$BUCKET" --delete --exclude "*/.*" --exclude ".*" --profile "$PROFILE" --only-show-errors

echo "=== register (stacs: collection first, then whatever the API lacks or serves stale)"
# Drift registers from the published catalogue, so it picks up these datasets,
# the refreshed extent, and anything an earlier interrupted run left behind.
"$STACS" register --config "$CONFIG" --mode drift

echo "=== verify (stacs: id sets both ways, every body by digest)"
VERIFY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/stacs_verify.XXXXXX")
# stacs prints at most 5 ids per drift class; the full lists (orphaned.txt is
# what item_unregister.sh needs after a rename) are in VERIFY_DIR.
"$STACS" verify --config "$CONFIG" --out-dir "$VERIFY_DIR" \
  || { echo "full id lists: $VERIFY_DIR" >&2; exit 1; }
echo "PUBLISH COMPLETE: ${#rels[@]} dataset(s) live"
