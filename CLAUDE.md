# reinstall

Personal dotfiles-style toolkit. Each top-level `*.sh` (`screen.sh`, `audio.sh`) downloads
prebuilt Go binaries from the latest GitHub Release, runs an interactive TUI setup, generates
a final shell script + systemd units from templates, and installs everything to `~/.local/bin`
/ `~/.config/systemd/user`. `power.sh` and `session.sh` are exceptions — see their gotchas
below — and so is `android.sh` (an Android tablet as player, network output, Home Assistant
and Moonlight screen, camera): its design and traps are the `android-tablet` skill, to load
before any work on `android.sh`, `tablet/` or a tablet. What was written but never run for
real is listed in two skills: `tests-left` (screen, audio, release) and `android-tests-left`
(the tablet).

Two rules on a tablet hold before that skill is loaded: `~/.termux/boot/10-dashboard` and
the Home Assistant app's own settings belong to the Home Assistant session — never touch;
and `dumpsys media.camera` cut short (`grep -m`, `head`) kills the camera HAL — dump it to
a file.

## Gotchas

### All installers

- Machine-specific files generated at install time (`screen/swapscreen.sh`,
  `screen/setup/profiles.conf`, `audio/setup/generated/`) are gitignored and may be absent or
  stale. For what is configured right now, trust the installed script
  (`~/.local/bin/swapscreen`) and live output (`gdctl show` / `kscreen-doctor -o`).
- No `envsubst`/Python: codegen is Go or bash heredocs. `audio/setup/generate.go` uses
  `text/template`+`embed`; `screen/setup/generate.go` uses `//go:embed` + one `strings.Replace`
  of the `#__PROFILES__` marker plus hand-built builders. `jq` is fine for bash-side JSON in a
  top-level installer, gated with `command -v` + the `install_with_pkg_manager` helper (don't
  re-inline the pacman/paru/yay prompt).
- Go modules are per tool (`screen/`, `audio/`, `power/`, `tablet/`), never at the root: from
  the root `go vet`/`go test` silently do nothing. `cd screen && go vet ./setup/ && go test
  ./setup/`. `go build ./setup/` fails (output name collides with the dir): `go build -o
  <path> ./setup/`. `power` and `tablet` are a stdlib-only `main.go` with no `setup/` and no
  wizard (`cd tablet && go vet . && go test .`; it is built for `android/arm64`).
- The `*.sh` run from the checkout, but everything built — the Go binaries, including the
  engine template `//go:embed`ded into `swapscreen-setup`, `tablet-server`, and the Input Home
  and adbwifi APKs — comes from the latest GitHub Release. A change under `screen/`/`audio/`/`power/`/
  `tablet/` reaches a reinstall only after an annotated `v*` tag (`vX.Y.0: summary`) is
  pushed (`release.yml`); pushing to main is not enough. `screen.sh`, `audio.sh` and
  `android.sh` take `--local` to build from the checkout instead.
- Installers can't run end-to-end outside a graphical session. To test engine logic: replace
  the `#__PROFILES__` line with a `BACKEND=` + `TV_CONNECTORS=(…)` + profile-array block (what
  `generate.go` does), `bash -n`, then stub `gdctl`/`kscreen-doctor`/`sudo`/`systemctl` on
  `PATH` and assert the emitted command order. For an installer, extract the block with
  `sed`/`awk` and stub `print_*`/`systemctl`.
- Never start an installer or a wizard with stdin closed or short of answers "just to look":
  at end of input every prompt takes its default and the run writes for real (`soundbar-setup`
  once rewrote the live audio config that way). Feed the explicit stop/cancel answer, or test
  a copy with an `exit` before the first write.
- The three HTTP servers (`swapscreen-server` :7920, `soundbar-status-server` :7921,
  `poweroff-server` :7922) bind all interfaces, no auth by default. Each installer can lock
  its own down with `ALLOWED_IPS`/`AUTH_TOKEN` in a `server.env` (chmod 600, loaded through
  `EnvironmentFile=-`); the middleware is duplicated in each `main.go` and gates every route,
  `/healthz` included. `ALLOWED_IPS` is asked at every run, blank = no restriction.
  **`power.sh` mints a new token at every run**: an external caller (a Home Assistant
  automation on `/shutdown`) then gets a bare 401 until its token is updated. `screen.sh` and
  `audio.sh` keep theirs (delete `server.env` to rotate). Same rule for the optional MPD
  server (`audio.sh` step 8b): the password in `~/.config/mpd/mpd.conf` is kept, and
  `default_permissions ""` means a wrong password is silently refused everything.
  A fourth one, `tablet-server` :7923, runs on each tablet (the `android-tablet` skill): same
  middleware, allowlist only, its `server.env` in Termux.

### Screen

- Two backends: `swapscreen-setup -de gnome|kde` (auto: `$XDG_CURRENT_DESKTOP`, else the tool
  on PATH) emits `BACKEND=` atop the profile block; the engine and `screen.sh` dispatch on it
  (`gdctl` / `kscreen-doctor`). GDM greeter layout is GNOME-only; KDE installs a root
  `swapscreen-drm` helper + sudoers rule for the TV DRM loop workaround. Backend quirks are
  documented at their call sites (`screen/setup/kscreen.go`) — read them before touching
  detection.
- TVs (KDE only) are handled per connector, not through the "tv" profile: the wizard asks
  which screens are TVs and emits `TV_CONNECTORS=(…)`, always, even empty (the engine expands
  it under `set -u`). In all three modes the engine wakes every TV of the target profile
  before validating it and sleeps every TV outside it.
- Each TV connector is PINNED: `screen.sh` saves the TV's EDID in
  `/var/lib/swapscreen/edid/<connector>.bin` and `swapscreen-pin-tv.service` re-applies every
  file at boot through amdgpu debugfs (`edid_override` + `force=on`). The connector is then
  always "connected", so a switch works with the TV off — the TV must boot INTO a stable
  signal; a mode change hitting it mid-boot wedges it at "no signal". Those files are also
  how the engine knows a connector is pinned (`tv_pinned`). **Never write a pinned
  connector's sysfs `status`** (`swapscreen-drm off`/`detect`): it overrides the pin until
  reboot; the engine gates this on `tv_pinned`. A TV that is off at a re-run keeps its EDID;
  an un-ticked one is released (`swapscreen-pin-tv --release`, untested on real hardware —
  on failure the pin lasts until the next boot). `screen.sh` migrates the older single
  `/var/lib/swapscreen/tv-edid.bin`.
- `swapscreen-setup` saves its answers in `~/.config/swapscreen-setup/choices.json` and offers
  a layout back when its connectors and modes are still detected (the other backend's answers
  are dropped: mode names differ). On KDE the screens are named from their EDID (`edid.go`).
  `ACCESSIBLE=1` turns the TUI into line prompts: feed answers slowly, descriptions are not
  printed, a select needs its number (Enter does not pick the default).
- `screen.sh` touches nothing of the previous install until the wizard is confirmed (cleanup
  is STEP 4): a cancelled wizard must leave a working machine. The wizard refuses a single
  screen (look again or quit): the engine tells the modes apart by which primary is lit, so
  one screen in both layouts would always read "tv". The engine's KDE apply is
  deliberately two `kscreen-doctor` calls with a propagation gate between them (kscreen
  submits full-state configs from possibly stale snapshots): don't merge or re-order them.
- `swapscreen-login.service` forces monitor mode at login and its `ExecStart` MUST keep
  `--wait=N`. `graphical-session.target` is reached before the DP connectors are all
  enumerated: `validate_profile` finds one missing, aborts on « profil obsolète », the display
  stays on the previous profile (typically the TV) and a black monitor reads as a machine that
  never booted — with the unit exiting 0. `validate_profile` therefore retries
  `validate_profile_once` until `WAIT_SECS` expires (`_once` returns its message on stdout so
  a wait doesn't emit an error per second). `--wait` defaults to 0, so an interactive failure
  stays immediate.
- KDE HDR and WCG are separate KWin flags. `hdr.disable` alone keeps BT.2020, which the
  Vestel TV treats as HDR: SDR content gets wrong colors. SDR means `hdr.disable wcg.disable`
  (what the Sunshine prep-cmd does). KWin persists both per output in
  `~/.config/kwinoutputconfig.json`, so an HDR-off whose undo never ran survives a reboot; the
  engine re-applying the profile's color on every switch is the repair path — keep it. The
  setup picks `bt2100` only when `kscreen-doctor -j` reports both `hdr` and `wcg` keys.
- Sunshine captures via KMS: `output_name` is a KMS index the engine derives from Sunshine's
  KMS log lines. With `capture = kwin`/`portal` it means something else: switching capture
  method needs an engine change. Probe Sunshine through its journal, never `sunshine
  --version`/`--help`: they start a second instance that truncates
  `~/.config/sunshine/sunshine.log`. The package doesn't enable its user unit: `screen.sh`
  enables then restarts it, so `global_prep_cmd` applies at once.
- Input Home (`screen/inputhome/`, an Android TV app: Home key, wake and boot open the HDMI
  input) is `screen.sh`'s last step, asked only when a TV is configured, and never aborts the
  run. `build.sh` (no Gradle, nothing to install) builds `inputhome.apk` (and, with an app
  dir as argument, the tablet's `adbwifi.apk`: same tools, same key), in `release.yml` or
  with `screen.sh --local`, with a toolchain it downloads
  itself into the gitignored `screen/inputhome/.sdk/` — build-tools, platform and JDK pinned
  by URL and sha256 at the top of the script. Signed with
  `~/.local/share/inputhome/debug.keystore`, created only when missing; an APK from another
  key can't update the installed one, so the installer then uninstalls it first and redoes
  every setting. `enabled_accessibility_services` is a `:` list shared with the TV's other
  services: append, never overwrite. The pinned input is the only HDMI input in state 0 of
  `dumpsys tv_input` (else asked); setting it means starting `TvActivity`, which opens that
  input on the TV at once. `adb shell input keyevent` goes past the accessibility filter:
  only a real remote tests the Home key.
- ddcutil ≥ 3.0.0 probes I2C buses in parallel, which on amdgpu hangs the GPU ring seconds
  after powerdevil starts at login (`Fence fallback timer expired` → `device lost from bus`).
  It looks like a hardware or kernel fault; it isn't (rockowitz/ddcutil#629). `screen.sh`
  writes `~/.config/ddcutil/ddcutilrc` with `--i2c-bus-checks-async-min 99
  --i2c-init-async-min 99` on amdgpu, only when no rc exists. Check with `ddcutil --verbose
  --version` ("Applying ddcutil options from …"); reproduce without Plasma with `ddcutil
  environment --verbose`. A boot where powerdevil hits EACCES on `/dev/i2c-*` never probes,
  so it proves nothing.

### Power and session

- `poweroff-server` is a **root system service** on purpose (`/etc/systemd/system`, binary in
  `/usr/local/bin`, config in `/etc/poweroff-server/server.env`): `POST /shutdown` must work
  with nobody logged in. `--user` + `loginctl enable-linger` was rejected because linger
  would also start `soundbar-status-server.service` at boot. `power.sh` needs `sudo`.
- `session.sh` (KDE Plasma Login Manager only; no download, no Go) edits `[Autologin]` in
  `/etc/plasmalogin.conf` (other sections untouched, an existing `Session=` wins). Autologin
  is how the `--user` services come back after an unattended reboot, linger being rejected.
  Under autologin `pam_kwallet5` has no password, so it neither unlocks the wallet nor starts
  `ksecretd`: `session.sh` installs `~/.config/systemd/user/ksecretd.service`, started with
  `graphical-session.target`. **Never replace that with a D-Bus activation file for
  `org.freedesktop.secrets`**: ksecretd is a Qt GUI app, gets activated headless and
  crash-loops on "could not connect to display". The one manual step is an empty wallet
  password (KWalletManager → Change Password…).

### Audio

- Extras are per output: the wizard ranks the outputs (`priority.session` from `outputPrio`,
  never hard-coded) and each one picks equalizer / left-right swap / keepalive. **No effect
  is a node of its own**: each is a filter graph set on the device node
  (`audioconvert.filter-graph.N`, `audio/setup/graphs.go`), so nothing extra shows up in the
  output list. Already tried and dropped, don't redo: smart filters (`filter.smart`, still a
  visible sink) and a second output per device (`audio_fx.<sink>`); `fxPrefix`/`fxDir` only
  survive to clean those up.
- Swap and correction EQ are permanent: `98-device-graphs.conf` holds WirePlumber
  `node.filter-graph.rules`, one rule per device, graphs numbered from 0 in rule order (swap,
  then correction). Correction EQs (AutoEq presets) are never asked: the wizard looks each
  output's model up in the embedded `audio/setup/eqdb.json` plus
  `~/.config/soundbar-setup/eqdb.json` (user entries win). The key is the *card's*
  `<bus>:<vendor>:<product>`, never a serial; a Bluetooth entry can add `"device"` (the device
  name) because cheap devices report their chipset's ids. Nodes don't carry those ids, so a
  rule matches `api.alsa.card.name` or the bluez `node.name`. An entry's `left`/`right` add a
  preamp and filters to one channel: the graph then also names `filename1`/`filename2`, which
  `param_eq` takes *in place of* the shared preset for that channel, so that file repeats the
  shared filters. The BlackShark's `right` (-1.5 dB, eased in the treble) was set by ear on
  this unit; Rtings' own unit measured 4.3 dB. AutoEq averages both ears, so it never shows.
- **An output's graph stays on one line under 511 bytes** (`maxGraph`): past that the ALSA
  node logs `spa.alsa: can't copy value … (max 511 bytes)` every time the graph is set. The
  error is about the node's own copy only: the converter, which runs the graph, takes the
  whole string and the graph loads (measured on PipeWire 1.6.9 with 1.2 kB, on a source and
  on a sink; not tried on a Bluetooth node). So it is noise, not a failure — and the voice
  chain below lives with it. Hence the correction graph is a `param_eq` naming a preset
  file (`~/.config/soundbar-setup/eq/`) and the mbeq graph uses the short plugin name. A set
  graph can't be read back (`pw-dump` shows nothing; its controls do show in `pw-cli
  enum-params <node> Props`, as `<node name>:<control>`, and can be set live the same way)
  and a sink's monitor taps *before* the graphs. To check one: raise the log level
  (`pw-metadata -n settings 0 log.level 4` for ALSA nodes, `wpctl set-log-level 4` for
  Bluetooth ones, which live in WirePlumber) and look for `load_filter_graph`; or set
  `debug.wav-path` on the node (`pw-cli set-param <id> Props '{ params = [ "debug.wav-path"
  "/path.wav" ] }'`, `""` to stop): the converter then dumps what goes to the device on a
  sink (after the graphs) and what comes from it on a source (before them).
- A microphone's **voice chain** (EQ, compressor, de-esser, limiter) is a graph on the
  mic's own node too, so apps keep picking the mic itself; never asked. One commented
  filter graph per model in `audio/setup/mics/<bus>-<vendor>-<product>.conf`
  (`micchain.go` strips it to one line; the same file name in
  `~/.config/soundbar-setup/mics/` wins), set by one more rule of `98-device-graphs.conf`
  matching `api.alsa.card.name` + `media.class = "Audio/Source"`. ALSA mics only. It is one
  graph of ~3 kB — the de-esser's two parallel branches alone don't fit in 511 bytes — so
  the error above shows up each time the mic appears. Don't move it to `monitor.alsa.rules`
  (a node *property* `audioconvert.filter-graph.N` has no size limit) without solving the
  match: `api.alsa.card.name` isn't on the node yet when those rules run, only the
  serial-bearing `node.name`. The mic's gain comes before the chain: the BlackShark's is
  calibrated at 100 % ("Mic" 67/67) for one voice, by ear, and its output level is the
  limiter's input gain. To re-check it, dump the raw input with `debug.wav-path` while
  `pw-record` takes the mic, render the dump with ffmpeg (`equalizer`/`highpass`… with
  `t=q`, `ladspa=file=sc4m_1916:…`) and subtract: −85 dB on 2026-10-12.
- **EQ on/off** is one global runtime switch with a single curve (`audio-eq
  on|off|status|apply`, `GET /eq`, `POST /eq/{on,off}`, the `eq` key of `GET /status`). Not a
  WirePlumber rule: `audio-eq` sets the mbeq graph at slot 8 (after the rules' graphs) with
  `pw-cli set-param <node> Props` and clears it for "off"; the swap is untouched. The graph
  dies with the node: the state lives in `~/.local/state/soundbar-setup/eq` and `audio-watch`
  applies it when an equalized device appears — only then, never on every pass (setting it
  again reloads the graph on a playing device).
- `audio-watch.service` (generated `~/.local/bin/audio-watch`) follows `pactl subscribe` under
  `LC_ALL=C` (the output is translated). It hands the EQ state to devices as they appear,
  plays the keepalive tone on the devices that want one while they are connected (and
  kills it itself: a `pw-cat` with `node.dont-reconnect` whose target is gone just sits
  there), and runs `wpctl clear-default` whenever a ranked output or mic comes or goes so
  the priority order decides again. When the default output becomes a device that
  appeared within 15 s (any device, not at its first pass), it restarts `plasma-kded6`:
  KDE's volume keys live there (`audioshortcutsservice`) and once stayed on the headset
  after the soundbar dropped and came back (2026-11-16, cause unknown; plasmashell or a
  module reload didn't help). The tone is per output (18 kHz at 5 % unless tuned;
  `tone_hz`/`tone_vol` in `choices.json`): the wizard's tuner (`audio/setup/tone.go`) plays
  it live on the device while "kHz-percent" is typed. 100 % is ffmpeg's sine at 1/8 of full
  scale, so a typo can't blast a speaker. It replaced a udev rule and the
  `soundbar-keepalive`/`soundbar-loopback` units, which `audio.sh`'s cleanup removes.
- **The tone's volume is the level at the device, whatever the output's volume.** Most
  Bluetooth speakers have no absolute volume: the PC applies it to the samples
  (`softVolumes` on the node), the tone's included — at 19 % a 5 % tone reached the soundbar
  at −90 dBFS and it fell asleep after its 15 min (measured 2026-10-14; a tone reaching it at
  −44 dBFS kept it awake, at 19 % and at 5 %). So the tone is boosted by 1/`softVolumes`
  (`toneGain`, the same formula in `audio-watch`), sent as f32, and replayed when a
  `'change' on sink` shows the volume moved: at once when it rose (the tone is too strong
  meanwhile), after 0.5 s of quiet when it fell. **The boost stops where the tone reaches
  full scale before the volume** (≈ 18 % for 5 %), so a volume raised in one go can never
  clip it (a clipped 18 kHz tone is audible) — the user chose that over covering 5 %. Below,
  the tone weakens again. No way around the volume on one node: a filter graph runs
  *before* it (a `sine` graph was tried), and only the dropped two-node layout kept the
  device at 100 %. The tone carries `node.dont-move`: boosted, it must never be dragged to
  a headset. `channelmix.lock-volumes = true` (`pw-cli set-param <node> Props`) freezes a
  node's applied volume — pactl still reports the requested one — a guard for live tests.
- **Delay offsets** are per model and per sample rate, never asked. Players (Firefox, mpv)
  delay the picture by the latency the output announces, and a Bluetooth device's share of
  it is whatever the device declares. The Shokz OpenRun Pro 2 declares 150 ms and takes 277
  at 48 kHz, 301 at 44.1 kHz (2026-12-03): its buffer is a number of samples, and the rate
  is picked at each connection — 48 kHz when the PC calls it or renegotiates, 44.1 kHz when
  the headset comes back by itself. `audio/setup/latencydb.json` (plus
  `~/.config/soundbar-setup/latencydb.json`, user entries win; same `id`/`device` key as
  the EQ database) holds `offset_ms` per rate, and `audio-watch` sets it with `pactl
  set-port-latency-offset` when the output appears and when its rate changes; a rate with no
  entry leaves the port alone. Not a WirePlumber rule: the rate isn't known before the
  device connects. It moves the picture only — the real delay has no knob (SBC only). To
  measure a device: hold a microphone against it, record that mic and the output's monitor
  in ONE two-channel stream (`pw-record --target 0`, then `pw-link` each port), play noise
  bursts, correlate, and subtract the mic's capture latency (its `Latency` param: one
  quantum plus the ALSA headroom). The delay swings ±15 ms over a minute, so measure for a
  minute. The Shokz phone app, when open, makes the stream click and the announced latency
  climb by steps (`total latency:` in WirePlumber's journal): close it first.
- Restarting PipeWire/WirePlumber disconnects every Bluetooth audio device and they don't
  come back on their own. So `audio.sh` restarts before the wizard only when it removed a
  config, `restart_pipewire` reconnects the devices that had a node (retrying), and the
  wizard opens on a "Detected devices" screen with a "look again" option. **Don't add a
  restart without going through `restart_pipewire`.**
- The wizard saves its answers in `~/.config/soundbar-setup/choices.json` and pre-fills the
  next run, including outputs that aren't connected. `soundbar-setup -apply` (`cd audio && go
  run ./setup -apply`) re-renders them without a question; it only writes files (rules load
  when WirePlumber starts, `audio-watch` needs a restart). `ACCESSIBLE=1` gives line prompts;
  feed answers slowly (each prompt buffers stdin). Hiding is per card: a Bluetooth device can
  only be hidden whole (`device.disabled` on `bluez_card.*`; on a node match it is ignored).
  `pactl -f json` prints `"(null)"` for a non-ASCII description, hence the fallback on
  `device.description`.
- Mics: `99-device-priorities.conf` sets `session.suspend-timeout-seconds = 0` on every
  `alsa_input.*` (a USB mic resumed by a new recording crackles for 1–2 s). That only stops
  an *idle* node from suspending — nodes still come up `suspended` at every WirePlumber start,
  so `mic-wake.service` opens each mic for 1 s with `pw-record`. Check with `pw-cli info
  <node> | grep state:` (`idle`, not `suspended`). The mics are ranked in the wizard
  like the outputs (`priority.session` 3000 and up, by `micPrio`; stock ALSA mics sit around
  2100): the highest one connected wins only when `default-nodes` has no configured source,
  which is why the cleanup deletes that state file. On top of that `audio-watch` forces it:
  at every pass, and on every `'change' on server` event (a default changed), the first
  ranked mic that is connected is set as default source if it isn't. Outputs are not forced
  that way: a hand-picked one lasts until a ranked output comes or goes. A `choices.json`
  from before the ranking has a single `default_source`: it becomes the first ranked mic.
- Network outputs (`node.network = true`: the tablets' tunnels, written by `android.sh`) are
  invisible to the audio wizard (`isNetwork` in `audio/setup/pactl.go`). Their
  `priority.session` can't come from a WirePlumber rule — the node belongs to its own
  `pipewire -c` client — so `audio.sh` rewrites it in `~/.config/tablet-sink/*.conf` (100,
  99, … in file order) just before its PipeWire restart. `restart_pipewire` restarts the
  `tablet-sink@*` units itself: it kills and starts PipeWire, which is no restart job, so
  `PartOf=pipewire.service` doesn't carry over — and a tunnel client that lost its daemon
  doesn't exit, it stays "active" with its sink gone.
- `bt-autoconnect` (optional) is a root system unit, like `poweroff-server`: it must run
  before anyone logs in. It keeps no device list: every paired device with the Audio Sink
  UUID, read from BlueZ at each pass, the wizard's ranked Bluetooth outputs first
  (`/etc/bt-autoconnect/order`, rewritten by `audio.sh`), the ones hidden in the wizard
  (`disabled_bt` → `/etc/bt-autoconnect/hidden`) skipped. **Audio outputs only, and calling
  in parallel doesn't help**: the radio pages one device at a time (two parallel connects to
  absent devices: 5 s, then 10 s) and while it pages an absent one (5 s; 20 s for a BLE
  controller) a speaker switched on meanwhile waits — with the controllers in the loop, the
  soundbar once waited ~20 s at boot. It retries 12×10 s within a 240 s budget that must
  stay under the unit's `RuntimeMaxSec`; each `bluetoothctl connect` has its own `timeout`
  (it can hang), capped by what is left of the budget. **The unit is `Type=exec`, never
  `oneshot`**: `multi-user.target` waits for a oneshot it wants, so with the speakers off the
  whole boot (lactd, power-profiles-daemon…) sat behind the 240 s budget (2026-10-25).
  Tunables: `/etc/bt-autoconnect/bt-autoconnect.env`.
