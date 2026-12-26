# AgeLapse Flatpak Packaging

This directory contains everything needed to build and publish AgeLapse as a Flatpak.

## Prerequisites (on Linux)

```bash
# Install Flatpak and flatpak-builder
sudo apt install flatpak flatpak-builder

# Add Flathub repo
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo

# Install the SDK and runtime
flatpak install flathub org.freedesktop.Platform//26.08 org.freedesktop.Sdk//26.08
```

## Building

### Step 1: Build the Flutter app

```bash
cd /path/to/agelapse
flutter build linux --release
```

### Step 2: Copy the bundle to flatpak directory

```bash
cp -r build/linux/x64/release/bundle flatpak/bundle
```

### Step 3: Build the Flatpak

```bash
cd flatpak

# Build (first time takes a while, downloads dependencies)
flatpak-builder --force-clean build-dir com.hugocornellier.agelapse.yaml

# Or with ccache for faster rebuilds:
flatpak-builder --force-clean --ccache build-dir com.hugocornellier.agelapse.yaml
```

### Step 4: Test locally

```bash
# Run directly from build directory
flatpak-builder --run build-dir com.hugocornellier.agelapse.yaml agelapse

# Or install locally for full testing
flatpak-builder --user --install --force-clean build-dir com.hugocornellier.agelapse.yaml
flatpak run com.hugocornellier.agelapse
```

### Step 5: Create distributable bundle (optional)

```bash
# Create a repo
flatpak-builder --repo=repo --force-clean build-dir com.hugocornellier.agelapse.yaml

# Create a single-file bundle
flatpak build-bundle \
  --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo \
  repo agelapse.flatpak com.hugocornellier.agelapse
```

## Publishing to Flathub

1. Fork https://github.com/flathub/flathub
2. Create a new branch
3. Copy `com.hugocornellier.agelapse.flathub.yaml` to the repo root as
   `com.hugocornellier.agelapse.yaml`, with `ffmpeg.yaml` next to it
4. Submit a Pull Request
5. Wait for review (typically 1-2 weeks)

The Flathub manifest fetches everything from URLs. After a release, point its
bundle at that release and update the hashes. `generate-hashes.sh` prints them.
It needs 2.9.0 or later: older versions ask for an encoder `ffmpeg.yaml` does
not have.

## FFmpeg

AgeLapse exports videos with its own FFmpeg, built by `ffmpeg.yaml` and
installed as `/app/bin/ffmpeg`. The one in the runtime cannot draw date stamps,
and its H.264 and HEVC encoders change from one runtime to the next.
It holds only what the app uses. An export that needs another filter, encoder
or format has to add it to `ffmpeg.yaml` too.

Videos are played, and RAW photos read, with the libraries of the runtime.

## Files in this directory

- `com.hugocornellier.agelapse.yaml` - Main Flatpak manifest
- `com.hugocornellier.agelapse.flathub.yaml` - The same for Flathub
- `ffmpeg.yaml` - FFmpeg, x264 and x265, used by both manifests
- `com.hugocornellier.agelapse.desktop` - Desktop entry file
- `com.hugocornellier.agelapse.metainfo.xml` - AppStream metadata (for software centers)
- `agelapse.sh` - Wrapper script that starts the app
- `icons/` - Application icons (128x128, 256x256)
- `bundle/` - Flutter build output (created by build script)

## Testing checklist

- [ ] App launches
- [ ] Camera works (requires real webcam)
- [ ] Can import photos from ~/Pictures
- [ ] Can export video to ~/Downloads
- [ ] FFmpeg encoding works, with a date stamp and a watermark (check logs)
- [ ] HEIC import works
- [ ] Notifications work
- [ ] File picker works

## Troubleshooting

### FFmpeg not found
The app uses `/app/bin/ffmpeg`. Check:
```bash
flatpak run --command=/app/bin/ffmpeg com.hugocornellier.agelapse -version
```

### Permission denied errors
Check that the manifest has the required permissions:
- `--filesystem=xdg-download:rw` for Downloads
- `--device=all` for camera
- `--filesystem=xdg-pictures:ro` for importing photos

### Check app logs
```bash
flatpak run com.hugocornellier.agelapse 2>&1 | tee agelapse.log
```
