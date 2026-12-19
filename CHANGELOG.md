# Changelog

## 1.5.1

- **Windows: the OpenXR loader of the headset view downloaded again after a failure.** With `MEDIA_KIT_360_XR` on, the
  build downloads the `OpenXR.Loader` package in up to four attempts with a pause that doubles (the
  `IMMUCH360_DOWNLOAD_ATTEMPTS` and `IMMUCH360_DOWNLOAD_PAUSE` of the libmpv and ANGLE downloads), each checked by its
  SHA-256 before it takes the package's name (`windows/download_checked.cmake`): one network cut no longer stops the
  Windows build.

- **Linux: no more freeze of the app when no PipeWire server runs (media_kit's IMMUCH360-NOTE.md, patch 2).** Without a
  server, libmpv's PipeWire output started a thread loop and stopped it at once, each time it listed the audio devices
  or opened the audio of a file, and libpipewire 1.6 could lose the wakeup of that stop: mpv's core waited for ever, and
  with it the Dart code of the app, which Flutter 3.47 runs on the window's thread. On Linux a player now asks whether a
  PipeWire server takes a connection, when it is made and when `open` loads a file; when none does (and the user named
  none), it plays through mpv's other outputs (PulseAudio, ALSA, and the others this libmpv has, unless the app set `ao`
  itself) and does not list the audio devices (`audioDevices` stays `[auto]` there), so mpv never starts its PipeWire
  output. The example's integration test `audio_outputs_test.dart`, run by the CI's Linux job, checks that a player
  never tries that output without a server, even with a device of PipeWire's, and makes, plays and disposes 40 players.

- **A frame counter for the video outputs on Windows and Linux (IMMUCH360-NOTE.md, patch 25).**
  `VideoFrameCounter.read(handle)` (`VideoOutputManager.FrameCounts`) tells, since its previous call, how many new
  video frames each take of the player's texture by Flutter showed: takes with a new frame (`shown`) or without
  (`repeated`), new frames drawn over before Flutter took them (`dropped`) and those not taken yet (`pending`), mpv's
  A/V offset read with each new frame, and mpv's drop counts of the file. A player's counter starts at its first read;
  until then it draws as before. Null on macOS. `VideoFrameCounter.flutterFramesBetween` counts the Flutter frames of
  the same span from the engine's `FrameTiming`, by the wall clock time their raster finished. The example's
  integration test `frame_counts_test.dart`, run by the CI on Linux and Windows, plays a clip and checks that the
  counts add up.
- **Windows: the Spatial debug view ends with the Spatial passes (patch 25).** The way back to flat gives up the
  disparity map, so that the next Spatial setup of the same player shows the view until the map is asked for again.
- **The log line of the frame counter** says "1 frame dropped" in the singular.
- **The CI:** the Windows jobs put an `unzip` in front of the PATH for the Flutter action, which the Git Bash of the
  December 2026 Windows images lacks.

## 1.5.0

- **The 360 view on macOS, in Metal (IMMUCH360-NOTE.md, patch 20).** `SetProjection` with an equirectangular frame
  (a 360 video, one eye of a 3D 360 one, a VR180 eye) is drawn on macOS by renderer C's viewport in Metal, from the
  frame mpv drew, read in place (no copy) from the pixel buffers of TextureSW and TextureHW: the eye and the part of
  the sphere it covers, Catmull-Rom while the view rests, four reads where the view shrinks the frame, bilinear while
  it moves, never a texel of the other eye. `ProjectionStats` answers in renderer C's shape, with `copiedFrames` and
  `frameSource`. In Dart, `PluginRenderer.supported` is true on macOS and `PluginTier.startFor` reads Metal's device
  names. The CI draws the views and compares them with a sphere.
- **The Spatial 2.5D passes on Linux (IMMUCH360-NOTE.md, patch 21).** `SetSpatial`, `SetViewpoint`,
  `SetSpatialDebug` and `SpatialStats` answered by the Linux plugin with the passes of Windows
  (`common/renderer/spatial_renderer.cc`, built through libepoxy), on renderer C of patch 19: drawn on Flutter's
  raster thread into the FBO of the texture Flutter shows (a target framebuffer, as renderer C's), a flat stereo
  output at one eye's shape, the settling of a paused picture by a GLib timer. Flat side by side and top and bottom
  videos, VR180 and 3D 360. The CI runs the passes as the Linux plugin builds them (each
  extreme viewpoint against its eye, a 3D 360 frame against renderer C's view of each eye, VR180), and the example's
  integration test plays a stereo clip through them on a virtual screen.
- **Renderer C's stitches of the raw 360 cameras on macOS, in Metal (IMMUCH360-NOTE.md, patch 22).** The fisheye
  pairs (Mei, equidistant, Kannala-Brandt) and the two EAC tracks of a GoPro .360 drawn on macOS by a line by line
  port of `projection_shaders.h` to the Metal Shading Language, with the uniforms the Dart sends, both streams of a
  stacked frame in one player, and the frame capped at the widest texture the device takes. `SetProjection`'s typed
  lists are read by their element type, in the nested map of the uniforms too. `PluginRenderer.stitchSupported` is
  true on macOS. Two streams of one file are stacked side by side by FFmpeg's `hstack` filter, which the macOS libmpv
  of [libmpv-builds](https://github.com/immuch360/libmpv-builds) carries from `libmpv-macos-20261206-4`. The CI draws
  the same fixtures (the app's plans of an Insta360 X3, a DJI Osmo 360, an Insta360 split pair and a GoPro MAX) with
  renderer C and with the Metal port, and compares them picture with picture.
- **The stabilisation of raw 360 videos on macOS (IMMUCH360-NOTE.md, patch 23).** `SetStabilization` answered on
  macOS as on Windows and Linux: `common/renderer/stabilization.h` ported to Swift with the test vectors of its C++
  test, the time of each frame read from mpv before it is drawn (time-pos, container-fps, the target time of
  `MPV_RENDER_PARAM_NEXT_FRAME_INFO`), and the correction drawn by the Metal stitch. TextureHW makes its OpenGL
  context current around that `mpv_render_context_get_info` call and releases it after, as libmpv's `render.h` asks of
  every call on its OpenGL backend, on the worker thread where `render` runs. `ProjectionStats` gains
  `stabilizedFrames`, `frameTime` and `stabilizing` (and `clockFrames`, `clockTargets` on macOS).
  `PluginRenderer.stabilizationSupported` is true on macOS (false on the web, read before `dart:io`), and
  `stabilizationSupportedOn(TargetPlatform)` gives the rule for a system the caller names. The CI compares the
  corrected pictures of the Metal stitch with renderer C's.
- **Linux, a hardware path more often, and the frame source said (IMMUCH360-NOTE.md, patch 24).** The hardware path
  of a video output falls back to an OpenGL ES 2.0 context when any step of it fails in the 3.0 context, before
  mpv's software path. `ProjectionStats` tells `frameSource` on Linux ("TextureGL" or "TextureSW"), with or without a
  projection, and `ProjectionStats.softwareFrames` says it in Dart. `SetSpatial` reads its viewpoint only from
  arguments that are a map. A native test runs the retry, and the example built for Linux reads the frame source.
- **The example:** its Spatial test plays a stereo clip in a 640 x 640 box and keeps one eye's shape (640 x 360), and
  the making of a video output fails within 60 s with its stage named, where it would wait for the job's end.

## 1.4.0, 1 December 2026

- **Renderer C on Linux (IMMUCH360-NOTE.md, patch 19).** The 360 view is drawn on Linux by the pass Windows draws
  (`common/renderer/projection_renderer.cc`, built through libepoxy), in the plugin's isolated EGL context, which now
  asks for OpenGL ES 3.0 first: equirectangular frames (mono, one eye of a stereo frame, VR180), the raw fisheye and
  EAC stitches with both streams in one player, and the stabilisation of raw videos. Two players for one raw file stay
  Windows only (`PluginRenderer.pairingSupported`), as do the Spatial passes and the headset view. The CI runs the
  pass as the Linux plugin builds it on Mesa, and plays two clips in the example on a virtual screen, turns the view by
  known angles with the keys and with a mouse drag, and checks the screenshots against a sphere.
- **The example:** the arrow keys turn the view by 15 degrees, a video loops, and the view, the status and the video's
  area are printed on the standard output.

## 1.3.0, 26 November 2026

- **The Spatial 2.5D passes of renderer C on Windows (IMMUCH360-NOTE.md, patch 17).** The passes of the phones'
  Spatial 2.5D player (each eye, grey, 7 x 7 block matching both ways, left right check, temporal blend, blur,
  synthesis at a viewpoint) drawn by the plugin from renderer C's intermediate texture, with the tiers and the adaptive
  rule of the phones: `VideoOutputManager.SetSpatial`, `SetViewpoint`, `SetSpatialDebug`, `SpatialStats`, and
  `lib/src/spatial_output.dart` on the Dart side. Re-landed from the app's October work on patches 14 to 16: in
  `common/renderer`, the equirectangular eye on the view of patch 15. The CI compiles the passes for Linux with g++ and
  clang, runs the shader test on Mesa (Linux) and in ANGLE (Windows).
- **The Spatial 2.5D passes on macOS, in Metal (IMMUCH360-NOTE.md, patch 18).** The same calls answered on macOS by
  the renderer of the app's iOS Spatial player and its shaders, drawing from the frame mpv drew (OpenGL or software)
  into a pixel buffer Flutter shows: flat and equirectangular eyes, VR180, the tiers and the adaptive rule, the
  redraw of a paused frame, the stats and the probe. The CI type checks the macOS plugin's Swift and runs the passes
  on a Mac runner's Metal device.

### Also in 1.3.0

- **Renderer C's portable files in one folder, no change of behaviour.** `projection_renderer.{h,cc}`,
  `projection_shaders.h`, `projection_view.h` and `stabilization.h` moved from `windows/` to `common/renderer/`
  (IMMUCH360-NOTE.md, patch 16), the first step towards renderer C on Linux. Windows builds them from there. The CI
  now compiles `projection_renderer.cc` against Mesa's EGL and GLES 3 headers on Ubuntu, checks that no Windows
  header enters the folder, and runs a new C++ test of the window's view (`common/renderer/test/projection_view_test.cc`)
  next to the stabilisation test.

## 1.2.0, 15 November 2026

- **Headset view.** In a Windows build with the
  `MEDIA_KIT_360_XR` option of CMake, media_kit_video shows a player in a PC VR headset through OpenXR (SteamVR, Meta
  Horizon Link, Virtual Desktop, Pico Connect): a 360 or 180 video around the head, a flat 2D or 3D film on a screen,
  a test pattern, or a dark room with a status strip the app draws. `lib/xr.dart` (`XrHeadset`): the active runtime
  read from the registry without loading anything, start, the next video or mode with no new session, the strip,
  recentering upright or lying down, a polled state with the controllers' events (play or pause, seek, recenter,
  lying down, leave) and stop codes. Controllers through OpenXR's action system with bindings for the simple, Touch,
  Index, Vive, Microsoft, HP and Pico controllers. Replaces the probe's `XrProbe`. Without the option nothing of it
  is built and every call answers `notInBuild`.
- **Kind 4, the flat pass, in every build.** `ProjectionKind.flat` and `PluginProjection.flat` draw a flat film
  letterboxed (a stereo film's left eye at its seen shape), so a flat player can keep its normal picture while its
  frame goes to the headset. `ProjectionKind` now carries the plugin's numbers (`code`).
- **Review of version 1.** An instance lost while the session is not running (IDLE)
  is seen by xrPollEvent and ends the view with `runtimeLost`, where the view stayed running before. The view holds
  the players' EGL display (`ANGLESurfaceManager::RetainDisplay` and `ReleaseDisplay`), so the last player going
  during a view no longer terminates it under the view. `XrStop`'s thread no longer holds the plugin: a window
  closed while the runtime takes its time drops the answer, and the plugin's destructor ends the view before any of
  its members goes.
- **Tests:** the headset view's portable C++ tests with ASan and UBSan in the analyze job and with MSVC in the
  `windows-xr` job, the Windows tests on the runner (registry, loader, action calls, WARP refused, strip bytes), the
  flat pass in ANGLE, the Dart calls.

## 1.1.1, 13 November 2026

- **libmpv with Dolby TrueHD and PGS subtitles.** media_kit_libs_windows_video now downloads libmpv from the release
  [`libmpv-windows-20261113-2`](https://github.com/immuch360/libmpv-builds/releases/tag/libmpv-windows-20261113-2) of
  [immuch360/libmpv-builds](https://github.com/immuch360/libmpv-builds) (recipe 1.2.0), pinned by the SHA-256 of its
  `SHA256SUMS.txt` (x64 and arm64). Its FFmpeg has the Dolby TrueHD and MLP decoders with the MLP parser, and the
  PGS subtitle decoder: the earlier build opened a TrueHD track, the default audio of most UHD Blu-ray remuxes, and
  played it silent ("ad: Failed to initialize a decoder for codec 'truehd'"), and showed no PGS subtitles. All three
  are LGPL parts of FFmpeg; the DLL stays LGPL-3.0-or-later. Same mpv (`0b7ed670`), FFmpeg (`5b9a3ad7`) and library
  commits as `libmpv-windows-20261110-1`.

## 1.1.0, 12 November 2026

- **Stabilisation of raw 360° videos.** Renderer C turns each frame of a raw fisheye or GoPro EAC video by a rotation
  of its own, from a table the app gives once (`PluginRenderer.setStabilization`, `PluginStabilization`): one
  presentation time and one unit quaternion per frame, the convention of Immuch360's Android player (the point of the
  stitched sphere at direction d is shown at K d). The pass reads the stitch at K^T v; `uStabilize` at 0 keeps every
  caller that knows nothing of it as before. The switch flips without sending the table again, and a paused frame is
  drawn again at once.
- **The time of the frame drawn.** libmpv's render API gives none, so the plugin reads mpv's `time-pos` when mpv hands
  a frame over and corrects it by one frame when the frame's target time (`MPV_RENDER_PARAM_NEXT_FRAME_INFO`) says
  the draw came after the next frame's display time. Measured with frames carrying their index: 3.35% of the draws one
  frame off with `time-pos` alone on Windows, 0.15% with the rule, all of them among the first five draws of a file.
  The target time is in nanoseconds in the libmpv of this repository (mpv `0b7ed670`), in microseconds in older ones:
  both are read.
- **Statistics:** `ProjectionStats.stabilizedFrames`, `frameTime` and `stabilizing`.
- **Tests:** the table lookup, the sign convention (four checks of the Android player ported, fifty random rotations,
  a mutation) and the frame clock in C++ (`windows/test/stabilization_test.cc`, run by the analyze job); the pass
  reading K^T v and never K v in ANGLE (`plugin_shaders_windows_test.dart`, Windows job).

## 1.0.1, 10 November 2026

- **libmpv from libmpv-builds.** media_kit_libs_windows_video now downloads libmpv from the release
  `libmpv-windows-20261110-1` of [immuch360/libmpv-builds](https://github.com/immuch360/libmpv-builds), where the
  recipe moved, pinned by the SHA-256 of its `SHA256SUMS.txt` (x64 and arm64). It is the same mpv (`0b7ed670`) and
  FFmpeg (`5b9a3ad7`) as the release `libmpv-windows-20261009-3` of freeKC/Immuch360 that 1.0.0 pinned, rebuilt from
  the same pinned sources. The README and the Windows notices name the new source.

## 1.0.0, 10 November 2026

The 360° video renderer as Immuch360 Desktop build 24 shipped it on 9 November 2026, out of the Immuch360 repository
with its history.

- **Renderer C on Windows.** media_kit_video's plugin draws the view of a 360°, VR180 or 3D video in one OpenGL ES 3.0
  pass, from the frame mpv draws into an intermediate texture, into the texture the player's `VideoController` already
  gives Flutter. The view is a uniform sent at most once per Flutter frame, bilinear while it moves and Catmull-Rom once
  it rests; a paused video is redrawn without mpv; the swap with Flutter's copy holds the lock for 0.01 ms.
- **Projections.** Equirectangular frames, mono or one eye of a stereo frame over under or side by side, over the
  whole sphere or its front half (VR180); raw dual fisheye videos stitched as they play (Mei, equidistant,
  Kannala-Brandt) and GoPro EAC pairs; the two streams of a raw file in one frame or in two players drawn together.
- **The Dart API** in `package:media_kit_video/sphere.dart`: `PluginRenderer` (attach before the file opens,
  `setView`, `setOutputSize`, `setProjection`, `setTier`, `setPartner`, `stats`, `detach`), `PluginTier` with the start
  tier of the GPU, `RendererProbe` and its verdicts. The app's own types gave way to `PluginStereoLayout`,
  `PluginCoverage` and `PluginGpu`.
- **Fixes carried by the packages**, each described in the package's `IMMUCH360-NOTE.md`: an OpenGL ES 3.0 context
  on Windows, a lost Direct3D device reported to Dart, a texture no longer replaced while Flutter reads it, the first
  texture of a video at the capped size; on Linux, GPU rendering on Flutter 3.38 and later under Wayland and X11 and
  libmpv opened at run time; media_kit's 2026 fixes and the Windows COM fix of media-kit/media-kit#1449.
- **The libmpv build** `libmpv-windows-20261009-3`, pinned by its SHA-256, and downloads checked by their SHA-256 and
  retried after a failure.
- **An example app** for Windows and Linux, and a CI that analyses and tests the packages, builds the example on both
  systems, compiles the passes of renderer C with ANGLE and checks the Linux plugin's EGL context.

This first version draws the view on Windows; Linux has it from 1.4.0, macOS from 1.5.0.
