---
name: audio
description: The design and the traps of audio.sh, the soundbar-setup wizard and what they install on this PC: per-output filter graphs (equalizer, left-right swap, a microphone's voice chain), audio-eq, audio-watch (keepalive tone, default devices, delay offsets), the microphones, the tablets' network outputs' priority, bt-autoconnect. Load before editing or running audio.sh or anything under audio/, before a pactl, wpctl or pw-* command or any restart of PipeWire or WirePlumber on this PC, and before diagnosing its sound, a microphone or a Bluetooth audio device.
---

# audio.sh and this PC's sound: design and traps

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
- Because a restart of PipeWire drops the Bluetooth devices (`CLAUDE.md`), `audio.sh`
  restarts before the wizard only when it removed a config, `restart_pipewire` reconnects
  the devices that had a node (retrying), and the wizard opens on a "Detected devices"
  screen with a "look again" option.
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
