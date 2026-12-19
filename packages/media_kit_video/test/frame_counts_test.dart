// The Dart side of the frame counter of the video outputs (packages/media_kit_video/lib/src/frame_counts.dart,
// IMMUCH360-NOTE.md patch 25), without the plugin: the call put on the channel, the counts read back, the line of a
// log, and a platform whose plugin does not count (macOS, or a plugin older than the counter).

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.alexmercerind/media_kit_video');
  final calls = <MethodCall>[];
  Object? answer;

  void answerWith(Object? value) {
    answer = value;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return answer;
    });
  }

  setUp(calls.clear);

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('the counts of a span, read for one player', () async {
    answerWith({
      'armed': true,
      'spanMs': 2000.0,
      'takes': 120,
      'newFrames': 61,
      'shown': 59,
      'repeated': 61,
      'dropped': 1,
      'pending': 1,
      'mostPerTake': 2,
      'avSamples': 61,
      'avLastMs': 2.5,
      'avMeanMs': 1.26,
      'avLargestMs': -8.0,
      'frameDropCount': 3,
      'decoderFrameDropCount': 0,
      'voDelayedFrameCount': 4,
      'mistimedFrameCount': 5,
    });
    final counts = await VideoFrameCounter.read(42);
    expect(calls.single.method, 'VideoOutputManager.FrameCounts');
    expect(calls.single.arguments, {'handle': 42});
    expect(counts, isNotNull);
    counts!;
    expect(counts.started, isFalse);
    expect(counts.span, const Duration(seconds: 2));
    expect(counts.takes, 120);
    expect(counts.newFrames, 61);
    expect(counts.shown, 59);
    expect(counts.repeated, 61);
    expect(counts.dropped, 1);
    expect(counts.pending, 1);
    expect(counts.mostPerTake, 2);
    expect(counts.avSamples, 61);
    expect(counts.avLastMs, 2.5);
    expect(counts.avMeanMs, 1.26);
    expect(counts.avLargestMs, -8.0);
    expect(counts.frameDropCount, 3);
    expect(counts.decoderFrameDropCount, 0);
    expect(counts.voDelayedFrameCount, 4);
    expect(counts.mistimedFrameCount, 5);
    expect(
      counts.describe(flutterFrames: 125),
      '125 Flutter frames in 2.0 s; the texture taken 120 times: 59 with a new video frame, 61 without one; 61 new '
      'video frames drawn into it; 1 drawn over before Flutter took it, 1 waiting for the next take; at most 2 in one '
      'take; A/V offset last 2.5 ms, mean 1.3 ms, largest -8.0 ms (61 readings); mpv since the file opened: 3 frames '
      'dropped, 0 dropped by the decoder, 4 delayed, 5 mistimed',
    );
  });

  test('the first read starts the counter', () async {
    answerWith({'armed': false, 'spanMs': 0.0, 'takes': 0, 'newFrames': 0});
    final counts = (await VideoFrameCounter.read(7))!;
    expect(counts.started, isTrue);
    expect(counts.takes, 0);
    expect(counts.avSamples, 0);
    expect(counts.avMeanMs, isNull, reason: 'no reading of the offset');
    expect(counts.frameDropCount, isNull, reason: 'mpv did not say');
    expect(counts.describe(), 'the counter starts now');
  });

  test('a span without audio has no offset, and the line says so', () async {
    answerWith({
      'armed': true,
      'spanMs': 1000.0,
      'takes': 30,
      'newFrames': 30,
      'shown': 30,
      'repeated': 0,
      'dropped': 0,
      'pending': 0,
      'mostPerTake': 1,
      'avSamples': 0,
    });
    final counts = (await VideoFrameCounter.read(7))!;
    expect(counts.avLastMs, isNull);
    expect(
      counts.describe(),
      'the texture taken 30 times in 1.0 s: 30 with a new video frame, 0 without one; 30 new video frames drawn into '
      'it; 0 drawn over before Flutter took it, 0 waiting for the next take; at most 1 in one take; no A/V offset (no '
      'audio, or mpv gave none)',
    );
  });

  test('a frame waiting at the previous read is taken in this span: the line gives no sum it does not hold', () async {
    // As the Windows job of run 50085454873 gave it: 90 new frames drawn in the span, 91 takes with a new frame (the
    // one waiting at the read before)
    answerWith({
      'armed': true,
      'spanMs': 3000.0,
      'takes': 91,
      'newFrames': 90,
      'shown': 91,
      'repeated': 0,
      'dropped': 0,
      'pending': 0,
      'mostPerTake': 1,
      'avSamples': 0,
    });
    final counts = (await VideoFrameCounter.read(7))!;
    expect(
      counts.describe(flutterFrames: 294),
      '294 Flutter frames in 3.0 s; the texture taken 91 times: 91 with a new video frame, 0 without one; 90 new video '
      'frames drawn into it; 0 drawn over before Flutter took it, 0 waiting for the next take; at most 1 in one take; '
      'no A/V offset (no audio, or mpv gave none)',
    );
  });

  test('one frame dropped by mpv: the line says it in the singular', () async {
    answerWith({
      'armed': true,
      'spanMs': 1000.0,
      'takes': 30,
      'newFrames': 30,
      'shown': 30,
      'repeated': 0,
      'dropped': 0,
      'pending': 0,
      'mostPerTake': 1,
      'avSamples': 0,
      'frameDropCount': 1,
      'decoderFrameDropCount': 0,
      'voDelayedFrameCount': 0,
      'mistimedFrameCount': 0,
    });
    final counts = (await VideoFrameCounter.read(7))!;
    expect(
      counts.describe(),
      'the texture taken 30 times in 1.0 s: 30 with a new video frame, 0 without one; 30 new video frames drawn into '
      'it; 0 drawn over before Flutter took it, 0 waiting for the next take; at most 1 in one take; no A/V offset (no '
      'audio, or mpv gave none); mpv since the file opened: 1 frame dropped, 0 dropped by the decoder, 0 delayed, 0 '
      'mistimed',
    );
  });

  test('no video output: null', () async {
    answerWith(null);
    expect(await VideoFrameCounter.read(3), isNull);
  });

  test('a plugin that does not count: null, not an error', () async {
    // No handler on the channel: the engine answers as for a method no plugin implements
    expect(await VideoFrameCounter.read(3), isNull);
  });

  test('the Flutter frames of a span: those whose raster finished between the wall clock times of its two reads', () {
    // The engine hands the timings over late (about once a second in a release build, in batches): the frames the
    // timings report after the end read may belong to the span, and the frames of the batch before the start read do
    // not. 60 frames a second, the reads at 1 s and at 6 s: 300 frames, whatever batch brought them.
    const origin = 1800000000000000;
    FrameTiming frame(int wall) => FrameTiming(
          vsyncStart: 0,
          buildStart: 100,
          buildFinish: 1100,
          rasterStart: 1200,
          rasterFinish: 3200,
          rasterFinishWallTime: wall,
        );
    final timings = [for (var index = 1; index <= 7 * 60; index++) frame(origin + index * 1000000 ~/ 60)];
    expect(VideoFrameCounter.flutterFramesBetween(timings, origin + 1000000, origin + 6000000), 300);
    expect(VideoFrameCounter.flutterFramesBetween(timings, origin + 6000000, origin + 1000000), 0);
    expect(VideoFrameCounter.flutterFramesBetween(const [], origin, origin + 6000000), 0);
  });
}
