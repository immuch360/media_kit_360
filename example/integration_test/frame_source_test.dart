// How mpv hands the Linux plugin its frames (IMMUCH360-NOTE.md of media_kit_video, patch 24), in the example app
// built for Linux with real players on a virtual screen (Mesa's software renderer in CI): ProjectionStats says
// "TextureGL" for an output drawn by mpv's OpenGL renderer in the isolated EGL context, and "TextureSW" for one drawn
// by mpv's software render API (a computer without a usable EGL context, or hardware acceleration turned off, as this
// test does). The Immuch360 app reads it: mpv's software path draws at most 1920 x 1080 and runs none of mpv's scalers,
// so the app's "Sharper picture" can do nothing there and says so. A flat player, no projection asked.
// Run by the Linux job of .github/workflows/ci.yml, from example/:
//   xvfb-run -a -s "-screen 0 1280x800x24" flutter test integration_test/frame_source_test.dart -d linux

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// 2 s of a grey 320 x 180 picture at 15 frames a second, uncompressed 4:2:0
String _writeGreyY4m(String path) {
  const width = 320;
  const height = 180;
  final out = File(path).openSync(mode: FileMode.write);
  try {
    out.writeStringSync('YUV4MPEG2 W$width H$height F15:1 Ip A1:1 C420jpeg\n');
    final luma = Uint8List(width * height)..fillRange(0, width * height, 120);
    final chroma = Uint8List(width * height ~/ 4)..fillRange(0, width * height ~/ 4, 128);
    for (var frame = 0; frame < 30; frame++) {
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

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  for (final hardware in [true, false]) {
    testWidgets('the frame path of a flat player with hardware acceleration ${hardware ? 'on' : 'off'}', (
      tester,
    ) async {
      final clip = _writeGreyY4m('${Directory.systemTemp.path}/frame-source-grey.y4m');
      MediaKit.ensureInitialized();
      final player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
      final controller = VideoController(
        player,
        configuration: VideoControllerConfiguration(enableHardwareAcceleration: hardware),
      );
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
        // The stage named, so that an output that never comes fails in a minute with its place (the hang of plugin CI
        // run 47579956145 was in libmpv's PipeWire output, where no Dart timeout can fire: media_kit's
        // IMMUCH360-NOTE.md, patch 2)
        await controller.platform.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw StateError('the video output was not made within 60 s'),
        );
        final handle = await player.handle;
        await player.open(Media(clip));
        await controller.waitUntilFirstFrameRendered.timeout(const Duration(seconds: 30));
        ProjectionStats? stats;
        for (var attempt = 0; attempt < 50 && stats == null; attempt++) {
          stats = await ProjectionOutput.stats(handle);
          if (stats == null) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
        }
        // ignore: avoid_print
        print(
          'hardware acceleration ${hardware ? 'on' : 'off'}: frameSource ${stats?.frameSource}, '
          'software frames ${stats?.softwareFrames}',
        );
        expect(stats, isNotNull, reason: 'the stats of the video output');
        expect(stats!.enabled, isFalse, reason: 'no projection asked');
        expect(stats.frameSource, hardware ? 'TextureGL' : 'TextureSW');
        expect(stats.softwareFrames, !hardware);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 100));
        await player.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
