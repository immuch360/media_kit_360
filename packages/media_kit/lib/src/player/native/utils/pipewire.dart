/// Immuch360: an addition to the copy of media_kit (IMMUCH360-NOTE.md, patch 2), under the MIT license of the package
/// (LICENSE).
///
/// libmpv's PipeWire audio output, when no PipeWire server answers, starts the thread of a pw_thread_loop and stops it
/// at once (mpv's ao_pipewire.c: pipewire_init_boilerplate, then uninit), each time it lists the audio devices and each
/// time it opens the audio of a file. libpipewire 1.6 can lose the wakeup of that stop (spa/plugins/support/loop.c: an
/// invoke made while the loop's thread has not yet entered the loop runs in the caller and signals nothing): mpv's core
/// thread then waits for ever, and so does every later call into that player, from the Dart code that Flutter 3.47 runs
/// on the window's thread. Without a server PipeWire can play nothing anyway, so on Linux the player keeps libmpv off
/// that output then: see [keepMpvOffPipeWire].
import 'dart:async';
import 'dart:io';

/// The folders where a PipeWire client of this process looks for the server's socket `pipewire-0` by default, as
/// libpipewire does (src/modules/module-protocol-native/local-socket.c): `$PIPEWIRE_RUNTIME_DIR`, else
/// `$XDG_RUNTIME_DIR`, else `$USERPROFILE`, then `/run/pipewire`.
List<String> pipeWireSocketFolders(Map<String, String> environment) {
  final runtime = environment['PIPEWIRE_RUNTIME_DIR'] ?? environment['XDG_RUNTIME_DIR'] ?? environment['USERPROFILE'];
  return [if (runtime != null && runtime.isNotEmpty) runtime, '/run/pipewire'];
}

/// Whether a PipeWire server takes a connection on `pipewire-0` in one of [folders]. A socket file nobody listens on
/// (a server that is gone) refuses it.
Future<bool> pipeWireServerAnswers(List<String> folders) async {
  for (final folder in folders) {
    try {
      final socket = await Socket.connect(
        InternetAddress('$folder/pipewire-0', type: InternetAddressType.unix),
        0,
        timeout: const Duration(seconds: 2),
      );
      socket.destroy();
      return true;
    } on SocketException {
      // No socket, or nobody listening on it
    } on TimeoutException {
      // A socket that does not answer is no server to play through
    }
  }
  return false;
}

/// Whether a player made now keeps libmpv off its PipeWire output: on Linux, when no PipeWire server answers and the
/// user named no server of their own (`PIPEWIRE_REMOTE`). The player then does not observe `audio-device-list`
/// (listing the devices tries every output of mpv, PipeWire's among them, whatever `ao` says) and names its outputs
/// (`ao` PulseAudio then ALSA, the next ones in mpv's order). Asked for each player, so that a server started later is
/// used by the players made after it.
Future<bool> keepMpvOffPipeWire() async {
  if (!Platform.isLinux) {
    return false;
  }
  final environment = Platform.environment;
  if ((environment['PIPEWIRE_REMOTE'] ?? '').isNotEmpty) {
    return false;
  }
  return !await pipeWireServerAnswers(pipeWireSocketFolders(environment));
}
