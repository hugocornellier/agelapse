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

### v2.8.0 (unreleased)

#### New Features
- In-app updates on desktop. When a newer release exists, a slim bar at the bottom of the window says so.
  - "Update and relaunch" downloads the release, checks its SHA-256, installs it and reopens the app (Windows installer, Linux .deb and Linux .tar.gz bundle). On macOS and other kinds of install, "Download" opens the release page instead.
  - The bar can be dismissed, which hides that version for good, and Settings > Advanced > "Check for updates" turns the check off.
  - The check is one request to GitHub after the window is up. Nothing about you or your computer is sent, and a computer with no connection starts exactly as before, with no message. The Mac App Store, Flathub, iOS and Android builds never check.
- Daily reminders now skip days you've already taken your photo. Once a photo dated today is in, taken in the app or imported, today's reminder is skipped and the next one comes tomorrow. Deleting that photo before the reminder time brings today's reminder back.

#### Improvements
- Detection engine update: face, pose, hand, cat and dog detection now share flutter_litert 3.9.0 (one runtime for every detector) with the animal_detection 4.1.0 species classifier behind cat and dog.
  - Cat and dog stabilization only keeps detections the species classifier agrees are a cat or a dog. Other animals the body detector finds are skipped instead of being stabilized as if they were the pet.
- Date Stamp no longer slows down as a project grows. A video with thousands of dated photos used to take minutes to compile, or crash; 5,000 dates now compile in seconds on Windows, macOS and Linux, with the same picture as before.
- Builds with Xcode 27 (iOS 15.5 and macOS 12 deployment targets) on Flutter 3.47.5.

#### Bug Fixes
- Fix the video compile failing with Date Stamp on once a project had more than about 100 dated photos on Windows, or about 450 on Linux (#76). Progress went back to 0% with no message. A failed compile now also shows an error instead of failing silently.
- Fix Date Stamp failing on Windows when the user folder name has an accent or non-Latin letters.
- Fix a custom Date Stamp format with a time (such as `HH:mm`) breaking the video compile or drawing the wrong text.
- Fix zip files being rejected on import ("No supported image files found") since 2.5.0. A picked or dropped `.zip` is extracted and its photos imported again.
- Daily reminders stopped working after the first launch: changing the reminder time or turning reminders back on silently failed in every launch after the one that created the project, and reminders never worked at all on devices reporting a legacy time zone name such as `Asia/Calcutta`. Reminders are now checked and rescheduled on every launch (so a reminder that was lost comes back after updating, without touching settings), turning reminders on restores them for every project, the Notifications settings show when the next reminder is due or why none can be shown, and a device that refuses exact alarms gets an inexact reminder instead of none.
- Fix reminders on iOS being dropped when they arrived while AgeLapse was open. They now show like any other notification.
- Fix HEIC photos (and any photo whose file name ends in an upper-case extension such as `.HEIC` or `.JPG`) importing with a thumbnail but then showing a black preview, failing to stabilize and reporting "Could not load photo file" on Linux (#41). The raw file was saved with the picked file's extension case while its record used lower case, which only a case-sensitive file system tells apart (Linux, Android and iOS; macOS and Windows were never affected). Photos an earlier version left in that state are renamed on the next launch and stabilized.
- Fix date stamps showing the previous photo's date on some frames (at the default 14 FPS, 8 photos out of every 20 were affected).
- Fix photos being repeated or skipped in videos compiled above 25 FPS, and uneven pacing below 10 FPS. Every photo now gets the same number of frames and the video is exactly photos / FPS long.
- Fix the automatic framerate locking itself in after the first compile (often at 3 FPS from a two-photo project) instead of adjusting as photos are added.
- The Framerate setting's help text now says what the setting does: photos shown per second, so higher is faster and shorter, not smoother and larger.
- Fix the app crashing on every launch when a photo or a video compile crashed it. AgeLapse resumes unfinished stabilization and compiles on launch, so a crash used to repeat each time it was opened. Now, if the app closes twice while stabilizing the same photo, that photo is marked as failed (manual stabilization still works) and the rest carry on. If it closes during two compiles in a row, auto-compile pauses for that project until a compile finishes or the app is updated, and the video page explains why and still offers Compile Video.
- Fix importing a few hundred photos at once on Android getting the app killed part way through stabilization, left showing "stabilizing" with little progress (#15). Two Android-only faults lined up: the face embedding saved for the project was read back with a few extra values, so matching the right face in any photo with more than one face failed every time (stabilization quietly fell back to a face picked without matching), and each of those failures threw away a face detector without shutting it down, leaking its isolate and models (about 150 MB) until the system killed the app after one to two hundred photos. Embeddings are now read back exactly, face matching works on Android, and a detector that fails is shut down before a new one starts, so memory stays flat through a large import.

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
