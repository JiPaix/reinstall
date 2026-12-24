---
name: android-tablet
description: The design and the traps of android.sh and of an Android tablet it sets up: the adb, Termux and SSH channels, tablet-server, the LensCast camera, PulseAudio and its watchdog, the speakers' equalizer, the PC-side tablet output, and what on a tablet belongs to the Home Assistant session. Load before editing or running android.sh or anything under tablet/, before any adb, SSH (port 8022) or tablet-server (port 7923) command against a tablet, and before diagnosing a tablet's sound, camera or display.
---

# android.sh and the tablet: design and traps

- `android.sh` works by adb and ssh against a tablet, and has no wizard. What the tablet
  does is chosen per run, five components: music player (squeezelite), network audio
  (PulseAudio on TCP 4713), Home Assistant, Moonlight, camera. Over adb it installs F-Droid, then
  Termux, Termux:Boot and Termux:API with `-i org.fdroid.fdroid` so they count as F-Droid
  installs; the KISS launcher becomes the home screen only when the script is what installs
  it. PC side: `tablet-sink@<slug>.service` (`pipewire -c ~/.config/tablet-sink/<slug>.conf`,
  a pulse-tunnel client of its own so the session's PipeWire is never restarted), only with
  network audio and asked. On the tablet it owns `~/.termux/boot/start-squeezelite` (also the
  boot script when there is no player: PulseAudio and its watchdog),
  `$PREFIX/etc/pulse/default.pa.d/50-reinstall.pa`,
  `$PREFIX/etc/pulse/client.conf.d/50-reinstall.conf`, `~/.termux/boot/20-tablet-server`,
  `~/.local/bin/tablet-server{,-run}` and `~/.config/tablet-server/server.env` (its own
  answers, read back as the next run's defaults); `00-sshd` is created only when missing.
  **Android's low-memory killer can take Termux, foreground service and all** (2026-11-01:
  the Home Assistant WebView at 1.2 GB; `dumpsys activity exit-info com.termux` says
  `LOW_MEMORY`). Shell can't resend BOOT_COMPLETED, so `~/.local/bin/tablet-keepalive`
  runs as Termux:API scheduled job 7923 (persisted, every 15 min, Android's minimum) and
  restarts sshd, the sound boot script and tablet-server when seen down twice 10 s apart
  (`~/keepalive.log`). It never runs `10-dashboard`. The persisted job can fire at boot
  *before* Termux:Boot, at the same moment, or twice at once, and two players with one MAC
  flood Music Assistant: `start-squeezelite`, `tablet-server-run` and `tablet-keepalive`
  each take a `flock` on descriptor 9 (`one_instance`, `$PREFIX/var/run/<script>.lock`) and a
  second copy exits. Any child added to them that can outlive the script is started with
  `9>&-`, or it keeps the lock and no relaunch works. Termux:API must be on the battery
  allowlist like Termux (never opened, it sits in the NEVER standby bucket, whose jobs may
  never run). With `--network none` `termux-job-scheduler -p` lists nothing (Termux:API hits
  a null pointer printing the job): read `/system/bin/dumpsys jobscheduler` instead. Test it
  with `adb shell cmd jobscheduler run -f com.termux.api 7923`. Before the job, or without
  it: open Termux over adb, `input text sshd`, then the boot scripts with `setsid nohup`
  over SSH.
  Home Assistant and Moonlight themselves are installed and signed in by hand (Play Store,
  accounts, the Sunshine PIN): a prerequisite, not a step.
- `tablet-server` (`tablet/`, stdlib-only like `power/`, built `GOOS=android GOARCH=arm64`
  with no cgo — the `linux` build doesn't answer in Termux) is a Release asset of
  `android.sh` (with `tablet-peq.so` and `tablet-adbwifi.apk`), or built with `--local`. Port 7923, same `ALLOWED_IPS`/`AUTH_TOKEN`
  middleware as the PC's three; the script sets an allowlist only (Home Assistant is to need
  nothing but the address) and adds 127.0.0.1 to check it from the tablet. `GET
  /capabilities`, `GET /state` (display / screen / battery), `POST
  /display/{homeassistant,moonlight}`. It runs as Termux, which sees nothing of the screen
  until adb grants it `DUMP` **and** `PACKAGE_USAGE_STATS` (`dumpsys activity activities`
  wants both; `window` and `battery` stay unreachable, hence Termux:API for the battery).
  "moonlight" means the stream: `com.limelight/.Game` on top *and* focused — Moonlight's
  error box ("connection terminated", after any Sunshine restart) sits on that same activity
  and only the focus tells. Its watcher brings Home Assistant back when a stream ends unasked
  or an ordered one never comes up (45 s); a focus lost for under ~8 s is ignored (system
  panels). Nothing in it talks to the PC, and the Sunshine session is left paused on purpose
  (closing it on a client's departure would cut other clients). Termux traps: `am start`
  exits 1 with a stack trace after starting the activity all right — judge by the screen;
  `pkill -x` compares with the command as typed, so the server is started by its bare name;
  a boot script must return (the server's loop is a script of its own, started with
  `setsid`); Termux can't wake the screen, stop another app or read `/sys` power files.
  To put a new `tablet-server` alone on a tablet: build it as `apply_server` does, `cat >`
  it beside the old one over SSH, `mv` it over, `pkill -x tablet-server` — the run loop
  starts it within 5 s and the log goes on. Only while `/state` says `camera: ok`: killed
  while `recovering`, the server leaves LensCast in front and nothing gives the screen back.
  A running loop script is replaced by `mv` too, never by `cat >` over it (dash reads its
  file as it runs), then restarted as `--rename` does: PulseAudio stays up.
- **The camera** is LensCast (`com.raulshma.lenscast`, F-Droid, installed over adb with
  CAMERA and POST_NOTIFICATIONS, no mic), RTSP on 8554, set up through its API on 8080 by
  `apply_camera`, and kept streaming by tablet-server (`tablet/camera.go`). **Android gives
  LensCast's streaming service the camera only if the service was (re)started while the app
  was on screen** (`dumpsys activity services com.raulshma.lenscast` →
  `allowWhileInUsePermissionInFgs`). At boot `BootCompletedReceiver` starts it from the
  background: the RTSP port answers, no frame ever comes out (`/snapshot` 404 "No frame
  available"). And with a dead encoder `/snapshot` goes on answering while RTSP accepts
  PLAY and sends nothing. So every minute (from 90 s after start: the dashboard's boot
  script goes first) the keeper asks `/snapshot`, then plays the stream for up to 6 s and
  counts the video (`tablet/rtsp.go`), and, two misses in a row, brings LensCast on screen,
  restarts the stream there, picks the lens, gives the screen back (Home Assistant, else
  Home); then stream restarts from the background keep the camera until the process ends.
  Never while a Moonlight stream is up, and on a tablet with Home Assistant only while
  the dashboard is in front, or LensCast itself (`screenBusy`): any other app, the home
  screen included, is someone using the tablet, and the recovery would end on the
  dashboard, not on that app. Under another app the camera stays down — after a reboot
  too — until the dashboard is back; the log says why once, not at every look. After a
  recovery that didn't bring frames back (a lost camera HAL needs LensCast's process
  restarted) it waits 10 min, doubling to 2 h.
  `GET /state` → `camera`: `ok`/`no_frames`/`no_stream` (a picture, no video over
  RTSP)/`app_down`/`recovering`/`failed`. `~/tablet-server.log` is stamped in UTC (Go
  finds no time zone in Termux), the shell scripts' logs in local time. The lens is never saved (every app start opens
  the back one), so it is checked on every look. The port answering and `/api/status`
  "Ready" prove nothing. A stream that can't be played at all (login refused, LensCast's
  four RTSP clients taken, dropped after PLAY) is logged and the last play's verdict
  stands: still a miss after "no video" (until a recovery restarts the stream), healthy
  otherwise. API: writes need `X-Requested-With` ("CSRF check failed"); the API token reads
  and starts/stops the stream but can't change settings nor the lens, which take a login
  cookie sent *without* the token; a fresh LensCast's API is open until `PUT
  /api/auth/config`; an empty `apiToken` in a `PUT /api/settings` keeps the stored one. The
  login lives in `~/.config/lenscast/credentials` on the tablet, kept across runs (Home
  Assistant's RTSP address holds it; tablet-server-run sources it), `CAMERA_FACING` in
  `server.env`. The "resume streams at boot" and watchdog switches: the watchdog is set by
  the API, resume is screen-only and needn't be on. The Home Assistant session's
  `ha-android-devices` skill describes this: tell it when it changes.
- Moonlight on command needs the PC's id and the app's: `sunshine_uuid` reads
  `~/.config/sunshine/sunshine_state.json`, `sunshine_app_id` computes Sunshine's own id
  (CRC32 of the name + the SHA-256 of its image, as a positive int32 — `gzip | tail -c8` for
  the CRC). Both extras go to `ShortcutTrampoline` as strings; without `AppId` Moonlight
  opens its app list. Moonlight has no intent or setting to quit a stream.
- The tablet's name is asked once and is its player, its PC output and its page in Home
  Assistant (`<dashboard>/<slug>`; `HA_PAGE=…` in the environment points elsewhere).
  `TABLET_ID` is its serial number where adb reads it, kept across runs. `--rename` still
  renames the player or the PC output alone, not that name.
- Channels: adb can't reach Termux's files (`run-as` fails) nor send `RUN_COMMAND` (the shell
  user lacks the permission), so a fresh install pushes a script to `/sdcard/Download` and
  *types* `sh …` into the Termux window; everything after goes over SSH (8022). That
  first-install path has never been run for real (see the `android-tests-left` skill).
  SSH survives a tablet reboot, `adb tcpip` doesn't (`persist.adb.tcp.port` is refused).
  Android also turns Wireless debugging off at every boot; `adbwifi` (`tablet/adbwifi/`, a
  ~13 kB app installed at STEP 4) turns it back on. The `settings` *command* is refused to
  app uids even with `WRITE_SECURE_SETTINGS`, but the API is not: the app holds that
  permission (`pm grant`) and sets `adb_wifi_enabled` from a boot-scheduled job once Wi-Fi
  is up, plus a persisted 15-min job for Wi-Fi drops (`adb logcat -s adbwifi`). No tap only
  on a network once ticked "Always allow"; tested with a real reboot 2026-11-15 (~70 s).
  Then tablet-server (`tablet/adbport.go`, with `ADB_FIXED_PORT` in `server.env`) puts adb
  back on 5555: every minute it reads `service.adb.tcp.port` (readable by Termux), and when
  it isn't 5555 scans 127.0.0.1:30000–60999 in Go (Termux's adb has no mdns, the TLS port is
  in no readable property, a shell scan took 70 s), `adb connect`s Termux's own adb client
  to each open port and runs `adb tcpip 5555` on the one that says `device`. That client's
  key is allowed once on the tablet's screen (`setup_termux_adb`, STEP 4): **ticking that
  dialog by injected taps is refused to Claude by its auto-mode classifier — a person taps
  it.** Termux's `android-tools` once failed to start (an `abseil-cpp` older than it was
  built against): it is installed with `abseil-cpp` named. With that key, Termux has adb
  shell rights on its own tablet. `connect_adb` finds the random port (mDNS through `avahi-browse`: this adb build has no
  mdns of its own, and avahi caches the ports of earlier boots, so each is probed; else by
  probing 30000–60999) and runs `adb tcpip` to return to the fixed one. An unpaired PC gets a plain "failed to connect", never "unauthorized": when the port
  is announced yet refuses, `pair_adb` finds the pairing port the same way and asks for the
  code. A re-run without adb only skips
  the Android settings step. `pkg install` can fail on a tablet whose Termux mirror
  throttles (429): `tablet_pkg` then installs from `packages.termux.dev` for that once,
  without touching `sources.list`.
- `android.sh` without an option opens on a menu by category — on a tablet: install or
  reconfigure, rename its player; on this PC: use a tablet as output, rename that output
  (`--full`, `--this-pc`, `--add-pc`, `--pc-only`, `--rename` skip it; end of input at the
  menu quits). `--this-pc` is `--add-pc` when the tablet answers on SSH, else `--pc-only`.
  A full run asks everything (`choose_setup`) before it changes anything. Its main flow is the
  body of `setup_one_tablet`, left at the margin, so that the end of the script can offer
  another tablet; an `exit` anywhere in it still ends the run. Every mode that writes
  the PC-side output ends by measuring `pulse.latency` itself (STEP 9), no ear needed: a
  probe client beside the installed one plays 60 s of silence per value and counts the
  tunnel's `underflow` lines (silence underflows like sound; an *idle* tunnel is corked and
  never does). The longest step is the reference, then the shortest step that is no worse
  wins; `TUNNEL_LATENCY_MS` imposes a value instead. Counts swing from one minute to the
  next (20 ms: 0 to 5 per 30 s the same night), so the result can move by a step between
  runs. Don't query the tablet (`pactl` over SSH) during a probe: that alone causes an
  underflow. The tablet's own ~16 ms buffer has no knob: `module-aaudio-sink`'s `latency=`
  only changes what it reports, and it already opens AAudio in low-latency mode.
- Tablet audio: the `module-aaudio-sink` sink (`tablet`) has ~20 ms of buffer against ~150 for
  the stock OpenSL ES one, but **deadlocks the whole PulseAudio daemon when it suspends**
  (intermittent; the log ends on "Sink … idle for too long, suspending"). So the config
  unloads `module-suspend-on-idle` — keep that — and the boot script has a watchdog that
  replaces a daemon that stops answering `pactl info` (`~/audio-watchdog.log`: one line
  per outage). **PulseAudio is found by its name in `/proc/*/comm` (`PULSE_KILL`,
  `PULSE_RUNS`), never `pkill -x`/`pgrep -x`**: a daemon a client started (libpulse's
  autospawn: `--start --log-target=syslog`) runs under its full path, which Termux's `-x`
  doesn't match — the watchdog then kills nothing and cuts squeezelite every 30 s. Such a
  daemon also lacks `--exit-idle-time=-1`, hence `autospawn = no` in `client.conf.d`:
  only the boot script starts the daemon, and `pactl` fails on a dead one.
  Symptom: `pactl` hangs on the tablet, a PC's tunnel gets "connection failure: Timeout".
  Plugging or unplugging the jack hung it the same way (the module closes its stream
  from its own error callback when Android moves it), and the watchdog's restart
  dropped the player from Music Assistant: hence `no_close_hack=1` on the AAudio sink
  (stop, then a new stream; tested 2026-10-21, jack out and back in, music on, same
  daemon). Keep it.
- **The speakers' equalizer** (asked at a full run, `speaker_eqs`: one `name|controls` line
  per speaker) is `module-ladspa-sink` with `peq`, a LADSPA plugin of our own
  (`tablet/peq/`): Termux packages no LADSPA equalizer. It is built freestanding (no libc,
  no libm, a fixed pool of instances) so clang and lld make it without an NDK; `build.sh
  test` checks it on the host, `build.sh curve <controls>` prints a curve and its highest
  point, which the preamp must cancel, and refuses a list that isn't exactly 25 values
  (the module would refuse it too). Release asset `tablet-peq.so`, installed in
  `$PREFIX/lib/ladspa` (the module's default path). With an EQ the AAudio sink becomes
  `tablet_out` and the EQ sink takes the name `tablet`, so squeezelite's `-o tablet` and
  the tunnels' `target.object` need no change. An EQ line the module refuses leaves the
  daemon up without `tablet` (seen 2026-10-21): squeezelite exits, the player is gone. Controls can't be changed on a loaded sink without D-Bus: to try a
  curve live, load a second EQ sink on top of `tablet` and `pactl move-sink-input` the
  stream (no cut), then unload the first.
- The PC output's `priority.session` is `audio.sh`'s to write (the `audio` skill):
  `android.sh` writes none (none = ranks last) and keeps the line `audio.sh` put there. The
  tunnel's remote sink goes in the module args (`target.object = "tablet"`); in
  `stream.props` it is ignored and the stream lands on the tablet's default sink.
- Every route shows what is installed and asks reconfigure/stop (`detect_existing`; SSH sees
  the tablet's files, adb alone only apps and processes, `--pc-only` only the audio port).
  Like `screen.sh`, nothing is removed at that prompt: the old player goes at STEP 7 and the
  PC output at STEP 8, right before the new ones are written — keep it that way. A full run
  replaces the allowlist; `--add-pc` only merges into it and reloads
  `module-native-protocol-tcp` live (music keeps playing, tunnels reconnect in ~3 s).
  `--rename … player` must restart the boot *script*, not just squeezelite (the running
  loop already read the old name), and leaves PulseAudio up. A full run gives the player
  and the PC output the tablet's name; `--rename` can still make them differ, and a PC
  added with `--this-pc` names its own output. A full run without network audio removes this
  PC's output for that tablet. The debloat list, the charge-protection setting and the
  maker's sound processing (`sound_effect_apps`) are per `ro.product.model`: another
  tablet, another case (Lenovo: `battery_protected_charge`; Dolby's DAP, which levels
  everything the tablet plays, after PulseAudio — it made a 12 dB quieter Assist voice
  sound the same. No `settings` key holds it: its service is disabled, and being a
  persistent app it keeps running until the next reboot).
- Bash traps in `android.sh`: every `tablet_ssh` closes stdin (`ssh -n`), or ssh swallows the
  answers typed ahead for the next prompt (`tablet_ssh_in` is for heredoc-fed calls); and a
  `pkill -f` pattern must not appear literally anywhere on the same remote command line —
  the `[s]` trick fails if the script's path is also there, hence two ssh calls.
