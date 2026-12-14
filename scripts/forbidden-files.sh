#!/usr/bin/env bash
# forbidden-files.sh <root> <glob>: fails when a file under <root> (an exported image filesystem)
# has a name matching <glob> (find -name), e.g. '*.map' for source maps a front-end image must not
# serve. Prints each match as its path inside the image.
# Exit: 0 none; 1 a match (listed, plus an ::error::); 64 usage.
set -uo pipefail
[ $# -eq 2 ] && [ -n "$2" ] || { echo "usage: forbidden-files.sh <root> <glob>" >&2; exit 64; }
root=$1 glob=$2
[ -d "$root" ] || { echo "forbidden-files: no directory '$root'" >&2; exit 64; }
hits=$(cd "$root" && find . -name "$glob" -print | sed 's|^\.||' | sort)
if [ -n "$hits" ]; then
  echo "::error::forbidden-files: $(grep -c . <<<"$hits") file(s) in the image match '$glob'"
  printf '%s\n' "$hits"
  exit 1
fi
echo "forbidden-files: no file in the image matches '$glob'"
