# AgeLapse patch

This directory is a minimal vendoring of `extended_image_library` 5.0.1 from
pub.dev (archive SHA-256
`1f9a24d3a00c2633891c6a7b5cab2807999eb2d5b597e5133b63f49d113811fe`).
The example is omitted because this copy is used only as a dependency.

AgeLapse makes one change, written by MrRussLuther and taken unmodified from the
open upstream pull request
https://github.com/fluttercandies/extended_image_library/pull/80 (commit
`7f2ae1ecfb27d785955315ec61cbfe45605ee265`): `ExtendedResizeImage` handles
`ResizeImagePolicy.cover`. Flutter 3.52 adds that value, and 5.0.1 does not
compile without a case for it, which breaks every AgeLapse build. The app gets
the package through `wechat_assets_picker` and `extended_image`.

Going back to pub.dev: once a release later than 5.0.1 contains that pull
request (or another case for `cover`), delete this directory and its
`dependency_overrides` entry, then run `flutter pub upgrade
extended_image_library`.
