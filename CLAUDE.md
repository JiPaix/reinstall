# reinstall

Personal dotfiles-style toolkit. Each top-level `*.sh` (`screen.sh`, `audio.sh`) downloads
prebuilt Go binaries from the latest GitHub Release, runs an interactive TUI setup, generates
a final shell script + systemd units from templates, and installs everything to `~/.local/bin`
/ `~/.config/systemd/user`. `power.sh`, `session.sh` and `zen.sh` are exceptions — see their
gotchas below — and so is `android.sh` (an Android tablet as player, network output, Home Assistant
and Moonlight screen, camera): its design and traps are the `android-tablet` skill, to load
before any work on `android.sh`, `tablet/` or a tablet. What was written but never run for
real is listed in two skills: `tests-left` (screen, audio, zen, release) and `android-tests-left`
(the tablet).

Two rules on a tablet hold before that skill is loaded: `~/.termux/boot/10-dashboard` and
the Home Assistant app's own settings belong to the Home Assistant session — never touch;
and `dumpsys media.camera` cut short (`grep -m`, `head`) kills the camera HAL — dump it to
a file.

`screen.sh` and `audio.sh` have theirs in the `screen` and `audio` skills, to load before
any work on them, on `screen/` or `audio/`, or on this PC's displays or sound. Five rules
hold before those are loaded:

- never restart PipeWire or WirePlumber by hand: every Bluetooth audio device drops and
  doesn't come back by itself. `restart_pipewire` in `audio.sh` is the one way;
- never run `sunshine --version` or `--help`: a second instance truncates
  `~/.config/sunshine/sunshine.log`. Read its journal;
- never write a pinned TV connector's sysfs `status` (`swapscreen-drm off`/`detect`): the
  TV's pin is gone until the next boot;
- never run `ddcutil` without `~/.config/ddcutil/ddcutilrc` in place: on amdgpu its
  parallel bus probe hangs the GPU;
- the Android TV's `enabled_accessibility_services` is a `:` list its other services share:
  append, never overwrite.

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

### Zen

- `zen.sh` (KDE only; no question, no download, no Go) is the PC side of the Zen Browser Claude
  drives from the server; the extension and the service there belong to the `server` session.
  Its `pc-busy` is what Home Assistant asks, through `GET /busy` of `soundbar-status-server`,
  before it powers the PC off: a check that fails must add a reason, never stay silent.
- `~/.config/autostart/zen.desktop` starts Zen without Marionette.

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
