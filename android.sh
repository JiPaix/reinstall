    line="$(sed -n 's/^eq=//p' <<<"$info")"
    [ -n "$line" ] && print_info "Tablet: equalizer for $line"
#!/bin/bash
# =============================================================================
# Android Tablet Setup Script
# - Sets up an Android tablet that lives on its charger (adb debugging on, no
#   root), for any of five things, chosen at each run:
#     music player    squeezelite, started at boot towards a Lyrion / Music
#                     Assistant server
#     network audio   the tablet's PulseAudio opened on TCP, so a PC can use
#                     the tablet as an audio output
#     Home Assistant  its app brought to the front, on the tablet's own page
#     Moonlight       the stream of this PC's screen started on command
#     camera          the tablet's camera streamed over RTSP (LensCast, from
#                     F-Droid), brought back by tablet-server when it stops
#   Home Assistant drives the last two through tablet-server (tablet/), a small
#   HTTP server left on the tablet: what is on screen, the battery, two orders.
#   It also brings Home Assistant back by itself when a stream ends.
# - Over adb, nothing to tap: F-Droid, then Termux, Termux:Boot and Termux:API
#   as F-Droid installs, the KISS launcher as home screen, the permissions and
#   Android settings it takes. Home Assistant and Moonlight themselves are the
#   user's to install and sign in.
# - With network audio, offers to make the tablet an output of THIS PC: a
#   small PipeWire client (tablet-sink@<name>.service) holding a PulseAudio
#   tunnel to it, whose latency is then measured (silence is played and the
#   link counts its dropouts: nothing to listen to). The output gets no
#   priority here: audio.sh, when used, ranks these network outputs under
#   every local device.
# - tablet-server comes from the GitHub Release, or is built from this
#   checkout with --local, and so is adbwifi (tablet/adbwifi), a small app
#   that turns Wireless debugging back on at every boot; tablet-server then
#   puts adb back on port 5555 with Termux's own adb client, allowed once on
#   the tablet's screen. Everything else is adb and ssh. adb is only needed for the first install and the Android
#   settings; once Termux has sshd, a re-run works over SSH alone.
# - SSH: this PC's public key (~/.ssh/id_ed25519.pub, else id_rsa.pub) is
#   authorized in Termux by the first-install step, whenever SSH doesn't
#   answer yet — including on a tablet another PC set up.
# - Run without an option, it opens on a menu and ends by offering another
#   tablet. An option skips the menu:
#     --full       install or reconfigure a tablet
#     --this-pc    use a tablet that is already set up as an output of this
#                  PC: --add-pc when it answers on SSH, else --pc-only
#     --add-pc     asks which addresses to add to the tablet's allowlist
#                  (duplicates ignored, nothing else on it is touched), then
#                  makes it an output of this PC
#     --pc-only    doesn't touch the tablet at all (this PC must already be
#                  allowed), only makes it an output of this PC
#     --rename     rename installed tablets, on this PC and/or as squeezelite
#                  players — from a menu, or in one go without a terminal:
#                  --rename <tablet IP or current name> <local|player|both> <new name>
# =============================================================================

set -e

PC_ONLY=false
ADD_PC=false
THIS_PC=false      # --this-pc: --add-pc when the tablet answers on SSH, else --pc-only
RENAME=false
RENAME_ARGS=()
RENAME_SCOPE=""    # the menu's "rename the player" / "rename the output": no scope question
MODE_GIVEN=false   # no option: the menu asks
LOCAL=false
while [ $# -gt 0 ]; do
  case "$1" in
    --local) LOCAL=true; shift; continue ;;
  esac
  MODE_GIVEN=true
  case "$1" in
    --full) ;;
    --pc-only) PC_ONLY=true ;;
    --add-pc) ADD_PC=true ;;
    --this-pc) THIS_PC=true ;;
    --rename) RENAME=true; shift; RENAME_ARGS=("$@"); break ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

SYSTEMD_USER_DIR="$HOME/.config/systemd/user"
SINK_CONFIG_DIR="$HOME/.config/tablet-sink"
ADB_PORT="${ADB_PORT:-5555}"
SSH_PORT=8022     # Termux's sshd default
PULSE_PORT=4713   # module-native-protocol-tcp default
# Buffer the tunnel aims for, in ms: what absorbs the Wi-Fi's jitter between
# this PC and the tablet. Too low and the sound crackles. STEP 9 measures the
# shortest one the link holds, among LATENCY_STEPS; set TUNNEL_LATENCY_MS to
# impose a value instead. (The tablet's own buffer, ~16 ms, comes on top and
# has no setting: the AAudio sink already asks Android for its low-latency
# mode, and its latency= option only changes what it reports.)
DEFAULT_LATENCY_MS=40
LATENCY_STEPS=(20 30 40 60 80 100 150 200)
TUNNEL_LATENCY_MS="${TUNNEL_LATENCY_MS:-}"
PROBE_SECS=60

TERMUX_PREFIX=/data/data/com.termux/files/usr
BOOTSTRAP_SCRIPT=/sdcard/Download/reinstall-bootstrap.sh
BOOTSTRAP_DONE=/sdcard/Download/reinstall-bootstrap.done

# tablet-server: what Home Assistant talks to on the tablet (tablet/main.go).
# Built by GitHub Actions and downloaded from the Release, or built from this
# checkout with --local. Override REPO or pin RELEASE_TAG as for the others.
REPO="${REPO:-JiPaix/reinstall}"
RELEASE_TAG="${RELEASE_TAG:-latest}"
SERVER_PORT=7923   # after the PC's 7920 (screen), 7921 (audio), 7922 (power)
HA_APP=io.homeassistant.companion.android
MOONLIGHT_APP=com.limelight
# The Sunshine app Moonlight streams on command.
MOONLIGHT_STREAM="${MOONLIGHT_STREAM:-Desktop}"
# The camera: LensCast (F-Droid), set up over its API, kept streaming by
# tablet-server (tablet/camera.go says why it needs the screen at each boot).
LENSCAST_APP=com.raulshma.lenscast
LENSCAST_PORT=8080   # its web server and API, on the tablet
RTSP_PORT=8554
LENSCAST_CREDS='~/.config/lenscast/credentials'   # on the tablet; kept across runs
# The tablet's PulseAudio, found by its name in /proc and never with `pgrep -x`
# / `pkill -x`: Termux's compare with the command as it was typed, and a daemon
# started by a client (libpulse's autospawn) runs under its full path. On
# 2026-12-11 the watchdog killed nothing that way, and cut the player every
# 30 s for four days.
PULSE_RUNS='grep -qx pulseaudio /proc/[0-9]*/comm 2>/dev/null'
PULSE_KILL='for p in $(grep -lx pulseaudio /proc/[0-9]*/comm 2>/dev/null | cut -d/ -f3); do kill -9 "$p"; done'

# The lines that let one instance of a tablet script run, whoever starts it:
# Termux:Boot and the keepalive job do at the same moment after a boot, and a
# pid file read then written let both through (2026-12-24: two players with one
# MAC, flooding Music Assistant). The kernel drops the lock with the last
# process that holds descriptor 9: nothing stale after a power cut, but a
# child that can outlive the script must be started with 9>&-, or it bars the
# next one. Only "held" ends the script, with a status of its own (75: Android's
# linker says 1 for a flock that can't load). A flock that can't run, or a lock
# file that can't be opened (tried first in a subshell: a failed exec ends dash),
# must not leave the tablet silent.
one_instance() {
  cat <<EOF
mkdir -p $TERMUX_PREFIX/var/run
( : > $TERMUX_PREFIX/var/run/$1.lock ) 2>/dev/null && exec 9> $TERMUX_PREFIX/var/run/$1.lock
flock -n -E 75 9
[ \$? = 75 ] && exit 0
EOF
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# fetch <asset> <dest> — download one asset from the GitHub Release.
fetch() {
  local asset="$1" dest="$2" url
  if [ "$RELEASE_TAG" = latest ]; then
    url="https://github.com/$REPO/releases/latest/download/$asset"
  else
    url="https://github.com/$REPO/releases/download/$RELEASE_TAG/$asset"
  fi
  curl -fSL --proto '=https' --tlsv1.2 "$url" -o "$dest"
}

print_header() { echo -e "\n${BOLD}${BLUE}=== $1 ===${NC}\n"; }
print_ok()     { echo -e "${GREEN}✓${NC} $1"; }
print_info()   { echo -e "${CYAN}→${NC} $1"; }
print_warn()   { echo -e "${YELLOW}!${NC} $1"; }
print_error()  { echo -e "${RED}✗${NC} $1"; }
ask()          { echo -e "${BOLD}$1${NC}"; }

PKG_MANAGER=""
install_with_pkg_manager() {  # $@ = packages
  if [ -z "$PKG_MANAGER" ]; then
    ask "Which package manager do you use?"
    echo "  1) pacman"
    echo "  2) paru"
    echo "  3) yay"
    read -rp "Choice [1-3]: " pm_choice

    case $pm_choice in
      1) PKG_MANAGER="sudo pacman -S --noconfirm" ;;
      2) PKG_MANAGER="paru -S --noconfirm" ;;
      3) PKG_MANAGER="yay -S --noconfirm" ;;
      *) print_error "Invalid choice"; exit 1 ;;
    esac
  fi

  print_info "Installing $* with: $PKG_MANAGER"
  $PKG_MANAGER "$@"
}

ask_default() {  # $1 = prompt, $2 = default (may be empty) → answer on stdout
  local answer
  if [ -n "$2" ]; then
    read -rp "$1 [$2]: " answer
    echo "${answer:-$2}"
  else
    read -rp "$1: " answer
    echo "$answer"
  fi
}

adb_() { adb -s "$TABLET_IP:$ADB_PORT" "$@"; }
# -n: these run inside `while read` loops and must not eat their stdin.
adb_sh() { adb_ shell -n "$@"; }
# tablet_ssh never reads stdin (it would swallow the answers typed ahead);
# tablet_ssh_in is for the calls that are fed a file.
tablet_ssh() { tablet_ssh_in -n "$@"; }
tablet_ssh_in() {
  ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
    -p "$SSH_PORT" "$TABLET_IP" "$@"
}

slugify() { tr '[:upper:] ' '[:lower:]_' <<<"$1" | tr -cd 'a-z0-9_'; }

# Installs Termux packages on the tablet. A Termux whose configured mirror
# refuses (429 from a throttling mirror, met on the first tablet) gets them
# from Termux's main repository for this once; its sources.list is left alone.
tablet_pkg() {  # $@ = packages
  tablet_ssh "pkg install -y $* >/dev/null 2>&1 || {
    echo 'deb https://packages.termux.dev/apt/termux-main stable main' > \$TMPDIR/reinstall-main.list
    o=\"-o Dir::Etc::sourcelist=\$TMPDIR/reinstall-main.list -o Dir::Etc::sourceparts=/dev/null\"
    apt-get \$o update >/dev/null 2>&1 && apt-get \$o install -y $* >/dev/null 2>&1
    rc=\$?; rm -f \$TMPDIR/reinstall-main.list; exit \$rc
  }"
}

# One value of the tablet's server.env (read once into $SERVER_ENV), without
# its quotes; empty when the tablet has none.
SERVER_ENV=""
prev_env() {  # $1 = key
  sed -n "s/^$1='\\(.*\\)'\$/\\1/p" <<<"$SERVER_ENV" | head -n1
}

# Sunshine's id for one of its apps on this PC, the way Sunshine computes it:
# CRC32 of the name followed by the SHA-256 of its image (none for the default
# image), as a positive 32-bit number. Moonlight needs it to start a stream on
# command; it is what "View details" shows there. Nothing when it can't be
# worked out here (Sunshine isn't on this PC, or doesn't have that app).
sunshine_app_id() {  # $1 = app name
  local apps="$HOME/.config/sunshine/apps.json" image file input crc
  [ -f "$apps" ] && command -v jq &>/dev/null || return 0
  jq -e --arg n "$1" '.apps[] | select(.name == $n)' "$apps" &>/dev/null || return 0
  image="$(jq -r --arg n "$1" '[.apps[] | select(.name == $n)][0]."image-path" // ""' "$apps")"
  input="$1"
  if [ -n "$image" ] && [ "$(basename "$image")" != box.png ]; then
    case "$image" in
      /*) file="$image" ;;
      *)  file="/usr/share/sunshine/$image" ;;
    esac
    [ -f "$file" ] && input+="$(sha256sum "$file" | cut -d' ' -f1)"
  fi
  # A gzip stream ends on the CRC32 of its content.
  crc="$(printf '%s' "$input" | gzip -c | tail -c 8 | od -An -N4 -tu4 | tr -d ' ')"
  [ "$crc" -ge 2147483648 ] && crc=$((4294967296 - crc))
  echo "$crc"
}

# This PC's id as a Sunshine host: what Moonlight calls the PC's UUID.
sunshine_uuid() {
  local state="$HOME/.config/sunshine/sunshine_state.json"
  [ -f "$state" ] && command -v jq &>/dev/null || return 0
  jq -r '.root.uniqueid // .uniqueid // empty' "$state" 2>/dev/null
}

# Charge protection per tablet model: the `settings` writes that keep a tablet
# left on its charger from sitting at 100 % (each maker has its own, none is
# standard Android). Add a model: one more case, after reading its settings
# with `settings list global|system|secure`.
battery_protection() {  # $1 = ro.product.model
  case "$1" in
    # Holds the battery around 50 %; obeyed within seconds (dumpsys battery
    # goes from "charging" to "not charging").
    "Lenovo TB128FU") echo "settings put global battery_protected_charge 1" ;;
  esac
}

# The speakers an equalizer is known for, one "name|controls" per line. The
# controls are the peq plugin's (tablet/peq/peq.c): preamp dB, then six bands
# of type,Hz,dB,Q (0 off, 1 peak, 2 low shelf, 3 high shelf, 4 high-pass, 5
# low-pass). The preamp is minus the curve's highest point, or a boost clips
# (`tablet/peq/build.sh curve <controls>` prints it). Add a speaker: one line.
speaker_eqs() {
  # Logitech Z120: no published EQ. One measurement (dsprobotics.com forum,
  # 2013) finds +8 dB at 220 Hz, +5 dB around 3 kHz and beaming above 5 kHz.
  # Tuned by ear with JiPaix (2026-10-21, final) for punch, not loudness, into
  # a V: high-pass under what 2" drivers play, kick at 110 Hz, the 220 Hz hump
  # trimmed, mids dipped at 1 kHz, attack at 5 kHz, a little air past 10 kHz
  # (more was too much hi-hat).
  echo "Logitech Z120|-5.5,4,55,0,0.7,1,110,6,0.9,1,250,-2,1.4,1,1000,-3,0.8,1,5000,3.5,1,3,10000,2.5,0.7"
}

# Installs a package from F-Droid's repository over adb, unless `$installed`
# (the tablet's package list) already has it: 0 = installed now, 1 = was there.
# Nothing is tapped on the tablet. Everything but F-Droid itself is recorded as
# installed by F-Droid (`-i`), which is all that picking it in the F-Droid app
# would have left behind: same APK, same signature, and F-Droid lists it and
# offers its updates.
FDROID=org.fdroid.fdroid
fdroid_install() {  # $1 = package
  local pkg="$1" json code name codes c out flags=()
  if grep -qx "package:$pkg" <<<"$installed"; then
    print_ok "$pkg already installed"
    return 1
  fi
  json="$(curl -fsSL --proto '=https' --tlsv1.2 "https://f-droid.org/api/v1/packages/$pkg")"
  code="$(sed -n 's/.*"suggestedVersionCode":\([0-9]*\).*/\1/p' <<<"$json")"
  if [ -z "$code" ]; then
    print_error "Couldn't read $pkg's version from F-Droid."
    exit 1
  fi
  # Some apps come as one build per CPU type, each its own version code of the
  # same version, and the suggested one can be another CPU's (LensCast's was
  # x86_64): adb refuses it with NO_MATCHING_ABIS and the next one is tried.
  name="$(grep -o '"versionName":"[^"]*","versionCode":'"$code"'[,}]' <<<"$json" | sed 's/^"versionName":"\([^"]*\)".*/\1/')"
  codes="$code $(grep -o '"versionName":"[^"]*","versionCode":[0-9]*' <<<"$json" |
    grep -F "\"versionName\":\"$name\"," | sed 's/.*://' | grep -vx "$code")"
  [ "$pkg" = "$FDROID" ] || flags=(-i "$FDROID")
  for c in $codes; do
    print_info "Downloading $pkg ($c) from F-Droid"
    curl -fSL --proto '=https' --tlsv1.2 "https://f-droid.org/repo/${pkg}_${c}.apk" -o "$WORK/$pkg.apk" || exit 1
    if out="$(adb_ install "${flags[@]}" "$WORK/$pkg.apk" 2>&1)"; then
      print_ok "Installed $pkg"
      return 0
    fi
    grep -q NO_MATCHING_ABIS <<<"$out" || break
    print_info "That build is for another processor: trying the next one"
  done
  print_error "adb couldn't install $pkg${out:+: $(tail -n1 <<<"$out")}"
  exit 1
}

# The launcher a tablet that only does this gets: KISS, a search box and
# nothing else to draw or keep in memory.
LAUNCHER=fr.neamar.kiss
LAUNCHER_HOME="$LAUNCHER/.MainActivity"

# Apps disabled per tablet model (`pm disable-user`: reversible with `pm enable`,
# data kept). Preloads plus apps their owner doesn't use there; a package that
# isn't on the tablet is skipped. Add a model: one more case.
debloat_list() {  # $1 = ro.product.model
  case "$1" in
    "Lenovo TB128FU") cat <<'EOF'
com.alibaba.aliexpresshd
com.amazon.kindle
com.amazon.mShop.android.shopping
com.aura.oobe.lenovo
com.caf.fmradio
com.discord
com.facebook.lite
com.google.android.apps.books
com.google.android.apps.chromecast.app
com.google.android.apps.docs
com.google.android.apps.docs.editors.docs
com.google.android.apps.docs.editors.sheets
com.google.android.apps.docs.editors.slides
com.google.android.apps.fitness
com.google.android.apps.googleassistant
com.google.android.apps.kids.home
com.google.android.apps.magazines
com.google.android.apps.maps
com.google.android.apps.messaging
com.google.android.apps.photos
com.google.android.apps.safetyhub
com.google.android.apps.subscriptions.red
com.google.android.apps.tachyon
com.google.android.apps.walletnfcrel
com.google.android.calendar
com.google.android.googlequicksearchbox
com.google.android.play.games
com.google.android.videos
com.google.android.youtube
com.google.ar.core
com.hubup.livemapnativewrapper
com.lenovo.hec.lenovoextend
com.lenovo.hecplatform.hecagent
com.lenovo.tab_m10_plus_2023
com.lenovo.udcplatform
com.microsoft.copilot
com.microsoft.office.word
com.motorola.demo
com.netflix.partner.activation
com.patreon.android
com.tblenovo.center
com.tblenovo.lenovowhatsnew
com.tblenovo.soundrecorder
com.tblenovo.tabpushout
com.twitter.android
com.ubercab.eats
com.valvesoftware.android.steam.community
com.valvesoftware.steamlink
com.whatsapp
com.zui.notes
com.zzkko
fr.creditagricole.androidapp
fr.meteo
org.telegram.messenger
EOF
      ;;
  esac
}

# The maker's sound processing per tablet model, disabled like the apps above.
# It sits on Android's whole output, after PulseAudio: whatever the tablet
# plays goes through it, equalizer and Home Assistant's voice included.
sound_effect_apps() {  # $1 = ro.product.model
  case "$1" in
    # Dolby Sound: its DAP effect, created on output session 0 by daxservice
    # (the app is only its settings screen), levels every sound — a voice
    # Home Assistant lowered by 12 dB sounded the same (2026-10-21). No
    # `settings` key holds it: without its service, no effect.
    "Lenovo TB128FU") printf '%s\n' com.dolby.daxservice com.dolby.daxappui2 ;;
  esac
}

# Connects adb and sets HAVE_ADB. A PC the tablet has never seen comes up
# "unauthorized" until the dialog on the tablet's screen is accepted: wait for
# that instead of failing, whatever the route (first install or --add-pc).
adb_state() { adb devices | awk -v d="$1" '$1 == d { print $2 }'; }

# Android's Wireless debugging announces itself on the network (mDNS): its
# connection port, and its pairing port for as long as the pairing dialog is
# open. Echoes that port, or nothing (no avahi-browse, nothing announced).
# avahi's cache keeps the ports of earlier boots (a new one at each): only a
# port that takes a connection counts.
adb_mdns_port() {  # $1 = connect|pairing
  command -v avahi-browse &>/dev/null || return 0
  local port
  for port in $(timeout 8 avahi-browse -rtp "_adb-tls-$1._tcp" 2>/dev/null |
      awk -F';' -v ip="$TABLET_IP" '$1 == "=" && $8 == ip { print $9 }' | sort -u); do
    if timeout 1 bash -c "</dev/tcp/$TABLET_IP/$port" 2>/dev/null; then
      echo "$port"
      return 0
    fi
  done
}

# Wireless debugging only talks to a PC it was paired with, and refuses the
# others outright (no dialog, no "unauthorized"). Pairing takes a code the
# tablet shows: the one thing here that has to be read on its screen.
pair_adb() {  # → 0 once paired
  local port="" code out waited=0 try
  print_warn "Wireless debugging is on, but this PC was never paired with the tablet"
  print_info "On the tablet: Developer options > Wireless debugging > Pair device with pairing code."
  print_info "Leave that dialog open: it shows a 6-digit code, and an address ending in :<port>."
  if command -v avahi-browse &>/dev/null; then
    print_info "Waiting for the dialog…"
    while [ -z "$port" ] && [ "$waited" -lt 90 ]; do
      port="$(adb_mdns_port pairing)"
      [ -n "$port" ] || { sleep 2; waited=$((waited + 10)); }
    done
  fi
  if [ -n "$port" ]; then
    print_ok "Pairing dialog found (port $port)"
  else
    read -rp "Pairing port shown on the tablet (blank = give up): " port || return 1
  fi
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  for try in 1 2 3; do
    read -rp "Pairing code (blank = give up): " code || return 1
    code="${code//[^0-9]/}"
    [ -n "$code" ] || return 1
    out="$(timeout 30 adb pair "$TABLET_IP:$port" "$code" 2>&1)" || true
    if [[ "$out" == *"Successfully paired"* ]]; then
      print_ok "Paired with the tablet"
      return 0
    fi
    print_warn "Pairing failed: $(tail -n 1 <<<"$out")"
  done
  return 1
}

connect_adb() {
  local target="$TABLET_IP:$ADB_PORT" state waited=0 port ports tls_port
  adb connect "$target" &>/dev/null || true
  state="$(adb_state "$target")"

  # Nothing on the fixed port: after a tablet reboot only Android's "Wireless
  # debugging" may be on, and it listens on a random port each time. It
  # announces that port; without the announcement, look for it among the open
  # high ports (a few seconds). Then use it to put adb back on the fixed port.
  if [ "$state" != device ] && [ "$state" != unauthorized ]; then
    adb disconnect "$target" &>/dev/null || true
    # A tablet that is off would cost over a minute of connection timeouts.
    ping -c 1 -W 2 "$TABLET_IP" &>/dev/null || return
    print_info "adb doesn't answer on port $ADB_PORT — looking for Wireless debugging…"
    tls_port="$(adb_mdns_port connect)"
    ports="$tls_port"
    [ -n "$ports" ] || ports="$(seq 30000 60999 | xargs -P 200 -I{} bash -c \
        "timeout 0.5 bash -c '</dev/tcp/$TABLET_IP/{}' 2>/dev/null && echo {}")"
    try_ports() {
      for port in $ports; do
        timeout 10 adb connect "$TABLET_IP:$port" &>/dev/null || true
        state="$(adb_state "$TABLET_IP:$port")"
        if [ "$state" = device ] || [ "$state" = unauthorized ]; then
          target="$TABLET_IP:$port"
          print_ok "Wireless debugging found on port $port"
          return 0
        fi
        adb disconnect "$TABLET_IP:$port" &>/dev/null || true
      done
      return 1
    }
    # Announced, yet it refuses this PC: it was never paired. Without the
    # announcement there is no telling, so ask.
    if ! try_ports && [ -n "$ports" ]; then
      if [ -z "$tls_port" ]; then
        ask "Is Wireless debugging on, on a tablet this PC was never paired with? [y/N]"
        read -rp "Choice: " port || port=n
        case "${port,,}" in y|yes) ;; *) return ;; esac
      fi
      pair_adb || return
      try_ports || return
    fi
  fi

  while :; do
    state="$(adb_state "$target")"
    case "$state" in
      device) break ;;
      unauthorized) ;;
      *) return ;;
    esac
    if [ "$waited" -eq 0 ]; then
      print_warn "The tablet doesn't know this PC yet"
      print_info "On its screen: tick 'Always allow from this computer', then Allow. Waiting…"
    elif [ "$waited" -ge 120 ]; then
      print_warn "Not authorized after 2 minutes"
      return
    elif [ $((waited % 30)) -eq 0 ]; then
      # The dialog went away (screen off, timeout): a new connection shows it again.
      adb disconnect "$target" &>/dev/null || true
      adb connect "$target" &>/dev/null || true
    fi
    sleep 3
    waited=$((waited + 3))
  done

  if [ "$target" != "$TABLET_IP:$ADB_PORT" ]; then
    adb -s "$target" tcpip "$ADB_PORT" &>/dev/null || true
    sleep 3
    adb disconnect "$target" &>/dev/null || true
    adb connect "$TABLET_IP:$ADB_PORT" &>/dev/null || true
    if [ "$(adb_state "$TABLET_IP:$ADB_PORT")" != device ]; then
      print_warn "Couldn't move adb to port $ADB_PORT"
      return
    fi
  fi
  HAVE_ADB=true
}

# Shows what is already installed for this tablet, on this PC and — as far as
# the route can see — on the tablet, then asks whether to redo it or stop.
#   SSH:        the tablet's files (player, allowlist) and processes
#   adb only:   installed apps and processes; Termux's files are private
#   --pc-only:  nothing but whether the audio port lets this PC in
# Nothing is removed here: the old pieces go right before the new ones are
# written (STEP 7 and 8), so stopping at any later prompt leaves things working.
detect_existing() {
  print_header "Existing Install"

  EXISTING_NAME=""   # the output's name on this PC, offered back by --pc-only
  local found=false conf slug desc state info line choice
  conf="$(grep -l "pulse.server.address = \"tcp:$TABLET_IP:" "$SINK_CONFIG_DIR"/*.conf 2>/dev/null | head -n1 || true)"
  if [ -n "$conf" ]; then
    slug="$(basename "$conf" .conf)"
    desc="$(sed -n 's/.*node\.description = "\(.*\)"/\1/p' "$conf")"
    state="$(systemctl --user is-active "tablet-sink@$slug.service" 2>/dev/null || true)"
    EXISTING_NAME="$desc"
    print_info "This PC: output '$desc' (tablet-sink@$slug.service, ${state:-unknown})"
    found=true
  else
    print_info "This PC: no output for this tablet"
  fi

  if [ "$PC_ONLY" = true ]; then
    if timeout 5 pactl -s "tcp:$TABLET_IP:$PULSE_PORT" info &>/dev/null; then
      print_info "Tablet: audio port $PULSE_PORT answers and lets this PC in"
    else
      print_warn "Tablet: audio port $PULSE_PORT doesn't let this PC in (tablet off, not set up, or this PC not allowed — see --add-pc)"
    fi
  elif [ "$HAVE_SSH" = true ]; then
    info="$(tablet_ssh "
      grep -m1 '^ *squeezelite ' ~/.termux/boot/start-squeezelite 2>/dev/null | sed 's/^ */player=/'
      grep -q 'Written by android.sh' ~/.termux/boot/start-squeezelite 2>/dev/null && echo ours=yes
      sed -n 's/^load-module module-native-protocol-tcp.*auth-ip-acl=\([^ ]*\).*/acl=\1/p; s/^load-module module-native-protocol-tcp.*auth-anonymous.*/acl=any/p' $TERMUX_PREFIX/etc/pulse/default.pa.d/50-reinstall.pa 2>/dev/null
      sed -n 's/^# speakers: /eq=/p' $TERMUX_PREFIX/etc/pulse/default.pa.d/50-reinstall.pa 2>/dev/null
      pgrep -x squeezelite >/dev/null && echo run_squeezelite=yes
      $PULSE_RUNS && echo run_pulseaudio=yes
      sed -n \"s/^TABLET_NAME='\\(.*\\)'\$/server=\\1/p; s/^COMPONENTS='\\(.*\\)'\$/components=\\1/p\" ~/.config/tablet-server/server.env 2>/dev/null
      pgrep -x tablet-server >/dev/null && echo run_server=yes
    " || true)"
    line="$(sed -n 's/^player=//p' <<<"$info")"
    if [ -n "$line" ]; then
      desc="$(sed -n 's/.* -n "\([^"]*\)".*/\1/p' <<<"$line")"
      print_info "Tablet: player '$desc' → $(sed -n 's/.* -s \([^ ]*\).*/\1/p' <<<"$line"), started at boot$(grep -q '^ours=yes' <<<"$info" || echo ' (not written by android.sh)')"
      found=true
    else
      print_info "Tablet: no player boot script"
    fi
    line="$(sed -n 's/^acl=//p' <<<"$info")"
    case "$line" in
      "")  print_info "Tablet: network audio not set up" ;;
      any) print_info "Tablet: network audio open to any address"; found=true ;;
      *)   print_info "Tablet: network audio allowed for ${line//;/, }"; found=true ;;
    esac
    line="$(sed -n 's/^eq=//p' <<<"$info")"
    [ -n "$line" ] && print_info "Tablet: equalizer for $line"
    grep -q '^run_squeezelite=yes' <<<"$info" && state=running || state=stopped
    print_info "Tablet: squeezelite $state, PulseAudio $(grep -q '^run_pulseaudio=yes' <<<"$info" && echo running || echo stopped)"
    line="$(sed -n 's/^server=//p' <<<"$info")"
    if [ -n "$line" ]; then
      desc="$(sed -n 's/^components=//p' <<<"$info")"
      print_info "Tablet: tablet-server as '$line' (${desc:-nothing to show on command}), $(grep -q '^run_server=yes' <<<"$info" && echo running || echo stopped)"
      found=true
    else
      print_info "Tablet: no tablet-server (what Home Assistant talks to)"
    fi
  elif [ "$HAVE_ADB" = true ]; then
    # SSH doesn't answer (new tablet, or one that only knows another PC's key).
    info="$(adb_sh 'pm list packages com.termux; ps -A -o ARGS' | tr -d '\r')"
    for line in com.termux com.termux.boot; do
      grep -qx "package:$line" <<<"$info" && print_info "Tablet: $line installed" || print_info "Tablet: $line not installed"
    done
    if grep -q '^squeezelite ' <<<"$info"; then
      desc="$(sed -n 's/^squeezelite -n \(.*\) -o .*/\1/p' <<<"$info" | head -n1)"
      print_info "Tablet: a player '$desc' is running (set up from another PC — its files can't be read before SSH works)"
      found=true
    else
      print_info "Tablet: no player running"
    fi
  fi

  [ "$found" = true ] || return 0
  echo ""
  ask "This tablet is already installed. What now?"
  if [ "$PC_ONLY" = true ] || [ "$ADD_PC" = true ]; then
    echo "  1) Reconfigure — remove its output from this PC and add it again"
  else
    echo "  1) Reconfigure — remove its output from this PC and its player from the tablet, then set both up again"
  fi
  echo "  2) Stop — change nothing"
  read -rp "Choice [1-2]: " choice
  case $choice in
    1) ;;
    2) print_info "Nothing changed."; exit 0 ;;
    *) print_error "Invalid choice"; exit 1 ;;
  esac
}

# --rename: the tablets installed on this PC, by config file.
RENAME_CONFS=()
rename_list() {
  RENAME_CONFS=()
  local conf
  for conf in "$SINK_CONFIG_DIR"/*.conf; do
    [ -f "$conf" ] && RENAME_CONFS+=("$conf")
  done
}
conf_name() { sed -n 's/.*node\.description = "\(.*\)"/\1/p' "$1"; }
conf_ip()   { sed -n 's/.*pulse\.server\.address = "tcp:\([^:"]*\).*/\1/p' "$1"; }

# rename_apply <conf> <local|player|both> <new name> — returns 1 (after saying
# why) when nothing or only part of it could be done.
rename_apply() {
  local conf="$1" scope="$2" new="$3"
  local old_slug new_slug new_conf
  if ! [[ "$new" =~ ^[A-Za-z0-9][A-Za-z0-9\ _-]*$ ]]; then
    print_error "Use letters, digits, spaces, - and _ only."
    return 1
  fi
  TABLET_IP="$(conf_ip "$conf")"

  if [ "$scope" = player ] || [ "$scope" = both ]; then
    # The name is on the squeezelite line of the boot script, which the running
    # loop has already read: the script is restarted, not just squeezelite.
    # PulseAudio stays up, so the PCs playing on the tablet aren't cut.
    if ! tablet_ssh 'grep -q "^ *squeezelite.* -n \"" ~/.termux/boot/start-squeezelite' 2>/dev/null; then
      print_error "Can't reach the player on $TABLET_IP over SSH (tablet off, or this PC's key not authorized there: --add-pc)."
      return 1
    fi
    tablet_ssh "sed -i 's/^\( *squeezelite.* -n \"\)[^\"]*\"/\1$new\"/' ~/.termux/boot/start-squeezelite"
    tablet_ssh 'pkill -f "boot/[s]tart-squeezelite"; pkill -x squeezelite' || true
    tablet_ssh 'setsid nohup ~/.termux/boot/start-squeezelite >/dev/null 2>&1 &'
    print_ok "Player renamed to '$new'"
  fi

  if [ "$scope" = local ] || [ "$scope" = both ]; then
    old_slug="$(basename "$conf" .conf)"
    new_slug="$(tr '[:upper:] ' '[:lower:]_' <<<"$new" | tr -cd 'a-z0-9_')"
    new_conf="$SINK_CONFIG_DIR/$new_slug.conf"
    if [ "$new_slug" != "$old_slug" ] && [ -e "$new_conf" ]; then
      print_error "'$new' is already the output of another tablet on this PC."
      return 1
    fi
    sed -e "s/node\.name = \"tablet_$old_slug\"/node.name = \"tablet_$new_slug\"/" \
        -e "s/node\.description = \".*\"/node.description = \"$new\"/" \
        -e "s/tablet-sink@$old_slug\.service/tablet-sink@$new_slug.service/" "$conf" > "$WORK/renamed.conf"
    systemctl --user disable --now "tablet-sink@$old_slug.service" 2>/dev/null || true
    rm -f "$conf"
    mv "$WORK/renamed.conf" "$new_conf"
    systemctl --user enable "tablet-sink@$new_slug.service" 2>/dev/null || true
    systemctl --user restart "tablet-sink@$new_slug.service"
    print_ok "Output on this PC renamed to '$new' (tablet-sink@$new_slug.service)"
  fi
}

# Without arguments: pick a tablet, what to rename and the new name, then back
# to the list until "Exit". With <tablet> <local|player|both> <new name>: one
# rename and no question — <tablet> is its IP or its current name on this PC.
rename_main() {
  local conf choice scope new i
  rename_list
  if [ "${#RENAME_CONFS[@]}" -eq 0 ]; then
    print_error "No tablet is installed on this PC."
    exit 1
  fi

  if [ "${#RENAME_ARGS[@]}" -gt 0 ]; then
    if [ "${#RENAME_ARGS[@]}" -ne 3 ] || ! [[ "${RENAME_ARGS[1]}" =~ ^(local|player|both)$ ]]; then
      print_error "Usage: android.sh --rename [<tablet IP or current name> <local|player|both> <new name>]"
      exit 1
    fi
    for conf in "${RENAME_CONFS[@]}"; do
      if [ "$(conf_ip "$conf")" = "${RENAME_ARGS[0]}" ] || [ "$(conf_name "$conf")" = "${RENAME_ARGS[0]}" ]; then
        rename_apply "$conf" "${RENAME_ARGS[1]}" "${RENAME_ARGS[2]}" || exit 1
        return
      fi
    done
    print_error "No tablet '${RENAME_ARGS[0]}' on this PC."
    exit 1
  fi

  while :; do
    print_header "Rename a Tablet"
    i=0
    for conf in "${RENAME_CONFS[@]}"; do
      i=$((i + 1))
      echo "  $i) $(conf_name "$conf") ($(conf_ip "$conf"))"
    done
    echo "  0) Exit"
    read -rp "Choice [0-$i]: " choice || exit 0
    [ "$choice" = 0 ] && break
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -gt "$i" ]; then
      print_error "Invalid choice"
      continue
    fi
    conf="${RENAME_CONFS[$((choice - 1))]}"

    if [ -n "$RENAME_SCOPE" ]; then
      scope="$RENAME_SCOPE"
    else
      ask "What should be renamed?"
      echo "  1) The output on this PC"
      echo "  2) The player in squeezelite (the name the music server shows)"
      echo "  3) Both"
      read -rp "Choice [1-3]: " scope || exit 0
      case $scope in
        1) scope=local ;;
        2) scope=player ;;
        3) scope=both ;;
        *) print_error "Invalid choice"; continue ;;
      esac
    fi
    read -rp "New name: " new || exit 0
    rename_apply "$conf" "$scope" "$new" || true
    rename_list
  done
}

# --add-pc: the tablet is already set up; only extend its allowlist. The rest
# of its config, the player and the Android settings are left alone.
add_allowed_ips() {
  print_header "Network Audio Access Control"

  local pa_conf="$TERMUX_PREFIX/etc/pulse/default.pa.d/50-reinstall.pa"
  local tcp_line cur_line acl add_ips ip added=""
  tcp_line="$(tablet_ssh "grep -m1 '^load-module module-native-protocol-tcp' $pa_conf 2>/dev/null" || true)"
  if [ -z "$tcp_line" ]; then
    print_error "This tablet wasn't set up by android.sh — run it without --add-pc first."
    exit 1
  fi
  cur_line="$(tablet_ssh 'grep -m1 "^ *squeezelite " ~/.termux/boot/start-squeezelite 2>/dev/null' || true)"
  PLAYER_NAME="$(tablet_ssh "sed -n \"s/^TABLET_NAME='\\(.*\\)'\$/\\1/p\" ~/.config/tablet-server/server.env 2>/dev/null" || true)"
  [ -n "$PLAYER_NAME" ] || PLAYER_NAME="$(sed -n 's/.* -n "\([^"]*\)".*/\1/p' <<<"$cur_line")"
  PLAYER_NAME="${PLAYER_NAME:-Tablet}"

  acl="$(sed -n 's/.*auth-ip-acl=\([^ ]*\).*/\1/p' <<<"$tcp_line")"
  if [ -z "$acl" ]; then
    print_ok "'$PLAYER_NAME' has no IP restriction — nothing to add"
    return
  fi
  print_info "Allowed on '$PLAYER_NAME' now: ${acl//;/, }"
  ask "Which addresses should also be allowed to play on it? (this PC's, typically)"
  print_info "Comma-separated IPs and/or CIDRs; the ones already allowed are ignored."
  read -rp "IPs to add (blank = none): " add_ips
  add_ips="${add_ips// /}"
  if ! [[ "$add_ips" =~ ^[0-9A-Fa-f.:/,]*$ ]]; then
    print_error "Only IPs and CIDRs, comma-separated."
    exit 1
  fi
  for ip in ${add_ips//,/ }; do
    case ";$acl;" in *";$ip;"*) continue ;; esac
    acl="$acl;$ip"
    added="$added $ip"
  done
  if [ -z "$added" ]; then
    print_ok "Nothing new to allow"
    return
  fi

  # The module is reloaded rather than the daemon restarted: the music keeps
  # playing, and the PCs already connected come back by themselves in seconds.
  # A daemon that isn't answering right now is waited for: no client starts one
  # any more, the boot script's watchdog does, within a minute.
  tablet_ssh "sed -i 's|^load-module module-native-protocol-tcp.*|load-module module-native-protocol-tcp port=$PULSE_PORT auth-ip-acl=$acl|' $pa_conf"
  if ! tablet_ssh 'for i in $(seq 60); do timeout 5 pactl info >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'; then
    print_error "PulseAudio doesn't answer on the tablet, and its watchdog hasn't brought it back within a minute."
    print_info "The new list is in its config and applies when it starts — run this again once the tablet plays."
    exit 1
  elif tablet_ssh "timeout 10 pactl unload-module module-native-protocol-tcp
timeout 10 pactl load-module module-native-protocol-tcp port=$PULSE_PORT 'auth-ip-acl=$acl' >/dev/null"; then
    print_ok "Added:$added"
  else
    print_error "The tablet's PulseAudio didn't take the new list: its network output may be down until its boot script is restarted (a full run of android.sh does that)."
    exit 1
  fi
}

# A full run in three parts: choose_setup asks everything, then apply_audio and
# apply_server write to the tablet. Nothing is changed before the last question.

# What the tablet is to do and under which name; fills the WANT_* switches and
# every setting the other two need.
choose_setup() {
  local pa_conf="$TERMUX_PREFIX/etc/pulse/default.pa.d/50-reinstall.pa"
  local cur_line cur_name cur_server cur_mac cur_tcp cur_eq apps defaults choice n dash answer serial eqs creds

  # What the tablet has now: the defaults of every question below.
  SERVER_ENV="$(tablet_ssh 'cat ~/.config/tablet-server/server.env 2>/dev/null' || true)"
  cur_line="$(tablet_ssh 'grep -m1 "^ *squeezelite " ~/.termux/boot/start-squeezelite 2>/dev/null' || true)"
  cur_name="$(sed -n 's/.* -n "\([^"]*\)".*/\1/p' <<<"$cur_line")"
  cur_server="$(sed -n 's/.* -s \([^ ]*\).*/\1/p' <<<"$cur_line")"
  cur_mac="$(sed -n 's/.* -m \([^ ]*\).*/\1/p' <<<"$cur_line")"
  cur_tcp="$(tablet_ssh "grep -m1 '^load-module module-native-protocol-tcp' $pa_conf 2>/dev/null" || true)"
  cur_eq="$(tablet_ssh "sed -n 's/^# speakers: //p' $pa_conf 2>/dev/null" || true)"
  # Termux can tell which apps are there (not adb's job: a re-run has none).
  apps="$(tablet_ssh "for p in $HA_APP $HA_APP.minimal $MOONLIGHT_APP $LENSCAST_APP; do pm path \$p >/dev/null 2>&1 && echo \$p; done" || true)"
  HA_PKG="$(grep -m1 "^$HA_APP" <<<"$apps" || true)"
  TABLET_MODEL="$(tablet_ssh '/system/bin/getprop ro.product.model' 2>/dev/null | tr -d "\r'" || true)"

  # ── components ──
  print_header "What This Tablet Does"
  if [ -n "$SERVER_ENV" ]; then
    defaults=""
    case ",$(prev_env COMPONENTS)," in *,squeezelite,*) defaults+="1 " ;; esac
    [ -n "$cur_tcp" ] && defaults+="2 "
    case ",$(prev_env COMPONENTS)," in *,homeassistant,*) defaults+="3 " ;; esac
    case ",$(prev_env COMPONENTS)," in *,moonlight,*) defaults+="4 " ;; esac
    case ",$(prev_env COMPONENTS)," in
      *,camera,*) defaults+="5 " ;;
      # Never asked (a run from before the camera was a component): LensCast
      # there means a camera was set up by hand.
      *) [ -z "$(prev_env CAMERA_FACING)" ] && grep -qx "$LENSCAST_APP" <<<"$apps" && defaults+="5 " ;;
    esac
  else
    # First run of this version: what an earlier one set up, and both apps
    # when they are there. A tablet with nothing yet gets everything it can.
    defaults=""
    if [ -n "$cur_line" ] || [ -z "$cur_tcp" ]; then defaults+="1 "; fi
    if [ -n "$cur_tcp" ] || [ -z "$cur_line" ]; then defaults+="2 "; fi
    [ -n "$HA_PKG" ] && defaults+="3 "
    grep -qx "$MOONLIGHT_APP" <<<"$apps" && defaults+="4 "
    grep -qx "$LENSCAST_APP" <<<"$apps" && defaults+="5 "
  fi
  defaults="${defaults% }"
  ask "What should this tablet do?"
  echo "  1) Music player     squeezelite: a player for Lyrion / Music Assistant"
  echo "  2) Network audio    PCs can use the tablet as an audio output"
  echo "  3) Home Assistant   show its dashboard on command$([ -n "$HA_PKG" ] || echo '  (app not installed)')"
  echo "  4) Moonlight        stream this PC's screen on command$(grep -qx "$MOONLIGHT_APP" <<<"$apps" || echo '  (app not installed)')"
  echo "  5) Camera           stream the tablet's camera (RTSP), brought back when it stops$(grep -qx "$LENSCAST_APP" <<<"$apps" || echo '  (LensCast: installed over adb)')"
  print_info "Several numbers, separated by spaces. 0 = none of them."
  read -rp "Choice [${defaults:-0}]: " choice || exit 0
  choice="${choice:-${defaults:-0}}"
  if ! [[ "$choice" =~ ^[0-5](\ +[0-5])*$ ]]; then
    print_error "Numbers from 0 to 5, separated by spaces."
    exit 1
  fi
  WANT_PLAYER=false; WANT_AUDIO=false; WANT_HA=false; WANT_MOONLIGHT=false; WANT_CAMERA=false
  for n in $choice; do
    case "$n" in
      1) WANT_PLAYER=true ;;
      2) WANT_AUDIO=true ;;
      3) WANT_HA=true ;;
      4) WANT_MOONLIGHT=true ;;
      5) WANT_CAMERA=true ;;
    esac
  done
  if [ "$WANT_HA" = true ] && [ -z "$HA_PKG" ]; then
    print_warn "Home Assistant isn't installed on the tablet — left out (install it, sign in, run this again)"
    WANT_HA=false
  fi
  if [ "$WANT_MOONLIGHT" = true ] && ! grep -qx "$MOONLIGHT_APP" <<<"$apps"; then
    print_warn "Moonlight isn't installed on the tablet — left out (install it, pair it, run this again)"
    WANT_MOONLIGHT=false
  fi
  if [ "$WANT_CAMERA" = true ] && [ "$HAVE_ADB" != true ] && ! grep -qx "$LENSCAST_APP" <<<"$apps"; then
    print_warn "LensCast is installed over adb, not connected — camera left out (Wireless debugging on, run this again)"
    WANT_CAMERA=false
  fi

  # ── the tablet's name: its player, its output on a PC, its page in Home
  # Assistant all go by it ──
  print_header "Tablet Name"
  TABLET_NAME="$(prev_env TABLET_NAME)"
  TABLET_NAME="$(ask_default "Name of this tablet" "${TABLET_NAME:-${cur_name:-${TABLET_MODEL:-Tablet}}}")"
  if ! [[ "$TABLET_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9\ _-]*$ ]]; then
    print_error "Use letters, digits, spaces, - and _ only."
    exit 1
  fi
  TABLET_SLUG="$(slugify "$TABLET_NAME")"
  PLAYER_NAME="$TABLET_NAME"
  # An id that survives a rename: the serial number where adb can read it.
  TABLET_ID="$(prev_env TABLET_ID)"
  if [ -z "$TABLET_ID" ] && [ "$HAVE_ADB" = true ]; then
    serial="$(adb_sh getprop ro.serialno | tr -cd 'A-Za-z0-9')"
    [ -n "$serial" ] && TABLET_ID="$serial"
  fi
  [ -n "$TABLET_ID" ] || TABLET_ID="$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"

  # ── music player ──
  if [ "$WANT_PLAYER" = true ]; then
    print_header "Music Player"
    # Android hides the real MAC and the server keys the player on it, so each
    # tablet gets a fixed made-up one (02: = locally administered).
    [ -n "$cur_mac" ] || cur_mac="$(od -An -N5 -tx1 /dev/urandom | sed 's/^ */02:/; s/ /:/g')"
    print_info "The Lyrion / Music Assistant host (Music Assistant: its Squeezelite provider must be enabled)."
    SERVER="$(ask_default "Music server address" "$cur_server")"
    if ! [[ "$SERVER" =~ ^[A-Za-z0-9.:-]+$ ]]; then
      print_error "Not a host name or address: '$SERVER'"
      exit 1
    fi
    PLAYER_MAC="$(ask_default "Player MAC" "$cur_mac")"
    if ! [[ "$PLAYER_MAC" =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]]; then
      print_error "Not a MAC address: '$PLAYER_MAC'"
      exit 1
    fi
  fi

  # ── network audio ──
  TCP_AUTH=""
  if [ "$WANT_AUDIO" = true ]; then
    print_header "Network Audio Access Control"
    ask "Restrict who can play on the tablet (PulseAudio, TCP $PULSE_PORT) by IP?"
    print_info "Comma-separated IPs and/or CIDRs — every PC that will use the tablet as an output."
    read -rp "Allowed IPs (blank = no restriction): " ALLOWED_IPS
    ALLOWED_IPS="${ALLOWED_IPS// /}"
    if ! [[ "$ALLOWED_IPS" =~ ^[0-9A-Fa-f.:/,]*$ ]]; then
      print_error "Only IPs and CIDRs, comma-separated."
      exit 1
    fi
    if [ -n "$ALLOWED_IPS" ]; then
      TCP_AUTH="auth-ip-acl=127.0.0.1;${ALLOWED_IPS//,/;}"
      print_ok "Restricting access to: $ALLOWED_IPS"
    else
      TCP_AUTH="auth-anonymous=1"
      print_warn "No IP restriction set — any host that can reach the tablet can play on it"
    fi
  fi

  # ── an equalizer for the speakers plugged in ──
  EQ_NAME=""; EQ_CONTROLS=""
  if [ "$WANT_PLAYER" = true ] || [ "$WANT_AUDIO" = true ]; then
    print_header "Speakers"
    mapfile -t eqs < <(speaker_eqs)
    defaults=0
    ask "Which speakers does the tablet play through?"
    echo "  0) None             no equalizer"
    for n in "${!eqs[@]}"; do
      echo "  $((n + 1))) ${eqs[n]%%|*}"
      [ "${eqs[n]%%|*}" = "$cur_eq" ] && defaults=$((n + 1))
    done
    print_info "The equalizer is on whatever plays: the tablet's own speaker too, when they are unplugged."
    read -rp "Choice [$defaults]: " choice || exit 0
    choice="${choice:-$defaults}"
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -gt "${#eqs[@]}" ]; then
      print_error "A number from 0 to ${#eqs[@]}."
      exit 1
    fi
    if [ "$choice" -gt 0 ]; then
      EQ_NAME="${eqs[choice - 1]%%|*}"
      EQ_CONTROLS="${eqs[choice - 1]#*|}"
      # 25 values exactly (preamp + 6 bands × 4): any other count and the
      # module refuses to load, leaving no 'tablet' sink for the player.
      if [ "$(tr -cd ',' <<<"$EQ_CONTROLS" | wc -c)" -ne 24 ]; then
        print_error "The $EQ_NAME profile in speaker_eqs doesn't have 25 values — not applied."
        exit 1
      fi
    fi
  fi

  # ── Home Assistant: the page it shows ──
  HA_PAGE_VALUE=""
  if [ "$WANT_HA" = true ]; then
    print_header "Home Assistant"
    if [ -n "${HA_PAGE:-}" ]; then
      HA_PAGE_VALUE="$HA_PAGE"
    else
      # <dashboard>/<the tablet's name>: one page per tablet, found by its name.
      dash="$(prev_env HA_PAGE)"
      dash="${dash%/*}"
      [ -n "$dash" ] || dash="$(tablet_ssh "sed -n 's|.*homeassistant://navigate/\([^\"/]*\)/.*|\1|p' ~/.termux/boot/10-dashboard 2>/dev/null" | head -n1 || true)"
      dash="$(ask_default "Dashboard that holds this tablet's page" "${dash:-lovelace}")"
      if ! [[ "$dash" =~ ^[A-Za-z0-9_-]+$ ]]; then
        print_error "A dashboard's address: letters, digits, - and _ only."
        exit 1
      fi
      HA_PAGE_VALUE="$dash/$TABLET_SLUG"
    fi
    print_info "The tablet will show the page $HA_PAGE_VALUE (set HA_PAGE to point elsewhere)"
  fi

  # ── Moonlight: which PC, which app ──
  ML_UUID=""; ML_APPID=""
  if [ "$WANT_MOONLIGHT" = true ]; then
    print_header "Moonlight"
    if [ -z "$(prev_env MOONLIGHT_UUID)" ]; then
      print_info "Moonlight on the tablet must have connected to this PC once: open it there,"
      print_info "pick the PC, and enter the PIN it shows in Sunshine's web page."
      read -rp "Press Enter when that is done, or type 'skip' to leave Moonlight out: " answer || exit 0
      if [ "${answer,,}" = skip ]; then
        WANT_MOONLIGHT=false
      fi
    fi
  fi
  if [ "$WANT_MOONLIGHT" = true ]; then
    # Starting a stream on command takes the PC's id and the app's, as Sunshine
    # knows them. Sunshine being on this PC, both are read here; elsewhere they
    # are what Moonlight shows under "View details".
    if [ -f "$HOME/.config/sunshine/apps.json" ] && ! command -v jq &>/dev/null; then
      print_warn "jq not found (reads Sunshine's files)"
      install_with_pkg_manager jq
    fi
    ML_UUID="$(sunshine_uuid)"
    ML_APPID="$(sunshine_app_id "$MOONLIGHT_STREAM")"
    [ -n "$ML_UUID" ] || ML_UUID="$(prev_env MOONLIGHT_UUID)"
    [ -n "$ML_APPID" ] || ML_APPID="$(prev_env MOONLIGHT_APP_ID)"
    if [ -n "$ML_UUID" ] && [ -n "$ML_APPID" ]; then
      print_ok "Stream: '$MOONLIGHT_STREAM' of PC $ML_UUID (app id $ML_APPID)"
    else
      print_warn "Sunshine's '$MOONLIGHT_STREAM' app wasn't found on this PC."
      print_info "In Moonlight on the tablet: long press on the PC, then on the app > View details."
      ML_UUID="$(ask_default "PC UUID" "$ML_UUID")"
      ML_APPID="$(ask_default "App id" "$ML_APPID")"
      if ! [[ "$ML_UUID" =~ ^[0-9A-Fa-f-]+$ ]] || ! [[ "$ML_APPID" =~ ^[0-9]+$ ]]; then
        print_error "A UUID (hex digits and dashes) and a number are expected."
        exit 1
      fi
    fi
  fi

  # ── camera: which lens, and LensCast's login ──
  # The login is kept on the tablet across runs: Home Assistant's camera has it
  # in its RTSP address. Read back even when the camera isn't wanted this time,
  # so that taking it back later keeps the same one.
  creds="$(tablet_ssh "cat $LENSCAST_CREDS 2>/dev/null" || true)"
  CAM_USER="$(sed -n "s/^LENSCAST_USER='\(.*\)'\$/\1/p" <<<"$creds")"
  CAM_PASS="$(sed -n "s/^LENSCAST_PASSWORD='\(.*\)'\$/\1/p" <<<"$creds")"
  CAM_TOKEN="$(sed -n "s/^LENSCAST_API_TOKEN='\(.*\)'\$/\1/p" <<<"$creds")"
  CAM_FACING="$(prev_env CAMERA_FACING)"
  # Allowed at an earlier run: kept when this one has no adb (STEP 4 skipped).
  ADB_FIXED="$(prev_env ADB_FIXED_PORT)"
  CAM_NEW=false
  if [ "$WANT_CAMERA" = true ]; then
    print_header "Camera"
    defaults=1
    [ "$CAM_FACING" = back ] && defaults=2
    ask "Which camera streams?"
    echo "  1) Front   the screen's side"
    echo "  2) Back"
    read -rp "Choice [$defaults]: " choice || exit 0
    case "${choice:-$defaults}" in
      1) CAM_FACING=front ;;
      2) CAM_FACING=back ;;
      *) print_error "1 or 2."; exit 1 ;;
    esac
    CAM_USER="${CAM_USER:-homeassistant}"
    if [ -z "$CAM_PASS" ]; then
      CAM_PASS="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20)"
      CAM_NEW=true
      print_info "LensCast gets a new login ($CAM_USER), shown at the end for Home Assistant's camera"
    else
      print_ok "LensCast keeps its login ($CAM_USER)"
    fi
    # The token is only this tablet's own (tablet-server): a new one costs nothing.
    [ -n "$CAM_TOKEN" ] || CAM_TOKEN="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  fi

  # ── who may give the tablet orders ──
  print_header "Tablet Server Access Control"
  ask "Restrict who can give orders to the tablet (HTTP, TCP $SERVER_PORT) by IP?"
  print_info "Comma-separated IPs and/or CIDRs — your Home Assistant server."
  read -rp "Allowed IPs (blank = no restriction): " SERVER_ALLOWED
  SERVER_ALLOWED="${SERVER_ALLOWED// /}"
  if ! [[ "$SERVER_ALLOWED" =~ ^[0-9A-Fa-f.:/,]*$ ]]; then
    print_error "Only IPs and CIDRs, comma-separated."
    exit 1
  fi
  if [ -n "$SERVER_ALLOWED" ]; then
    print_ok "Restricting access to: $SERVER_ALLOWED"
    SERVER_ALLOWED="127.0.0.1,$SERVER_ALLOWED"   # this script checks it from the tablet itself
  else
    print_warn "No IP restriction set — any host that can reach the tablet can change what it shows"
  fi
}

# The equalizer's plugin (tablet/peq), in the folder module-ladspa-sink looks
# in. Termux packages no LADSPA equalizer. From the Release, or built with
# --local (clang and lld, no NDK: the plugin uses no libc).
install_peq() {
  local so="$WORK/peq.so"
  if [ "$LOCAL" = true ]; then
    if ! command -v clang &>/dev/null || ! command -v ld.lld &>/dev/null; then
      print_warn "--local builds the equalizer with clang and lld, not found here"
      return 1
    fi
    print_info "Building the equalizer from $SCRIPT_DIR/tablet/peq"
    "$SCRIPT_DIR/tablet/peq/build.sh" >/dev/null && cp "$SCRIPT_DIR/tablet/peq/out/peq.so" "$so" || return 1
  elif ! fetch tablet-peq.so "$so" 2>/dev/null; then
    print_warn "The $RELEASE_TAG Release of $REPO has no tablet-peq.so (the equalizer)"
    return 1
  fi
  if [ "$(tablet_ssh 'uname -m')" != aarch64 ]; then
    print_warn "The equalizer is built for 64-bit ARM tablets only"
    return 1
  fi
  tablet_ssh_in "mkdir -p $TERMUX_PREFIX/lib/ladspa && cat > $TERMUX_PREFIX/lib/ladspa/peq.so.new && mv $TERMUX_PREFIX/lib/ladspa/peq.so.new $TERMUX_PREFIX/lib/ladspa/peq.so" < "$so"
}

# adbwifi (tablet/adbwifi): Android turns Wireless debugging off at every boot,
# and Termux can't turn it back on (the `settings` command is refused to apps).
# This small app can: it holds WRITE_SECURE_SETTINGS (granted here) and sets
# adb_wifi_enabled through the API at boot, once Wi-Fi is up, then every 15 min
# in case Wi-Fi dropped. Without a tap only on a network ticked "Always allow"
# once on the tablet. From the Release, or built with --local (Input Home's
# toolchain, downloaded on the first build).
ADBWIFI_PKG=net.homelab.adbwifi
install_adbwifi() {
  local apk="$WORK/adbwifi.apk" sdk out waited=0
  sdk="$(adb_sh getprop ro.build.version.sdk | tr -d '\r')"
  if ! [[ "$sdk" =~ ^[0-9]+$ ]] || [ "$sdk" -lt 30 ]; then
    print_info "Android API ${sdk:-unknown}: Wireless debugging needs Android 11 (API 30) — adb at boot skipped"
    return 1
  fi
  if [ "$LOCAL" = true ]; then
    print_info "Building adbwifi from $SCRIPT_DIR/tablet/adbwifi (the first build downloads its toolchain, ~320 MB)"
    if ! "$SCRIPT_DIR/tablet/adbwifi/build.sh" > "$WORK/adbwifi-build.log" 2>&1; then
      print_warn "Build failed: $(tail -n 1 "$WORK/adbwifi-build.log")"
      return 1
    fi
    cp "$SCRIPT_DIR/tablet/adbwifi/out/adbwifi.apk" "$apk"
  elif ! fetch tablet-adbwifi.apk "$apk" 2>/dev/null; then
    print_warn "The $RELEASE_TAG Release of $REPO has no tablet-adbwifi.apk (adb at boot)"
    return 1
  fi
  out="$(adb_ install -r "$apk" 2>&1)" || true
  case "$out" in
    *INSTALL_FAILED_UPDATE_INCOMPATIBLE*|*INSTALL_FAILED_VERSION_DOWNGRADE*)
      # Signed by another key, or a newer build: it keeps no state, replace it.
      adb_ uninstall "$ADBWIFI_PKG" &>/dev/null || true
      out="$(adb_ install "$apk" 2>&1)" || true ;;
  esac
  if [[ "$out" != *Success* ]]; then
    print_warn "adb install of adbwifi failed: $(tail -n 1 <<<"$out")"
    return 1
  fi
  if ! adb_sh "pm grant $ADBWIFI_PKG android.permission.WRITE_SECURE_SETTINGS"; then
    print_warn "Couldn't grant adbwifi WRITE_SECURE_SETTINGS"
    return 1
  fi
  # Started once: an app never opened is "stopped" and gets no boot broadcast.
  # The activity schedules the jobs and closes at once.
  adb_sh "am start -n $ADBWIFI_PKG/.StartActivity" >/dev/null
  # Its first job runs ~3 s later and checks its work 5 s after that.
  while [ "$(adb_sh settings get global adb_wifi_enabled | tr -d '\r')" != 1 ] && [ "$waited" -lt 20 ]; do
    sleep 2
    waited=$((waited + 2))
  done
  if [ "$waited" -ge 20 ]; then
    print_warn "Wireless debugging didn't come on: on the tablet, accept it for this Wi-Fi with 'Always allow on this network'"
    print_info "Its log: adb logcat -s adbwifi"
    return 1
  fi
  print_ok "Wireless debugging comes back by itself at every boot (undo: adb uninstall $ADBWIFI_PKG)"
}

# Termux's own adb client, allowed once on the tablet's screen: tablet-server
# uses it to put adb back on port $ADB_PORT after each boot, once adbwifi has
# brought Wireless debugging back on its random port (tablet/adbport.go). Only
# an adb client can do that (`adb tcpip`); the persist property is refused.
# Sets ADB_FIXED. Needs adb on $ADB_PORT now (connect_adb put it there) and SSH.
setup_termux_adb() {
  local state="" waited=0
  tablet_ssh true 2>/dev/null || return 1
  # abseil-cpp named too: Termux's mirror once had an adb newer than its
  # library, which then didn't start (CANNOT LINK EXECUTABLE).
  if ! tablet_ssh 'adb version >/dev/null 2>&1'; then
    tablet_pkg android-tools abseil-cpp || true
    if ! tablet_ssh 'adb version >/dev/null 2>&1'; then
      print_warn "Termux's adb doesn't start — adb won't come back on port $ADB_PORT after a reboot"
      return 1
    fi
  fi
  state="$(tablet_ssh "adb connect 127.0.0.1:$ADB_PORT >/dev/null 2>&1; sleep 2; adb -s 127.0.0.1:$ADB_PORT get-state 2>/dev/null" || true)"
  if [ "$state" != device ]; then
    print_warn "Termux's own adb has to be allowed once, like this PC was"
    print_info "On the tablet's screen: tick 'Always allow from this computer', then Allow (the key is Termux's). Waiting…"
    while [ "$state" != device ] && [ "$waited" -lt 120 ]; do
      sleep 3
      waited=$((waited + 3))
      if [ $((waited % 30)) -eq 0 ]; then
        # The dialog went away (screen off, timeout): a new connection shows it again.
        tablet_ssh "adb disconnect 127.0.0.1:$ADB_PORT >/dev/null 2>&1; adb connect 127.0.0.1:$ADB_PORT >/dev/null 2>&1" || true
      fi
      state="$(tablet_ssh "adb -s 127.0.0.1:$ADB_PORT get-state 2>/dev/null" || true)"
    done
  fi
  tablet_ssh 'adb kill-server >/dev/null 2>&1' || true
  if [ "$state" != device ]; then
    print_warn "Not allowed — after a reboot adb is back on Wireless debugging's random port only"
    return 1
  fi
  ADB_FIXED="$ADB_PORT"
  print_ok "adb comes back on port $ADB_PORT after each boot (tablet-server moves it, ~1 min after Wi-Fi)"
}

# The tablet's sound: PulseAudio for the player and for the PCs, squeezelite.
apply_audio() {
  local pa_conf="$TERMUX_PREFIX/etc/pulse/default.pa.d/50-reinstall.pa" pkgs=(pulseaudio)
  local client_conf="$TERMUX_PREFIX/etc/pulse/client.conf.d/50-reinstall.conf"
  # ===========================================================================
  # STEP 7 — Tablet: PulseAudio config, boot script, (re)start
  # ===========================================================================
  print_header "Tablet Sound"

  # What was there goes first (two calls: see the [s] note below).
  tablet_ssh 'pkill -f "boot/[s]tart-squeezelite"; pkill -x squeezelite; '"$PULSE_KILL" || true
  tablet_ssh "rm -f ~/.termux/boot/start-squeezelite $pa_conf $client_conf"
  if [ "$WANT_PLAYER" = false ] && [ "$WANT_AUDIO" = false ]; then
    print_info "Neither a music player nor network audio: nothing left running for sound"
    return 0
  fi

  [ "$WANT_PLAYER" = true ] && pkgs+=(squeezelite)
  if ! tablet_ssh "for p in ${pkgs[*]}; do command -v \$p >/dev/null || exit 1; done"; then
    print_info "Installing ${pkgs[*]} in Termux…"
    if ! tablet_pkg "${pkgs[@]}"; then
      print_error "Termux couldn't install ${pkgs[*]} — check on the tablet: pkg install ${pkgs[*]}"
      exit 1
    fi
  fi

  if [ -n "$EQ_NAME" ] && ! install_peq; then
    print_warn "No equalizer this time: the sound goes out as it is"
    EQ_NAME=""
  fi

  # Stock default.pa includes default.pa.d/ and only offers the OpenSL ES sink.
  # AAudio is Android's low-latency path (~20 ms of buffer against ~150).
  # Suspend-on-idle has to go: the AAudio sink sometimes deadlocks the whole
  # daemon while suspending after 5 s of silence.
  # no_close_hack: when Android moves the stream (a jack plugged or pulled) the
  # module closes it from its own error callback, which waits for that very
  # callback — the daemon hung and the watchdog cut the music. With it, the
  # stream is stopped and a new one opened (0.2 s, same daemon; 2026-10-21).
  # With an equalizer, 'tablet' is the equalizer's sink (in front of the AAudio
  # one): squeezelite and the PCs' tunnels play to 'tablet' either way.
  tablet_ssh_in "mkdir -p $TERMUX_PREFIX/etc/pulse/default.pa.d && cat > $pa_conf" <<EOF
# Written by android.sh (reinstall) — rewritten at every run.
$(if [ -n "$EQ_NAME" ]; then cat <<EQ
# speakers: $EQ_NAME
load-module module-aaudio-sink sink_name=tablet_out no_close_hack=1
load-module module-ladspa-sink sink_name=tablet sink_master=tablet_out plugin=peq label=peq control=$EQ_CONTROLS
set-default-sink tablet
EQ
else echo "load-module module-aaudio-sink sink_name=tablet no_close_hack=1"; fi)
unload-module module-suspend-on-idle
$([ "$WANT_AUDIO" = true ] && echo "load-module module-native-protocol-tcp port=$PULSE_PORT $TCP_AUTH")
EOF
  if [ "$WANT_AUDIO" = true ]; then
    print_ok "PulseAudio: AAudio sink 'tablet', TCP $PULSE_PORT"
  else
    print_ok "PulseAudio: AAudio sink 'tablet', not open to the network"
  fi
  [ -n "$EQ_NAME" ] && print_ok "Equalizer for $EQ_NAME on 'tablet'"

  # Only the boot script starts the daemon. A client that finds none (pactl,
  # squeezelite) otherwise starts its own, without --exit-idle-time=-1: the
  # daemon that stopped answering on 2026-12-11 was one of those (its
  # arguments: --start --log-target=syslog), and with one in place the
  # watchdog never sees a dead daemon to replace by the right one.
  tablet_ssh_in "mkdir -p $TERMUX_PREFIX/etc/pulse/client.conf.d && cat > $client_conf" <<EOF
# Written by android.sh (reinstall) — rewritten at every run.
# ~/.termux/boot/start-squeezelite starts PulseAudio, with its arguments, and
# replaces it when it stops answering: no client is to start one of its own.
autospawn = no
EOF

  tablet_ssh_in 'mkdir -p ~/.termux/boot && cat > ~/.termux/boot/start-squeezelite && chmod 700 ~/.termux/boot/start-squeezelite' <<EOF
#!$TERMUX_PREFIX/bin/sh
# Written by android.sh (reinstall). Termux:Boot runs this once at boot. The
# wake lock keeps Android from suspending Termux; the loop restarts squeezelite
# if it exits. android.sh reads the squeezelite line back: keep its shape.
# One instance only: the keepalive job can start this at the same moment as
# Termux:Boot. Descriptor 9 holds the lock: no lasting child is to inherit it.
$(one_instance start-squeezelite)
termux-wake-lock 9>&-
pulseaudio --start --exit-idle-time=-1 9>&-

# A PulseAudio that stopped answering takes the player and the network output
# with it: replace it, and squeezelite with it (the loop below restarts it).
# The old one is found by its name in /proc: pkill -x misses a daemon started
# under its full path. One line per outage in the log, written when the new
# daemon answers — or once, when it doesn't: that file is how the hangs are
# counted afterwards.
stuck=
while sleep 30; do
    timeout 10 pactl info >/dev/null 2>&1 && { stuck=; continue; }
    $PULSE_KILL
    sleep 1
    pulseaudio --start --exit-idle-time=-1
    pkill -x squeezelite
    if timeout 10 pactl info >/dev/null 2>&1; then
        echo "\$(date '+%F %T') PulseAudio stopped answering: replaced" >> ~/audio-watchdog.log
        stuck=
    elif [ -z "\$stuck" ]; then
        echo "\$(date '+%F %T') PulseAudio stopped answering and its replacement doesn't answer either: tried again every 30 s" >> ~/audio-watchdog.log
        stuck=1
    fi
done 9>&- &

$(if [ "$WANT_PLAYER" = true ]; then cat <<PLAYER
while true; do
    squeezelite -n "$PLAYER_NAME" -o tablet -s $SERVER -m $PLAYER_MAC 9>&-
    sleep 5 9>&-
done
PLAYER
else echo "# No music player on this tablet: only the watchdog above keeps running.
wait"; fi)
EOF
  print_ok "Boot script ~/.termux/boot/start-squeezelite"

  # [s]: keeps pkill -f from matching the shell that runs this very command —
  # hence two calls, the second one has the script's name on its command line.
  tablet_ssh 'pkill -f "boot/[s]tart-squeezelite"; pkill -x squeezelite; '"$PULSE_KILL"'; sleep 1' || true
  tablet_ssh 'setsid nohup ~/.termux/boot/start-squeezelite >/dev/null 2>&1 &'
  # No client starts a daemon any more: wait for the boot script's (a tablet
  # can take longer than the 6 s this used to sleep).
  sleep 3
  tablet_ssh 'for i in $(seq 30); do timeout 5 pactl info >/dev/null 2>&1 && break; sleep 1; done' || true
  sleep 2
  if ! tablet_ssh 'timeout 10 pactl list short sinks | grep -q "tablet.*aaudio"'; then
    print_error "PulseAudio didn't come up — check on the tablet: pactl list short sinks"
    exit 1
  fi
  if [ -n "$EQ_NAME" ] && ! tablet_ssh 'timeout 10 pactl list short sinks | grep -q "tablet	module-ladspa-sink"'; then
    print_error "The equalizer's sink isn't there — check on the tablet: pactl list short sinks"
    exit 1
  fi
  if [ "$WANT_PLAYER" = true ]; then
    if tablet_ssh 'pgrep -x squeezelite >/dev/null'; then
      print_ok "PulseAudio and squeezelite running — '$PLAYER_NAME' should appear on $SERVER"
    else
      print_error "squeezelite didn't come up — check on the tablet: squeezelite -n test -o tablet -s $SERVER"
      exit 1
    fi
  else
    print_ok "PulseAudio running"
  fi
}

# The server Home Assistant talks to (tablet/main.go). A missing binary, or a
# tablet it can't run on, is no reason to stop: sound doesn't depend on it.
# The camera: LensCast set up through its API, then its stream started the one
# way that gets the camera (tablet/camera.go): restarted with the app on
# screen. tablet-server does that again by itself after each boot.
#   - a fresh LensCast's API is open: settings, then its login switched on;
#   - after that everything takes the login (a session cookie): the API token
#     only reads and starts/stops the stream, and can't choose a lens.
# An empty apiToken in a PUT keeps the stored one; this sends it anyway.
# LensCast's "resume streams at boot" switch exists only on its own screen,
# and doesn't matter: tablet-server restarts the stream after a boot anyway.
apply_camera() {
  [ "$WANT_CAMERA" = true ] || return 0
  local out ha_uri=""
  print_header "Camera"

  if ! tablet_ssh "pm path $LENSCAST_APP >/dev/null 2>&1"; then
    print_warn "LensCast isn't installed — camera left out (it is installed over adb: Wireless debugging on, run this again)"
    WANT_CAMERA=false
    return 0
  fi
  if ! tablet_ssh 'command -v jq >/dev/null' && ! tablet_pkg jq; then
    print_warn "Termux couldn't install jq — camera left out"
    WANT_CAMERA=false
    return 0
  fi
  # Written first: if a step below fails after LensCast took the login, the
  # next run still knows it.
  tablet_ssh_in "mkdir -p \$(dirname $LENSCAST_CREDS) && umask 077 && cat > $LENSCAST_CREDS" <<EOF
LENSCAST_USER='$CAM_USER'
LENSCAST_PASSWORD='$CAM_PASS'
LENSCAST_API_TOKEN='$CAM_TOKEN'
EOF
  [ "$WANT_HA" = true ] && ha_uri="homeassistant://navigate/$HA_PAGE_VALUE"

  # The values go in through stdin (printf %q), not on a command line.
  out="$( { printf 'U=%q P=%q T=%q FRONT=%q PORT=%q RTSP=%q HA_URI=%q\n' \
              "$CAM_USER" "$CAM_PASS" "$CAM_TOKEN" "$([ "$CAM_FACING" = back ] && echo false || echo true)" \
              "$LENSCAST_PORT" "$RTSP_PORT" "$ha_uri"
            cat <<'EOF'
B=http://127.0.0.1:$PORT
X='X-Requested-With: XMLHttpRequest'
J=$TMPDIR/lenscast.cookies
JSON='Content-Type: application/json'
rm -f "$J"
code() { curl -s -m 10 -o /dev/null -w '%{http_code}' -H "$X" "$@"; }
frames() { [ "$(code -H "Authorization: Bearer $T" "$B/snapshot")" = 200 ]; }
login() { jq -nc --arg u "$U" --arg p "$P" '{username:$u,password:$p}' | code -c "$J" -H "$JSON" --data @- "$B/api/auth/login"; }

# On screen first: a stream started there gets the camera.
am start -n com.raulshma.lenscast/.MainActivity >/dev/null 2>&1
for i in $(seq 30); do curl -s -m 2 -o /dev/null "$B/api/auth/status" && break; sleep 1; done
case "$(curl -s -m 5 "$B/api/auth/status")" in
  *'"required":false'*) auth=() ;;
  *'"required":true'*) [ "$(login)" = 200 ] || { echo "ERR login"; exit 0; }; auth=(-b "$J") ;;
  *) echo "ERR down"; exit 0 ;;
esac

settings="$(curl -s -m 10 -H "$X" "${auth[@]}" "$B/api/settings" | jq -c --arg t "$T" --argjson rtsp "$RTSP" '
  .camera.resolution = "HD_720P" | .camera.frameRate = 15
  | .streaming += {rtspEnabled: true, rtspPort: $rtsp, rtspResolution: "720p", onvifEnabled: true,
                   streamAudioEnabled: false, recordingAudioEnabled: false,
                   watchdogEnabled: true, apiTokenEnabled: true, apiToken: $t}')"
[ -n "$settings" ] || { echo "ERR settings-read"; exit 0; }
c="$(printf '%s' "$settings" | code "${auth[@]}" -X PUT -H "$JSON" --data @- "$B/api/settings")"
[ "$c" = 200 ] || { echo "ERR settings $c"; exit 0; }
c="$(jq -nc --arg u "$U" --arg p "$P" '{enabled:true, username:$u, password:$p, viewerEnabled:false, viewerPassword:""}' |
     code "${auth[@]}" -X PUT -H "$JSON" --data @- "$B/api/auth/config")"
[ "$c" = 200 ] || { echo "ERR auth $c"; exit 0; }
echo "OK settings"

# The stream, restarted on screen; then the lens (the login, without the token).
code -X POST -H "Authorization: Bearer $T" "$B/api/stream/stop" >/dev/null
sleep 2
code -X POST -H "Authorization: Bearer $T" "$B/api/stream/start" >/dev/null
for i in $(seq 15); do frames && break; sleep 1; done
rm -f "$J"
if [ "$(login)" = 200 ]; then
  lenses="$(curl -s -m 10 -H "Authorization: Bearer $T" "$B/api/camera/lenses")"
  want="$(jq --argjson f "$FRONT" '[.lenses[] | select(.isFront == $f) | .index][0] // empty' <<<"$lenses")"
  if [ -n "$want" ] && [ "$want" != "$(jq '.selectedIndex' <<<"$lenses")" ]; then
    c="$(code -b "$J" -X POST -H "$JSON" -d "{\"index\":$want}" "$B/api/camera/lens")"
    [ "$c" = 200 ] && echo "OK lens $want" || echo "WARN lens $c"
  fi
  code -b "$J" -X POST "$B/api/auth/logout" >/dev/null
fi
rm -f "$J"

# The screen back, then the proof: frames with LensCast behind.
if [ -n "$HA_URI" ]; then
  am start -a android.intent.action.VIEW -d "$HA_URI" >/dev/null 2>&1
else
  am start -a android.intent.action.MAIN -c android.intent.category.HOME >/dev/null 2>&1
fi
sleep 5
frames && echo "OK frames" || echo "WARN no-frames"
EOF
          } | tablet_ssh_in 'bash -s' 2>&1 )" || true

  case "$out" in
    *"ERR login"*)
      print_warn "LensCast asks for a login this script doesn't know (set by hand?) — camera left out"
      print_info "Put it in $LENSCAST_CREDS on the tablet (LENSCAST_USER / LENSCAST_PASSWORD), or clear LensCast's data, and run this again."
      WANT_CAMERA=false; return 0 ;;
    *"ERR down"*)
      print_warn "LensCast's API doesn't answer on port $LENSCAST_PORT — camera left out"
      WANT_CAMERA=false; return 0 ;;
    *ERR*)
      print_warn "Setting LensCast up failed ($(grep -m1 ERR <<<"$out")) — camera left out"
      WANT_CAMERA=false; return 0 ;;
  esac
  print_ok "LensCast: 720p, 15 fps, RTSP on port $RTSP_PORT, its watchdog on, the $CAM_FACING camera"
  if grep -q "OK frames" <<<"$out"; then
    print_ok "The camera streams, with LensCast behind the screen"
  else
    print_warn "No frame from the camera yet — tablet-server tries again within a few minutes (GET /state: camera)"
  fi
}

apply_server() {
  local bin="$WORK/tablet-server" components="" state
  print_header "Tablet Server"

  if [ "$LOCAL" = true ]; then
    if ! command -v go &>/dev/null || [ ! -f "$SCRIPT_DIR/tablet/go.mod" ]; then
      print_error "--local needs the Go toolchain and a checkout of $REPO (tablet/)."
      exit 1
    fi
    print_info "Building tablet-server from $SCRIPT_DIR/tablet"
    ( cd "$SCRIPT_DIR/tablet" && GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "$bin" . )
  elif ! fetch tablet-server "$bin" 2>/dev/null; then
    print_warn "The $RELEASE_TAG Release of $REPO has no tablet-server — Home Assistant can't reach this tablet yet"
    print_info "Run this again after the next release, or with --local from a checkout."
    return 0
  fi
  if [ "$(tablet_ssh 'uname -m')" != aarch64 ]; then
    print_warn "tablet-server is built for 64-bit ARM tablets only — not installed on this one"
    return 0
  fi
  # termux-battery-status: the command side of the Termux:API app.
  if ! tablet_ssh 'command -v termux-battery-status >/dev/null'; then
    tablet_pkg termux-api || print_warn "Termux couldn't install termux-api — the battery won't be reported"
  fi

  [ "$WANT_HA" = true ] && components+="homeassistant,"
  [ "$WANT_MOONLIGHT" = true ] && components+="moonlight,"
  [ "$WANT_PLAYER" = true ] && components+="squeezelite,"
  [ "$WANT_CAMERA" = true ] && components+="camera,"

  # Termux's pkill -x compares with the command as it was typed: the server is
  # started by its bare name for that. (-f for one started by its full path,
  # as a first version of this script did.)
  tablet_ssh 'pkill -f "bin/[t]ablet-server-run"; pkill -f "bin/[t]ablet-server\$"; pkill -x tablet-server' || true
  tablet_ssh_in 'mkdir -p ~/.local/bin ~/.config/tablet-server ~/.termux/boot && cat > ~/.local/bin/tablet-server.new && chmod 700 ~/.local/bin/tablet-server.new && mv ~/.local/bin/tablet-server.new ~/.local/bin/tablet-server' < "$bin"
  tablet_ssh_in 'cat > ~/.config/tablet-server/server.env && chmod 600 ~/.config/tablet-server/server.env' <<EOF
# Written by android.sh (reinstall) — rewritten at every run, and read back by it.
PORT='$SERVER_PORT'
ALLOWED_IPS='$SERVER_ALLOWED'
TABLET_ID='$TABLET_ID'
TABLET_NAME='$TABLET_NAME'
TABLET_MODEL='$TABLET_MODEL'
COMPONENTS='${components%,}'
HA_PACKAGE='$([ "$WANT_HA" = true ] && echo "$HA_PKG")'
HA_PAGE='$HA_PAGE_VALUE'
MOONLIGHT_UUID='$ML_UUID'
MOONLIGHT_APP_ID='$ML_APPID'
CAMERA_FACING='$CAM_FACING'
ADB_FIXED_PORT='$ADB_FIXED'
EOF
  # The loop lives in a script of its own, started in the background: a boot
  # script that never returned could hold back the ones after it.
  tablet_ssh_in 'cat > ~/.local/bin/tablet-server-run && chmod 700 ~/.local/bin/tablet-server-run' <<EOF
#!$TERMUX_PREFIX/bin/sh
# Written by android.sh (reinstall): tablet-server with its settings, restarted
# if it exits. One instance only (see start-squeezelite): a second one would
# retry the bound port forever and empty the log.
$(one_instance tablet-server-run)
set -a
. ~/.config/tablet-server/server.env
# LensCast's login and token, for the camera (kept apart: they outlive a run).
[ -f $LENSCAST_CREDS ] && . $LENSCAST_CREDS
set +a
PATH="\$HOME/.local/bin:\$PATH"
: > ~/tablet-server.log
while true; do
    tablet-server >> ~/tablet-server.log 2>&1 9>&-
    sleep 5 9>&-
done
EOF
  tablet_ssh_in 'cat > ~/.termux/boot/20-tablet-server && chmod 700 ~/.termux/boot/20-tablet-server' <<EOF
#!$TERMUX_PREFIX/bin/sh
# Written by android.sh (reinstall). Termux:Boot runs this at boot: the server
# Home Assistant talks to (port $SERVER_PORT).
termux-wake-lock
setsid nohup ~/.local/bin/tablet-server-run >/dev/null 2>&1 &
EOF
  tablet_ssh 'setsid nohup ~/.local/bin/tablet-server-run >/dev/null 2>&1 &'
  sleep 3

  state="$(tablet_ssh "curl -s -m 15 http://127.0.0.1:$SERVER_PORT/state" || true)"
  case "$state" in
    *'"display":"unknown"'*)
      print_warn "tablet-server runs, but can't see the screen: Termux lacks two permissions only adb can grant"
      print_info "Run this again with adb connected (Wireless debugging on)." ;;
    *'"display":'*)
      print_ok "tablet-server running on port $SERVER_PORT — $state" ;;
    *)
      print_warn "tablet-server doesn't answer — check on the tablet: cat ~/tablet-server.log" ;;
  esac
}

# Android's low-memory killer can take Termux even as a foreground service: on
# 2026-11-01 the Home Assistant app's WebView reached 1.2 GB and lmkd killed
# down to the foreground app, Termux with sshd, the player and tablet-server.
# Nothing brought them back short of a reboot. A job of Termux:API's scheduler
# outlives the process (the system holds it, and it survives a reboot) and
# restarts what is down, every 15 min at best (Android's minimum).
apply_keepalive() {
  local job_id=7923
  print_header "Tablet Keepalive"

  if ! tablet_ssh 'command -v termux-job-scheduler >/dev/null'; then
    tablet_pkg termux-api || { print_warn "Termux couldn't install termux-api — no keepalive"; return 0; }
  fi
  # Only a part seen down twice, 10 s apart, is restarted: android.sh restarting
  # it at that moment never reads as dead (a second player would join under the
  # same name). One wait for all: after a kill everything is down (2026-11-01:
  # a wait per part made it 30 s).
  # 10-dashboard is the Home Assistant session's: never run from here.
  tablet_ssh_in 'mkdir -p ~/.local/bin && cat > ~/.local/bin/tablet-keepalive && chmod 700 ~/.local/bin/tablet-keepalive' <<EOF
#!$TERMUX_PREFIX/bin/sh
# Written by android.sh (reinstall). Termux:API's job scheduler runs this about
# every 15 min: restarts what the boot scripts started when Android killed it.
# One instance only: Android can start the job twice at boot (2026-12-22).
$(one_instance tablet-keepalive)
down() {
    [ -e ~/.termux/boot/00-sshd ] && ! pgrep -x sshd >/dev/null && echo sshd
    [ -x ~/.termux/boot/start-squeezelite ] && ! pgrep -f 'boot/[s]tart-squeezelite' >/dev/null && echo sound
    [ -x ~/.termux/boot/20-tablet-server ] && ! pgrep -f 'bin/[t]ablet-server-run' >/dev/null && echo tablet-server
}
before="\$(down)"
[ -n "\$before" ] || exit 0
sleep 10 9>&-
for part in \$(down); do
    case " \$(echo \$before) " in *" \$part "*) ;; *) continue ;; esac
    case \$part in
        sshd) sshd 9>&- ;;
        sound) setsid nohup ~/.termux/boot/start-squeezelite >/dev/null 2>&1 9>&- & ;;
        tablet-server) setsid nohup ~/.termux/boot/20-tablet-server >/dev/null 2>&1 9>&- & ;;
    esac
    echo "\$(date '+%F %T') \$part was down: restarted" >> ~/keepalive.log
done
EOF
  # --network none: no network required (the default waits for one). Termux:API
  # then can't print the job (null pointer formatting it): -p lists nothing,
  # yet the job is there. Hence the check in Android's own list, which the DUMP
  # permission granted to Termux at STEP 4 lets it read.
  # The Termux:API app missing makes its commands hang: hence the timeout.
  tablet_ssh "timeout 20 termux-job-scheduler --job-id $job_id --script ~/.local/bin/tablet-keepalive --period-ms 900000 --persisted true --network none --battery-not-low false" >/dev/null 2>&1 || true
  if tablet_ssh "/system/bin/dumpsys jobscheduler 2>/dev/null | grep -qE 'JOB #u0a[0-9]+/$job_id: [0-9a-f]+ com\.termux\.api/'"; then
    print_ok "Keepalive every 15 min (restarts logged in ~/keepalive.log)"
  else
    print_warn "Termux:API didn't take the keepalive job — check with adb: dumpsys jobscheduler | grep /$job_id:"
  fi
}

# One tablet from the menu to the summary. A function only so that the end of
# the script can run it again for the next tablet: its body is the script's
# main flow and stays at the margin (the heredocs in it can't be indented).
# Every `exit` in it still ends the whole run.
setup_one_tablet() {
# No option: ask what to do. An option (--full, --this-pc, …) skips this.
if [ "$MODE_GIVEN" = false ]; then
  PC_ONLY=false; ADD_PC=false; THIS_PC=false; RENAME=false; RENAME_SCOPE=""
  print_header "Android Tablet"
  ask "What do you want to do?"
  echo "  On a tablet"
  echo "    1) Install or reconfigure   Choose what it does — music player, network audio,"
  echo "                                Home Assistant, Moonlight — and set it up."
  echo "    2) Rename its music player  The name the music server shows."
  echo "  On this PC"
  echo "    3) Use a tablet as an audio output   For a tablet that is already set up."
  echo "                                Allows this PC on it if it has to; music keeps playing."
  echo "    4) Rename a tablet's output The name in this PC's sound settings."
  echo "    0) Quit"
  read -rp "Choice [0-4]: " mode_choice || exit 0
  case "$mode_choice" in
    1) ;;
    2) RENAME=true; RENAME_SCOPE=player ;;
    3) THIS_PC=true ;;
    4) RENAME=true; RENAME_SCOPE=local ;;
    0|"") exit 0 ;;
    *) print_error "Invalid choice"; exit 1 ;;
  esac
fi

if [ "$RENAME" = true ]; then
  rename_main
  exit 0
fi

# =============================================================================
# STEP 0 — What to do on the tablet first
# =============================================================================
if [ "$PC_ONLY" = false ] && [ "$ADD_PC" = false ] && [ "$THIS_PC" = false ]; then
  print_header "Before You Start"
  echo "On the tablet (a first install only — skip what is already done):"
  echo ""
  echo "  1. Nothing to install by hand for the basics: this script puts F-Droid,"
  echo "     Termux, Termux:Boot, Termux:API and the KISS launcher on the tablet. If"
  echo "     Termux is already there, it must come from F-Droid, not the Play Store."
  echo "  2. Settings > About tablet: tap 'Build number' 7 times, then in"
  echo "     Developer options turn on USB debugging."
  echo "  3. Debugging over Wi-Fi, one of:"
  echo "       - plug the tablet in over USB, accept the dialog, run: adb tcpip 5555"
  echo "       - Developer options > Wireless debugging on. A PC the tablet has never"
  echo "         seen is paired by this script: it only asks for the code the tablet"
  echo "         shows under 'Pair device with pairing code'."
  echo "  4. Give the tablet a fixed IP in your router (DHCP reservation). Its"
  echo "     Wi-Fi MAC is under Settings > Wi-Fi > your network; this script also"
  echo "     prints it once connected."
  echo "  5. Remove the lock screen (or the player only starts after the first"
  echo "     unlock following a reboot)."
  echo "  6. Only for a tablet that is to show Home Assistant or Moonlight: install"
  echo "     them from the Play Store and sign in — Home Assistant to your server,"
  echo "     Moonlight connected once to your PC (it shows a PIN to enter in"
  echo "     Sunshine). This script doesn't do it: both need your accounts."
  echo ""
  read -rp "Press Enter when the tablet is ready… " _
fi

# =============================================================================
# STEP 1 — Tools on this PC
# =============================================================================
print_header "Checking Tools"

if ! command -v pipewire &>/dev/null || ! command -v pactl &>/dev/null; then
  print_error "pipewire and pactl (pipewire-pulse) are needed on this PC."
  exit 1
fi
# The latency probe generates its silence with ffmpeg and plays it with pw-cat.
if ! command -v ffmpeg &>/dev/null; then
  print_warn "ffmpeg not found"
  install_with_pkg_manager ffmpeg
fi

if [ "$PC_ONLY" = false ]; then
  for tool in curl ssh; do
    if ! command -v "$tool" &>/dev/null; then
      print_error "$tool not found — install it for your distro, then retry."
      exit 1
    fi
  done
  PUBKEY_FILE=""
  for f in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
    [ -f "$f" ] && { PUBKEY_FILE="$f"; break; }
  done
  # --this-pc gets by without one: it then only adds the output on this PC.
  if [ -z "$PUBKEY_FILE" ] && [ "$THIS_PC" = false ]; then
    print_error "No SSH key (~/.ssh/id_ed25519.pub or id_rsa.pub) — run ssh-keygen, then retry."
    exit 1
  fi
fi
print_ok "Tools present"

# =============================================================================
# STEP 2 — Which tablet
# =============================================================================
print_header "Tablet"

# A previous run on this PC left <name>.conf; offer its address back when
# there is exactly one.
PREV_IP=""
shopt -s nullglob
prev_confs=("$SINK_CONFIG_DIR"/*.conf)
shopt -u nullglob
if [ "${#prev_confs[@]}" -eq 1 ]; then
  PREV_IP="$(sed -n 's/.*pulse.server.address = "tcp:\([^:"]*\).*/\1/p' "${prev_confs[0]}")"
fi

TABLET_IP="$(ask_default "Tablet IP address" "$PREV_IP")"
if ! [[ "$TABLET_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  print_error "Not an IPv4 address: '$TABLET_IP'"
  exit 1
fi

# "Use a tablet as an audio output": with SSH access, this PC is added to the
# tablet's allowlist first (--add-pc); without, the tablet isn't touched
# (--pc-only) and this PC has to be allowed there already.
if [ "$THIS_PC" = true ]; then
  if tablet_ssh true &>/dev/null; then
    ADD_PC=true
  else
    PC_ONLY=true
    print_info "No SSH access to this tablet from this PC: only its output is added here."
  fi
fi

WANT_PC_OUTPUT=true   # a full run asks; the PC-side modes are about nothing else
if [ "$PC_ONLY" = false ]; then
  HAVE_SSH=false
  HAVE_ADB=false
  tablet_ssh true &>/dev/null && HAVE_SSH=true
  # --add-pc only needs adb when this PC's key isn't authorized in Termux yet.
  if [ "$ADD_PC" = false ] || [ "$HAVE_SSH" = false ]; then
    if ! command -v adb &>/dev/null; then
      print_warn "adb not found"
      install_with_pkg_manager android-tools
    fi
    connect_adb
  fi

  if [ "$HAVE_ADB" = true ]; then
    print_ok "adb connected"
    # Android uses one random MAC per Wi-Fi network: this is the one the router sees.
    WIFI_MAC="$(adb_sh cmd wifi status 2>/dev/null | grep -io -m1 'MAC: [0-9a-f:]*' | cut -d' ' -f2)"
    [ -n "$WIFI_MAC" ] && print_info "Wi-Fi MAC for the router's DHCP reservation: $WIFI_MAC"
  elif [ "$HAVE_SSH" = true ]; then
    if [ "$ADD_PC" = false ]; then
      print_warn "adb not connected — the Android settings step will be skipped"
      print_info "(adb over Wi-Fi is lost at each tablet reboot: turn on Wireless debugging on the tablet and run this again, or plug USB once and run 'adb tcpip $ADB_PORT')"
    fi
  else
    print_error "Can't reach the tablet over adb ($TABLET_IP:$ADB_PORT) or SSH (port $SSH_PORT)."
    print_info "Enable USB debugging, plug the tablet in, accept the dialog, run 'adb tcpip $ADB_PORT', then retry."
    exit 1
  fi
  [ "$HAVE_SSH" = true ] && print_ok "Termux reachable over SSH — existing install"
  detect_existing

  # ===========================================================================
  # STEP 3 — First install: Termux + Termux:Boot, then sshd (adb only)
  # ===========================================================================
  if [ "$HAVE_SSH" = false ]; then
    print_header "Installing Termux"

    # F-Droid first, then Termux and Termux:Boot as F-Droid installs — both
    # from there: Termux:Boot only works with a Termux signed by the same key,
    # so a Play Store Termux + F-Droid Termux:Boot does not.
    FRESH_BOOT_APP=false
    installed="$(adb_sh pm list packages | tr -d '\r')"
    fdroid_install "$FDROID" || true
    # Lets F-Droid install the updates it finds without a detour through
    # Android's "unknown sources" screen.
    adb_sh "appops set $FDROID REQUEST_INSTALL_PACKAGES allow" || true
    fdroid_install com.termux || true
    if fdroid_install com.termux.boot; then FRESH_BOOT_APP=true; fi

    # adb can't write Termux's private files and can't send it a RUN_COMMAND
    # intent (the shell user lacks the permission), so the first commands go
    # through shared storage and are typed into the Termux window. Everything
    # after that goes over SSH.
    adb_sh 'pm grant com.termux android.permission.READ_EXTERNAL_STORAGE
pm grant com.termux android.permission.WRITE_EXTERNAL_STORAGE' || true

    cat > "$WORK/bootstrap.sh" <<EOF
#!$TERMUX_PREFIX/bin/sh
# Written by android.sh (reinstall): packages, then key-only sshd at boot.
rm -f $BOOTSTRAP_DONE
# The mirror Termux picked may refuse: then its main repository, for this once.
pkg install -y openssh || {
  echo 'deb https://packages.termux.dev/apt/termux-main stable main' > \$TMPDIR/reinstall-main.list
  o="-o Dir::Etc::sourcelist=\$TMPDIR/reinstall-main.list -o Dir::Etc::sourceparts=/dev/null"
  apt-get \$o update && apt-get \$o install -y openssh
} || { echo failed > $BOOTSTRAP_DONE; exit 1; }
mkdir -p ~/.ssh ~/.termux/boot $TERMUX_PREFIX/etc/ssh/sshd_config.d
chmod 700 ~/.ssh
key='$(cat "$PUBKEY_FILE")'
grep -qxF "\$key" ~/.ssh/authorized_keys 2>/dev/null || echo "\$key" >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
echo 'PasswordAuthentication no' > $TERMUX_PREFIX/etc/ssh/sshd_config.d/reinstall.conf
if [ ! -e ~/.termux/boot/00-sshd ]; then
  printf '%s\n' '#!$TERMUX_PREFIX/bin/sh' '# Termux:Boot runs this at boot: key-only SSH on port $SSH_PORT.' sshd > ~/.termux/boot/00-sshd
  chmod 700 ~/.termux/boot/00-sshd
fi
pgrep -x sshd >/dev/null || sshd
echo ok > $BOOTSTRAP_DONE
EOF
    adb_ push "$WORK/bootstrap.sh" "$BOOTSTRAP_SCRIPT" >/dev/null
    adb_sh "rm -f $BOOTSTRAP_DONE"

    # An activity started with the screen off is paused at once: wake first.
    adb_sh 'input keyevent KEYCODE_WAKEUP; am start -n com.termux/.app.TermuxActivity' >/dev/null
    print_info "Termux is opening on the tablet; its first start unpacks its files…"
    sleep 20
    # Ctrl+U clears whatever already sits on the prompt (typed text appends).
    adb_sh "input keycombination 113 49 2>/dev/null; input text 'sh%s$BOOTSTRAP_SCRIPT'; input keyevent 66"
    print_info "Typed the install command into Termux. If nothing runs there, type it yourself:"
    print_info "  sh $BOOTSTRAP_SCRIPT"

    print_info "Waiting for the packages and sshd (up to 10 minutes)…"
    result=""
    for _ in $(seq 120); do
      result="$(adb_sh "cat $BOOTSTRAP_DONE 2>/dev/null" | tr -d '\r')"
      [ -n "$result" ] && break
      sleep 5
    done
    adb_sh "rm -f $BOOTSTRAP_SCRIPT $BOOTSTRAP_DONE"
    if [ "$result" != ok ]; then
      print_error "The Termux side didn't finish (${result:-timed out}) — look at the Termux window."
      exit 1
    fi
    if ! tablet_ssh true; then
      print_error "Packages installed, but SSH on port $SSH_PORT doesn't answer."
      exit 1
    fi
    print_ok "Termux packages installed, SSH up"

    if [ "$FRESH_BOOT_APP" = true ]; then
      # Android never delivers BOOT_COMPLETED to an app that was never opened.
      adb_sh 'am start -n com.termux.boot/.BootActivity' >/dev/null
      print_ok "Opened Termux:Boot once"
    fi
  fi

  # ===========================================================================
  # STEPS 5 and 6 — What the tablet does, its name, who may use it
  # ===========================================================================
  if [ "$ADD_PC" = false ]; then
    choose_setup
  fi

  # ===========================================================================
  # STEP 4 — Android settings (adb only)
  # ===========================================================================
  if [ "$HAVE_ADB" = true ] && [ "$ADD_PC" = false ]; then
    print_header "Android Settings"

    # What tablet-server needs: the app behind termux-battery-status, and the
    # two permissions without which Termux can't tell what is on screen
    # (`dumpsys activity` asks for both).
    installed="$(adb_sh pm list packages | tr -d '\r')"
    fdroid_install com.termux.api || true
    adb_sh 'pm grant com.termux android.permission.DUMP; pm grant com.termux android.permission.PACKAGE_USAGE_STATS'
    print_ok "Termux may read what the tablet shows"

    # Without the exemption Android stops Termux in the background. Termux:API
    # too: never opened, it sits in the NEVER standby bucket, whose jobs (the
    # keepalive's) Android may hold back indefinitely.
    adb_sh 'for p in com.termux com.termux.boot com.termux.api; do dumpsys deviceidle whitelist +$p; done' >/dev/null
    print_ok "Battery optimisation off for Termux, Termux:Boot and Termux:API"

    # adb back after a reboot, so the next run (or a repair) needs no one at the
    # tablet: Wireless debugging, then the fixed port.
    if install_adbwifi; then
      setup_termux_adb || true
    fi

    # "Display over other apps": what lets a boot script start an activity.
    adb_sh 'appops set com.termux SYSTEM_ALERT_WINDOW allow'
    # A tablet that only does this has no use for animations.
    adb_sh 'settings put global window_animation_scale 0
settings put global transition_animation_scale 0
settings put global animator_duration_scale 0
settings put global stay_on_while_plugged_in 7'
    print_ok "Animations off, screen stays on while charging"

    # The launcher: installed and made the home screen on a tablet that doesn't
    # have it. One that has it keeps whatever home screen was chosen since.
    installed="$(adb_sh pm list packages | tr -d '\r')"
    if fdroid_install "$LAUNCHER"; then
      if adb_sh "cmd package set-home-activity $LAUNCHER_HOME" | grep -q Success; then
        print_ok "Home screen: KISS launcher"
      else
        print_warn "Couldn't make KISS the home screen — pick it once when the tablet asks"
      fi
    fi

    # Home Assistant as the tablet's voice assistant (the long press on Home,
    # and what its wake word answers to). The wake word itself is switched on
    # in the app, by hand.
    if [ "$WANT_HA" = true ]; then
      if adb_sh "cmd role add-role-holder android.app.role.ASSISTANT $HA_PKG" &>/dev/null &&
         [ "$(adb_sh cmd role get-role-holders android.app.role.ASSISTANT | tr -d '\r' | tail -n1)" = "$HA_PKG" ]; then
        print_ok "Voice assistant: Home Assistant"
      else
        print_warn "Couldn't make Home Assistant the voice assistant — set it in Settings > Apps > Default apps"
      fi
      # Its app must stay alive in the background, and be allowed to come to
      # the front when it isn't the one showing.
      adb_sh "dumpsys deviceidle whitelist +$HA_PKG; appops set $HA_PKG SYSTEM_ALERT_WINDOW allow" >/dev/null
      print_ok "Home Assistant app: battery optimisation off, may display over other apps"
    fi

    # The camera's app, and what it takes to run unattended: the camera (not
    # the mic: no sound is streamed), its notification (it streams from a
    # foreground service), no battery optimisation.
    if [ "$WANT_CAMERA" = true ]; then
      installed="$(adb_sh pm list packages | tr -d '\r')"
      fdroid_install "$LENSCAST_APP" || true
      adb_sh "pm grant $LENSCAST_APP android.permission.CAMERA
pm grant $LENSCAST_APP android.permission.POST_NOTIFICATIONS 2>/dev/null
dumpsys deviceidle whitelist +$LENSCAST_APP" >/dev/null
      print_ok "LensCast: camera allowed, battery optimisation off"
    fi

    MODEL="$(adb_sh getprop ro.product.model | tr -d '\r')"
    # The tablet lives on its charger.
    if [ -n "$(battery_protection "$MODEL")" ]; then
      adb_sh "$(battery_protection "$MODEL")"
      print_ok "Battery charge protection on"
    else
      print_info "No known charge protection setting for model '$MODEL' — set it by hand in the battery settings if there is one"
    fi
    if [ -n "$(debloat_list "$MODEL")" ]; then
      enabled="$(adb_sh pm list packages -e | tr -d '\r')"
      count=0
      while read -r pkg; do
        grep -qx "package:$pkg" <<<"$enabled" || continue
        adb_sh "pm disable-user --user 0 $pkg" >/dev/null && count=$((count + 1))
      done < <(debloat_list "$MODEL")
      print_ok "Disabled $count unused app(s) for $MODEL (undo: adb shell pm enable <package>)"
    else
      print_info "No app list for model '$MODEL' — nothing disabled"
    fi
    if [ -n "$(sound_effect_apps "$MODEL")" ]; then
      enabled="$(adb_sh pm list packages -e | tr -d '\r')"
      while read -r pkg; do
        grep -qx "package:$pkg" <<<"$enabled" || continue
        adb_sh "pm disable-user --user 0 $pkg" >/dev/null
      done < <(sound_effect_apps "$MODEL")
      print_ok "The maker's sound processing off (undo: adb shell pm enable <package>)"
    fi
  fi

  if [ "$ADD_PC" = true ]; then
    add_allowed_ips
  else
    apply_audio
    apply_camera
    apply_server
    apply_keepalive

    # The tablet as an output of this PC: only with network audio, and asked.
    WANT_PC_OUTPUT=false
    if [ "$WANT_AUDIO" = true ]; then
      echo ""
      ask "Make the tablet an audio output of this PC? [Y/n]"
      read -rp "Choice: " answer || answer=n
      case "${answer,,}" in
        n|no) ;;
        *) WANT_PC_OUTPUT=true ;;
      esac
    fi
    if [ "$WANT_PC_OUTPUT" = false ]; then
      # No network audio any more, or not wanted here: an output left from an
      # earlier run would only show a dead entry.
      for old in "$SINK_CONFIG_DIR"/*.conf; do
        [ -f "$old" ] || continue
        grep -q "pulse.server.address = \"tcp:$TABLET_IP:" "$old" || continue
        systemctl --user disable --now "tablet-sink@$(basename "$old" .conf).service" 2>/dev/null || true
        rm -f "$old"
        print_ok "Removed this tablet's output from this PC"
      done
    fi
  fi
else
  detect_existing
  PLAYER_NAME="$(ask_default "Name for this output" "${EXISTING_NAME:-Tablet}")"
  if ! [[ "$PLAYER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9\ _-]*$ ]]; then
    print_error "Use letters, digits, spaces, - and _ only."
    exit 1
  fi
fi

if [ "$WANT_PC_OUTPUT" = true ]; then
# =============================================================================
# STEP 8 — This PC: the tablet as an audio output
# =============================================================================
print_header "Tablet as an Output of This PC"

SLUG="$(tr '[:upper:] ' '[:lower:]_' <<<"$PLAYER_NAME" | tr -cd 'a-z0-9_')"
mkdir -p "$SINK_CONFIG_DIR" "$SYSTEMD_USER_DIR"

# Two tablets with the same name would share one output: the second would
# silently replace the first.
if [ -f "$SINK_CONFIG_DIR/$SLUG.conf" ] && ! grep -q "pulse.server.address = \"tcp:$TABLET_IP:" "$SINK_CONFIG_DIR/$SLUG.conf"; then
  print_error "'$PLAYER_NAME' is already the output of another tablet on this PC — give this one another name."
  exit 1
fi

# Remove what this PC already has for this tablet — under this name or an older
# one (a renamed tablet would stay listed twice) — keeping the priority audio.sh
# gave it and the latency measured by a previous run.
PRIO_LINE=""
PREV_LATENCY=""
for old in "$SINK_CONFIG_DIR"/*.conf; do
  [ -f "$old" ] || continue
  old_slug="$(basename "$old" .conf)"
  grep -q "pulse.server.address = \"tcp:$TABLET_IP:" "$old" || continue
  [ -n "$PRIO_LINE" ] || PRIO_LINE="$(grep -m1 '^ *priority\.session = ' "$old" || true)"
  [ -n "$PREV_LATENCY" ] || PREV_LATENCY="$(sed -n 's/^ *pulse\.latency = \([0-9]\{1,\}\) *$/\1/p' "$old" | head -n1)"
  systemctl --user disable --now "tablet-sink@$old_slug.service" 2>/dev/null || true
  rm -f "$old"
  print_ok "Removed this tablet's previous output ($old_slug)"
done

LATENCY="${TUNNEL_LATENCY_MS:-${PREV_LATENCY:-$DEFAULT_LATENCY_MS}}"
if ! [[ "$LATENCY" =~ ^[0-9]+$ ]] || [ "$LATENCY" -lt 1 ]; then
  print_error "TUNNEL_LATENCY_MS must be a number of milliseconds: '$LATENCY'"
  exit 1
fi

# A PipeWire client of its own rather than a module of the session's PipeWire:
# nothing to restart (a PipeWire restart drops every Bluetooth device), and the
# output simply isn't there while the tablet is unreachable. No priority.session
# of our own: without one the node ranks under every real device (never picked
# by default), and audio.sh numbers these outputs when it runs.
cat > "$SINK_CONFIG_DIR/$SLUG.conf" <<EOF
# Written by android.sh (reinstall) — run by tablet-sink@$SLUG.service.
context.properties = {
    log.level = 2
}
context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.*       = support/libspa-support
}
context.modules = [
    { name = libpipewire-module-rt
        args = { nice.level = -11 }
        flags = [ ifexists nofail ]
    }
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-adapter }
    { name = libpipewire-module-pulse-tunnel
        args = {
            tunnel.mode = sink
            pulse.server.address = "tcp:$TABLET_IP:$PULSE_PORT"
            pulse.latency = $LATENCY
            reconnect.interval.ms = 5000
            target.object = "tablet"
            audio.rate = 48000
            audio.format = S16LE
            audio.position = [ FL FR ]
            stream.props = {
                node.name = "tablet_$SLUG"
                node.description = "$PLAYER_NAME"
$PRIO_LINE
            }
        }
    }
]
EOF

cat > "$SYSTEMD_USER_DIR/tablet-sink@.service" <<'EOF'
[Unit]
Description=Android tablet %i as an audio output (PulseAudio tunnel)
After=pipewire.service
PartOf=pipewire.service

[Service]
ExecStart=/usr/bin/pipewire -c %h/.config/tablet-sink/%i.conf
Restart=always
RestartSec=5

[Install]
WantedBy=pipewire.service
EOF

systemctl --user daemon-reload
systemctl --user enable "tablet-sink@$SLUG.service" 2>/dev/null && print_ok "Enabled tablet-sink@$SLUG" || true
systemctl --user restart "tablet-sink@$SLUG.service"

wait_for_output() {
  local _
  for _ in $(seq 10); do
    if pactl list short sinks 2>/dev/null | grep -q "tablet_$SLUG"; then return 0; fi
    sleep 1
  done
  return 1
}

found=false
if wait_for_output; then
  found=true
  print_ok "Output '$PLAYER_NAME' is available (pick it in your sound settings)"
else
  print_warn "Output '$PLAYER_NAME' not there yet — it appears once the tablet answers on TCP $PULSE_PORT"
  print_info "Is this PC in the tablet's allowed IPs? Log: journalctl --user -u tablet-sink@$SLUG"
fi

# =============================================================================
# STEP 9 — The shortest delay this PC's link to the tablet holds
# =============================================================================
# The tunnel keeps LATENCY ms of sound in reserve on the tablet. Wi-Fi jitter
# that outlasts it empties the buffer: a crackle, or a cut. The right value
# depends on this PC's and the tablet's reception, and nobody has to listen for
# it: the tunnel logs each time the buffer ran dry ("underflow"), and it does
# so for silence as for sound. Measured on a Lenovo TB128FU over Wi-Fi: every
# ~4 s at 10 ms, far less from 20 up. Below 20 the tablet's own buffer no
# longer shrinks anyway (13-17 ms held, whatever is asked), hence the first
# step. The counts vary a lot from one minute to the next: this picks a value
# that is no worse than a long buffer, not one that is proven clean.
#
# Each value is probed on a second client beside the installed one — its own
# log to read, and the output in use is restarted once, at the end.

# Plays PROBE_SECS of silence through a probe output at $1 ms and echoes how
# many times the link ran dry meanwhile. Fails when the probe never comes up.
probe_latency() {  # $1 = ms
  local conf="$WORK/probe.conf" log="$WORK/probe.log" name="tablet_${SLUG}_probe" pid seen upto _
  sed -e "s/^\\( *pulse\\.latency = \\).*/\\1$1/" \
      -e "s/^\\( *node\\.name = \\).*/\\1\"$name\"/" \
      -e '/priority\.session/d' "$SINK_CONFIG_DIR/$SLUG.conf" > "$conf"
  timeout $((PROBE_SECS + 40)) pipewire -c "$conf" > "$log" 2>&1 &
  pid=$!
  for _ in $(seq 10); do
    pactl list short sinks 2>/dev/null | grep -q "$name" && break
    sleep 1
  done
  if ! pactl list short sinks 2>/dev/null | grep -q "$name"; then
    kill "$pid" 2>/dev/null || true
    return 1
  fi
  sleep 2   # a stream that starts underflows once: not a dropout
  seen="$(wc -l < "$log")"
  # dont-reconnect: with the probe gone, nothing must land on another output.
  ffmpeg -nostdin -loglevel fatal -f lavfi -i "anullsrc=r=48000:cl=stereo:d=$PROBE_SECS" \
      -f s16le - 2>/dev/null |
    timeout $((PROBE_SECS + 10)) pw-cat --playback --raw --format s16 --rate 48000 --channels 2 \
      --target "$name" -P '{ node.dont-reconnect = true }' - &>/dev/null || true
  upto="$(wc -l < "$log")"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  # One line per burst, "underflow (N suppressed)": the suppressed ones count too.
  sed -n "$((seen + 1)),${upto}p" "$log" |
    awk '/underflow/ { n++; if (match($0, /[0-9]+ suppressed/)) n += substr($0, RSTART, RLENGTH) + 0 }
         END { print n + 0 }'
}

print_header "Link Latency"
if [ -n "$TUNNEL_LATENCY_MS" ]; then
  print_info "$LATENCY ms, as asked with TUNNEL_LATENCY_MS — not measured."
elif [ "$found" = false ]; then
  print_warn "No output to measure — latency left at $LATENCY ms. Run this again once the tablet answers."
else
  print_info "Looking for the shortest delay the link from this PC holds."
  print_info "Nothing to hear: silence is played, and the link counts each time it runs dry."
  print_info "Leave the tablet where it normally lives. A minute per value tried, a few at most."
  # The longest buffer first, as the reference: what still runs dry there is
  # not for want of buffer (it happens: 2-3 times a minute were measured at
  # 100 ms as at 20), and a shorter one is only held against what it adds.
  chosen="${LATENCY_STEPS[-1]}"
  if ! base="$(probe_latency "$chosen")"; then
    print_warn "Couldn't measure (the probe output didn't come up) — latency left at $LATENCY ms"
    chosen="$LATENCY"
  else
    if [ "$base" -gt 0 ]; then
      print_info "$chosen ms: ran dry $base time(s) in ${PROBE_SECS} s — whatever the buffer, then"
    else
      print_ok "$chosen ms: no dropout"
    fi
    # Dropouts come in bursts: one or two more in a minute say nothing.
    allowed=$((base + (base > 4 ? base / 2 : 2)))
    for step in "${LATENCY_STEPS[@]}"; do
      [ "$step" -lt "$chosen" ] || break
      drops="$(probe_latency "$step")" || break
      if [ "$drops" -le "$allowed" ]; then
        print_ok "$step ms: $drops dropout(s) in ${PROBE_SECS} s — no worse"
        chosen="$step"
        break
      fi
      print_info "$step ms: ran dry $drops time(s) in ${PROBE_SECS} s — too short"
    done
    if [ "$base" -gt 6 ]; then
      print_warn "The link drops out often whatever the buffer: look at the Wi-Fi between this PC and the tablet"
    fi
  fi
  if [ "$chosen" != "$LATENCY" ]; then
    LATENCY="$chosen"
    sed -i "s/^\\( *pulse\\.latency = \\).*/\\1$LATENCY/" "$SINK_CONFIG_DIR/$SLUG.conf"
    systemctl --user restart "tablet-sink@$SLUG.service"
    wait_for_output || print_warn "The output didn't come back — check: journalctl --user -u tablet-sink@$SLUG"
  fi
  print_ok "Latency of this PC's link: $LATENCY ms"
fi
fi   # WANT_PC_OUTPUT

# =============================================================================
# Done
# =============================================================================
print_header "Setup Complete"
echo -e "${GREEN}${BOLD}All done!${NC}"
echo ""
if [ "$PC_ONLY" = false ] && [ "$ADD_PC" = false ]; then
  does=""
  [ "$WANT_PLAYER" = true ] && does+="music player, "
  [ "$WANT_AUDIO" = true ] && does+="network audio, "
  [ "$WANT_HA" = true ] && does+="Home Assistant, "
  [ "$WANT_MOONLIGHT" = true ] && does+="Moonlight, "
  [ "$WANT_CAMERA" = true ] && does+="camera, "
  echo -e "  Tablet:             ${CYAN}$TABLET_NAME${NC} (${does%, })"
  echo -e "  For Home Assistant: ${CYAN}http://$TABLET_IP:$SERVER_PORT${NC} (/capabilities, /state, POST /display/…)"
  [ "$WANT_HA" = true ] && echo -e "  Its page there:     ${CYAN}$HA_PAGE_VALUE${NC}"
  if [ "$WANT_CAMERA" = true ]; then
    if [ "$CAM_NEW" = true ]; then
      echo -e "  Camera (new login): ${CYAN}rtsp://$CAM_USER:$CAM_PASS@$TABLET_IP:$RTSP_PORT/stream${NC}"
    else
      echo -e "  Camera:             ${CYAN}rtsp://$TABLET_IP:$RTSP_PORT/stream${NC} (login unchanged: $LENSCAST_CREDS on the tablet)"
    fi
  fi
fi
if [ "$WANT_PC_OUTPUT" = true ]; then
  echo -e "  Output on this PC:  ${CYAN}$PLAYER_NAME${NC} (tablet-sink@$SLUG.service, $LATENCY ms)"
  echo -e "  On another PC:      ${CYAN}android.sh --this-pc${NC}"
fi
if [ "$PC_ONLY" = false ]; then
  echo -e "  Tablet shell:       ${CYAN}ssh -p $SSH_PORT $TABLET_IP${NC}"
fi
}

# A tablet at a time, for as long as there is another one to set up. End of
# input quits.
while :; do
  setup_one_tablet
  echo ""
  ask "Set up another tablet? [y/N]"
  read -rp "Choice: " again || break
  case "${again,,}" in
    y|yes) ;;
    *) break ;;
  esac
done
