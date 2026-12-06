// Renderer C of the 360 player on Windows and Linux (decision DP1 of Immuch360 Desktop, 9 October 2026; Linux since
// patch 19 of IMMUCH360-NOTE.md; its 360 view on macOS in Metal since patch 20, its stitches of the raw 360 cameras
// there since patch 22): media_kit_video's plugin draws the
// view itself. mpv draws each frame, as for a flat video, into an intermediate texture of the
// video's size capped by a tier; one pass of the plugin draws the view from it into the player's texture, the one its
// VideoController already gives Flutter, so the page keeps the Video widget, the controller and any pool of players.
// Why not mpv's own renderer with a hook (renderer A): every view change went through glsl-shader-opts, which rebuilds
// mpv's passes, kept 40 to 200 MB of GPU memory per change on an RTX 4060 until the PC ran out of memory, and gave
// 11 fps on an Intel UHD (the measures of 9 October 2026, in the README of this repository).
//
// The rules this class keeps for the player (DP1):
// - the view is a uniform of the plugin's pass, sent at most once per Flutter frame however fast the drag events
//   come; nothing of mpv changes during a drag;
// - bilinear while the view moves, the sharper filter once it rests (settleDelay after the last move);
// - the output follows the window (physical pixels, at most maxOutputHeight lines from the first frame), the
//   intermediate texture follows the video and the tier only;
// - a tier changes at most once a second once a frame was drawn, since mpv then draws its frame again at the new size;
// - a paused video is redrawn by the plugin from the frame it keeps, without mpv;
// - a raw video stabilised with its camera's motion (setStabilization) has its table sent once; the plugin finds the
//   correction of each frame it draws at that frame's time (common/renderer/stabilization.h), so nothing goes per
//   frame.
//
// What a 360 player page calls: PluginRenderer.forController(controller), then attach before the file opens (so that
// the texture is the view from the first frame), setView on every drag, wheel or key event, setOutputSize when the
// window changes, setProjection for a 3D cycle and a 180/360 switch, setTier from the renderer probe
// (renderer_probe.dart), stats for the probe and a troubleshooting page, detach when the page closes or hands the
// player back to a pool.
//
// Moved here from the Immuch360 app (mobile/lib/desktop/video/render/plugin_renderer.dart of
// github.com/freeKC/Immuch360) with what tied it to the app taken out: the stereo layout, the coverage and the GPU
// description are this file's own types (PluginStereoLayout, PluginCoverage, PluginGpu), and the GPU of a player
// comes from the app through PluginRenderer.forController's adapter.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:logging/logging.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

final _log = Logger('PluginRenderer');

/// A GPU as the system describes it, for [PluginTier.startFor]: on Windows what DXGI says of the adapter the process
/// draws on (its description, its PCI device id, whether it shares the system memory, whether it is a software
/// adapter such as the Basic Render Driver). The app reads it its own way (Immuch360 through a small FFI plugin) and
/// gives it to [PluginRenderer.forController].
@immutable
class PluginGpu {
  const PluginGpu({required this.name, this.deviceId = 0, this.integrated = false, this.software = false});

  /// The adapter's description ("Intel(R) UHD Graphics")
  final String name;

  /// Its PCI device id, 0 when not known
  final int deviceId;

  /// It shares the system memory (unified memory architecture): an integrated GPU
  final bool integrated;

  /// A software adapter, whose answer says nothing of a real GPU
  final bool software;

  @override
  String toString() => 'PluginGpu($name, 0x${deviceId.toRadixString(16)}, ${integrated ? 'integrated' : 'dedicated'}'
      '${software ? ', software' : ''})';
}

/// How the two eyes of a stereo frame are laid out: one picture ([mono]), the left eye above the right one
/// ([topBottom], also called over under), or the left eye left of the right one ([leftRight], side by side)
enum PluginStereoLayout {
  mono,
  topBottom,
  leftRight;

  /// The left eye's part of the frame: x, y, width, height in fractions of the frame, top left origin
  List<double> get leftEye => switch (this) {
    PluginStereoLayout.mono => const [0.0, 0.0, 1.0, 1.0],
    PluginStereoLayout.topBottom => const [0.0, 0.0, 1.0, 0.5],
    PluginStereoLayout.leftRight => const [0.0, 0.0, 0.5, 1.0],
  };

  /// The right eye's part of the frame, the whole frame for [mono]
  List<double> get rightEye => switch (this) {
    PluginStereoLayout.mono => const [0.0, 0.0, 1.0, 1.0],
    PluginStereoLayout.topBottom => const [0.0, 0.5, 1.0, 0.5],
    PluginStereoLayout.leftRight => const [0.5, 0.0, 0.5, 1.0],
  };
}

/// The part of the sphere an equirectangular frame covers: all of it (360 degrees), or its front half (VR180:
/// longitudes from -90 to +90 degrees, all latitudes, black behind)
enum PluginCoverage { full, half }

/// The size of the intermediate texture mpv draws each frame into (DP1). The texture is RGBA 8 bits:
/// Flutter's texture is BGRA 8 bits anyway and mpv tone maps HDR before it draws.
enum PluginTier {
  /// The video's own size, at most 8192 wide: 66 MB for a 5.7K video, 118 MB for an 8K one. The start on a dedicated
  /// GPU.
  full(maxFrameWidth: 8192, maxFramePixels: 8192 * 4096),

  /// At most 4096 x 2048 (33.5 MB): the step down from [full]
  w4096(maxFrameWidth: 4096, maxFramePixels: 4096 * 2048),

  /// At most 2880 x 1440 (16.6 MB), the render height cap of the flat player: the start on an integrated GPU
  w2880(maxFrameWidth: 2880, maxFramePixels: 2880 * 1440);

  const PluginTier({required this.maxFrameWidth, required this.maxFramePixels});

  final int maxFrameWidth;
  final int maxFramePixels;

  /// The next tier down, null below [w2880] (renderer B or the flat player then)
  PluginTier? get lower => switch (this) {
    PluginTier.full => PluginTier.w4096,
    PluginTier.w4096 => PluginTier.w2880,
    PluginTier.w2880 => null,
  };

  /// The tier a player starts at on the GPU ANGLE names in [glRenderer] (its renderer string, "ANGLE (Intel,
  /// Intel(R) UHD Graphics ...)"): [full] on a dedicated GPU, [w2880] on an integrated one or one not recognised.
  /// DP1 assumed [w4096] for an integrated GPU; the first build measured on an Intel UHD (9 October 2026) 22 frames a
  /// second at rest and 17 while dragging for a 5.7K video at [w4096], 27 and 19 at [w2880], and for an 8K video 21
  /// at [w4096] against 29 at [w2880]. An RTX 4060 holds 30 at [full] for both.
  ///
  /// [adapter], the GPU in use as DXGI describes it, decides when it is the GPU ANGLE draws on: DXGI says whether it
  /// shares the system memory, where a name cannot (the integrated GPUs of the Intel Core Ultra call themselves
  /// "Intel(R) Arc(TM) Graphics" or "Intel(R) Arc(TM) 140V GPU", as the dedicated Arc cards do). The names decide
  /// otherwise, an Arc counted as dedicated only with the model number of a card (A770, B580, Pro A60).
  ///
  /// macOS (patch 20) names the Metal device, "Metal (Apple M2)": an Apple chip shares its memory with the processor
  /// but is no small integrated GPU, so it starts at [w4096], its Pro, Max and Ultra at [full]; the paravirtual device
  /// of a Mac virtual machine (GitHub's runners) is an Apple chip's, at [w4096]. Intel graphics of the Intel Macs
  /// start at [w2880], their Radeon Pro cards at [full] by the names below. No adapter decides for a Metal device.
  static PluginTier startFor(String? glRenderer, {PluginGpu? adapter}) {
    final name = (glRenderer ?? '').toLowerCase();
    if (name.startsWith('metal (apple ')) {
      return RegExp(r'\b(pro|max|ultra)\b').hasMatch(name) ? PluginTier.full : PluginTier.w4096;
    }
    if (adapter != null && !adapter.software && _sameGpu(adapter, name)) {
      return adapter.integrated ? PluginTier.w2880 : PluginTier.full;
    }
    final dedicated =
        name.contains('nvidia') ||
        name.contains('geforce') ||
        name.contains('quadro') ||
        name.contains('rtx') ||
        name.contains('radeon rx') ||
        name.contains('radeon pro') ||
        RegExp(r'\barc(\(tm\))?\s+(pro\s+)?[ab]\d{2,3}m?\b').hasMatch(name);
    return dedicated ? PluginTier.full : PluginTier.w2880;
  }

  // ANGLE's renderer string holds the adapter's description and its device id ("... UHD Graphics (0x0000A788) ...")
  static bool _sameGpu(PluginGpu adapter, String glRenderer) {
    final device = adapter.deviceId > 0 ? '(0x${adapter.deviceId.toRadixString(16).padLeft(8, '0')})' : null;
    final name = adapter.name.trim().toLowerCase();
    return (device != null && glRenderer.contains(device)) || (name.isNotEmpty && glRenderer.contains(name));
  }
}

/// Which eye of a stereo frame is shown
enum PluginEye { left, right }

/// What renderer C draws: an equirectangular frame (mono, one eye of a stereo frame, 360 or 180 degrees), or the
/// stitch of a raw camera's frame from its rawProjection JSON
@immutable
class PluginProjection {
  const PluginProjection._({
    required this.kind,
    this.eye = const [0, 0, 1, 1],
    this.crop = const [0, 0, 1, 1],
    this.tracks = 1,
    this.streamsEnabled = const [1, 1],
    this.uniforms = const {},
    this.partnerStream = false,
    this.secondary = false,
    this.aspect = 0,
  });

  /// The player that decodes stream 1 of a fisheye pair for the player that draws the view (two players for one raw
  /// file, IMMUCH360-NOTE.md of this package, patch 7): it draws its frame into its texture and shows nothing
  const PluginProjection.secondary() : this._(kind: ProjectionKind.fisheyePair, secondary: true);

  /// An equirectangular frame in [layout], [eye] shown (the left one by default, as phones show it), over the whole
  /// sphere or, for [PluginCoverage.half], its front half with black behind (VR180)
  factory PluginProjection.equirect({
    PluginStereoLayout layout = PluginStereoLayout.mono,
    PluginCoverage coverage = PluginCoverage.full,
    PluginEye eye = PluginEye.left,
  }) => PluginProjection._(
    kind: ProjectionKind.equirect,
    eye: eye == PluginEye.left ? layout.leftEye : layout.rightEye,
    crop: coverage == PluginCoverage.half ? const [0.25, 0.0, 0.5, 1.0] : const [0.0, 0.0, 1.0, 1.0],
  );

  /// A flat film drawn as it is, letterboxed into the window (IMMUCH360-NOTE.md of this package, patch 15): what the
  /// flat player shows while the headset view reads its frame. A stereo film in [layout] shows its left eye, at
  /// [aspect] (width / height, the shape it is seen with: 16 / 9 for a half side by side 16:9 film) or, when 0, at
  /// the shape the eye has in the frame.
  factory PluginProjection.flat({PluginStereoLayout layout = PluginStereoLayout.mono, double aspect = 0}) =>
      PluginProjection._(kind: ProjectionKind.flat, eye: layout.leftEye, aspect: aspect);

  /// The stitch of a raw 360 video from its rawProjection JSON version 2 (what the Immuch360 app writes for a raw
  /// camera file, read by [rawStitchUniforms]): a fisheye pair (Mei, equidistant, Kannala-Brandt) or a GoPro EAC
  /// pair. The frame mpv draws holds the decoded streams side by side: the one frame of a side by side file, or the
  /// tracks (or files) of the JSON's "tracks" in their order, stacked with lavfi-complex "[vidA] [vidB] hstack [vo]".
  /// [streamsEnabled]: false for a stream that is not decoded (one lens mode, half of the sphere black).
  /// [streamsInFrame]: the streams the frame holds when it is not the JSON's number of tracks (1 when only the first
  /// of two tracks is decoded). Throws a [FormatException] for a JSON it cannot draw.
  ///
  /// [partnerStream]: stream 1 is the frame of a second player ([PluginRenderer.setPartner]), not a part of this
  /// player's frame; it stays off until that player drew a frame.
  factory PluginProjection.raw(
    String rawProjectionJson, {
    List<bool> streamsEnabled = const [true, true],
    int? streamsInFrame,
    bool partnerStream = false,
  }) {
    final decoded = jsonDecode(rawProjectionJson);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('rawProjection: not an object');
    }
    return PluginProjection._(
      kind: decoded['kind'] == 'eacGoPro' ? ProjectionKind.eacPair : ProjectionKind.fisheyePair,
      tracks: switch (decoded['tracks']) {
        final List<Object?> tracks when tracks.isNotEmpty => streamsInFrame ?? tracks.length,
        _ => throw const FormatException('rawProjection: no tracks'),
      },
      streamsEnabled: [for (var i = 0; i < 2; i++) (i < streamsEnabled.length && !streamsEnabled[i]) ? 0.0 : 1.0],
      uniforms: rawStitchUniforms(decoded),
      partnerStream: partnerStream,
    );
  }

  final ProjectionKind kind;
  final List<double> eye;
  final List<double> crop;
  final int tracks;
  final List<double> streamsEnabled;
  final Map<String, List<double>> uniforms;

  /// Stream 1 from a second player, see [PluginProjection.raw]
  final bool partnerStream;

  /// The second player of a pair, see [PluginProjection.secondary]
  final bool secondary;

  /// [ProjectionKind.flat]: the picture's shape as seen, see [PluginProjection.flat]
  final double aspect;

  /// Two players share the tier: each stream gets half of its intermediate frame, as the two streams stacked in one
  /// frame had
  bool get halfTier => partnerStream || secondary;

  @override
  String toString() =>
      'PluginProjection(${kind.name}, eye $eye, crop $crop, tracks $tracks'
      '${partnerStream ? ', stream 1 from a second player' : ''}${secondary ? ', second player' : ''})';
}

/// The uniforms of the stitch pass for the rawProjection [json] (version 2), by the names of RawStitchShaders.kt and
/// with the values RawStitchUniforms.kt computes (the stitch of the Immuch360 Android app), so that the desktop draws
/// the phones' picture: matrices column major (the JSON writes them row major), lens-local intrinsics (lens i's cx
/// minus i times the canvas square), angles in radians. The half texels are left out: the pass computes them from its
/// own texture. Throws a [FormatException] for a kind, a model or a lens it does not know.
///
/// The keys read: "version" (2), "kind" ("dualFisheye" or "eacGoPro"), "tracks" (a non empty list, one entry per
/// decoded stream). For "dualFisheye": "model" ("mei", "equidistant" or "kannalaBrandt"), "canvasSquare", "maxTheta",
/// "blendStart" and "blendEnd" in degrees, and two "lenses", each with "viewToLens" (9 values, row major), "cx", "cy",
/// "fx", "fy", "k1" to "k5", "xi", "p1", "p2", "region" (x, y, width, height in fractions of the frame), "texture"
/// (the stream it is in), and "radius" with "radiusTheta" for the equidistant model. For "eacGoPro": "face", "half",
/// "right", "overlap", "middle" in pixels, "viewToCamera" (9 values, row major) and six "faces", each with "right",
/// "down", "forward" (3 values each), "texture" and "slot".
@visibleForTesting
Map<String, List<double>> rawStitchUniforms(Map<String, Object?> json) {
  if (json['version'] != 2) {
    throw FormatException('rawProjection: version ${json['version']}');
  }
  double number(Object? value, String what) => switch (value) {
    final num n => n.toDouble(),
    _ => throw FormatException('rawProjection: $what'),
  };
  double optional(Object? value) => value is num ? value.toDouble() : 0.0;
  List<double> numbers(Object? value, int length, String what) => switch (value) {
    final List<Object?> list when list.length == length => [for (final item in list) number(item, what)],
    _ => throw FormatException('rawProjection: $what'),
  };
  List<double> columnMajor(List<double> rowMajor) => [for (var i = 0; i < 9; i++) rowMajor[(i % 3) * 3 + i ~/ 3]];
  double radians(double degrees) => degrees * math.pi / 180;

  final values = <String, List<double>>{};
  switch (json['kind']) {
    case 'dualFisheye':
      final model = json['model'];
      final modelValue = switch (model) {
        'mei' => 0.0,
        'equidistant' => 1.0,
        'kannalaBrandt' => 2.0,
        _ => throw FormatException('rawProjection: model $model'),
      };
      final square = number(json['canvasSquare'], 'canvasSquare');
      final lenses = switch (json['lenses']) {
        final List<Object?> list when list.length == 2 => list,
        _ => throw const FormatException('rawProjection: lenses'),
      };
      for (final (index, item) in lenses.indexed) {
        if (item is! Map<String, Object?>) {
          throw const FormatException('rawProjection: lens');
        }
        values['uViewToLens$index'] = columnMajor(numbers(item['viewToLens'], 9, 'viewToLens'));
        values['uIntr$index'] = [
          optional(item['fx']),
          optional(item['fy']),
          number(item['cx'], 'cx') - index * square,
          number(item['cy'], 'cy'),
        ];
        values['uK$index'] = [optional(item['k1']), optional(item['k2']), optional(item['k3']), optional(item['k4'])];
        values['uX$index'] = [optional(item['k5']), optional(item['xi']), optional(item['p1']), optional(item['p2'])];
        values['uRegion$index'] = numbers(item['region'], 4, 'region');
        values['uTexOf$index'] = [number(item['texture'], 'texture')];
        values['uEquidistantFocal$index'] = [
          model == 'equidistant'
              ? number(item['radius'], 'radius') / radians(number(item['radiusTheta'], 'radiusTheta'))
              : 0.0,
        ];
      }
      values['uModel'] = [modelValue];
      values['uSquare'] = [square];
      values['uTheta'] = [
        radians(number(json['maxTheta'], 'maxTheta')),
        radians(number(json['blendStart'], 'blendStart')),
        radians(number(json['blendEnd'], 'blendEnd')),
      ];
    case 'eacGoPro':
      final face = number(json['face'], 'face');
      final half = number(json['half'], 'half');
      final right = number(json['right'], 'right');
      values['uViewToCamera'] = columnMajor(numbers(json['viewToCamera'], 9, 'viewToCamera'));
      final faces = switch (json['faces']) {
        final List<Object?> list when list.length == 6 => list,
        _ => throw const FormatException('rawProjection: faces'),
      };
      for (final (index, item) in faces.indexed) {
        if (item is! Map<String, Object?>) {
          throw const FormatException('rawProjection: face');
        }
        // Rows right, down, forward: face * c gives the coordinates of c on the face, forward in z
        values['uFace$index'] = columnMajor([
          ...numbers(item['right'], 3, 'right'),
          ...numbers(item['down'], 3, 'down'),
          ...numbers(item['forward'], 3, 'forward'),
        ]);
        values['uFaceSlot$index'] = [number(item['texture'], 'texture'), number(item['slot'], 'slot')];
      }
      values['uEac'] = [face, half, number(json['overlap'], 'overlap'), number(json['middle'], 'middle')];
      values['uEacRight'] = [right];
      values['uTrackSize'] = [right + 2 * half, face];
    default:
      throw FormatException('rawProjection: kind ${json['kind']}');
  }
  return values;
}

/// A view of the sphere: [yaw] and [pitch] in degrees (yaw positive to the right of the frame's centre, pitch
/// positive up, the longitude and latitude of the photo sphere), [fov] the vertical field of view in degrees
@immutable
class PluginView {
  const PluginView({this.yaw = 0, this.pitch = 0, this.fov = 90});

  final double yaw;
  final double pitch;
  final double fov;

  @override
  bool operator ==(Object other) => other is PluginView && other.yaw == yaw && other.pitch == pitch && other.fov == fov;

  @override
  int get hashCode => Object.hash(yaw, pitch, fov);

  @override
  String toString() => 'PluginView($yaw, $pitch, $fov)';
}

/// The stabilisation of a raw 360 video with the motion track of its camera (IMMUCH360-NOTE.md, patch 14): for each
/// frame, its presentation time in microseconds ([timesUs], rising) and its correction ([corrections], four values a
/// frame, the unit quaternion w, x, y, z). A point of the stitched sphere at direction d of the stitch's view frame
/// (x right, y down, z forward) is shown at K d, K the frame's correction: the convention of the app's table and of
/// its Android player. Only the stitches (raw fisheye and EAC pairs) use it. The renderer compares tables by
/// identity: a new table is a new object, not a changed list.
class PluginStabilization {
  PluginStabilization({required this.timesUs, required this.corrections})
    : assert(corrections.length == 4 * timesUs.length, '4 values a frame');

  final Int64List timesUs;
  final Float64List corrections;

  int get length => timesUs.length;

  @override
  String toString() => 'PluginStabilization($length frames)';
}

/// The calls of the plugin, so that the tests give their own (ProjectionOutput's static calls otherwise)
abstract interface class PluginChannel {
  Future<ProjectionResult> enable(int handle, ProjectionSetup setup);
  Future<ProjectionResult> disable(int handle);
  Future<bool> setView(int handle, PluginView view, {required bool sharp});
  Future<ProjectionStats?> stats(int handle, {bool probe = false});
  Future<ProjectionResult> setPartner(int handle, int? partner);

  /// [ProjectionOutput.setStabilization]: [table] replaces the plugin's when [replaceTable] (null removes it)
  Future<StabilizationResult> setStabilization(
    int handle, {
    required bool enabled,
    required bool replaceTable,
    PluginStabilization? table,
  });
}

class _MethodChannelPlugin implements PluginChannel {
  const _MethodChannelPlugin();

  @override
  Future<ProjectionResult> enable(int handle, ProjectionSetup setup) => ProjectionOutput.enable(handle, setup);

  @override
  Future<ProjectionResult> disable(int handle) => ProjectionOutput.disable(handle);

  @override
  Future<bool> setView(int handle, PluginView view, {required bool sharp}) =>
      ProjectionOutput.setView(handle, yaw: view.yaw, pitch: view.pitch, fov: view.fov, sharp: sharp);

  @override
  Future<ProjectionStats?> stats(int handle, {bool probe = false}) => ProjectionOutput.stats(handle, probe: probe);

  @override
  Future<ProjectionResult> setPartner(int handle, int? partner) => ProjectionOutput.setPartner(handle, partner);

  @override
  Future<StabilizationResult> setStabilization(
    int handle, {
    required bool enabled,
    required bool replaceTable,
    PluginStabilization? table,
  }) => ProjectionOutput.setStabilization(
    handle,
    enabled: enabled,
    replaceTable: replaceTable,
    timesUs: table?.timesUs,
    corrections: table?.corrections,
  );
}

/// The answer of [PluginRenderer.attach]: whether renderer C draws the player, and if not why (the probe then tries
/// renderer B, then the flat player)
@immutable
class PluginAttach {
  const PluginAttach({required this.ok, this.reason, this.tier, this.glRenderer, this.outputSize});

  final bool ok;
  final String? reason;
  final PluginTier? tier;

  /// The GPU that draws, as ANGLE names it: for the troubleshooting page
  final String? glRenderer;
  final Size? outputSize;

  @override
  String toString() => ok ? 'PluginAttach(${tier?.name}, $glRenderer, $outputSize)' : 'PluginAttach(refused: $reason)';
}

/// Renderer C for one player, see the top of this file
class PluginRenderer {
  /// [handle] gives the player's handle once the plugin knows it ([Player.handle] after the controller made the
  /// texture), [setMpvProperty] sets an mpv property of that player (keepaspect), [channel] replaces the plugin's
  /// method calls (the tests), [adapter] gives the GPU in use, [now] the clock.
  PluginRenderer({
    required Future<int> Function() handle,
    Future<void> Function(String name, String value)? setMpvProperty,
    PluginChannel? channel,
    Future<PluginGpu?> Function()? adapter,
    this.maxOutputHeight = defaultMaxOutputHeight,
    this.settleDelay = const Duration(milliseconds: 150),
    this.resizeDelay = const Duration(milliseconds: 100),
    this.tierInterval = const Duration(seconds: 1),
    DateTime Function()? now,
  }) : _handle = handle,
       _setMpvProperty = setMpvProperty,
       _adapter = adapter,
       _channel = channel ?? const _MethodChannelPlugin(),
       _now = now ?? DateTime.now;

  /// Renderer C for the player of [controller]: its texture becomes the view once [attach] answers. [adapter] gives
  /// the GPU the process draws on, for the start tier (see [PluginTier.startFor]); without it the renderer string of
  /// ANGLE decides alone.
  factory PluginRenderer.forController(
    VideoController controller, {
    int maxOutputHeight = defaultMaxOutputHeight,
    Future<PluginGpu?> Function()? adapter,
  }) {
    final player = controller.player;
    return PluginRenderer(
      handle: () async {
        // The plugin knows the player once its controller made the texture
        await controller.platform.future;
        return player.handle;
      },
      setMpvProperty: (name, value) async {
        final native = player.platform;
        if (native is NativePlayer) {
          await native.setProperty(name, value);
        }
      },
      adapter: adapter,
      maxOutputHeight: maxOutputHeight,
    );
  }

  /// Where renderer C exists: this package's plugin draws it on Windows and on Linux (patch 19 of IMMUCH360-NOTE.md:
  /// the same pass, in the OpenGL ES 3.0 context of the Linux plugin), and its 360 view on macOS (patch 20: the
  /// equirectangular projection, drawn in Metal; see [stitchSupported]). On Linux [attach] answers not ok when the
  /// plugin renders in software (no EGL, no OpenGL ES 3.0), and the video plays flat.
  static bool get supported => !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  /// Where two players may draw one raw file ([setPartner], patch 7): Windows only, where the players' ANGLE contexts
  /// share their textures. On Linux and macOS a raw file of two streams is stacked in one player instead.
  static bool get pairingSupported => !kIsWeb && Platform.isWindows;

  /// Where renderer C stitches raw 360 files ([PluginProjection.raw]: fisheye and EAC pairs): Windows, Linux, and
  /// macOS since patch 22 (the Metal port of the stitches of projection_shaders.h; a raw file of two streams is
  /// stacked in one player there, as on Linux, [pairingSupported] being Windows only).
  static bool get stitchSupported => !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  /// Where renderer C stabilises a raw 360 video with its camera's motion ([setStabilization]): wherever it stitches,
  /// Windows, Linux, and macOS since patch 23 (the Swift port of stabilization.h, the correction drawn by the Metal port
  /// of the stitches). [stabilizationSupportedOn] gives the same rule for a system the caller names.
  static bool get stabilizationSupported {
    // kIsWeb first: dart:io's Platform, which [_system] reads, throws on the web
    if (kIsWeb) {
      return false;
    }
    final system = _system;
    return system != null && stabilizationSupportedOn(system);
  }

  /// [stabilizationSupported] on [platform]: the app's gate asks it of defaultTargetPlatform, which its tests set, so
  /// that a test of the gate tells every system apart wherever it runs
  static bool stabilizationSupportedOn(TargetPlatform platform) => switch (platform) {
        TargetPlatform.windows || TargetPlatform.linux || TargetPlatform.macOS => true,
        _ => false,
      };

  /// The computer this runs on, null on another system
  static TargetPlatform? get _system => Platform.isWindows
      ? TargetPlatform.windows
      : Platform.isLinux
          ? TargetPlatform.linux
          : Platform.isMacOS
              ? TargetPlatform.macOS
              : null;

  /// The default cap of the output's height, in lines: the render height cap of Immuch360's flat player
  /// ([VideoController.maxOutputHeight] there)
  static const defaultMaxOutputHeight = 1440;

  final Future<int> Function() _handle;
  final Future<void> Function(String name, String value)? _setMpvProperty;
  final PluginChannel _channel;

  /// The GPU in use as DXGI describes it, for the start tier (PluginTier.startFor); none in the tests
  final Future<PluginGpu?> Function()? _adapter;

  /// The longest wait for [_adapter] at an attach: an app that reads it at its start has it long before a 360° video
  static const adapterTimeout = Duration(seconds: 2);
  final DateTime Function() _now;

  /// The most lines of the output; the window's shape is kept
  final int maxOutputHeight;

  /// After the last move of the view, the sharper filter of a view at rest
  final Duration settleDelay;

  /// Window size changes closer than this are merged: each new size is a new texture of the player
  final Duration resizeDelay;

  /// The least time between two tier changes once a frame was drawn
  final Duration tierInterval;

  int? _handleValue;
  PluginProjection? _projection;
  PluginTier? _tier;
  Size? _outputSize;
  String? _glRenderer;
  bool _attached = false;
  bool _disposed = false;
  DateTime? _lastTierChange;

  // The view: the newest one asked, the one last sent, and whether a send waits for a frame or for the plugin
  PluginView _view = const PluginView();
  bool _viewSharp = true;
  PluginView? _sentView;
  bool? _sentSharp;
  bool _frameScheduled = false;
  bool _sending = false;
  Timer? _settle;
  Timer? _resize;

  // setProjection, setOutputSize, setTier and detach go to the plugin one after the other
  Future<void> _queue = Future.value();

  /// The renderer of the second player of a pair ([setPartner]): its tier follows this one's
  PluginRenderer? _partner;

  // The stabilisation ([setStabilization]): the table and the switch asked, and what the plugin has
  PluginStabilization? _stabilization;
  bool _stabilizationEnabled = false;
  PluginStabilization? _sentStabilization;
  bool? _sentStabilizationEnabled;

  bool get attached => _attached;
  PluginTier? get tier => _tier;
  PluginProjection? get projection => _projection;
  String? get glRenderer => _glRenderer;
  PluginView get view => _view;
  PluginStabilization? get stabilization => _stabilization;
  bool get stabilizationEnabled => _stabilizationEnabled;

  /// Draws the player through renderer C from now on: [projection] at [tier] (or the start tier of the GPU when
  /// null), into an output of [outputSize] physical pixels capped at [maxOutputHeight] lines. Call it before the file
  /// opens, so that the first texture already is the view. Answers whether C draws; when not, the player is as
  /// before.
  Future<PluginAttach> attach({
    required PluginProjection projection,
    required Size outputSize,
    PluginTier? tier,
    PluginView view = const PluginView(),
  }) {
    final done = Completer<PluginAttach>();
    _enqueue(() async {
      if (_disposed) {
        done.complete(const PluginAttach(ok: false, reason: 'disposed'));
        return;
      }
      final handle = _handleValue ??= await _handle();
      _projection = projection;
      _outputSize = outputSize;
      _view = view;
      _viewSharp = true;
      // The frame mpv draws keeps the video's shape exactly: mpv's own letterbox would leave a row or a column of
      // black at the seam or at a pole, where the intermediate size was rounded
      await _setMpvProperty?.call('keepaspect', 'no');
      var chosen = tier ?? PluginTier.w2880;
      var result = await _channel.enable(handle, _setup(projection, chosen, outputSize));
      if (result.ok && tier == null) {
        // The GPU is known once the plugin made its context: a dedicated one starts at the full size. No frame is
        // drawn yet, so the change costs nothing.
        final start = PluginTier.startFor(result.glRenderer, adapter: await _gpuAdapter());
        if (start != chosen) {
          chosen = start;
          result = await _channel.enable(handle, _setup(projection, chosen, outputSize));
        }
      }
      if (!result.ok) {
        _log.warning('renderer C refused: ${result.reason}');
        // The plugin draws the player flat again, a projection that was on before included
        _attached = false;
        await _setMpvProperty?.call('keepaspect', 'yes');
        done.complete(PluginAttach(ok: false, reason: result.reason, glRenderer: result.glRenderer));
        return;
      }
      _attached = true;
      _tier = chosen;
      _glRenderer = result.glRenderer;
      _lastTierChange = null;
      _sentView = null;
      _sentSharp = null;
      _scheduleViewSend();
      // A table given before the attach, or kept from the previous file of the same video
      await _sendStabilization();
      _log.info('renderer C: ${chosen.name}, ${result.glRenderer}, ${result.outputWidth}x${result.outputHeight}');
      done.complete(
        PluginAttach(
          ok: true,
          tier: chosen,
          glRenderer: result.glRenderer,
          outputSize: result.outputWidth == null || result.outputHeight == null
              ? null
              : Size(result.outputWidth!.toDouble(), result.outputHeight!.toDouble()),
        ),
      );
    }, onError: (error) => done.complete(PluginAttach(ok: false, reason: '$error')));
    return done.future;
  }

  /// The view. [moving]: part of a drag, a wheel turn or a held key, drawn bilinear, the sharper filter coming
  /// [settleDelay] after the last move; false for a view that rests at once. However often this is called, the plugin
  /// gets at most one view per Flutter frame, the newest.
  void setView(PluginView view, {bool moving = true}) {
    if (_disposed) {
      return;
    }
    _view = view;
    if (!_attached) {
      // Kept for the next attach, which sends it
      return;
    }
    _settle?.cancel();
    if (moving) {
      _viewSharp = false;
      _settle = Timer(settleDelay, () {
        _viewSharp = true;
        _scheduleViewSend();
      });
    } else {
      _viewSharp = true;
    }
    _scheduleViewSend();
  }

  /// Another projection for the same video (the 3D cycle, the 180 and 360 switch): uniforms of the pass only,
  /// nothing of mpv
  Future<bool> setProjection(PluginProjection projection) => _change(() async {
    _projection = projection;
    return _enable();
  });

  /// The window's new size in physical pixels: the output follows after [resizeDelay] without a new size, so that a
  /// window dragged by its border makes a few textures, not one per pixel. The intermediate texture does not change.
  void setOutputSize(Size size) {
    if (_disposed || size == _outputSize) {
      return;
    }
    _outputSize = size;
    _resize?.cancel();
    _resize = Timer(resizeDelay, () => unawaited(_change(_enable)));
  }

  /// Another tier, from the renderer probe; false (nothing done) within [tierInterval] of the previous change, since
  /// mpv then draws its frame again at the new size
  Future<bool> setTier(PluginTier tier) {
    final last = _lastTierChange;
    if (tier == _tier) {
      return Future.value(true);
    }
    if (last != null && _now().difference(last) < tierInterval) {
      return Future.value(false);
    }
    return _change(() async {
      final previous = _tier;
      _tier = tier;
      final ok = await _enable();
      if (ok) {
        _lastTierChange = _now();
        // The second player of a pair draws its stream at the same tier
        await _partner?._followTier(tier);
      } else {
        _tier = previous;
      }
      return ok;
    });
  }

  // The tier of the primary player of a pair, at once: the second player's frame changes with the first's
  Future<bool> _followTier(PluginTier tier) => tier == _tier
      ? Future.value(true)
      : _change(() async {
          final previous = _tier;
          _tier = tier;
          final ok = await _enable();
          if (!ok) {
            _tier = previous;
          }
          return ok;
        });

  /// The player of [partner], attached with [PluginProjection.secondary], decodes stream 1 of this player's stitch
  /// (two players for one raw file); null ends the pairing. Both must be attached, this one with a projection of
  /// [PluginProjection.partnerStream]. False when the plugin refused (the two players cannot read each other's
  /// textures).
  Future<bool> setPartner(PluginRenderer? partner) => _change(() async {
    final handle = _handleValue;
    final other = partner?._handleValue;
    if (!_attached || handle == null || (partner != null && (other == null || !partner._attached))) {
      return false;
    }
    final result = await _channel.setPartner(handle, other);
    if (!result.ok) {
      _log.warning('renderer C refused the second player: ${result.reason}');
      _partner = null;
      return false;
    }
    _partner = partner;
    final tier = _tier;
    if (partner != null && tier != null) {
      await partner._followTier(tier);
    }
    return true;
  });

  /// The stabilisation of the raw video this player draws: [table] the corrections of its frames (null for none), the
  /// correction applied while [enabled] (the player's switch). The table goes to the plugin once (a switch flipped
  /// sends the switch only), and is kept for the next attach of the same renderer; [detach] takes it out of the
  /// plugin, so that a player handed to another video does not keep it. The frame shown is drawn again at once, a
  /// paused one included. False while not attached (kept for the attach) or when the plugin refused the table.
  Future<bool> setStabilization(PluginStabilization? table, {required bool enabled}) => _change(() async {
    _stabilization = table;
    _stabilizationEnabled = enabled;
    return _sendStabilization();
  });

  Future<bool> _sendStabilization() async {
    final handle = _handleValue;
    if (!_attached || handle == null) {
      return false;
    }
    final table = _stabilization;
    final enabled = _stabilizationEnabled;
    final replace = !identical(table, _sentStabilization);
    if (!replace && enabled == _sentStabilizationEnabled) {
      return true;
    }
    if (table == null && _sentStabilizationEnabled == null) {
      // Nothing was ever sent: nothing to take back
      return true;
    }
    final result = await _channel.setStabilization(handle, enabled: enabled, replaceTable: replace, table: table);
    if (!result.ok) {
      _log.warning('renderer C refused the stabilisation: ${result.reason}');
      return false;
    }
    _sentStabilization = table;
    _sentStabilizationEnabled = enabled;
    if (replace && table != null) {
      _log.info('renderer C stabilises with ${table.length} frames, ${enabled ? 'on' : 'off'}');
    }
    return true;
  }

  /// What the plugin drew since the previous call; [probe] asks for five pixels of the next draw (the next call
  /// gives them)
  Future<ProjectionStats?> stats({bool probe = false}) async {
    final handle = _handleValue;
    if (handle == null || !_attached) {
      return null;
    }
    final stats = await _channel.stats(handle, probe: probe);
    if (stats != null && (stats.frames > 0 || stats.redraws > 0) && _lastTierChange == null) {
      // The first frame: from now on a tier change makes mpv draw again
      _lastTierChange = _now().subtract(tierInterval);
    }
    return stats;
  }

  /// The player's texture shows the video's frame again, as for a flat video; the renderer can attach again
  Future<void> detach() {
    _settle?.cancel();
    _resize?.cancel();
    final done = Completer<void>();
    _enqueue(() async {
      // The plugin ends the pairing of a player that goes flat
      _partner = null;
      if (_attached) {
        _attached = false;
        final handle = _handleValue;
        if (handle != null) {
          if (_sentStabilizationEnabled != null) {
            // The plugin's player may go to another video: the table leaves with this one
            await _channel.setStabilization(handle, enabled: false, replaceTable: true);
          }
          await _channel.disable(handle);
        }
        _sentStabilization = null;
        _sentStabilizationEnabled = null;
        await _setMpvProperty?.call('keepaspect', 'yes');
      }
      done.complete();
    }, onError: (_) => done.complete());
    return done.future;
  }

  /// [detach], and no call afterwards
  Future<void> dispose() async {
    await detach();
    _disposed = true;
  }

  ProjectionSetup _setup(PluginProjection projection, PluginTier tier, Size outputSize) => ProjectionSetup(
    kind: projection.kind,
    eye: projection.eye,
    crop: projection.crop,
    tracks: projection.tracks,
    streamsEnabled: projection.streamsEnabled,
    uniforms: projection.uniforms,
    maxFrameWidth: projection.halfTier ? tier.maxFrameWidth ~/ 2 : tier.maxFrameWidth,
    maxFramePixels: projection.halfTier ? tier.maxFramePixels ~/ 2 : tier.maxFramePixels,
    // The second player of a pair shows nothing: the smallest texture
    outputWidth: projection.secondary ? 2 : math.max(1, outputSize.width.round()),
    outputHeight: projection.secondary ? 2 : math.max(1, outputSize.height.round()),
    maxOutputHeight: maxOutputHeight,
    partnerStream: projection.partnerStream,
    secondary: projection.secondary,
    aspect: projection.aspect,
  );

  Future<PluginGpu?> _gpuAdapter() async {
    final adapter = _adapter;
    if (adapter == null) {
      return null;
    }
    try {
      return await adapter().timeout(adapterTimeout, onTimeout: () => null);
    } catch (error) {
      _log.fine('GPU adapter not known, the start tier follows the name: $error');
      return null;
    }
  }

  Future<bool> _enable() async {
    final handle = _handleValue;
    final projection = _projection;
    final tier = _tier;
    final size = _outputSize;
    if (!_attached || handle == null || projection == null || tier == null || size == null) {
      return false;
    }
    final result = await _channel.enable(handle, _setup(projection, tier, size));
    if (!result.ok) {
      _log.warning('renderer C refused a change: ${result.reason}');
    }
    return result.ok;
  }

  Future<bool> _change(Future<bool> Function() action) {
    final done = Completer<bool>();
    _enqueue(() async => done.complete(_disposed ? false : await action()), onError: (_) => done.complete(false));
    return done.future;
  }

  void _enqueue(Future<void> Function() action, {required void Function(Object error) onError}) {
    _queue = _queue.then((_) async {
      try {
        await action();
      } catch (error, stack) {
        _log.warning('renderer C call failed', error, stack);
        onError(error);
      }
    });
  }

  /// One view per Flutter frame at most: the newest when the frame comes, and only once the plugin answered the
  /// previous one, so that views never pile up on the platform thread
  void _scheduleViewSend() {
    if (_frameScheduled || !_attached || _disposed) {
      return;
    }
    _frameScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _frameScheduled = false;
      unawaited(_sendView());
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  Future<void> _sendView() async {
    final handle = _handleValue;
    if (_sending || handle == null || !_attached || _disposed) {
      return;
    }
    final view = _view;
    final sharp = _viewSharp;
    if (view == _sentView && sharp == _sentSharp) {
      return;
    }
    _sending = true;
    try {
      await _channel.setView(handle, view, sharp: sharp);
      _sentView = view;
      _sentSharp = sharp;
    } catch (error) {
      _log.fine('renderer C view not sent: $error');
    } finally {
      _sending = false;
    }
    if (_view != _sentView || _viewSharp != _sentSharp) {
      _scheduleViewSend();
    }
  }
}
