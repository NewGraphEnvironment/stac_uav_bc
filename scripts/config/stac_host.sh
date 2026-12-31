#!/bin/bash
# Print the STAC host's ssh target, found as stacs finds it: [transport] host in the config
# when it is set, else STACS_HOST. With neither, say so and exit 1.
#
# Usage: HOST=$(scripts/config/stac_host.sh stacs.toml) || exit 1
#
# One place for the order, so the delete path finds the host as the write path does (#35), and
# so a release asks before it writes to the bucket.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $(basename "$0") <stacs.toml>" >&2; exit 1; }
exec python3 -c '
import os, sys, tomllib
try:
    with open(sys.argv[1], "rb") as fh:
        host = tomllib.load(fh).get("transport", {}).get("host", "")
except (OSError, tomllib.TOMLDecodeError) as e:
    sys.exit(f"ERROR: could not read {sys.argv[1]}: {e}")
if not isinstance(host, str):
    sys.exit(f"ERROR: host in {sys.argv[1]} is not a string: {host!r}")
if not host.strip():
    host = os.environ.get("STACS_HOST", "")
if not host.strip():
    sys.exit(f"ERROR: no STAC host: set STACS_HOST to its ssh target, <user>@<host> (or host in [transport] of {sys.argv[1]})")
# stacs passes the value on as it stands, and ssh refuses a space only after the upload.
if host.startswith("-") or any(c.isspace() for c in host):
    sys.exit(f"ERROR: invalid ssh host: {host!r}")
print(host)' "$1"
