## 6.0.0

* **FFmpeg 9.1, stable.** The FFmpeg 9.1 of the betas, now a stable release. Android uses `com.antonkarpenko:ffmpeg-kit-full-gpl:3.0.0`; iOS, macOS, Linux and Windows use the `9.1-full-gpl` release. Coming from FFmpeg 8.1? Read [Migrating from 8.1](README.md#migrating-from-81): HTTPS certificates are now checked, and some `ffmpeg` options are gone.
* **Linux: runs on Ubuntu 24.04** ([#190](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/190)). The bundle used Ubuntu 22.04's codec libraries at their exact versions, so FFmpeg couldn't load where those don't exist, Ubuntu 24.04 included. Now the bundle carries them, and needs only glibc 2.35 or later and what every GTK 3 desktop has. Each library's copyright file is in the bundle's `ffmpeg-kit/LICENSES/bundled/`.
* **Linux and Windows: a session the app holds can still be used after 10 newer ones start** ([#188](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/188)). As on Android, iOS and macOS since the betas, it can be started, queried and completed, and keeps its log lines, statistics and media information. Starting many sessions at once therefore runs every one of them.
* **iOS: the FFmpeg frameworks carry privacy manifests.** Each framework that reads file metadata (`stat` and similar calls) now has a `PrivacyInfo.xcprivacy` that declares it, as App Store Connect requires of a framework that uses these APIs.
* **The 8.1 line has ended.** Versions on FFmpeg 8.1 get no more releases. They have CVE-2026-135709, an out-of-bounds write in FFmpeg's Ogg muxer that FFmpeg 9.1 doesn't have.

## 6.0.0-beta.3

* **Completion callbacks are no longer lost when more than 10 sessions run at once** ([#188](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/188)). FFmpegKit keeps only the 10 newest sessions, and a session that dropped out of that history before it finished never called its completion callback. On Android, iOS, macOS and Windows each lost callback also raised an uncaught `getSession failed.` error. Now every session started asynchronously gets its completion callback once, with the session object the call returned and its start time filled in. After that the session's callbacks are released, so `getCompleteCallback()`, `getLogCallback()` and `getStatisticsCallback()` return null.
* **Android, iOS and macOS: a session the app holds can still be queried after 10 newer ones start** ([#188](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/188)). `getReturnCode()`, `getState()`, `getAllLogs()` and the other getters failed once the session left the history. Now the plugin keeps each session it creates for as long as the app holds the session object, and records its log lines and statistics after it leaves the history. Its native memory, logs included, lasts as long as that object. Linux and Windows aren't covered yet.
* **Linux and Windows: starting a session the history has already dropped now fails instead of doing nothing** ([#188](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/188)). When an app started many sessions at once, for example with `Future.wait`, a session that had left the 10-session history before it started never ran and never called back, although the call succeeded. Now `executeAsync` and the other execute calls fail with an error for such a session, so the app knows it didn't run.
* **Calls made during setup wait for it, and a failed setup runs again** ([#189](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/189)). On Android, a session started while setup was still running could miss its first log lines and statistics, and after a failed setup, log and statistics callbacks stayed silent for the rest of the app's life. A log level the app sets during setup is now kept; `getLogLevel()` returns the new level once `setLogLevel()` completes.
* **Fixed: `thereAreAsynchronousMessagesInTransmit()` threw `MissingPluginException` on every platform** ([#194](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/194)). It now returns `true` or `false`.
* **iOS, macOS, Linux and Windows: the FFmpeg download is checked against a pinned SHA-256.** Each package refuses any other file. With CocoaPods, a mirror that serves a different zip needs `FFMPEG_KIT_IOS_SHA256` or `FFMPEG_KIT_MACOS_SHA256`. Linux and Windows build folders from earlier versions download the libraries again.
* FFmpeg is unchanged: Android still uses `com.antonkarpenko:ffmpeg-kit-full-gpl:3.0.0-beta02`, and iOS, macOS, Linux and Windows the `9.1-beta.1-full-gpl` release.

## 6.0.0-beta.2

* **Android: a failing log or statistics callback no longer crashes the app** ([#177](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/177)). When memory ran low, or when an app's log or statistics callback threw an `Error`, FFmpegKit's callback thread took the whole app down. Now that one log line or statistics update is dropped and a warning goes to logcat.
* **Android: a smaller library.** `com.antonkarpenko:ffmpeg-kit-full-gpl:3.0.0-beta02` leaves out 32-bit x86, which Flutter can't build for, and the ARMv7 build without NEON, which FFmpegKit never loaded; it's 39% smaller. Flutter apps aren't affected. An app that uses the AAR directly on a 32-bit x86 device or emulator can stay on `3.0.0-beta01`.
* iOS, macOS, Linux and Windows are unchanged and still use the `9.1-beta.1-full-gpl` release.

## 6.0.0-beta.1

* **FFmpeg 9.1, a new major version.** Every platform now ships FFmpeg n9.1 (was n8.1.3), with FFmpeg 9's multi-threaded `ffmpeg`. The Dart API is unchanged, but some commands behave differently: read [Migrating from 8.1](README.md#migrating-from-81) before upgrading. Android uses `com.antonkarpenko:ffmpeg-kit-full-gpl:3.0.0-beta01`; the iOS, macOS, Linux and Windows binaries come from the `9.1-beta.1-full-gpl` release.
* **HTTPS certificates are checked by default.** FFmpeg 9 verifies the server's certificate on every `https://` input and output. On iOS and macOS, FFmpegKit checks it against the system's trust store, including user- and MDM-installed certificates. Expired, self-signed and wrong-host certificates now fail; `-tls_verify 0` before an input's `-i` turns the check off for it.
* **Removed `ffmpeg` options:** `-vsync` (use `-fps_mode`), `-map_channel`, `-psnr`, `-top`, `-absf`, `-vbsf`, `-filter_script`, `-filter_complex_script`, `-qphist` and `-adrift_threshold`. `-copytb` is accepted but has no effect. The README lists their replacements.
* **Newer libraries:** GnuTLS 3.8.14, FreeType 2.15.0, HarfBuzz 15.2.0, OpenH264 2.7.0, snappy 1.3.1 and giflib 6.1.3, in the variants that include them.

## 5.0.0

* **Requires iOS 15.0 and macOS 11.0.** The FFmpeg 8.1.3 frameworks are built with Xcode 27, which can't target older versions. Before upgrading, raise the app's deployment target: `platform :ios, '15.0'` in `ios/Podfile` or `platform :osx, '11.0'` in `macos/Podfile`, and the same in the Runner target's build settings. Apps that need older versions can stay on 4.7.2.
* **FFmpeg 8.1.3, rebuilt from source.** Every platform now ships FFmpeg n8.1.3. The Android, iOS and macOS builds compile FFmpeg and the libraries it bundles from source at pinned versions, most of them upgraded. FreeType 2.14.3 and libwebp 1.6.0 replace 2.13.0 (CVE-2025-27363) and 1.3.1 (CVE-2023-4863); GnuTLS 3.8.13 replaces 3.8.9; x265 4.2 replaces 3.4. Android uses `com.antonkarpenko:ffmpeg-kit-full-gpl:2.3.0`.
* **Licence notices in every download.** The Android AAR, the iOS and macOS zips and the Linux bundle now carry a `LICENSES/` folder, as the Windows bundle does. Its `NOTICE.txt` lists FFmpeg, FFmpegKit and each library inside, with its version, licence and source.
* **iOS and macOS: the frameworks come with their dSYMs (#174).** CocoaPods and Swift Package Manager both install them, so archives include them: crash reports symbolicate inside FFmpeg, and App Store uploads carry the FFmpeg frameworks' dSYMs that #64 and #100 found missing.
* **Fixed: rotation metadata (#152, #121, #126).** FFprobe reports each stream's side data again (`side_data_list`), including the display matrix that holds a phone video's rotation, and `-display_rotation`, `-display_hflip` and `-display_vflip` are applied.
* **Fixed: video with no colour information was marked as RGB when encoded.** Players that honour the tag showed H.264 and HEVC output in the wrong colours, VP9 output couldn't be decoded, and VP9 and AV1 encoding failed with newer libvpx and libaom. Such video now stays untagged, as it does with FFmpeg's own command line.
* **Fixed: Linux apps could crash when they exited.** The native library could crash with `SIGSEGV` during exit, after all work was done, and logs and statistics could reach their callbacks up to 100 ms late.
* **Fixed: setting up the iOS frameworks failed with Xcode 26.4.1** (reported on #156 and #157), whose `vtool` rejects the platform number `scripts/setup_ios.sh` passed. It now passes the platform name `iossim`.
* **Fixed: Linux apps couldn't load FFmpegKit's native library.** Since Linux support was added, the plugin looked for `libffmpegkit.so` on the library search path, which in a Flutter Linux app doesn't include the bundle's `lib/` folder for the plugin, so every FFmpegKit call failed unless the app was started with `LD_LIBRARY_PATH` pointing there. The plugin now loads the bundled libraries from its own folder.
* **Fixed: Windows and Linux builds kept the FFmpeg libraries of an earlier plugin version.** The release version and variant were CMake cache entries, which keep their first value in an existing build folder, so after upgrading the plugin, or switching to another of the packages, the app kept the old release's libraries until `flutter clean`. They now come from the installed plugin on every build.
* **Windows: the bundles use the Universal C Runtime (UCRT)** that Windows 10 and later include, instead of `msvcrt.dll`, and their third-party DLLs are updated. `LICENSES/NOTICE.txt` lists each one with its version.
* **Android x86_64: FFmpeg's own x86 assembly is now built in.** It was left out before.
* **New package: `ffmpeg_kit_flutter_new_converter_gpl` (#166).** x264 and x265 plus LAME, Opus, libvorbis, libvpx, libwebp and dav1d: the codecs for converting between common formats, without the rest of `full-gpl`.
* README: FFmpeg 8.1.3, the new minimums, the converter-gpl package, and the libraries the `full` and `full-gpl` builds have.
* Tests: `scripts/tests/test_linux_library_loading.sh` builds a bundle laid out the way Flutter lays one out and checks that the plugin finds its libraries without `LD_LIBRARY_PATH`. `scripts/tests/test_desktop_cmake_release.sh` reconfigures a build folder after a simulated upgrade and checks which release it downloads. `scripts/tests/test_apple_setup.sh` also checks the installed dSYMs.
* Static analysis: the plugin imports `package:flutter/foundation.dart` instead of `package:flutter/material.dart`, which Flutter 3.47 deprecates.

## 4.7.2

* **iOS and macOS with CocoaPods: optional SHA-256 check of the downloaded frameworks (#174).** Set `FFMPEG_KIT_IOS_SHA256` or `FFMPEG_KIT_MACOS_SHA256` to the SHA-256 of the release zip before `pod install`. A zip with another SHA-256 is then refused before it is unpacked, whether it comes from the GitHub release or from a mirror set with `FFMPEG_KIT_IOS_URL` or `FFMPEG_KIT_MACOS_URL`. Without the variable nothing changes. Swift Package Manager builds already check pinned checksums.
* README: describes the check, and no longer says the CocoaPods download is checksum-pinned.

## 4.7.1

* **Fixed: registered pipes could not be used on Windows (#175).** `FFmpegKitConfig.registerNewFFmpegPipe()` returned a path that did not exist, so `File(path).openWrite()` failed with `Cannot open file` and FFmpeg reported `No such file or directory`. `FFmpegKitConfig.writeToPipe` failed the same way. Registered pipes now work as they do on the other platforms: open the path with `File(path).openWrite()` or `File(path).openRead()`, pass it to FFmpeg as an input or an output, and call `FFmpegKitConfig.closeFFmpegPipe` when you are done. FFmpeg receives everything written to the pipe before it sees the end of the input, and `closeFFmpegPipe` lets a transfer that is still running finish. On Windows the path now has the form `\\?\pipe\fk_pipe_...`, because Dart's `File` cannot open `\\.\pipe\` paths. Only the current Windows user can open the pipe, and connections from other machines are refused.
* **Fixed: some invalid input crashed the app on Windows and Linux, and non-ASCII text was mangled (ffmpeg-kit PR #5).** Calls such as `MediaInformationJsonParser.fromWithError('x')`, `MediaInformationJsonParser.from('123')` or `FFmpegKitConfig.setSessionHistorySize` with a size above the limit raised an error inside the native library that ended the app. Now `fromWithError` throws its usual error, `from` returns `null`, and `setSessionHistorySize` keeps the current size. FFmpeg logs, media information and chapter titles keep non-ASCII text such as `RØDE Café ✓` instead of turning it into `?`, and invalid bytes become `U+FFFD`. `FFmpegKitConfig.getLastSession` returns the newest session instead of the oldest. On Linux, media information no longer comes back with `null` streams and chapters.
* The prebuilt FFmpeg 8.1.2 Windows and Linux bundles on the GitHub releases have been rebuilt with these fixes, and existing build directories download them once more. FFmpeg itself is unchanged on both: the same n8.1.2 source and configuration, with the same codecs, filters, formats, protocols and headers. On Windows, the bundled third-party DLLs are updated to current MSYS2 builds, including OpenSSL 3.6.5, x265 4.3, aom 3.15.2, libvpx 1.17.0, dav1d 1.5.4, curl 8.22.0 and libxml2 2.15.4, and the bundle is built with GCC 16.2.0. `libx265`, `libnettle`, `libhogweed` and `libngtcp2_crypto_ossl` have new DLL file names with their new versions; `LICENSES/NOTICE.txt` lists every bundled DLL with its version.

## 4.7.0

* **Requires Flutter 3.41 or later (Dart 3.11).** Apps on an older Flutter keep resolving 4.6.8.
* **iOS and macOS: the Swift package now depends on `FlutterFramework` (#176).** When Flutter builds plugins through Swift Package Manager, the default since Flutter 3.44, it generates a `FlutterFramework` package next to them. Flutter asks plugins to depend on it and says future Flutter versions will require that. CocoaPods builds are unchanged. No changes to the native libraries.
* README: states the Flutter 3.41 minimum, and no longer says Swift Package Manager needs Flutter 3.24.

## 4.6.8

* **Fixed: Windows apps raised an uncaught `FileSystemException` when no log callback was set.** By default, when no log callback is set, the plugin prints FFmpeg's logs to stdout. A Windows app started from Explorer, or from a console without redirected output, has no stdout handle, so the write failed and Dart reported it afterwards as an uncaught `FileSystemException: writeFrom failed ... (OS Error: The handle is invalid, errno = 6)`. Error reporters such as Sentry recorded it once per run, and apps that treat uncaught errors as fatal exited. The plugin now handles the failure and stops printing logs for the rest of the run. Where stdout works, the printed output is unchanged. No changes to the native libraries.
* Tests: `test/ffmpeg_kit_flutter_initializer_test.dart` sends log events to a stdout that fails the same way and checks that no uncaught error is raised.

## 4.6.7

* **Fixed: macOS release builds and App Store archives failed at code signing (#170).** The prebuilt 8.1.2 iOS and macOS framework zips on the GitHub releases, which versions 4.4.2 to 4.6.6 download, contained macOS metadata files (`._*` AppleDouble files) inside every framework. `codesign` refuses to sign a macOS framework with extra files in its root, so macOS builds through CocoaPods failed at the app's CodeSign step with `code object is not signed at all` and `In subcomponent: .../<one of the frameworks>.framework`. iOS builds through CocoaPods still worked, but the files were copied into the app and sealed into its signature. macOS builds that use Swift Package Manager were not affected.
* The release zips have been repacked without those files. Everything else in them is byte-identical, so those versions work once the frameworks are downloaded again: delete `<pub-cache>/hosted/pub.dev/ffmpeg_kit_flutter_new-<version>/macos/Frameworks` (and `ios/Frameworks`), then run `flutter clean` and `flutter build macos --release` (or `ios`) before archiving in Xcode. After `flutter clean`, `flutter pub get` and `pod install` alone are not enough for an Xcode archive. Upgrading to this version also downloads the frameworks fresh, on the next `flutter build`. `scripts/setup_macos.sh` and `scripts/setup_ios.sh` now also delete `._*` files after unzipping, so a zip like that can no longer break a build.
* **Fixed: iOS and macOS crashed with `-[NSNull allKeys]` when the font name map was omitted (#167).** Calling `FFmpegKitConfig.setFontDirectory` or `setFontDirectoryList` without the optional map, or with `null`, aborted the app. Omitting it now behaves like passing an empty map. No changes to the native libraries.
* Maintainers: new `scripts/check_apple_zip.sh`, a release gate for the Apple framework zips. It rejects `._*` and `__MACOSX` entries, missing frameworks and wrong bundle layouts, and checks that the frameworks sign the way CocoaPods and Xcode sign them. `scripts/build_spm_artifacts.sh` now strips `._*` files, runs that gate on the frameworks it packages, zips without extended attributes, and fails if a packed xcframework zip still has `._*` or `__MACOSX` entries.
* Tests: `scripts/tests/test_apple_setup.sh` is an offline regression test that runs the real setup scripts on zips packed the way the affected ones were (#170). `example/integration_test/font_directory_test.dart` calls both methods with and without a map and checks the `fonts.conf` they write (#167).

## 4.6.6

* **Android: the plugin no longer applies the Kotlin Gradle Plugin (#168, #171).** The plugin's Android code is Java only, so `android/build.gradle` no longer applies `kotlin-android` or adds the Kotlin Gradle Plugin to its build script. This removes Flutter's warning that the plugin applies the Kotlin Gradle Plugin (KGP), and fixes the build failure `Failed to apply plugin 'kotlin-android'` in apps that use Android Gradle Plugin 9 with built-in Kotlin (`android.builtInKotlin=true`). Apps on Android Gradle Plugin 8 are unaffected. No changes to the plugin's API or native libraries.
* README: the Android minimum no longer lists a Kotlin version, since the plugin no longer uses Kotlin.

## 4.6.5

* **Android: corrected Maven metadata.** The plugin now depends on `com.antonkarpenko:ffmpeg-kit-full-gpl:2.2.3`. Its native libraries are byte-identical to the previous release (FFmpeg n8.1.2); only the POM changed. The POM no longer describes the libraries as "FFmpeg v8.1.1", and its project and SCM URLs point to the real source repository. No other changes.

## 4.6.4

* **Windows: the bundled DLLs keep ASLR.** Earlier versions ran `editbin` on every bundled DLL to turn off address space layout randomization (`DYNAMIC_BASE`, `HIGH_ENTROPY_VA`) and rebase it below 4 GB. That guarded against MinGW 32-bit pseudo-relocations overflowing when DLLs load far apart, but the published 8.1.2 bundles contain no 32-bit pseudo-relocations, so the DLLs are now shipped exactly as built. Builds also no longer need MSVC's `editbin`. Existing build directories download the bundle once more to replace the previously patched copies.
* If you build against your own bundle (`FFMPEGKIT_LOCAL_DIR`) and need the old behaviour, set `FFMPEGKIT_DISABLE_ASLR=ON`, either as an environment variable before `flutter build windows` or as a CMake cache variable.

## 4.6.3

* **Windows: the app now ships the native libraries' license notices.** The prebuilt FFmpeg 8.1.2 Windows bundle now includes `LICENSES/`, covering FFmpeg, FFmpegKit and every bundled third-party DLL with a link to its exact source. The plugin installs it into `licenses/ffmpeg_kit_flutter_new/` next to your executable. Existing build directories download the bundle once more to pick it up. The DLLs themselves are unchanged.
* **Fixed: native errors bypassed the plugin's error handling.** The async API methods returned the platform call from inside their `try` block without awaiting it, so a `PlatformException` from the native side skipped the `catch` and reached your code unwrapped. They now await it, and these failures arrive as the documented `"<method> failed."` error. If you were catching `PlatformException` from these methods, catch the returned error instead.

## 4.6.2

* **Fixed: Windows build failure `Cannot extract through symlink ... .plugin_symlinks` (#165).** The prebuilt FFmpeg archive was unpacked into the plugin's own source directory. For a package resolved from the pub cache that directory is reached through a symlink, and the extractor refuses to write through it. The archive now unpacks into the application's build directory instead.
* The same change stops the plugin writing ~19 MB of native libraries into the shared pub cache on every platform. `flutter clean` never removed those; to reclaim the space delete `<pub-cache>/hosted/pub.dev/<package>-<version>/{linux,windows}/ffmpeg-kit` or run `dart pub cache repair`. The archive is now fetched once per build configuration rather than once per machine.

## 4.6.1

* **Fixed: `FFmpegKitConfig.getPlatform()` returned `windows` on Linux.** The Linux native layer was reporting the wrong platform name, so any code branching on it took the Windows path. It now returns `linux`. The prebuilt libraries attached to the `8.1.2-<variant>` release have been rebuilt with the fix; nothing else changed.

## 4.6.0

* **Linux support (x86_64).** `flutter run -d linux` and `flutter build linux` now work. Prebuilt FFmpeg **8.1.2** libraries for the `full-gpl` variant are downloaded at build time, the same way the Windows bundle already worked; set `FFMPEGKIT_LOCAL_DIR` (env or CMake cache variable) to build against a self-built bundle instead.
* Linux builds additionally require **`libjson-glib-dev`** (runtime: `libjson-glib`) alongside Flutter's standard Linux prerequisites. It ships with GNOME, so most desktops already have the runtime.

## 4.5.3

* **Fixed: log/statistics/complete callbacks silently dropped in apps with a second `FlutterEngine`** (e.g. a Firebase Messaging background isolate), a 4.4.1+ regression (#163). FFmpegKit's global native callbacks are now registered once and dispatched to every attached engine that is actually listening, instead of being captured by whichever engine attached last. Background-isolate execution (#155) keeps working.

## 4.5.2

* **Fixed: App Store rejection `Invalid architecture ... arm64e slice with the ios 18.5 SDK` (#164).** The iOS device slices of the bundled FFmpeg XCFrameworks are now arm64 only, for both Swift Package Manager (regenerated binary targets + checksums) and CocoaPods (setup script). arm64e was never used by App Store apps, so nothing is lost.

## 4.5.1

* Fixed the iOS/macOS build error `'ffmpegkit/FFmpegKitConfig.h' file not found` (#88). The framework setup scripts now download and install atomically, verify the archive, and never leave an empty `Frameworks/` directory behind after a failed download; the podspec re-runs setup until the frameworks are actually present. On restricted networks, point `FFMPEG_KIT_IOS_URL` / `FFMPEG_KIT_MACOS_URL` at a mirror of the release zip.
* Docs: made the FFmpeg badge a link and tidied the README badges.

## 4.5.0

* **Swift Package Manager support** (iOS & macOS): the plugin now integrates via Flutter's SPM support (`flutter config --enable-swift-package-manager`; enabled by default from Flutter 3.44) as well as CocoaPods. Native FFmpeg frameworks are consumed as prebuilt, checksum-pinned XCFrameworks with a native arm64 iOS-simulator slice, downloaded from the GitHub release.
* iOS/macOS plugin sources moved to the Flutter SPM plugin layout; CocoaPods integration is unchanged (and still supported).
* Example app now includes runtime integration tests (`example/integration_test/`).

## 4.4.2

* Fixes the native binary wiring for the CVE-2026-8461 (MagicYUV / "PixelSmash") security patch: Android now pulls `com.antonkarpenko:ffmpeg-kit-*:2.2.1` and iOS/macOS fetch the FFmpeg 8.1.2 frameworks (the 8.1.2 rebuild was previously only wired for Windows). Please upgrade from any earlier version.

## 4.4.1

* **Security (CVE-2026-8461):** updated **FFmpeg to v8.1.2** (arthenica `n8.1.2`) to fix a heap out-of-bounds write in the MagicYUV decoder ("PixelSmash", CVSS 8.8). All platforms (Android/iOS/macOS/Windows) rebuilt against FFmpeg 8.1.2; no API changes.

## 4.4.0

* Updated **FFmpeg to v8.1.1** (arthenica `n8.1.1`), up from 8.0.0.
* iOS/macOS `.xcframework`s, the Android Maven library (`com.antonkarpenko:ffmpeg-kit-*`), and the Windows binaries are now built against FFmpeg 8.1.1.

## 4.3.2

* Android: broadened the bundled ProGuard/R8 consumer rules to keep **all** `com.antonkarpenko.ffmpegkit.**` classes (plus `-dontwarn`), not just the JNI entry points. Fully prevents R8 from stripping FFmpegKit in release builds — fixes the release-only white screen / `channel-error` (FFmpegKit failing to initialise, which cascades into errors like `shared_preferences` `getAll`). Closes #158.

## 4.3.1

* Android: ship ProGuard/R8 **consumer rules** (`consumer-rules.pro`, applied automatically via `consumerProguardFiles`) that keep the FFmpegKit JNI bindings — `FFmpegKitConfig` native/callback methods and `AbiDetect`. Prevents release-mode crashes such as `Bad JNI version returned from JNI_OnLoad` without requiring any ProGuard rules in your app. Thanks @niclasEX (#133).

## 4.3.0

* Fixed **iOS Simulator on Apple Silicon** (`arm64`) support — required for Xcode 26 / iOS 26+ simulators. Builds previously failed with *"The following target(s) do not support arm64 architecture, which is a requirement for Apple Silicon iOS 26+ simulators"*.
* The downloaded iOS `.framework` bundles are now converted to `.xcframework`s at build time (`scripts/setup_ios.sh`), exposing a native `ios-arm64_x86_64-simulator` slice alongside the `ios-arm64_arm64e` device slice. The simulator `arm64` slice is produced by retagging the device `arm64` slice's Mach-O build-version platform to `iOS-Simulator` via `vtool`.
* The iOS podspec now vendors `.xcframework`s and no longer excludes `arm64` for the simulator (`EXCLUDED_ARCHS[sdk=iphonesimulator*]` is now `i386` only).
* If you previously added `config.build_settings["EXCLUDED_ARCHS[sdk=iphonesimulator*]"] = "arm64"` to your app's `ios/Podfile` `post_install` hook as a workaround, **remove it** — it now prevents the simulator `arm64` slice from linking.

## 4.2.2

* Fixed the Windows release build: `windows/ffmpeg_kit_flutter_plugin_c_api.cpp` included the generated public header from the wrong package directory (`ffmpeg_kit_flutter_new_full` instead of `ffmpeg_kit_flutter_new`), so building the published package on Windows failed to find the header. Thanks [@Nicoeevee](https://github.com/Nicoeevee) ([#159](https://github.com/sk3llo/ffmpeg_kit_flutter/pull/159)).

## 4.2.1

* Fixed iOS/macOS `pod install` failure introduced in 4.2.0: the setup scripts (`scripts/setup_ios.sh`, `scripts/setup_macos.sh`, `scripts/setup_android.sh`) were published with Windows CRLF line endings, causing `/bin/bash^M: bad interpreter: No such file or directory`. Scripts are now forced to LF via `.gitattributes` so the published package is always packaged with Unix line endings (fixes [#153](https://github.com/sk3llo/ffmpeg_kit_flutter/issues/153)).

## 4.2.0

* Added **Windows** support (x86_64) with a genuine `full-gpl` FFmpeg 8.0 build (all 27 external libraries, GPL components enabled).
* Native libraries are downloaded from the `8.0.0-full-gpl` release; for local development point `FFMPEGKIT_LOCAL_DIR` (CMake cache var or environment) at a locally built bundle.
* The bundled MinGW DLLs are rebased/ASLR-adjusted at build time and the full runtime dependency closure (gnutls, gmp, nettle, libxml2, lame, …) is shipped so the plugin loads standalone.

## 4.1.0

* Fixed the FFmpeg 8.0 compatibility issue across all platforms. The problem was that `all_channel_counts` was being set AFTER the filter was created, but FFmpeg 8.0 requires it to be set DURING filter creation.

## 4.0.0

* FFmpeg `v8.0.0` with [all the sweet perks](https://ffmpeg.org/index.html#news)

## 3.2.0

* Upgraded `freetype` from **2.13.0** to **2.13.3**
* Upgraded `harfbuzz` from **8.0.1** to **11.3.3**
* Upgraded `fontconfig` from **2.16.2** to 2.17.1
* Added support for `harfbuzz` library in order to support `drawtext` filter
* Fixed missing `libunibreak` for `libass.sh`

## 3.1.0

* Updated README.md with new package links
* Uploaded new binary with Kotlin 1.8.22
* Downgraded required Kotlin version in `example` project to 1.8.22
* Formatted code

## 3.0.2

* Updated README.md with new package links

## 3.0.1

* Updated README.md with link to Minimal-GPL

## 3.0.0

* FFmpeg `v7.1.1`
* Multiple upgrade of internal libraries:
    - `Nettle` - from `3.8.2` to `3.10.2`
    - `SDL` from `2.0.0` to `3.2.16`
    - `Libxml2` from `2.11.4` to `2.14.0`
    - `SRT` from `1.5.2` to `1.5.4`
    - `Leptonica` from `1.83.1` to `1.85.0`
    - `GnuTLS` from `3.7.9` to `3.8.9`
* Cleaned up iOS and Macos .podspec code
* Bumped Kotlin version to 2.2.0
* Fixed iOS and MacOS dowload scripts and added Videotoolbox support
* New Android Full-GPL Maven Central dependency
* Got rid of obsolete `ffmpeg_kit_flutter_android` package
* Updated `example` project with Hardware, Software and Videotoolbox encoding commands

## 2.0.0

* Uploaded updated Android .aar, compatible with Google 16 KB requirement
* Updated `setup_ios.sh` script
* Removed resource shrinking for Android
* Updated `setup_ios.sh` script
* Updated `setup_android.sh` script to include latest FFmpeg 7.0 kit
* Upgraded `ffmpeg_kit_flutter_android` to 1.7.0
* Merged @nischhalcodetrade fix for .aar post processing

## 1.6.1

* Removed manual packaging of prebuilt dependencies for Android
* Cleaned up unnecessary logs

## 1.6.0

* Added new seamless Android .aar support

## 1.5.0

* Added MacOS support by directly downloading and unpacking frameworks

## 1.4.1

* Updated README.md

## 1.4.0

* Added build.bat jni
* Updated Gradle script in order to be able to download and unpack .aar on Windows.

## 1.3.0

* Moved from FFmpeg `http` to `full_gpl` for Android
* Added downloading and unpacking of 6.0.2 `full-gpl` .aar

## 1.2.1

* Added displaying of Android platform to pub.dev
* Fixed static analysis issues

## 1.2.0

* New example project
* Resurrected Android by creating new `ffmpeg_kit_flutter_android` library with `com.arthenica:ffmpeg-kit-https:6.0-2.LTS` implementation
* iOS deployment target is increased to 14.0
* Upgraded plugin_platform_interface version

## 1.1.0

* Moved from `https` to `full-gpl` binding for MacOS
* Upgraded Flutter and Dart versions

## 1.0.0

* Initial release
* Fixed Android and MacOS bindings
* Upgraded FFmpegKitFlutterPlugin.java to work with Flutter 3.29