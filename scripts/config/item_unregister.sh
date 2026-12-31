#!/bin/bash
# Unregister (delete) STAC items from the API database (pgstac) on the geoserv
# droplet. Registration is `stacs register` (scripts/stacs.sh), which is upsert-only, so
# deletion stays here and goes through pgstac SQL (delete_item).
#
# Usage:
#   scripts/config/item_unregister.sh [--collection <id>] <item-id> [<item-id>...]
#
# Deletes from the collection stacs.toml names. While an old collection still serves
# the same ids (a rename's window, #48), pass --collection <old-id> to remove its copy
# too; collection_unregister.sh names the ids that need it.
#
# Idempotent: an id that is not registered warns and continues (exit 0).
# This removes items from the API only — S3 objects and prod-tree files are
# handled separately; see the retraction recipe in README.md (#18).
set -euo pipefail

# Host and db are the write path's own: db from stacs.toml, the host as stacs finds it
# (stac_host.sh), so a host move cannot leave the delete path pointing at the old machine (#35).
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# Joined with a character no setting contains, so a blank one stays in its position
# (a whitespace IFS would collapse it and shift the rest).
CFG=$(python3 -c '
import sys, tomllib
t = tomllib.load(open(sys.argv[1], "rb"))
tr, c = t["transport"], t["catalogue"]
print("|".join([tr["db"], c["api"].rstrip("/"), c["collection_id"]]))' "$REPO/stacs.toml")
IFS='|' read -r DB API CID <<< "$CFG"
[ -n "$DB" ] && [ -n "$API" ] && [ -n "$CID" ] \
  || { echo "ERROR: a blank setting in $REPO/stacs.toml (db='$DB' api='$API' collection_id='$CID')" >&2; exit 1; }

HOST=$("$REPO/scripts/config/stac_host.sh" "$REPO/stacs.toml") || exit 1

usage() { echo "usage: $(basename "$0") [--collection <id>] item-id [item-id ...]" >&2; exit 1; }
COLL="$CID"
while [ $# -gt 0 ]; do
  case "$1" in
    --collection) [ $# -ge 2 ] || usage; COLL="$2"; shift 2 ;;
    --) shift; break ;;
    -*) echo "ERROR: unknown option: $1" >&2; usage ;;
    *) break ;;
  esac
done
case "$COLL" in
  ''|*[!A-Za-z0-9_-]*) echo "ERROR: suspicious collection id: '$COLL'" >&2; exit 1 ;;
esac
[ $# -ge 1 ] || usage

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
for id in "$@"; do
  # An option-shaped token is never an id: a misplaced or misspelt --collection would
  # otherwise be deleted as an item, and the real ids from the configured collection.
  case "$id" in
    ''|-*|*[!A-Za-z0-9_-]*) echo "ERROR: suspicious item id: '$id'" >&2; exit 1 ;;
  esac
  # The collection is passed: pgstac's delete_item deletes RETURNING ... INTO STRICT, so
  # while two collections hold the same id (a rename's window, #48) the one-argument
  # form matches two rows, raises, and the EXCEPTION arm reports it as missing.
  cat >> "$TMP" << SQL
DO \$\$
BEGIN
  PERFORM pgstac.delete_item('$id', '$COLL');
  RAISE NOTICE 'deleted: $id';
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'not deleted (missing?): $id';
END
\$\$;
SQL
done

echo "unregistering $# item(s) from collection $COLL in $DB db on $HOST"
ssh "$HOST" "docker exec -i geoserv-db psql -U stac -d $DB -v ON_ERROR_STOP=1" < "$TMP"
echo "OK — verify 404: curl -s -o /dev/null -w '%{http_code}' $API/collections/$COLL/items/<item-id>"
