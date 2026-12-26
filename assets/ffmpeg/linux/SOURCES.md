# FFmpeg for Linux

`ffmpeg` in this folder is FFmpeg 9.1 with x264, x265 4.2, libvpx 1.17.0,
FreeType 2.15.0, HarfBuzz 15.2.0, FriBidi 1.0.18, zlib 1.3.2 and the GNU C
Library inside. Together they are under the GNU General Public License (see
`LICENSE`). `THIRD-PARTY-LICENSES.txt` has the licences of the parts that have
their own.

The exact sources (address, version and hash of each) and the steps to build the
program again are in `tool/ffmpeg_linux/build.sh` of
https://github.com/hugocornellier/agelapse, which
`.github/workflows/build-ffmpeg-linux.yml` runs. The file in the repository was
made by that workflow:

SHA-256: d891637a53b291dce6b9f0fd7acdb32d9b49b2a213db3e5072c8feda45d3f735  ffmpeg
