---
name: screen
description: The design and the traps of screen.sh, the swapscreen engine and its setup wizard: the GNOME (gdctl) and KDE (kscreen-doctor) backends, TV connectors pinned by their EDID, HDR and WCG, the login unit, Sunshine's capture and prep-cmd, Input Home on the Android TV, ddcutil on amdgpu. Load before editing or running screen.sh or anything under screen/, before a swapscreen, kscreen-doctor, gdctl, sunshine or ddcutil command, and before diagnosing a monitor, a TV or a stream's picture.
---

# screen.sh and the displays: design and traps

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
  how the engine knows a connector is pinned (`tv_pinned`), and what it gates every write
  to a connector's sysfs `status` on (`CLAUDE.md`). A TV that is off at a re-run keeps its EDID;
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
  method needs an engine change. The package doesn't enable its user unit: `screen.sh`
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
  every setting. The pinned input is the only HDMI input in state 0 of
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
