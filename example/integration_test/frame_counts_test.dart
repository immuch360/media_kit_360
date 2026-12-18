// The frame counter of the video outputs (IMMUCH360-NOTE.md of media_kit_video, patch 25) in the example app, with a
// real player: how many new video frames each take of the player's texture by Flutter showed (shown, repeated, drawn
// over), mpv's A/V offset, and the Flutter frames of the same span; then, on Windows, the Spatial debug view (the
// disparity map) given up on the way back to flat, so that the next Spatial setup starts on the view.
// Built for Linux on a virtual screen (Mesa's software renderer) and for Windows (ANGLE on the runner's WARP) by
// .github/workflows/ci.yml, from example/:
//   xvfb-run -a -s "-screen 0 1280x800x24" flutter test integration_test/frame_counts_test.dart -d linux
//   flutter test integration_test/frame_counts_test.dart -d windows
// The counts it prints are what this machine did with this clip; they are no measure of a player's smoothness
// elsewhere. Run with another clip and span on a real screen:
//   IMMUCH360_FRAME_CLIP     a video file (default: 6 s of a 320 x 180 bar moving one step a frame, 30 frames a
//                            second, written as a y4m here)
//   IMMUCH360_FRAME_SECONDS  the span counted while the video plays (default 3)
//   IMMUCH360_FRAME_SIZE     the size of the video on screen, WIDTHxHEIGHT (default 320x180)
//   IMMUCH360_FRAME_AO       mpv's audio output for a clip with audio (null on a machine without a sound device,
//                            which still keeps the audio clock): the A/V offset must then be read with the new frames
// The Flutter frames of the span are those whose raster finished between the wall clock times of its two reads; the
// engine reports them late (in batches, about once a second), so the timings are kept 1.5 s after the end read.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// 6 s of a 320 x 180 picture at 30 frames a second, uncompressed 4:2:0: a white bar 8 pixels wide that moves 8
/// pixels at each frame over grey, so that each frame differs from the one before
String _writeBarY4m(String path) {
  const width = 320;
  const height = 180;
  const frames = 180;
  final out = File(path).openSync(mode: FileMode.write);
  try {
    out.writeStringSync('YUV4MPEG2 W$width H$height F30:1 Ip A1:1 C420jpeg\n');
    final chroma = Uint8List(width * height ~/ 4)..fillRange(0, width * height ~/ 4, 128);
    for (var frame = 0; frame < frames; frame++) {
      final luma = Uint8List(width * height)..fillRange(0, width * height, 60);
      final x = (frame * 8) % width;
      for (var y = 0; y < height; y++) {
        luma.fillRange(y * width + x, y * width + x + 8, 235);
      }
      out
        ..writeStringSync('FRAME\n')
        ..writeFromSync(luma)
        ..writeFromSync(chroma)
        ..writeFromSync(chroma);
    }
  } finally {
    out.closeSync();
  }
  return path;
}

String _clip() {
  final given = Platform.environment['IMMUCH360_FRAME_CLIP'];
  if (given != null && given.isNotEmpty) {
    return given;
  }
  return _writeBarY4m('${Directory.systemTemp.path}/frame-counts-bar-6s.y4m');
}

Duration _span() {
  final seconds = double.tryParse(Platform.environment['IMMUCH360_FRAME_SECONDS'] ?? '') ?? 3;
  return Duration(milliseconds: (seconds * 1000).round());
}

/// mpv's audio output asked for a clip with audio, null when none is
String? _audioOutput() {
  final given = Platform.environment['IMMUCH360_FRAME_AO'];
  return given == null || given.isEmpty ? null : given;
}

Size _size() {
  final parts = (Platform.environment['IMMUCH360_FRAME_SIZE'] ?? '').split('x');
  final width = parts.length == 2 ? double.tryParse(parts[0]) : null;
  final height = parts.length == 2 ? double.tryParse(parts[1]) : null;
  return width != null && height != null ? Size(width, height) : const Size(320, 180);
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Frames as in the app: the engine draws the video texture as it comes
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('the new video frames of each take of the texture', (tester) async {
    final clip = _clip();
    expect(File(clip).existsSync(), isTrue, reason: 'the clip $clip');
    final span = _span();
    final size = _size();
    MediaKit.ensureInitialized();
    final player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
    final logs = <String>[];
    final logSubscription = player.stream.log.listen((log) => logs.add('${log.prefix}: ${log.text}'));
    final controller = VideoController(player);
    // The Flutter frames drawn, as the engine reports them (in batches, late by up to about a second): kept, and
    // counted for the span by the wall clock time their raster finished
    final frameTimings = <FrameTiming>[];
    void onTimings(List<FrameTiming> timings) => frameTimings.addAll(timings);
    int wallClock() => DateTime.now().microsecondsSinceEpoch;
    SchedulerBinding.instance.addTimingsCallback(onTimings);
    try {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: ColoredBox(
            color: Colors.black,
            child: Center(
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: Video(controller: controller, controls: NoVideoControls, wakelock: false),
              ),
            ),
          ),
        ),
      );
      await controller.platform.future.timeout(
        const Duration(seconds: 60),
        onTimeout: () => throw StateError('the video output was not made within 60 s'),
      );
      final handle = await player.handle;

      // The video output is made on a thread of its own: until it exists the answer is null
      var first = await VideoFrameCounter.read(handle);
      for (var attempt = 0; attempt < 50 && first == null; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        first = await VideoFrameCounter.read(handle);
      }
      expect(first, isNotNull, reason: 'the plugin of this platform counts the frames of its video outputs');
      expect(first!.started, isTrue, reason: 'the first read starts the counter');

      final audioOutput = _audioOutput();
      if (audioOutput != null) {
        await (player.platform! as NativePlayer).setProperty('ao', audioOutput);
      }
      await player.setPlaylistMode(PlaylistMode.loop);
      await player.open(Media(clip));
      await controller.waitUntilFirstFrameRendered.timeout(const Duration(seconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final spanStart = wallClock();
      final before = (await VideoFrameCounter.read(handle))!;
      await Future<void>.delayed(span);
      final spanEnd = wallClock();
      final playing = (await VideoFrameCounter.read(handle))!;
      // The timings of the span's last frames come in a later batch
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final framesOfSpan = VideoFrameCounter.flutterFramesBetween(frameTimings, spanStart, spanEnd);
      final framesAfter = VideoFrameCounter.flutterFramesBetween(frameTimings, spanEnd, wallClock());
      // ignore: avoid_print
      print('clip $clip, ${size.width.round()}x${size.height.round()} on screen');
      // ignore: avoid_print
      print('playing: ${playing.describe(flutterFrames: framesOfSpan)}');
      // ignore: avoid_print
      print('Flutter frames reported: ${frameTimings.length}, of them $framesAfter drawn after the span');
      expect(playing.started, isFalse);
      expect(
        playing.span.inMilliseconds,
        inInclusiveRange(span.inMilliseconds - 100, span.inMilliseconds + 3000),
        reason: 'the span since the previous read',
      );
      expect(framesOfSpan, greaterThan(0), reason: 'Flutter frames drawn between the two reads, by the wall clock');
      expect(playing.takes, greaterThan(0), reason: 'Flutter took the texture while the video played');
      expect(
        playing.newFrames,
        greaterThanOrEqualTo(span.inSeconds * 5),
        reason: 'new video frames drawn into the texture while the video played',
      );
      expect(playing.shown + playing.repeated, playing.takes, reason: 'each take shown or repeated');
      expect(playing.shown, greaterThan(0));
      expect(
        playing.newFrames + before.pending,
        playing.shown + playing.dropped + playing.pending,
        reason: 'each new frame shown, drawn over or still waiting',
      );
      expect(playing.mostPerTake, greaterThanOrEqualTo(1));
      if (audioOutput != null) {
        expect(
          playing.avSamples,
          greaterThan(0),
          reason: "mpv's A/V offset read with the new frames of a clip with audio",
        );
        expect(playing.avLastMs, isNotNull);
        expect(playing.avLargestMs!.abs(), greaterThanOrEqualTo(playing.avLastMs!.abs()));
      }

      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await VideoFrameCounter.read(handle);
      await Future<void>.delayed(const Duration(seconds: 1));
      final paused = (await VideoFrameCounter.read(handle))!;
      // ignore: avoid_print
      print('paused: ${paused.describe()}');
      expect(paused.newFrames, 0, reason: 'no new video frame while paused');
    } finally {
      SchedulerBinding.instance.removeTimingsCallback(onTimings);
      for (final line in logs.take(40)) {
        // ignore: avoid_print
        print('mpv: $line');
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 100));
      await logSubscription.cancel();
      await player.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  // The Spatial debug view on Windows: SetSpatialDebug is kept by the player, and the way back to flat (the Spatial
  // passes or renderer C turned off) gives it up, so that the next Spatial setup of this pooled player starts on the
  // view, not on the disparity map. The Linux plugin keeps it across flat (not changed by patch 25).
  testWidgets(
    'the debug view given up on the way back to flat',
    (tester) async {
      MediaKit.ensureInitialized();
      final player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
      final controller = VideoController(player);
      try {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            home: Center(
              child: SizedBox(
                width: 320,
                height: 180,
                child: Video(controller: controller, controls: NoVideoControls, wakelock: false),
              ),
            ),
          ),
        );
        await controller.platform.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw StateError('the video output was not made within 60 s'),
        );
        final handle = await player.handle;
        await player.open(Media(_clip()), play: false);
        await controller.waitUntilFirstFrameRendered.timeout(const Duration(seconds: 30));
        const setup = SpatialSetup(adaptiveQuality: false, viewpoint: 0.5, outputWidth: 320, outputHeight: 180);
        // The video output is made on a thread of its own: until it exists the answer is "no video output"
        var on = await SpatialOutput.enable(handle, setup);
        for (var attempt = 0; attempt < 50 && !on.ok && on.reason == 'no video output'; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          on = await SpatialOutput.enable(handle, setup);
        }
        expect(on.ok, isTrue, reason: 'SetSpatial: ${on.reason}');
        expect(await SpatialOutput.setDebug(handle, disparityMap: true), isTrue);
        final debug = (await SpatialOutput.stats(handle))!;
        expect(debug.showDisparity, isTrue, reason: 'the disparity map asked');
        final off = await SpatialOutput.disable(handle);
        expect(off.ok, isTrue, reason: off.reason);
        final flat = (await SpatialOutput.stats(handle))!;
        // ignore: avoid_print
        print('flat again: spatial ${flat.spatial}, disparity map ${flat.showDisparity}');
        expect(flat.spatial, isFalse);
        expect(flat.showDisparity, isFalse, reason: 'the way back to flat gives the debug view up');
        final again = await SpatialOutput.enable(handle, setup);
        expect(again.ok, isTrue, reason: 'SetSpatial again: ${again.reason}');
        final view = (await SpatialOutput.stats(handle))!;
        expect(view.showDisparity, isFalse, reason: 'the next Spatial setup shows the view');
        expect((await SpatialOutput.disable(handle)).ok, isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 100));
        await player.dispose();
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
