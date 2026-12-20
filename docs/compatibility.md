# builds and platform compatibility

## platforms

| platform      | playback engine         | audio                  | tested / target                                                      |
| ------------- | ----------------------- | ---------------------- | -------------------------------------------------------------------- |
| webOS         | FFmpeg + Starfish       | AAC-LC (ADTS)          | LG B9 (webOS 4.9), UJ630V (webOS 3.5); webOS 5.x via `webos_foreign` |
| Android TV    | Media3 (ExoPlayer)      | Opus (AAC-LC fallback) | Android 10+ (`arm64-v8a`, `armeabi-v7a`)                             |
| Linux desktop | libmpv (embedded GLES2) | Opus (AAC-LC fallback) | Wayland `x86_64` and `arm64`                                         |
| Odroid N2+    | libmpv (DRM/KMS + V4L2) | Opus (AAC-LC fallback) | Arch Linux ARM `aarch64`                                             |

on webOS, LeanTube uses app id `org.hyperpuncher.leantube` and does not replace
either installed YouTube app. live streams remain unsupported.

## build and package

run `just setup` once for the webOS ARM32 soft-float toolchain and `just setup-android`
for the Android SDK/NDK. all build and package recipes run without device access:

| task                                      | output                                                 |
| ----------------------------------------- | ------------------------------------------------------ |
| `just build` / `just build linux release` | host Linux binary in `build/linux-<arch>/<profile>/`   |
| `just build arm64 release`                | Odroid `arm64` binary in `build/linux-arm64/release/`  |
| `just build webos release`                | webOS IPK in `build/webos/release/`                    |
| `just build android release`              | Android TV APK in `build/leantube-android-release.apk` |
| `just deb` / `just rpm`                   | Linux `.deb` and `.rpm` packages in `build/`           |
| `just install webos                       | odroid                                                 | android [dev | release]`                                                  | install an existing artifact to a device |
| `just release patch                       | minor                                                  | major`       | run checks/tests, bump `app/appinfo.json`, commit, and tag |

## image cache

the app defaults to a 64 MiB disk image cache (separate from the 64 MiB decoded
texture cache in RAM). override the disk limit at build time with
`IMAGE_CACHE_MIB=<0..256>`. zero disables new disk image writes.

## webOS firmware compatibility

one binary covers all tested webOS versions; runtime probes select behavior by
available APIs rather than TV model:

- **video plane**: `libAcbAPI` is loaded with `dlopen`. webOS 5+ removed it and
  exports a `webos_foreign` window instead (`option.windowId` in Starfish load).
- **window**: created without high pixel density because webOS 3.5 rejects
  `wl_surface.set_buffer_scale`.
- **seat**: `wl_seat` binds at protocol version 1 everywhere (version 4 broke
  key delivery on UJ630V).
- **codec limits**: queried from firmware via `videoLimits`, falling back to
  H.264 1080p60 and VP9 (including Profile 2 HDR10) 2160p60. AV1 is excluded
  when absent (UJ630V accepts AV1 but renders black). if the decoder rejects an
  HDR stream before its first frame (60UH8507-ZA, webOS 3.4.3), the video
  reloads in SDR at the same position and HDR stays off for the session.
- **video metadata**: ACB `setMediaVideoData` includes `pixelAspectRatio` and
  `data3D`. webOS 3.4 rejects it without them (`ERROR_06`) and leaves the video
  plane black.
- **seek**: plain integer milliseconds on every firmware (webOS 3.5 parses with
  `g_ascii_strtoll` and rejects JSON).
- **C++ / EGL runtime**: Starfish C++ string ABI is selected by symbol lookup;
  the SDK dual-ABI `libstdc++.so.6` is bundled, and older firmware uses an
  app-private `.so.1` alias to the TV's installed EGL adapter.
- **SDK upload patch**: `patches/@webos-tools%2Fcli@3.2.6.patch` keeps stream
  transfer for `ares-install` instead of SFTP, avoiding `Unable to exec` on B9.

### contributor test results (UJ630V, webOS 3.5)

- grid navigation, search, OK/Back, pause/resume, 10s seeks, and clean exit worked.
- H.264 1080p60, VP9 2160p60 SDR, and VP9.2 HDR10 2160p60 decoded at real time
  with 0 dropped frames and matching source frames; AV1 rendered black.
