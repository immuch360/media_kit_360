// The audio outputs of libmpv on a Linux computer where no PipeWire server answers (media_kit's IMMUCH360-NOTE.md,
// patch 2), in the example app built for Linux on a virtual screen, as the plugin CI's runner and a desktop without
// PipeWire are. Without a server, libmpv's PipeWire output started a pw_thread_loop and stopped it at once each time it
// listed the audio devices (which media_kit observed for every player) and each time it opened the audio of a file, and
// libpipewire 1.6 could lose the wakeup of that stop: mpv's core thread waited for ever, the app's next call into that
// player too, and since Dart runs on the window's thread with Flutter 3.47 the whole app froze (plugin CI runs
// 47579956145 and 47736638350, last line "NativeReferenceHolder: Allocated"). Checked here:
// - a PipeWire server answers only when its socket takes a connection;
// - without a server, a player plays a sound to its end with no line of mpv's PipeWire output in its log (mpv names the
//   output it tries in its verbose log: ao/pipewire), with the default device and with a device of PipeWire's, and an
//   output the app chose itself stays;
// - many players made, played and disposed one after another, no video output at all. A hang there shows as a test
//   that never ends (Dart's own timeouts cannot fire while its thread waits in libmpv), so the CI step runs it under
//   `timeout`.
// Run by the Linux job of .github/workflows/ci.yml, from example/:
//   timeout 600 xvfb-run -a -s "-screen 0 1280x800x24" flutter test integration_test/audio_outputs_test.dart -d linux
//   IMMUCH360_AUDIO_PLAYERS   how many players in the last test (default 40)

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
// ignore: implementation_imports
import 'package:media_kit/src/player/native/utils/pipewire.dart';

/// 0.3 s of a 440 Hz tone, 48 kHz mono 16 bit PCM in a WAV file
String _writeToneWav(String path) {
  const rate = 48000;
  const samples = rate * 3 ~/ 10;
  final data = ByteData(44 + 2 * samples);
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      data.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + 2 * samples, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, 2 * rate, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, 2 * samples, Endian.little);
  for (var i = 0; i < samples; i++) {
    data.setInt16(44 + 2 * i, (8000 * math.sin(2 * math.pi * 440 * i / rate)).round(), Endian.little);
  }
  File(path).writeAsBytesSync(data.buffer.asUint8List());
  return path;
}

/// Opens [clip] in [player] and waits for its end: the file opened (its duration known) and played to its end, at
/// once when no audio output opened (no sound card on a runner); false after 10 s
Future<bool> _playToEnd(Player player, String clip) async {
  await player.open(Media(clip));
  for (var waited = 0; waited < 200; waited++) {
    if (player.state.duration > Duration.zero && player.state.completed) {
      return true;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return false;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a PipeWire server answers only when its socket takes a connection', (tester) async {
    final empty = Directory.systemTemp.createTempSync('pipewire-empty');
    final serving = Directory.systemTemp.createTempSync('pipewire-serving');
    final gone = Directory.systemTemp.createTempSync('pipewire-gone');
    final server = await ServerSocket.bind(
      InternetAddress('${serving.path}/pipewire-0', type: InternetAddressType.unix),
      0,
    );
    // A socket file left by a server that is gone: closed, its file kept
    final left = await ServerSocket.bind(InternetAddress('${gone.path}/pipewire-0', type: InternetAddressType.unix), 0);
    await left.close();
    try {
      expect(await pipeWireServerAnswers([empty.path]), isFalse, reason: 'no socket');
      expect(await pipeWireServerAnswers([]), isFalse, reason: 'no folder');
      expect(await pipeWireServerAnswers([gone.path]), isFalse, reason: 'a socket file nobody listens on');
      expect(await pipeWireServerAnswers([serving.path]), isTrue, reason: 'a listening socket');
      expect(await pipeWireServerAnswers([empty.path, serving.path]), isTrue, reason: 'in the second folder');
      expect(pipeWireSocketFolders({'XDG_RUNTIME_DIR': '/run/user/1000'}), ['/run/user/1000', '/run/pipewire']);
      expect(pipeWireSocketFolders({'PIPEWIRE_RUNTIME_DIR': '/tmp/pw', 'XDG_RUNTIME_DIR': '/run/user/1000'}), [
        '/tmp/pw',
        '/run/pipewire',
      ]);
      expect(pipeWireSocketFolders({}), ['/run/pipewire']);
    } finally {
      await server.close();
      for (final folder in [empty, serving, gone]) {
        folder.deleteSync(recursive: true);
      }
    }
  });

  testWidgets('without a PipeWire server a player never tries libmpv\'s PipeWire output', (tester) async {
    if (await pipeWireServerAnswers(pipeWireSocketFolders(Platform.environment))) {
      // ignore: avoid_print
      print('skipped: a PipeWire server answers here');
      return;
    }
    final clip = _writeToneWav('${Directory.systemTemp.path}/audio-outputs-tone.wav');
    MediaKit.ensureInitialized();
    // The default device; a device of PipeWire's, as an app may have kept from a session that had a server; and an
    // output the app chose itself, which stays
    for (final (device, chosen) in const [
      (null, null),
      (AudioDevice('pipewire/alsa_output.pci-0000_00_1f.3.analog-stereo', ''), null),
      (null, 'alsa'),
    ]) {
      // mpv names in its verbose log the output it tries for a file: ao/pipewire, ao/pulse, ao/alsa
      final player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.v));
      var playing = false;
      final outputs = <String>[];
      final pipeWire = <String>[];
      final subscription = player.stream.log.listen((log) {
        if (log.prefix == 'cplayer' && log.text.startsWith('Playing:')) {
          playing = true;
        }
        if (playing && log.prefix.startsWith('ao/') && !outputs.contains(log.prefix)) {
          outputs.add(log.prefix);
        }
        if (log.prefix.contains('pipewire')) {
          pipeWire.add('${log.prefix}: ${log.text.trim()}');
        }
      });
      try {
        if (device != null) {
          await player.setAudioDevice(device);
        }
        if (chosen != null) {
          await (player.platform! as NativePlayer).setProperty('ao', chosen);
        }
        final ended = await _playToEnd(player, clip);
        // mpv's log comes a little after the player's state: the outputs it tried for the tone
        for (var waited = 0; waited < 100 && outputs.isEmpty; waited++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        // ignore: avoid_print
        print(
          '${device?.name ?? chosen ?? 'default device'}: outputs tried for the tone $outputs, '
          'lines of the PipeWire output ${pipeWire.length}',
        );
        expect(ended, isTrue, reason: 'the tone played to its end');
        expect(outputs, isNotEmpty, reason: 'mpv tried an output for the tone');
        expect(pipeWire, isEmpty, reason: 'no line of mpv\'s PipeWire output');
        if (chosen != null) {
          expect(outputs, ['ao/$chosen'], reason: 'the output the app chose, alone');
        }
      } finally {
        await subscription.cancel();
        await player.dispose();
      }
    }
  });

  testWidgets('players made, played and disposed one after another never leave the app waiting for libmpv', (
    tester,
  ) async {
    final clip = _writeToneWav('${Directory.systemTemp.path}/audio-outputs-tone.wav');
    final count = int.tryParse(Platform.environment['IMMUCH360_AUDIO_PLAYERS'] ?? '') ?? 40;
    MediaKit.ensureInitialized();
    final watch = Stopwatch()..start();
    var played = 0;
    for (var i = 0; i < count; i++) {
      final player = Player(configuration: const PlayerConfiguration(logLevel: MPVLogLevel.warn));
      try {
        if (await _playToEnd(player, clip)) {
          played++;
        }
      } finally {
        await player.dispose();
      }
    }
    // ignore: avoid_print
    print('$count players made, played and disposed in ${watch.elapsedMilliseconds} ms, $played to the end');
    expect(played, count, reason: 'every player reached the end of the tone');
  }, timeout: const Timeout(Duration(minutes: 8)));
}
