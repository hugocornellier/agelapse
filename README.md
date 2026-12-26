<p align="center" style="font-size:16px; font-family:Arial, sans-serif;">
  <a href="https://agelapse.com" style="text-decoration:none; font-weight:bold;">DOWNLOAD</a> •
  <a href="https://agelapse.com/docs/intro/" style="text-decoration:none; font-weight:bold;">DOCS</a> •
  <a href="https://agelapse.com/docs/support-and-feedback/" style="text-decoration:none; font-weight:bold;">CONTACT</a>
</p>

<p align="center"> 
<a href="https://github.com/hugocornellier/agelapse/actions/workflows/build.yml"><img src="https://github.com/hugocornellier/agelapse/actions/workflows/build.yml/badge.svg?branch=main&event=push" alt="CI"></a>
<a href="https://github.com/hugocornellier/agelapse/actions/workflows/integration.yml"><img src="https://github.com/hugocornellier/agelapse/actions/workflows/integration.yml/badge.svg?branch=main&event=push" alt="Tests"></a>
</p>

<p align="center">
  <img
    src="https://i.imgur.com/CmsixvW.png"
    alt="Demo animation"
  />
</p>

<p align="center">
  <img
    src="/assets/demo.gif"
    alt="Demo animation"
    width="540"
  />
</p> 

## Overview

**AgeLapse** automates the process of aligning face pictures and creating stabilized aging time-lapses, i.e. "photo-a-day" videos. The application runs natively on desktop (MacOS, Windows, Linux) and on mobile (iOS and Android).

### Installation

Download AgeLapse: [https://agelapse.com](https://agelapse.com)

### How Does It Work? 

AgeLapse takes a raw photo, detects a set of landmarks on the person (eyes for face), and applies affine transformations (scale, rotate, translate) so that those anchors land on fixed “goal” coordinates inside a fixed-size canvas.

## What's New / Changelog

### v2.9.0 (unreleased)

#### New Features
- **Pose, cat and dog models download when you need them.** The app is smaller, and face projects still work with no internet from the first launch. The first time a project needs the pose, cat or dog models, AgeLapse shows the download size and asks. After that they work offline. Settings shows how much space they use and can remove them.

#### Improvements
- Updated detection engine for faces, poses, cats and dogs, and a new desktop camera version.
- Photos that are already stabilized are left as they are. New photos use the updated models.

#### Bug Fixes
- "Save to camera roll" works again on iPhone and Android. If you turned it on earlier, new photos are now copied to your gallery. You can turn it off in Settings > Camera. AgeLapse now asks for permission when it needs it, and tells you if it was refused. On iPhone, copies go to the "AgeLapse Exports" album only if AgeLapse has full access to your photos. Otherwise you find them in Recents.
- The save button in the photo preview said "Saved to Photos" even when the photo was not saved. It now says what happened.
- Settings switches that jumped back after a tap, and settings that did not show the saved value (notifications, watermark opacity, framerate).

### v2.8.0 (December 2026)

#### New Features
- **In-app updates on desktop.** When a new version is out, a small bar at the bottom of the window lets you know. On Windows and Linux (.deb and .tar.gz) one click updates and reopens the app; other installs get a download link. You can dismiss the bar or turn the check off in Settings > Advanced. Nothing about you is sent, and the app works the same with no internet.
- **Smarter daily reminders.** No reminder on days you've already taken your photo.

#### Improvements
- Date Stamp is fast on big projects. Videos with thousands of photos now compile in seconds instead of minutes.
- Cat and dog stabilization ignores other animals in the photo.
- Updated detection engine for faces, poses, hands, cats and dogs.

#### Bug Fixes
- Videos failing to compile with Date Stamp on in larger projects (#76). A failed compile now shows an error instead of quietly starting over.
- Date Stamp failing on Windows when your user folder name has accents or non-Latin letters.
- Date Stamp formats that include a time (like `HH:mm`) breaking the video.
- Date stamps showing the previous photo's date on some frames.
- Zip files being rejected on import.
- Compiled videos playing black until the last few seconds.
- Daily reminders that stopped working after the first launch (#36), and iOS reminders not showing while the app was open.
- Hand-picked faces and manual edits being lost when photos were stabilized again (#35).
- HEIC photos showing a black preview and failing to stabilize on Linux (#41).
- Photos repeated or skipped in fast videos, uneven pacing in slow ones, and the automatic framerate getting stuck.
- The app crashing on every launch after one photo or video crashed it.
- Large imports on Android closing the app partway through (#15).
- Export file names changing with the system language (#68).

### v2.7.0 (August 2026)

#### New Features
- Recently Deleted
  - Deleted photos remain in Recently Deleted for 30 days before being purged.
  - Restore or permanently delete individual photos, selected photos, or the entire trash.

#### Improvements
- ~1.3x faster stabilization on all platforms with identical output
- Manual stabilization edits are now saved and re-used
  - Hand-tuned alignments from the Manual Stabilization page (horizontal/vertical offset, scale, and rotation) now survive a full re-stabilization. Previously they were discarded whenever a settings change re-ran stabilization across every photo.
  - A saved manual edit takes precedence over the automatic alignment and is re-applied on every subsequent re-stabilization, so your adjustments stick.
  - "Stabilize on Other Faces" is remembered too: the specific face you pick is stored per photo and automatically re-selected on every later re-stabilization, at any resolution.
  - Changing the output resolution rescales saved manual edits proportionally instead of throwing them away. They are only recomputed from scratch when a change would invalidate them (aspect ratio, eye offsets, or project orientation).
- New Inspection Mode setting: images-per-row control (1-4)
  - Previously, Inspection Mode locked the grid at 2 images per row. The user can now select between 1-4.
  - Available both in the inspection toolbar and as a synced Gallery setting
- Maintain a shared scroll position across stabilized and raw tabs

#### Bug Fixes
- Fix re-importing a previously deleted photo being blocked by duplicate fingerprint checks.
- Fix inspection guidelines and thumbnails being cropped or misaligned for custom (WIDTH×HEIGHT) resolutions.
- Fix several crashes and memory leaks (video player teardown, concurrent re-stabilization, and disposed-widget callbacks).
- Fix macOS window traffic-light buttons sitting too high until the window was focused.

For previous releases, see the [full changelog](https://agelapse.com/docs/changelog/).

## Platform Support

| Platform | x86_64 | arm64 | Package              |
|----------|--------|-------|----------------------|
| Windows  | ✅     |       | `.exe`               |
| macOS    | ✅     | ✅    | `.app`               |
| Linux    | ✅     |       | `.deb` or `.flatpak` |
| iOS      |        | ✅    | App Store            |
| Android  | ✅     | ✅    | `.apk`               |

The `.deb` and `.tar.gz` need Ubuntu 22.04, Debian 12 or another system with glibc 2.35 or newer. The `.flatpak` does not.

## Development Setup

- To run the application in a development environment, refer to the [AgeLapse Documentation (Dev Setup)](https://agelapse.com/docs/dev-setup/).

## Resources

- **Documentation:** https://agelapse.com/docs/intro/
- **Demo Video:** [https://www.youtube.com/watch?v=vMOWSAHdwhA](https://www.youtube.com/watch?v=vMOWSAHdwhA)
- **Contact:** For suggestions, feature requests or bug reports: 
  - Email **agelapse@gmail.com**, or open an [issue](https://github.com/hugocornellier/agelapse/issues) on GitHub.

## Contributions

Contributions to AgeLapse are welcome. Please follow these steps:

1. Fork the repository
2. Create a new branch for your feature or bug fix
3. Make your changes with descriptive commit messages
4. Push your changes to your forked repository
5. Open a pull request explaining your changes
