#!/usr/bin/env bash
# Checks that programs and libraries start on the system this runs on, and names
# the ones that need a newer one.
#
#   tool/linux_build/run.sh tool/linux_build/starts_here.sh <file or folder>...
#
# A file says which versions of the system's libraries it was linked with. The
# dynamic linker, which refuses to load it on an older system, checks them here.
set -euo pipefail

bad=0 count=0
while IFS= read -r file; do
  readelf -h "$file" >/dev/null 2>&1 || continue
  count=$((count + 1))
  newer=$(ldd "$file" 2>&1 | grep "not found (required by $file)" || true)
  if [ -n "$newer" ]; then
    echo "$file needs a newer system:"
    echo "$newer"
    bad=1
  fi
done < <(find -L "$@" -type f | sort)
if [ "$count" = 0 ]; then
  echo "No program or library in $*"
  exit 1
fi
[ "$bad" = 1 ] || echo "$count programs and libraries start on $(. /etc/os-release && echo "$PRETTY_NAME")"
exit "$bad"
