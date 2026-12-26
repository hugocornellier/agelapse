#!/usr/bin/env bash
# Adds the glibc version that the libraries of an unpacked .deb need to its
# dependencies. Without it, apt installs the app on systems where it cannot
# start (Ubuntu 22.04 and Debian 12 for a build that needs glibc 2.38).
#
# Usage: add_deb_glibc_dependency.sh <unpacked .deb>
set -euo pipefail

CONTROL="$1/DEBIAN/control"

# objdump reports an error for files that are not ELF; those need no glibc.
NEEDS=$({ find "$1" -type f \( -name '*.so*' -o -perm -u+x \) \
  -exec objdump -T {} + 2>/dev/null || true; } |
  { grep -oE '\(GLIBC_2\.[0-9]+' || true; } | sed 's/.*_//' | sort -uV | tail -1)

if [ -z "$NEEDS" ]; then
  echo "::error::Found no glibc version in the libraries of $1."
  exit 1
fi

sed -i "s/^Depends: /Depends: libc6 (>= $NEEDS), /" "$CONTROL"
grep "^Depends: libc6 (>= $NEEDS), " "$CONTROL"
