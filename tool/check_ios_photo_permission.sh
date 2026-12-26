#!/usr/bin/env bash
# Fails when a built iPhone app cannot ask to add photos to the camera roll.
#
# permission_handler_apple compiles its photo code only when it finds the photo
# keys of Info.plist while Xcode resolves the package. When it does not, the
# build still passes and every photo permission request is refused at once.

set -euo pipefail

app_bundle="${1:?usage: check_ios_photo_permission.sh <app-bundle>}"

if [[ ! -d "$app_bundle" ]]; then
  echo "App bundle does not exist: $app_bundle" >&2
  exit 2
fi

for key in NSPhotoLibraryAddUsageDescription NSPhotoLibraryUsageDescription; do
  if ! plutil -extract "$key" raw "$app_bundle/Info.plist" > /dev/null; then
    echo "Info.plist of $app_bundle has no $key" >&2
    exit 1
  fi
done

# The plugin uses this selector only with PERMISSION_PHOTOS=1. Its class
# PhotoPermissionStrategy is there either way, so its name proves nothing.
selector='initWithAccessAddOnly:'

while IFS= read -r -d '' candidate; do
  if file -b "$candidate" | grep 'Mach-O' > /dev/null &&
    grep -aF "$selector" "$candidate" > /dev/null; then
    echo "Photo permission code found in $candidate"
    exit 0
  fi
done < <(find "$app_bundle" -type f -print0)

echo "No photo permission code in $app_bundle: permission_handler_apple was built without PERMISSION_PHOTOS" >&2
exit 1
