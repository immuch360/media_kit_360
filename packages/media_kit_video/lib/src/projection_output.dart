/// Immuch360: the calls of renderer C, the 360 projection drawn by the plugin on Windows (IMMUCH360-NOTE.md, patch 6)
/// and on Linux (patch 19; there [ProjectionOutput.setPartner] is refused, and the headset calls are not implemented;
/// the Spatial calls are, since patch 21).
///
/// mpv draws each frame of the player into an intermediate texture at the video's size, capped by the tier asked
/// here; one pass of the plugin draws the view from it into the player's texture, the one its [VideoController]
/// already gives Flutter. The view changes uniforms of that pass only, never an option of mpv, and a paused video is
/// redrawn from the texture kept, without mpv. The calls take the handle of the player (`Player.handle`).
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What the frame of the video holds
enum ProjectionKind {
  /// An equirectangular frame: mono, or stereo with one eye shown, over the whole sphere or its front half
  equirect(0),

  /// The two fisheye lenses of a raw 360 camera, side by side in the frame
  fisheyePair(1),

  /// The two EAC tracks of a GoPro .360, side by side in the frame
  eacPair(2),

  /// A flat film drawn as it is, letterboxed into the output (IMMUCH360-NOTE.md, patch 15): the window keeps its
  /// normal picture while the headset view reads the player's frame. A stereo film shows one eye
  /// ([ProjectionSetup.eye]) at the shape it is seen with ([ProjectionSetup.aspect]). Code 3 is the plugin's test
  /// pattern, never asked from Dart.
  flat(4);

  const ProjectionKind(this.code);

  /// The number the plugin knows the kind by (PROJECTION_KIND of the passes)
  final int code;
}

/// How the plugin draws a player: the projection, its tier and the output size
@immutable
class ProjectionSetup {
  const ProjectionSetup({
    required this.kind,
    this.eye = const [0, 0, 1, 1],
    this.crop = const [0, 0, 1, 1],
    this.tracks = 1,
    this.streamsEnabled = const [1, 1],
    this.uniforms = const {},
    required this.maxFrameWidth,
    required this.maxFramePixels,
    required this.outputWidth,
    required this.outputHeight,
    required this.maxOutputHeight,
    this.partnerStream = false,
    this.secondary = false,
    this.aspect = 0,
  });

  final ProjectionKind kind;

  /// [ProjectionKind.equirect]: the eye shown, x, y, width, height in fractions of the frame, top left origin
  final List<double> eye;

  /// [ProjectionKind.equirect]: the part of the sphere that eye covers, in fractions of the equirectangular frame of
  /// the whole sphere (u 0.5 ahead, v 0 up): [0, 0, 1, 1] for 360 degrees, [0.25, 0, 0.5, 1] for VR180
  final List<double> crop;

  /// The stitches: the decoded streams side by side in the frame (2 once lavfi-complex stacked two tracks)
  final int tracks;

  /// The stitches: 1 for a decoded stream, 0 for the missing one in one lens mode
  final List<double> streamsEnabled;

  /// The stitches: the uniforms of the lenses or the faces by name (RawStitchShaders.kt's names; matrices of 9
  /// values, column major)
  final Map<String, List<double>> uniforms;

  /// The tier: the intermediate texture keeps the video's shape, at most [maxFrameWidth] wide and [maxFramePixels]
  /// pixels
  final int maxFrameWidth;
  final int maxFramePixels;

  /// The output in physical pixels, at most [maxOutputHeight] lines high (the shape kept)
  final int outputWidth;
  final int outputHeight;
  final int maxOutputHeight;

  /// Two players for the two streams of a raw file (IMMUCH360-NOTE.md, patch 7): stream 1 of the stitch is the frame
  /// of the partner player ([ProjectionOutput.setPartner]), read from its own texture, and stays off until the partner
  /// drew a frame
  final bool partnerStream;

  /// This player only decodes its stream into its intermediate texture for the primary player of a pair, and shows
  /// nothing
  final bool secondary;

  /// [ProjectionKind.flat]: the shape of the picture of [eye] as seen, width / height (16 / 9 for a half side by side
  /// 16:9 film, whose eye is squeezed in the frame); 0 for the shape it has in the frame
  final double aspect;

  Map<String, Object?> toArguments(int handle) => {
        'handle': handle,
        'enabled': true,
        'kind': kind.code,
        'eye': Float64List.fromList(eye),
        'crop': Float64List.fromList(crop),
        'tracks': tracks,
        'streamsEnabled': Float64List.fromList(streamsEnabled),
        'uniforms': {
          for (final MapEntry(:key, :value) in uniforms.entries)
            key: Float64List.fromList(value)
        },
        'maxFrameWidth': maxFrameWidth,
        'maxFramePixels': maxFramePixels,
        'outputWidth': outputWidth,
        'outputHeight': outputHeight,
        'maxOutputHeight': maxOutputHeight,
        'partnerStream': partnerStream,
        'secondary': secondary,
        'aspect': aspect,
      };
}

/// The answer of [ProjectionOutput.enable]
@immutable
class ProjectionResult {
  const ProjectionResult({
    required this.ok,
    this.reason,
    this.clientVersion,
    this.glRenderer,
    this.outputWidth,
    this.outputHeight,
  });

  factory ProjectionResult.fromMap(Object? value) {
    final map = value is Map ? value : const {};
    return ProjectionResult(
      ok: map['ok'] == true,
      reason: map['reason'] as String?,
      clientVersion: map['clientVersion'] as int?,
      glRenderer: map['glRenderer'] as String?,
      outputWidth: map['outputWidth'] as int?,
      outputHeight: map['outputHeight'] as int?,
    );
  }

  final bool ok;

  /// Why not, when not ok: "OpenGL ES 2.0 context: renderer C needs ES 3.0", "software rendering", ...
  final String? reason;

  /// The OpenGL ES version of the player's context (3, or 2 on a Direct3D 9 or feature level 9_3 device)
  final int? clientVersion;

  /// ANGLE's renderer string: the GPU that draws ("ANGLE (Intel, Intel(R) UHD Graphics ...)")
  final String? glRenderer;
  final int? outputWidth;
  final int? outputHeight;

  @override
  String toString() =>
      'ProjectionResult(${ok ? 'ok' : 'refused: $reason'}, ES $clientVersion, $glRenderer, '
      '${outputWidth}x$outputHeight)';
}

/// What the plugin drew since the previous [ProjectionOutput.stats] of the same player
@immutable
class ProjectionStats {
  const ProjectionStats({
    required this.enabled,
    required this.frames,
    required this.redraws,
    required this.failed,
    required this.frameMs,
    required this.redrawMs,
    required this.lockedMs,
    this.sizeMs = const [],
    this.mpvMs = const [],
    this.viewMs = const [],
    required this.frameWidth,
    required this.frameHeight,
    this.outputWidth,
    this.outputHeight,
    this.error,
    this.glRenderer,
    this.probe,
    this.pairedFrames = 0,
    this.aloneFrames = 0,
    this.catchUpFrames = 0,
    this.partnerFrames = 0,
    this.partnerOffsetMs = 0,
    this.partnerSpeed = 0,
    this.stabilizedFrames = 0,
    this.frameTime,
    this.stabilizing = false,
    this.copiedFrames = 0,
    this.frameSource,
  });

  factory ProjectionStats.fromMap(Map<Object?, Object?> map) {
    List<double> times(Object? value) => switch (value) {
          final List<Object?> list => [
              for (final item in list) (item as num).toDouble()
            ],
          _ => const [],
        };
    final probe = map['probe'];
    final error = map['error'] as String?;
    return ProjectionStats(
      enabled: map['enabled'] == true,
      frames: map['frames'] as int? ?? 0,
      redraws: map['redraws'] as int? ?? 0,
      failed: map['failed'] as int? ?? 0,
      frameMs: times(map['frameMs']),
      redrawMs: times(map['redrawMs']),
      lockedMs: times(map['lockedMs']),
      sizeMs: times(map['sizeMs']),
      mpvMs: times(map['mpvMs']),
      viewMs: times(map['viewMs']),
      frameWidth: map['frameWidth'] as int? ?? 0,
      frameHeight: map['frameHeight'] as int? ?? 0,
      outputWidth: map['outputWidth'] as int?,
      outputHeight: map['outputHeight'] as int?,
      error: error == null || error.isEmpty ? null : error,
      glRenderer: map['glRenderer'] as String?,
      probe: probe is List ? [for (final pixel in probe) pixel as int] : null,
      pairedFrames: map['pairedFrames'] as int? ?? 0,
      aloneFrames: map['aloneFrames'] as int? ?? 0,
      catchUpFrames: map['catchUpFrames'] as int? ?? 0,
      partnerFrames: map['partnerFrames'] as int? ?? 0,
      partnerOffsetMs: (map['partnerOffsetMs'] as num?)?.toDouble() ?? 0,
      partnerSpeed: (map['partnerSpeed'] as num?)?.toDouble() ?? 0,
      stabilizedFrames: map['stabilizedFrames'] as int? ?? 0,
      frameTime: switch ((map['frameTime'] as num?)?.toDouble()) {
        final double time when time >= 0 => time,
        _ => null,
      },
      stabilizing: map['stabilizing'] == true,
      copiedFrames: map['copiedFrames'] as int? ?? 0,
      frameSource: switch (map['frameSource']) {
        final String source when source.isNotEmpty => source,
        _ => null,
      },
    );
  }

  final bool enabled;

  /// Draws with a new frame of mpv (mpv into the intermediate texture, then the view)
  final int frames;

  /// Draws of a new view from the frame kept, without mpv
  final int redraws;

  /// Draws that could not happen (no frame yet, a program that did not compile)
  final int failed;

  /// Duration of each draw with a new frame, and of each redraw, in milliseconds, on the plugin's render thread
  final List<double> frameMs;
  final List<double> redrawMs;

  /// The part of each draw during which Flutter's raster thread would wait to copy the texture
  final List<double> lockedMs;

  /// The parts of each draw with a new frame: asking mpv the video's size, mpv's render call, then the view and the
  /// GPU's end of all of it
  final List<double> sizeMs;
  final List<double> mpvMs;
  final List<double> viewMs;

  /// The intermediate texture, 0 x 0 before the first frame
  final int frameWidth;
  final int frameHeight;
  final int? outputWidth;
  final int? outputHeight;
  final String? error;
  final String? glRenderer;

  /// Five pixels of the output (centre, top, bottom, left, right), 0xAABBGGRR, when an earlier call asked for them
  final List<int>? probe;

  /// Two players (IMMUCH360-NOTE.md, patch 7): draws of both frames of one time, of a frame alone once it waited long
  /// enough for its partner's, of a frame drawn without a view to catch up, and the partner's frames drawn
  final int pairedFrames;
  final int aloneFrames;
  final int catchUpFrames;
  final int partnerFrames;

  /// How much later the partner's frames come than this player's, smoothed, and the speed it was last given (0 before
  /// the first correction)
  final double partnerOffsetMs;
  final double partnerSpeed;

  /// The stabilisation (IMMUCH360-NOTE.md, patch 14): the views drawn with a
  /// correction since the previous call, the time in seconds of the frame of
  /// the last view drawn (null when unknown, or when nothing stabilises), and
  /// whether a correction applies (on, with a table)
  final int stabilizedFrames;
  final double? frameTime;
  final bool stabilizing;

  /// macOS (IMMUCH360-NOTE.md, patch 20): the frames of mpv copied on their way to the Metal pass since the previous
  /// call, 0 when each was read in place (an IOSurface); and how mpv hands them over: "TextureHW" (OpenGL into
  /// IOSurfaces, hardware decoding) or "TextureSW" (its software renderer, a Mac without OpenGL such as a virtual
  /// machine). Linux (patch 24) tells [frameSource] too, with or without a projection: "TextureGL" (mpv's OpenGL
  /// renderer in the isolated EGL context) or "TextureSW" (mpv's software render API, when no EGL context could be
  /// used or hardware acceleration is off). 0 and null on Windows; [copiedFrames] 0 on Linux.
  final int copiedFrames;
  final String? frameSource;

  /// Whether mpv draws this player's frames with its software render API ([frameSource] "TextureSW", on Linux and
  /// macOS): at most 1920 x 1080, through none of mpv's scalers (`scale` and its kin are options of its OpenGL
  /// renderer), so that a larger texture or a finer scaler asked of such a player changes nothing on screen
  bool get softwareFrames => frameSource == 'TextureSW';
}

/// The answer of [ProjectionOutput.setStabilization]
@immutable
class StabilizationResult {
  const StabilizationResult({required this.ok, this.reason});

  factory StabilizationResult.fromMap(Object? value) {
    final map = value is Map ? value : const {};
    return StabilizationResult(
      ok: map['ok'] == true,
      reason: map['reason'] as String?,
    );
  }

  final bool ok;

  /// Why not: "no video output", or what is wrong with the table
  final String? reason;

  @override
  String toString() =>
      'StabilizationResult(${ok ? 'ok' : 'refused: $reason'})';
}

/// The method calls of renderer C on the channel of media_kit_video
abstract final class ProjectionOutput {
  static const _channel = MethodChannel('com.alexmercerind/media_kit_video');

  /// Turns renderer C on for the player [handle] with [setup], or changes its setup (another output size, another
  /// tier). The texture of the player's [VideoController] becomes the view, at the output size.
  static Future<ProjectionResult> enable(
          int handle, ProjectionSetup setup) async =>
      ProjectionResult.fromMap(await _channel.invokeMethod<Object?>(
        'VideoOutputManager.SetProjection',
        setup.toArguments(handle),
      ));

  /// Turns renderer C off: the texture shows the video's frame again, as upstream draws it
  static Future<ProjectionResult> disable(int handle) async =>
      ProjectionResult.fromMap(
        await _channel.invokeMethod<Object?>('VideoOutputManager.SetProjection',
            {'handle': handle, 'enabled': false}),
      );

  /// The view: [yaw] and [pitch] in degrees (yaw positive to the right of the frame's centre, pitch positive up),
  /// [fov] the vertical field of view in degrees, [sharp] the sharper filter of a view at rest. False when the
  /// player has no video output.
  static Future<bool> setView(int handle,
          {required double yaw,
          required double pitch,
          required double fov,
          required bool sharp}) async =>
      await _channel.invokeMethod<bool>('VideoOutputManager.SetView', {
        'handle': handle,
        'yaw': yaw,
        'pitch': pitch,
        'fov': fov,
        'sharp': sharp,
      }) ??
      false;

  /// The player [partner], whose projection is a secondary one, decodes stream 1 of the stitch of the player [handle]
  /// (IMMUCH360-NOTE.md, patch 7); null ends the pairing. Refused when the two players cannot read each other's
  /// textures, or their projections are not those of a pair.
  static Future<ProjectionResult> setPartner(int handle, int? partner) async =>
      ProjectionResult.fromMap(await _channel.invokeMethod<Object?>(
        'VideoOutputManager.SetPartner',
        {'handle': handle, 'partner': partner ?? 0},
      ));

  /// The stabilisation of a raw 360 video (IMMUCH360-NOTE.md, patch 14): the
  /// stitches turn the frame drawn by its correction while [enabled], from
  /// [timesUs] (the presentation time of each frame in microseconds, rising)
  /// and [corrections] (four values a frame, the unit quaternion w, x, y, z
  /// that shows the point of the stitched sphere at direction d at K d, in
  /// the stitch's view frame: x right, y down, z forward). [replaceTable]
  /// false keeps the table given before (a switch flipped); true replaces it,
  /// or removes it when [timesUs] is null. The frame shown is drawn again at
  /// once, a paused one included. The time of each frame is mpv's time-pos
  /// when the frame is handed over, corrected by its target time (see
  /// common/renderer/stabilization.h).
  static Future<StabilizationResult> setStabilization(
    int handle, {
    required bool enabled,
    bool replaceTable = false,
    Int64List? timesUs,
    Float64List? corrections,
  }) async =>
      StabilizationResult.fromMap(await _channel.invokeMethod<Object?>(
        'VideoOutputManager.SetStabilization',
        {
          'handle': handle,
          'enabled': enabled,
          'table': replaceTable,
          if (replaceTable && timesUs != null) 'timesUs': timesUs,
          if (replaceTable && corrections != null) 'corrections': corrections,
        },
      ));

  /// What the plugin drew since the previous call; [probe] asks for five pixels of the next draw, given by the
  /// next call. Null when the player has no video output.
  static Future<ProjectionStats?> stats(int handle,
      {bool probe = false}) async {
    final value = await _channel
        .invokeMethod<Object?>('VideoOutputManager.ProjectionStats', {
      'handle': handle,
      'probe': probe,
    });
    return value is Map ? ProjectionStats.fromMap(value) : null;
  }
}
