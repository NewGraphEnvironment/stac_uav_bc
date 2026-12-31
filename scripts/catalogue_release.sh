#!/bin/bash
# Release the catalogue: full rebuild from data/sites.csv -> validate -> S3 ->
# register -> verify. One command per release; idempotent end to end (#16).
# Registration and verification are stacs, configured by stacs.toml (#35).
#
# Usage:
#   scripts/catalogue_release.sh [version]
#
# version defaults to the latest git tag — tag first, then release:
#   git tag v1.1.0 && scripts/catalogue_release.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PROD=/Users/airvine/Projects/gis/uav_imagery/stac/prod/imagery_uav_bc
BUCKET=s3://imagery-uav-bc
PROFILE=airvine
STACS="$REPO/scripts/stacs.sh"
CONFIG="$REPO/stacs.toml"
# stacs needs the STAC host only at register, after the upload; ask for it before anything is
# written, so a machine with none set does not leave the bucket ahead of the API.
"$REPO/scripts/config/stac_host.sh" "$CONFIG" > /dev/null || exit 1
# The checks below read the same API and collection stacs does.
API=$(python3 -c 'import sys, tomllib; c = tomllib.load(open(sys.argv[1], "rb"))["catalogue"]; print(c["api"].rstrip("/") + "/collections/" + c["collection_id"])' "$CONFIG")

VERSION="${1:-$(git -C "$REPO" describe --tags --abbrev=0 | sed 's/^v//')}"
echo "=== catalogue release v$VERSION"

echo "=== rebuild items from sites.csv"
conda run -n titiler python "$REPO/scripts/item_create.py" --rebuild --version "$VERSION"

echo "=== alignment table against the trees and the rebuilt items"
# A fitted row whose cloud was re-stitched since, or a published or COG-tree raster
# that is not the raw tree's, would otherwise publish alignment: fields for another
# cloud (#41); runs after the rebuild, so its items arm reads the items this release
# wrote from the table, and still stops a stale cloud or raster before the sync.
# Reads the laz headers, samples each raster pair, reads each item; laspy lives under uv.
uv run "$REPO/scripts/dataset_align-lidarbc.py" --check || exit 1

echo "=== validate + audit (gate)"
# Paths on stdin, because --dir does not recurse and the prod tree is nested. Given
# on stdin, collection.json is validated too (--dir would skip it).
find "$PROD" -name "*.json" | sort | "$STACS" validate
# --expect is the collection's own link count, so an item JSON the rebuild did not
# link (the old-id file a rename leaves behind) fails here instead of being synced.
n_links=$(python3 -c 'import json,sys; print(sum(l["rel"] == "item" for l in json.load(open(sys.argv[1]))["links"]))' "$PROD/collection.json")
find "$PROD" -name "*.json" -not -name "collection.json" | sort \
  | "$STACS" audit --config "$CONFIG" --expect "$n_links"

echo "=== sync JSONs to S3"
aws s3 sync "$PROD" "$BUCKET" --delete --exclude "*/.*" --exclude ".*" --profile "$PROFILE" --only-show-errors
echo "    sync OK"

echo "=== register (stacs: collection first, then whatever the API lacks or serves stale)"
"$STACS" register --config "$CONFIG" --mode drift

echo "=== verify (stacs: id sets both ways, every body by digest)"
VERIFY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/stacs_verify.XXXXXX")
# stacs prints at most 5 ids per drift class; the full lists (orphaned.txt is
# what item_unregister.sh needs after a rename) are in VERIFY_DIR.
"$STACS" verify --config "$CONFIG" --out-dir "$VERIFY_DIR" \
  || { echo "full id lists: $VERIFY_DIR" >&2; exit 1; }

echo "=== verify (this catalogue: version stamp, registry coverage)"
live_version=$(curl -s "$API" | python3 -c "import json,sys; print(json.load(sys.stdin).get('version','MISSING'))")
n_items=$(curl -s -X POST "${API%/collections/*}/search" -H "Content-Type: application/json" \
  -d "{\"collections\":[\"${API##*/}\"],\"limit\":1000}" | python3 -c "import json,sys; f = json.load(sys.stdin)['features']; len(f) < 1000 or sys.exit('search page full: the checks below would see part of the catalogue'); print(len(f))")
echo "live collection version: $live_version | items: $n_items"
[ "$live_version" = "$VERSION" ] || { echo "RELEASE INCOMPLETE: live version != $VERSION" >&2; exit 1; }

# n_items was printed but never asserted, so a release that dropped or stranded
# items still said RELEASE COMPLETE. Opt in with EXPECT_ITEMS=<n> (#22).
if [ -n "${EXPECT_ITEMS:-}" ]; then
  [ "$n_items" -eq "$EXPECT_ITEMS" ] \
    || { echo "RELEASE INCOMPLETE: $n_items items live, expected $EXPECT_ITEMS" >&2; exit 1; }
  echo "    item count OK: $n_items"
fi

# A registry miss is silent: item_create.py falls back to the directory name as
# title and emits no registry properties at all. Count checks cannot see it, so
# assert every live item actually joined its sites.csv row (#22).
#
# Check uav:stream_name as well as newgraph:region, because registry_props drops any
# column that is blank after strip: a row that joins fine but has an empty
# stream_name still titles from the directory name while carrying newgraph:region.
# stream_name is the property the title actually reads, so it is the one that
# has to be present.
#
# This runs after the sync and register, so it confirms rather than gates: the gate
# is item_create.py's prefix guard before anything is written.
#
# And no live item may carry a field outside item_create.py's FIELD_PREFIXES (#38):
# an nge: key left live means a filter on the new names finds only part of the
# catalogue. The set is read from item_create.py, not restated here.
curl -s -X POST "${API%/collections/*}/search" -H "Content-Type: application/json" \
  -d "{\"collections\":[\"${API##*/}\"],\"limit\":1000}" | python3 -c "
import ast, json, sys
tree = ast.parse(open(sys.argv[1]).read())
declared = next(ast.literal_eval(n.value) for n in tree.body if isinstance(n, ast.Assign)
                and any(getattr(t, 'id', None) == 'FIELD_PREFIXES' for t in n.targets))
feats = json.load(sys.stdin)['features']
if len(feats) >= 1000:
    sys.exit('search page full: this check would see part of the catalogue')
need = {'newgraph:region', 'uav:stream_name'}
orphans = [f['id'] for f in feats if not need <= f.get('properties', {}).keys()]
if orphans:
    print('RELEASE INCOMPLETE: %d item(s) missing registry properties -- registry miss or blank '
          'stream_name; the title fell back to the directory name:' % len(orphans), file=sys.stderr)
    for i in orphans[:10]:
        print('   ', i, file=sys.stderr)
    sys.exit(1)
stray = {}
for f in feats:
    keys = list(f.get('properties', {})) + [k for a in f.get('assets', {}).values() for k in a]
    bad = sorted({k for k in keys if ':' in k and k.split(':', 1)[0] not in declared})
    if bad:
        stray[f['id']] = bad
if stray:
    print('RELEASE INCOMPLETE: %d live item(s) carry fields outside FIELD_PREFIXES:' % len(stray),
          file=sys.stderr)
    for i, bad in list(stray.items())[:10]:
        print('   ', i, bad, file=sys.stderr)
    sys.exit(1)
print('    registry coverage OK: %d/%d items carry newgraph:region + uav:stream_name, '
      'no undeclared fields' % (len(feats), len(feats)))
" "$REPO/scripts/item_create.py" || exit 1

# And the alignment fields (#41): a live item carries alignment:reference exactly when
# its dataset's row in data/alignment_lidarbc.csv is fitted. The table is the one
# source; the dataset is read off the asset href, whose path under the virtual-hosted
# bucket URL (https://<bucket>.s3.amazonaws.com/) is <region>/<wsg>/<year>/<item>/...
curl -s -X POST "${API%/collections/*}/search" -H "Content-Type: application/json" \
  -d "{\"collections\":[\"${API##*/}\"],\"limit\":1000}" | python3 -c "
import csv, json, sys
from urllib.parse import urlsplit, unquote
fitted = {(r['region'], r['watershed'], r['year'], r['item']) for r in csv.DictReader(open(sys.argv[1]))
          if r['status'] == 'fitted'}
feats = json.load(sys.stdin)['features']
if len(feats) >= 1000:
    sys.exit('search page full: this check would see part of the catalogue')
wrong = []
for f in feats:
    key = tuple(unquote(urlsplit(f['assets']['image']['href']).path).strip('/').split('/')[:4])
    has = 'alignment:reference' in f.get('properties', {})
    if has != (key in fitted):
        wrong.append('%s: %s' % (f['id'], 'carries alignment fields, row not fitted' if has else 'row fitted, no alignment fields'))
if wrong:
    print('RELEASE INCOMPLETE: %d live item(s) disagree with %s:' % (len(wrong), sys.argv[1]), file=sys.stderr)
    for w in wrong[:10]:
        print('   ', w, file=sys.stderr)
    sys.exit(1)
n = sum('alignment:reference' in f.get('properties', {}) for f in feats)
print('    alignment coverage OK: %d/%d items carry alignment: fields, matching %d fitted rows' % (n, len(feats), len(fitted)))
" "$REPO/data/alignment_lidarbc.csv" || exit 1

echo "RELEASE COMPLETE: v$VERSION"
