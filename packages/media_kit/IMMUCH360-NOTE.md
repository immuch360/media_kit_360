> This note was written in the Immuch360 app repository (github.com/freeKC/Immuch360), where this package lived
> under `mobile/packages/` until it moved to github.com/immuch360/media_kit_360 on 10 November 2026: the paths
> under `mobile/` and `.github/` below are that repository's, and "the app" is Immuch360.

Copy of `media_kit` 1.2.6 (MIT, https://github.com/media-kit/media-kit, folder `media_kit`) at commit
`c533e446755f51cf53c7e57aea873f2aa5355f81` of `main` (2026-08-30), the newest commit of `main` on 2026-10-08, which
carries the 2026 fixes the pub.dev release 1.2.6 of 2025-12-13 lacks (#1440, #1446, `observeEvent` of #1429). Used by
Immuch360 Desktop through `dependency_overrides` in `mobile/pubspec.yaml`, with the copies of `media_kit_video` and
`media_kit_libs_windows_video` of the same commit. The MIT notice is in `LICENSE`, as upstream has it. `lib/ffi/` is
upstream's copy of `package:ffi` 1.2.1 (the Dart project authors, BSD-3-Clause), whose file headers refer to a LICENSE
and an AUTHORS file that upstream left out: both are added there, from the pub.dev archive of that version, and the
licence is also in `mobile/packages/media_kit_video/windows/NOTICES.md`, which the Windows ZIP carries. The Dart code
under `lib/` is unchanged but for punctuation (four em dashes of doc comments in
`lib/src/player/platform_player.dart` and `lib/src/player/web/utils/duration.dart` became commas and brackets, the
fork's texts having none) and for the patches below.

Why a copy and not a git dependency on that commit: upstream's `pubspec.yaml` declares `assets/web/hls1.4.10.js`
(375 KB) for its web player, and Flutter bundles the assets of every dependency of an app into every build of it
(`flutter_tools` `asset.dart`), so the Android and iOS apps of Immuch360, which share `mobile/pubspec.yaml` with the
desktop, would carry that file. Immuch360 has no web build.

What differs from upstream, to apply again when a newer commit is copied here:

- `pubspec.yaml`: no `flutter: assets:` section; no `resolution: workspace`, no `screenshots`, no dev dependencies;
  `publish_to: none`, version `1.2.6+immuch360`.
- Left out: `assets/` (the web player's hls.js), `screenshots/`, `example/`, `test/`.

Patches:

1. media_kit #1449, "Player.dispose() leaves COM uninitialized on Windows, permanently breaking drag-and-drop after 4
   disposals" (open on 2026-10-08, the code of the pinned commit unchanged on that path)
   (`lib/src/player/native/player/real.dart`, `_restoreComReference`). Each disposal of a player took one COM
   reference off the thread the Dart code runs on, the window's thread, without the matching initialisation; once the
   references Flutter and the plugins hold were gone, OLE tore the window's drop target down. After
   `mpv_terminate_destroy`, which `dispose` runs five seconds later, one `CoInitializeEx(NULL,
   COINIT_APARTMENTTHREADED)` gives the reference back (S_FALSE: COM was set up, one more reference), the workaround
   the issue measured (41 players made and disposed, drag and drop alive). Should a later libmpv balance its calls,
   the thread keeps one reference more per disposal, which keeps COM set up as it must stay. The app's player pool
   (`mobile/lib/desktop/video/player_pool.dart`) also disposes rarely. Checked on 2026-10-08 by the soak of the
   measurement harness (`IMMUCH360_MEASURE_SOAK=8`, its `oleAtEnd`, which probes COM on the window's thread), with
   the libmpv of `media_kit_libs_windows_video`: without the patch COM was torn down after 8 disposals, with it COM
   stayed set up, handles and memory flat.

2. Linux, libmpv's PipeWire output kept out of a player when no PipeWire server answers
   (`lib/src/player/native/utils/pipewire.dart`, `lib/src/player/native/player/real.dart`, `_create`, `open` and
   `_keepOffPipeWire`; `example/integration_test/audio_outputs_test.dart`; 17 December 2026, lot MK-LINUX-HANG of Immuch360's program of 17
   December). The example's integration tests hung now and then on the plugin CI's Ubuntu 26.04 runner (runs 47579956145
   and 47736638350, about 2 runs in 10; last line `NativeReferenceHolder: Allocated`, and the test's own 60 s timeout
   never fired). Reproduced in an Ubuntu 26.04 container (Mesa 26.2.4, libmpv 0.41.0, libpipewire 1.6.2, Xvfb, no
   PipeWire server, as on the runner): 3 hangs in 112 runs of the Spatial test on two CPUs, none in 30 on four. gdb at
   each hang, before anything else touched the process: mpv's core thread waits in `pw_thread_loop_stop`, joining the
   thread of mpv's PipeWire output (`ao_pipewire.c`, `uninit` from `hotplug_init`, while it lists the audio devices for
   `audio-device-list`, which this player observes), and that thread sleeps in `epoll_wait` with no wakeup to come; the
   window's thread, which runs the Dart code since Flutter 3.47 (there is no `io.flutter.ui` thread), waits in
   `mpv_hook_add` for the core (`lock_core`), so the whole window is frozen. Other hangs left Dart waiting for an answer
   of the core that never came (the player never finished opening): the same core, the same stop. The cause is in
   libpipewire 1.6 (`spa/plugins/support/loop.c`, `loop_queue_invoke`, still so on `master` in December 2026): an invoke
   made from another thread while the loop's thread has not yet entered the loop (`impl->thread` still 0) runs in the
   caller and signals no wakeup. mpv's PipeWire output, when `pw_context_connect` fails (no server), stops the loop it
   started a moment before, right after unlocking it: when the loop's thread takes the lock between the stopper's read
   of `impl->thread` and its own lock, it enters, sees the loop still running and sleeps; the stop then sets `running`
   to false with nobody to wake. In the lot's runs, gdb's attach, by interrupting the sleep, was often enough to end
   it: once the first backtraces were taken, the hung app went on (not always: in one hang attached at about 4 minutes
   the run still did not finish). The same steps in a small C program with no Flutter and no plugin
   (`pw_thread_loop_new`, lock, start, `pw_context_new`, `pw_context_connect` failing, unlock, stop) hung 3 times in
   9,000 rounds on one starved CPU. Without a server, mpv tries this output each time it lists the devices (every output
   of mpv is tried there, whatever `ao` says, `audio/out/ao.c`, `ao_hotplug_get_device_list`) and each time it opens the
   audio of a file (PipeWire first in mpv's order). Who could meet it: a Linux computer whose libmpv has the PipeWire
   output and whose libpipewire is 1.6 (1.4 tests `impl->thread` the same way, not tried), but where no PipeWire server
   runs for the user (PulseAudio alone, a session without one, a container, a CI runner).

   Now, on Linux, each player asks first (`keepMpvOffPipeWire`) whether a PipeWire server takes a connection on the
   sockets libpipewire would use (`$PIPEWIRE_RUNTIME_DIR`, else `$XDG_RUNTIME_DIR`, else `$USERPROFILE`, then
   `/run/pipewire`, each with `pipewire-0`, as `src/modules/module-protocol-native/local-socket.c`; a socket file nobody
   listens on, or any error of the check, counts as none). When none does and the user named no server
   (`PIPEWIRE_REMOTE`), the player does not observe `audio-device-list` (it sends `[auto]` once on
   `stream.audioDevices`, so that no listener waits), and right after `mpv_initialize`, before any output is opened, it
   names in `ao` mpv's usual outputs for Linux that this libmpv has, in mpv's order (`pulse`, `alsa`, `oss`, `jack`,
   `sndio`, each tried alone first, since a list naming an output libmpv lacks is refused whole; none at all gives
   `null`, no sound, with an error in the log): mpv then never starts its PipeWire output, so the stop cannot be lost.
   An `ao` the app set itself is left as it is. A preferred device of the form `pipewire/...` cannot bring the output
   back (`ao_init_best` follows the driver of `audio-device` only when `ao` names none). The question is asked again
   when `open` loads a file (after its stop, when no output is open): a server gone since the player was made keeps that
   file off PipeWire's output and ends the observation of `audio-device-list`; a server started later serves the players
   made after it. `Player.state.audioDevices` stays `[auto]` on a computer without a server (the Immuch360 app reads no
   device list). Nothing changes where a server answers, on the other systems, or in the test mode of media_kit, and
   nothing of the process changes (no environment variable, nothing for the programs the app starts). What is left, for
   a player made while a server answered whose server goes away later: until its next `open`, mpv may list the devices
   again through PipeWire's output when it refreshes the list, and it opens the next entry of a playlist itself, as
   `add` and `jump` do, without the question. And where ALSA's default device is PipeWire's ALSA plugin (pipewire-alsa)
   with no server, the `alsa` output loads libpipewire itself, which mpv's autoprobe did before too; not tried. A
   workaround of a library bug: the lost wakeup belongs to libpipewire (an invoke from another thread should signal the
   loop, or read `impl->thread` under the loop's lock); not reported upstream from here.

   Checked by `example/integration_test/audio_outputs_test.dart` (the plugin CI's Linux job, under `timeout`, since a
   hang leaves Dart unable to fail by itself): a server answers only when its socket takes a connection (none, no
   folder, a socket file nobody listens on, a listening socket in the first or the second folder) and the folders are
   libpipewire's; without a server, a player with mpv's verbose log plays a short tone to its end with no line of
   `ao/pipewire` in its log, with the default device and with a device `pipewire/...` (before the change: `requested
   format: 48000 Hz, mono channels, s16`, `Headers version: 1.6.0`, `Library version: 1.6.2`; after: the tone tried on
   `ao/pulse`, `ao/alsa`, `ao/jack` and `ao/sndio` in turn, the runner having no sound card, and never on
   `ao/pipewire`); and 40 players made, played and disposed one after another, no video output at all.
