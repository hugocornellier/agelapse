#!/usr/bin/env bash
# Runs a command inside the system the Linux release is built in (Dockerfile).
#
#   tool/linux_build/run.sh flutter build linux --release
#
# The checkout, the Flutter SDK and the package cache are the ones of this
# machine, at the same paths, so what is downloaded or built outside is found
# inside and the other way round. Needs Docker.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
checkout=$(cd "$here/../.." && pwd)
flutter=$(dirname "$(dirname "$(realpath "$(command -v flutter)")")")
packages=${PUB_CACHE:-$HOME/.pub-cache}
# Not in build/: fastforge deletes that folder.
home="$checkout/.linux_build/home"
image=${LINUX_BUILD_IMAGE:-agelapse-linux-build}

mkdir -p "$packages" "$home"
if [ -z "${LINUX_BUILD_IMAGE:-}" ]; then
  for delay in 0 20 60; do
    sleep "$delay"
    docker build --quiet --tag "$image" "$here" && break
  done
fi

exec docker run --rm --init \
  --user "$(id -u):$(id -g)" \
  --volume "$checkout:$checkout" --workdir "$PWD" \
  --volume "$flutter:$flutter" \
  --volume "$packages:$packages" \
  --env HOME="$home" --env PUB_CACHE="$packages" --env CI="${CI:-}" \
  --env PATH="$flutter/bin:$packages/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  "$image" "$@"
