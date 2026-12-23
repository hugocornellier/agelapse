# FFmpeg Android Minimal AAR: Research Notes

## Summary

Investigation into reducing the Android FFmpegKit AAR from 108MB to ~10MB by building FFmpeg with `--disable-everything` and only enabling the codecs/filters AgeLapse actually uses.

**Status: in use.** The CI workflow (`build-ffmpeg-android.yml`) builds FFmpeg 9.1 (n9.1) from source and compiles the JNI wrapper from the sk3llo/ffmpeg-kit source, so no pre-built wrapper is needed. The iOS workflow (`build-ffmpeg-ios.yml`) does the same with the wrapper's Apple sources.

### Approach: FFmpeg 9.1 + the sk3llo wrapper

`plugins/ffmpeg_kit_flutter_new` is version 6.0.0 of the pub.dev package of that name. Its native wrapper is the fork at sk3llo/ffmpeg-kit, tag `android-apple-9.1.1` (`WRAPPER_TAG` in the workflows), which targets FFmpeg 9.1 and already uses the `antonkarpenko` package name of `classes.jar`. It compiles against vanilla FFmpeg without changes.

The one patch goes to FFmpeg itself: in `libavutil/log.c`, `static atomic_int av_log_level` becomes `__thread atomic_int av_log_level`, so that sessions running at the same time keep their own log level.

Two things to watch in the wrapper build:

- The wrapper brings its own copy of FFmpeg's `fftools`. Its source folder must come before FFmpeg's on the include path, or `<fftools/...>` headers are taken from FFmpeg and the build fails.
- The FFmpeg version, `WRAPPER_TAG`, the plugin's Dart/Java/Objective-C code and `classes.jar` belong together. Update them in one go.

Every `.so` is linked for 16 KB pages, and the workflow checks it.

## What We Built

### CI Workflow (`build-ffmpeg-android.yml` in agelapse repo)

Successfully builds minimal FFmpeg for 3 Android ABIs (arm64-v8a, armeabi-v7a, x86_64):

```
FFmpeg configure flags:
--disable-everything --disable-doc --disable-programs --disable-autodetect
--enable-encoder=libx264 --enable-encoder=libvpx_vp9
--enable-decoder=png --enable-decoder=wrapped_avframe
--enable-muxer=mp4 --enable-muxer=webm --enable-muxer=matroska
--enable-demuxer=concat --enable-demuxer=image2
--enable-filter=split,format,scale,crop,gblur,overlay,colorchannelmixer,color,drawtext,sendcmd
--enable-libx264 --enable-libvpx --enable-libfreetype --enable-libharfbuzz
--enable-protocol=file --enable-indev=lavfi --enable-zlib
--enable-avdevice  # required: NativeLoader.java hard-loads libavdevice.so
```

### Size Results

| Library (arm64-v8a) | Full-GPL | Minimal | Reduction |
|---|---|---|---|
| libavcodec.so | 21.5 MB | 2.9 MB | 87% |
| libavfilter.so | 10.3 MB | 2.1 MB | 80% |
| libavformat.so | 7.9 MB | 453 KB | 94% |
| libavdevice.so | 55 KB | ~20 KB | 64% |
| **Total AAR** | **108 MB** | **~10 MB** | **91%** |
| **APK (arm64+armv7)** | **~512 MB** | **~370 MB** | **~28%** |

## The Former Blocker: `libffmpegkit.so` (now resolved)

### What It Is

`libffmpegkit.so` is the JNI wrapper that bridges Java/Kotlin (FFmpegKit Flutter plugin) to FFmpeg's C API. It contains:
- JNI method implementations (`Java_com_antonkarpenko_ffmpegkit_*`)
- Vendored `fftools` source code (FFmpeg's command-line tool logic)
- SAF (Storage Access Framework) integration for Android

### Why the Pre-Built Wrapper Couldn't Be Reused

The pre-built `libffmpegkit.so` in the Maven AAR (`com.antonkarpenko:ffmpeg-kit-full-gpl:2.1.0`) was compiled against a **patched FFmpeg 8 fork** (patches not public). Pairing it with our minimal `.so` files failed because the wrapper's vendored `fftools` code references internal FFmpeg symbols removed by `--disable-everything`.

### Resolution

At first (April 2026) the only public wrapper source was arthenica/ffmpeg-kit, which targets FFmpeg 6, and moving it to FFmpeg 8 meant porting 50+ API changes. So AgeLapse built FFmpeg 6.1.2 with the arthenica v6.0.LTS wrapper and two sed patches (JNI class name, SAF off).

The sk3llo fork has since published its wrapper source for newer FFmpeg versions. AgeLapse 2.9.0 moved to it and to FFmpeg 9.1, and the sed patches are gone.

## Key Findings

### NativeLoader.java Hard-Loads 7 Libraries
The AAR's `NativeLoader.java` calls `System.loadLibrary()` for: avutil, swscale, swresample, avcodec, avformat, avfilter, **avdevice**. All 7 must be present as `.so` files or the app crashes with `UnsatisfiedLinkError`. This is why `--enable-avdevice` is mandatory even though AgeLapse doesn't use any devices.

### Gradle Repository Shadowing Is Fragile
A Flutter plugin's `allprojects` block in its `build.gradle` does NOT propagate repositories to the consuming app. The consuming app must independently add the local Maven repo. `exclusiveContent` with `includeGroup`/`excludeGroup` is the correct mechanism but must be set up on BOTH sides.

### The Wrapper Uses 345+ FFmpeg Public API Symbols
All are from the stable public API (av_*, avformat_*, avcodec_*, etc.). `--disable-everything` doesn't remove these; it only removes codec/filter implementations. The ABI incompatibility comes from the vendored `fftools` code using INTERNAL APIs and struct members, not from the public API.

### Android x86/x86_64 Stripping
Adding `packaging { jniLibs { excludes += setOf("lib/x86_64/**", "lib/x86/**") } }` to the release build type in `android/app/build.gradle.kts` strips ~43MB of unused emulator-only native libs from release APKs. Debug builds keep all ABIs for emulator testing.

## References

- Wrapper source in use: https://github.com/sk3llo/ffmpeg-kit
- Original FFmpegKit source (retired): https://github.com/arthenica/ffmpeg-kit
- FFmpeg 7 changelog (API removals): https://ffmpeg.org/index.html#news
- Flutter FFmpegKit fork: https://github.com/hugocornellier/ffmpeg_kit_flutter
- Maven artifact: `com.antonkarpenko:ffmpeg-kit-full-gpl` (3.0.1 for `classes.jar`)
