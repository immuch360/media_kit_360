/// Immuch360: the frame counter of the video outputs (IMMUCH360-NOTE.md, patch 25), on Windows and Linux.
///
/// How many new video frames each Flutter frame shows. Flutter takes a player's texture once for each of its frames
/// that paints it after the plugin marked a new picture; between two takes mpv drew no new video frame into it (the
/// take repeats the frame shown), one (shown), or several (the newest shown, the others drawn over and never seen).
/// mpv's own counts of the file (frame-drop-count and the others) and its A/V offset (avsync, read with each new
/// frame) come with them. The counter of a player starts at the first [VideoFrameCounter.read]: until then the player
/// draws exactly as before. It counts what reaches the texture, not what the screen showed (the compositor of the
/// system may still repeat or skip a frame of Flutter); with the number of Flutter frames of the same span (the app's
/// FrameTiming), it tells how many Flutter frames showed no new video frame. The Flutter frames of a span are those
/// whose raster finished between the wall clock times of its two reads ([VideoFrameCounter.flutterFramesBetween]): the
/// engine hands the timings over late, in batches, so the frames reported while a span lasts are not its frames.
library;

import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The counts of one span: since the previous [VideoFrameCounter.read] of the same player
@immutable
class VideoFrameCounts {
  const VideoFrameCounts({
    required this.started,
    required this.span,
    this.takes = 0,
    this.shown = 0,
    this.repeated = 0,
    this.newFrames = 0,
    this.dropped = 0,
    this.pending = 0,
    this.mostPerTake = 0,
    this.avSamples = 0,
    this.avLastMs,
    this.avMeanMs,
    this.avLargestMs,
    this.frameDropCount,
    this.decoderFrameDropCount,
    this.voDelayedFrameCount,
    this.mistimedFrameCount,
  });

  factory VideoFrameCounts.fromMap(Map<Object?, Object?> map) {
    int count(String key) => (map[key] as num?)?.toInt() ?? 0;
    int? mpvCount(String key) => (map[key] as num?)?.toInt();
    final samples = count('avSamples');
    double? offset(String key) => samples > 0 ? (map[key] as num?)?.toDouble() : null;
    return VideoFrameCounts(
      started: map['armed'] != true,
      span: Duration(microseconds: (((map['spanMs'] as num?) ?? 0) * 1000).round()),
      takes: count('takes'),
      shown: count('shown'),
      repeated: count('repeated'),
      newFrames: count('newFrames'),
      dropped: count('dropped'),
      pending: count('pending'),
      mostPerTake: count('mostPerTake'),
      avSamples: samples,
      avLastMs: offset('avLastMs'),
      avMeanMs: offset('avMeanMs'),
      avLargestMs: offset('avLargestMs'),
      frameDropCount: mpvCount('frameDropCount'),
      decoderFrameDropCount: mpvCount('decoderFrameDropCount'),
      voDelayedFrameCount: mpvCount('voDelayedFrameCount'),
      mistimedFrameCount: mpvCount('mistimedFrameCount'),
    );
  }

  /// This read started the counter: nothing is counted in it
  final bool started;

  /// The time since the previous read
  final Duration span;

  /// The takes of the texture by Flutter: [shown] with at least one new video frame, [repeated] with none
  final int takes;
  final int shown;
  final int repeated;

  /// The new video frames mpv drew into the texture; [dropped] drawn over before a take, never seen; [pending] drawn
  /// after the last take, at the time of the read (they count in the next read's takes)
  final int newFrames;
  final int dropped;
  final int pending;

  /// The most new video frames one take found
  final int mostPerTake;

  /// mpv's A/V offset (its avsync property, in milliseconds), read with each new frame: how many readings, the last,
  /// their mean and the one farthest from zero with its sign; null without a reading (no audio)
  final int avSamples;
  final double? avLastMs;
  final double? avMeanMs;
  final double? avLargestMs;

  /// mpv's counts since the file opened (frame-drop-count, decoder-frame-drop-count, vo-delayed-frame-count,
  /// mistimed-frame-count); null when mpv did not give one
  final int? frameDropCount;
  final int? decoderFrameDropCount;
  final int? voDelayedFrameCount;
  final int? mistimedFrameCount;

  static String _ms(double value) => value.toStringAsFixed(1);

  /// One line for a log; with [flutterFrames], the Flutter frames of the same span (the app counts them)
  String describe({int? flutterFrames}) {
    if (started) {
      return 'the counter starts now';
    }
    final seconds = (span.inMicroseconds / 1e6).toStringAsFixed(1);
    final takesPart = flutterFrames == null
        ? 'the texture taken $takes times in $seconds s'
        : '$flutterFrames Flutter frames in $seconds s; the texture taken $takes times';
    final offsets = avSamples > 0
        ? 'A/V offset last ${_ms(avLastMs ?? 0)} ms, mean ${_ms(avMeanMs ?? 0)} ms, largest '
            '${_ms(avLargestMs ?? 0)} ms ($avSamples readings)'
        : 'no A/V offset (no audio, or mpv gave none)';
    final drops = frameDropCount;
    final mpv = drops == null
        ? ''
        : '; mpv since the file opened: $drops ${drops == 1 ? 'frame' : 'frames'} dropped, '
            '${decoderFrameDropCount ?? 0} dropped by the decoder, ${voDelayedFrameCount ?? 0} delayed, '
            '${mistimedFrameCount ?? 0} mistimed';
    // The new frames drawn and the takes with a new frame are said apart: a frame waiting at the previous read is
    // drawn in that span and taken in this one
    return '$takesPart: $shown with a new video frame, $repeated without one; $newFrames new video frames drawn into '
        'it; $dropped drawn over before Flutter took it, $pending waiting for the next take; at most $mostPerTake in '
        'one take; $offsets$mpv';
  }

  @override
  String toString() => 'VideoFrameCounts(${describe()})';
}

/// The method call of the frame counter on the channel of media_kit_video
abstract final class VideoFrameCounter {
  static const _channel = MethodChannel('com.alexmercerind/media_kit_video');

  /// The counts of the player [handle] (`Player.handle`) since the previous call; the first call starts its counter.
  /// Null when the player has no video output, and on a platform whose plugin does not count (macOS today).
  static Future<VideoFrameCounts?> read(int handle) async {
    final Object? value;
    try {
      value = await _channel.invokeMethod<Object?>('VideoOutputManager.FrameCounts', {'handle': handle});
    } on MissingPluginException {
      return null;
    }
    return value is Map ? VideoFrameCounts.fromMap(value) : null;
  }

  /// How many of [timings] (the engine's FrameTiming) finished their raster after [fromMicros] and up to [toMicros],
  /// on the wall clock (`DateTime.now().microsecondsSinceEpoch` taken just before each [read]): the Flutter frames of
  /// the span between those two reads, to give [VideoFrameCounts.describe]. The engine reports a frame up to about one
  /// second after it was drawn (100 ms in profile and debug builds), so the timings are kept until a while after the
  /// end read.
  static int flutterFramesBetween(Iterable<FrameTiming> timings, int fromMicros, int toMicros) => timings
      .map((timing) => timing.timestampInMicroseconds(FramePhase.rasterFinishWallTime))
      .where((micros) => micros > fromMicros && micros <= toMicros)
      .length;
}
