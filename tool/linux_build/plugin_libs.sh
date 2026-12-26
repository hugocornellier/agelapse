#!/usr/bin/env bash
# Replaces the ready-made libraries inside two plugins with ones built here.
#
#   tool/linux_build/run.sh tool/linux_build/plugin_libs.sh
#
# heic_native 1.2.0 and flutter_litert 4.5.0 ship libraries that were built on
# Ubuntu 24.04. They need glibc 2.38, so with them the app starts on nothing
# older, whatever system it is built in. This builds the same versions of the
# same sources with the options the plugins use, in the build system, and puts
# them in the package folders `flutter pub get` made.
#
# A plugin whose libraries already start on this system is left alone, so this
# does nothing, and can be deleted, once both plugins have such a release.
# The built libraries stay in .linux_build/plugin_libs for the next run.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
checkout=$(cd "$here/../.." && pwd)
built="$checkout/.linux_build/plugin_libs"
work="$checkout/.linux_build/work"
export CC=${CC:-gcc-12} CXX=${CXX:-g++-12}

package() { # <name>: its folder
  python3 - "$checkout/.dart_tool/package_config.json" "$1" <<'PY'
import json, sys, urllib.parse
for package in json.load(open(sys.argv[1]))["packages"]:
    if package["name"] == sys.argv[2]:
        print(urllib.parse.unquote(urllib.parse.urlparse(package["rootUri"]).path))
        break
else:
    sys.exit(f"{sys.argv[2]} is not a package of this app")
PY
}
version() { sed -n 's/^version: *//p' "$1/pubspec.yaml"; }

starts_here() { "$here/starts_here.sh" "$@"; }

archive() { # <folder> <sha256> <url>
  curl -fsSL --retry 5 --retry-all-errors -o "$1.tar.gz" "$3"
  echo "$2  $1.tar.gz" | sha256sum -c --quiet -
  mkdir -p "$1"
  tar xf "$1.tar.gz" -C "$1" --strip-components=1
}

expect() { # <package folder> <version>
  if [ "$(version "$1")" != "$2" ]; then
    echo "::error::$(basename "$1") is not version $2: check which sources its libraries come from, then update $0"
    exit 1
  fi
}

heif() {
  local prefix="$work/heif"
  archive libde265 00251986c29d34d3af7117ed05874950c875dd9292d016be29d3b3762666511d \
    https://github.com/strukturag/libde265/releases/download/v1.0.15/libde265-1.0.15.tar.gz
  archive libheif 8390baf4913eda0a183e132cec62b875fb2ef507ced5ddddc98dfd2f17780aee \
    https://github.com/strukturag/libheif/releases/download/v1.17.6/libheif-1.17.6.tar.gz
  (cd libde265 && ./configure --prefix="$prefix" --disable-static \
    --disable-dec265 --disable-sherlock265 && make -j"$(nproc)" install)
  PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" cmake -S libheif -B libheif/build \
    -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH="$prefix" \
    -DWITH_EXAMPLES=OFF -DWITH_GDK_PIXBUF=OFF -DBUILD_TESTING=OFF
  cmake --build libheif/build --target install
  local name
  for name in libheif.so libheif.so.1 libde265.so libde265.so.0; do
    cp -L "$prefix/lib/$name" "$built/$name"
    strip --strip-unneeded "$built/$name"
  done
}

litert() {
  # v2.22.0
  local commit=b3c3b32d1f3d78ea64e375cf9cd344119e5a4120 delay
  git init -q tensorflow
  for delay in 0 20 60; do
    sleep "$delay"
    git -C tensorflow fetch -q --depth 1 \
      https://github.com/tensorflow/tensorflow.git "$commit" && break
  done
  git -C tensorflow checkout -q "$commit"
  python3 "$here/patch_tflite_version.py" tensorflow 2.22.0
  cmake -S tensorflow/tensorflow/lite/c -B tflite -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DTFLITE_ENABLE_XNNPACK=ON \
    -DTENSORFLOW_SOURCE_DIR="$PWD/tensorflow"
  cmake --build tflite --target tensorflowlite_c
  cp -L tflite/libtensorflowlite_c.so "$built/libtensorflowlite_c-linux.so"
  strip --strip-unneeded "$built/libtensorflowlite_c-linux.so"
}

replace() { # <package> <version> <folder in it> <function> <library>...
  local name=$1 wanted=$2 build=$4 folder lib
  folder="$(package "$name")"
  local target="$folder/$3"; shift 4
  local libs=("${@/#/$target/}")
  if starts_here "${libs[@]}"; then
    echo "$name: its libraries start here"
    return
  fi
  expect "$folder" "$wanted"
  if ! [ -f "$built/${!#}" ]; then
    echo "$name: building $*"
    rm -rf "$work"
    mkdir -p "$built" "$work"
    (cd "$work" && "$build")
    rm -rf "$work"
  fi
  for lib in "$@"; do cp "$built/$lib" "$target/$lib"; done
  if ! starts_here "${libs[@]}"; then
    echo "::error::$name: the libraries built here do not start here"
    exit 1
  fi
  echo "$name: replaced $*"
}

replace heic_native 1.2.0 linux/third_party/lib heif \
  libheif.so libheif.so.1 libde265.so libde265.so.0
replace flutter_litert 4.5.0 linux/lib litert libtensorflowlite_c-linux.so
