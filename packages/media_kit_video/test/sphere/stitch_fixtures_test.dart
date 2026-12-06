// Immuch360, patch 22: the fixtures of the comparison of renderer C's stitches between Linux and macOS (patch 23: a
// fixture may also hold the correction of a stabilised frame, which both harnesses turn the stitch by). Each JSON of
// common/renderer/test/stitch_fixtures holds a rawProjection as the Immuch360 app sends it to the plugin for the frame
// mpv draws (its RawVideoPlan of a camera, then rewriteRawRegions of the route: written by the app's code, see the
// "note" of each file), with that frame's size, the streams decoded and the streams in the frame. This test writes
// what the plugin's Dart makes of them (PluginProjection.raw: the kind, the streams, the uniforms by name) into
// common/renderer/test/stitch_fixtures.txt, with the views both harnesses draw, and fails when the file is not the
// one it writes: the Linux reference (linux/test/stitch_reference.cc) and the macOS test (macos/test/spatial/main.swift)
// read that file, so both draw what the plugin is given on every system.
//
//   flutter test test/sphere/stitch_fixtures_test.dart                         # checks the file
//   STITCH_FIXTURES_WRITE=1 flutter test test/sphere/stitch_fixtures_test.dart # writes it

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit_video/sphere.dart';

/// The views drawn of every fixture: name, yaw, pitch, vertical field of view (degrees), sharp (1 at rest, 0 moving),
/// output width and height. At 480 x 270 a frame of up to 1060 texels around the sphere is magnified (Catmull-Rom at
/// rest), a wider one is shrunk (four reads at rest); 240 x 136 shrinks every frame. Sizes are even, as the outputs of
/// renderer C and of the Metal output are
const _views = <(String, double, double, double, int, int, int)>[
  ('ahead', 0, 0, 90, 1, 480, 270),
  ('right', 90, 0, 90, 1, 480, 270),
  ('behind', 180, 0, 90, 1, 480, 270),
  ('left-up', -90, 30, 100, 1, 480, 270),
  ('down', 45, -60, 90, 1, 480, 270),
  ('zenith', 0, 85, 90, 1, 480, 270),
  ('moving', 30, 10, 90, 0, 480, 270),
  ('shrunk', -150, -20, 110, 1, 240, 136),
];

String _number(double value) => value == value.roundToDouble() && value.abs() < 1e9 ? '${value.toInt()}' : '$value';

String fixturesText(Directory folder) {
  final out = StringBuffer()
    ..writeln('# Written by test/sphere/stitch_fixtures_test.dart from common/renderer/test/stitch_fixtures/*.json:')
    ..writeln(
        '# what PluginProjection.raw makes of each rawProjection, as the plugin receives it. Do not edit by hand.')
    ..writeln('# view NAME YAW PITCH FOV SHARP WIDTH HEIGHT')
    ..writeln(
        '# fixture NAME, then kind, tracks, enabled, frame WIDTH HEIGHT, uniform NAME VALUES..., correction W X Y Z '
        '(a fixture turned by a stabilisation correction, patch 23), end');
  for (final (name, yaw, pitch, fov, sharp, width, height) in _views) {
    out.writeln('view $name ${_number(yaw)} ${_number(pitch)} ${_number(fov)} $sharp $width $height');
  }
  final files = folder.listSync().whereType<File>().where((file) => file.path.endsWith('.json')).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final name = file.uri.pathSegments.last.replaceAll('.json', '');
    final fixture = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final projection = PluginProjection.raw(
      jsonEncode(fixture['rawProjection']),
      streamsEnabled: [for (final value in fixture['streamsEnabled']! as List) value as bool],
      streamsInFrame: fixture['streamsInFrame'] as int?,
    );
    final frame = fixture['frame']! as List;
    out
      ..writeln('fixture $name')
      ..writeln('kind ${projection.kind.code}')
      ..writeln('tracks ${projection.tracks}')
      ..writeln('enabled ${projection.streamsEnabled.map(_number).join(' ')}')
      ..writeln('frame ${frame[0]} ${frame[1]}');
    final names = projection.uniforms.keys.toList()..sort();
    for (final uniform in names) {
      out.writeln('uniform $uniform ${projection.uniforms[uniform]!.map(_number).join(' ')}');
    }
    // Patch 23: the correction of the frame (a unit quaternion w, x, y, z of SetStabilization's table), which both
    // harnesses turn the stitch by, as renderer C and the Metal output do with the table of a stabilised video
    final correction = fixture['correction'] as List?;
    if (correction != null) {
      out.writeln('correction ${[for (final value in correction) (value as num).toDouble()].map(_number).join(' ')}');
    }
    out.writeln('end');
  }
  return out.toString();
}

void main() {
  test('stitch_fixtures.txt is what the plugin makes of the fixtures', () {
    final folder = Directory('common/renderer/test/stitch_fixtures');
    final target = File('common/renderer/test/stitch_fixtures.txt');
    final text = fixturesText(folder);
    expect(text, contains('fixture '), reason: 'the fixtures of ${folder.path}');
    if (Platform.environment['STITCH_FIXTURES_WRITE'] == '1') {
      target.writeAsStringSync(text);
    }
    expect(target.readAsStringSync(), text, reason: 'run with STITCH_FIXTURES_WRITE=1 to write it');
  });

  test('every fixture is a stitch of the kinds the passes draw, with its frame and both lenses or faces', () {
    final text = fixturesText(Directory('common/renderer/test/stitch_fixtures'));
    final kinds = RegExp(r'^kind (\d)$', multiLine: true).allMatches(text).map((match) => match[1]).toSet();
    expect(kinds, {'1', '2'}, reason: 'fisheye pairs and EAC pairs');
    expect(RegExp(r'^enabled 1 0$', multiLine: true).hasMatch(text), isTrue, reason: 'a one lens mode');
    expect(RegExp(r'^tracks 2$', multiLine: true).hasMatch(text), isTrue, reason: 'two EAC tracks stacked');
  });
}
