#!/bin/bash
# =============================================================================
# Zen Browser Session Setup Script (KDE Plasma)
# The PC side of a Zen Browser that Claude drives from the server, through an
# extension: Home Assistant wakes the PC for it, and turns it off afterwards.
# - pc-busy: says whether somebody or something is using the PC, and why.
#   soundbar-status-server (audio.sh) answers it on GET /busy, and Home
#   Assistant asks before it powers the PC off.
# - pc-input.service and pc-gamepad.path: note the first key press, mouse move or
#   gamepad since power-on. pc-busy reads that note.
# - zen-session, a KWin script: keeps the windows the extension opens out of the
#   user's way, and brings one forward when the user is needed.
# - Zen starts with the session, so it is there when the PC was woken for it.
# - Downloads nothing; needs sudo only to install swayidle and jq.
# =============================================================================

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

print_header() { echo -e "\n${BOLD}${BLUE}=== $1 ===${NC}\n"; }
print_ok()     { echo -e "${GREEN}✓${NC} $1"; }
print_info()   { echo -e "${CYAN}→${NC} $1"; }
print_warn()   { echo -e "${YELLOW}!${NC} $1"; }
print_error()  { echo -e "${RED}✗${NC} $1"; }
ask()          { echo -e "${BOLD}$1${NC}"; }

UNIT_DIR="$HOME/.config/systemd/user"
SCRIPTS_DIR="$HOME/.local/bin"
KWIN_SCRIPT=zen-session
KWIN_SCRIPT_DIR="$HOME/.local/share/kwin/scripts/$KWIN_SCRIPT"
AUTOSTART_DIR="$HOME/.config/autostart"
ZEN_DESKTOP=/usr/share/applications/zen.desktop

install_with_pkg_manager() {  # $@ = packages
  local pm_choice
  ask "Which package manager do you use?"
  echo "  1) pacman"
  echo "  2) paru"
  echo "  3) yay"
  read -rp "Choice [1-3]: " pm_choice
  case $pm_choice in
    1) sudo pacman -S --noconfirm "$@" ;;
    2) paru -S --noconfirm "$@" ;;
    3) yay -S --noconfirm "$@" ;;
    *) print_error "Invalid choice"; exit 1 ;;
  esac
}

# =============================================================================
# STEP 1 — Prerequisites
# =============================================================================
print_header "Checking Prerequisites"

if ! busctl --user status org.kde.KWin &>/dev/null; then
  print_error "KWin is not running: this script needs a KDE Plasma session."
  exit 1
fi

missing=()
for cmd in swayidle jq; do
  command -v "$cmd" &>/dev/null || missing+=("$cmd")
done
[ ${#missing[@]} -eq 0 ] || install_with_pkg_manager "${missing[@]}"
print_ok "KWin, swayidle and jq present"

mkdir -p "$UNIT_DIR" "$SCRIPTS_DIR" "$KWIN_SCRIPT_DIR/contents/code" "$AUTOSTART_DIR"

# =============================================================================
# STEP 2 — Keyboard, mouse and gamepad watchers
# =============================================================================
print_header "Keyboard, Mouse and Gamepad Watchers"

cat > "$UNIT_DIR/pc-input.service" <<'EOF'
[Unit]
Description=Note the first key press or mouse move since power-on, for pc-busy
# The note, %t/pc-input, goes away with the runtime directory at power-off. Once
# it is there the service has nothing left to do: it stops, and does not start again.
ConditionPathExists=!%t/pc-input
PartOf=graphical-session.target
After=graphical-session.target

[Service]
# Stopped during a pause, swayidle runs its resume command: the service is then
# "deactivating", and is-active keeps that from passing for a key press.
ExecStart=/usr/bin/swayidle -C /dev/null timeout 1 true resume 'systemctl --user is-active -q pc-input.service && echo "keyboard or mouse" >"%t/pc-input" && systemctl --user stop --no-block pc-input.service'
# Not on-failure: swayidle exits with 0 when KWin goes away.
Restart=always
RestartSec=3

[Install]
WantedBy=graphical-session.target
EOF

# A gamepad is no input for KWin, so swayidle never sees it. It connects because
# somebody switched it on: that is enough, its buttons are not read.
cat > "$UNIT_DIR/pc-gamepad.path" <<'EOF'
[Unit]
Description=Wait for a gamepad, for pc-busy

[Path]
PathExistsGlob=/dev/input/js*

[Install]
WantedBy=default.target
EOF
cat > "$UNIT_DIR/pc-gamepad.service" <<'EOF'
[Unit]
Description=Note that a gamepad was connected since power-on, for pc-busy

[Service]
Type=oneshot
# Without it the path unit would start this again and again while the gamepad is there.
RemainAfterExit=yes
ExecStart=/bin/sh -c '[ -e "%t/pc-input" ] || echo gamepad >"%t/pc-input"'
EOF
systemctl --user daemon-reload
systemctl --user enable pc-input.service pc-gamepad.path
systemctl --user restart pc-input.service pc-gamepad.path
print_ok "Enabled pc-input.service and pc-gamepad.path"

# =============================================================================
# STEP 3 — pc-busy
# =============================================================================
print_header "PC Busy Check"

cat > "$SCRIPTS_DIR/pc-busy" <<'EOF'
#!/bin/bash
# pc-busy — is somebody, or something, using this PC? Prints
#   {"busy":true,"reasons":["claude: /home/me/project","ssh: 192.168.1.9"]}
# What can't be read counts as a reason: the answer decides a power-off.
# Generated by zen.sh; GET /busy of soundbar-status-server runs it.
set -o pipefail
reasons=()

# list <kind> <jq filter> <command…> — one reason per line the filter prints from its JSON.
list() {
  local kind=$1 filter=$2 out line
  shift 2
  if ! out=$(timeout 3 "$@" | jq -r "$filter"); then
    reasons+=("$kind: unreadable")
    return
  fi
  while read -r line; do
    [ -z "$line" ] || reasons+=("$kind: $line")
  done <<<"$out"
}

note="$XDG_RUNTIME_DIR/pc-input"
if [ -e "$note" ]; then
  reasons+=("input: $(<"$note"), first at $(date -r "$note" '+%F %T')")
else
  for unit in pc-input.service pc-gamepad.path; do
    systemctl --user is-active -q "$unit" || reasons+=("input: $unit is not running")
  done
fi

# Every open session, idle ones included; `claude remote-control` only waits for one.
claudes=$(pgrep -u "$UID" -xa claude) || [ $? -eq 1 ] || reasons+=("claude: unreadable")
while read -r pid _ command _; do
  [ -z "$pid" ] || [ "$command" = remote-control ] || reasons+=("claude: $(readlink "/proc/$pid/cwd")")
done <<<"$claudes"

# A session whose connection ended but left a process behind is "closing".
sessions=$(loginctl list-sessions --no-legend) || reasons+=("ssh: unreadable")
while read -r id _; do
  [ -n "$id" ] || continue
  { read -r remote; read -r host; read -r state; } < <(loginctl show-session "$id" -P Remote -P RemoteHost -P State)
  [ "$remote" = no ] || [ "$state" = closing ] || reasons+=("ssh: ${host:-unreadable}")
done <<<"$sessions"

list lock '.data[0][] | select(.[3] | startswith("block"))
  | select(.[0] | split(":") | any(. == "shutdown" or . == "sleep" or . == "idle"))
  | "\(.[1]) (\(.[2]))"' \
  busctl --json=short call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager ListInhibitors

# What keeps the screen or the PC awake in KDE: a video, a call, some games.
list awake '.data[] | "\(.[1]) (\(.[2]))"' \
  busctl --json=short --user get-property org.kde.Solid.PowerManagement.PolicyAgent /org/kde/Solid/PowerManagement/PolicyAgent \
  org.kde.Solid.PowerManagement.PolicyAgent ActiveInhibitions

# The state, and not pactl's "corked": speech-dispatcher always looks like it plays.
# audio-keepalive is the inaudible tone of audio-watch (audio.sh).
list sound '.[].info | select(.props."media.class"? == "Stream/Output/Audio" and .state == "running")
  | .props | select(."application.name" != "audio-keepalive") | ."application.name" // ."node.name"' \
  pw-dump

jq -nc '{busy: ($ARGS.positional != []), reasons: $ARGS.positional}' --args -- "${reasons[@]}"
EOF
chmod +x "$SCRIPTS_DIR/pc-busy"
print_ok "Installed $SCRIPTS_DIR/pc-busy"

# =============================================================================
# STEP 4 — KWin script
# =============================================================================
print_header "KWin Script"

cat > "$KWIN_SCRIPT_DIR/metadata.json" <<EOF
{
  "KPackageStructure": "KWin/Script",
  "KPlugin": {
    "Id": "$KWIN_SCRIPT",
    "Name": "Zen session windows",
    "Description": "Keeps the windows of Zen that Claude drives out of the way until the user is needed"
  },
  "X-Plasma-API": "javascript",
  "X-Plasma-MainScript": "code/main.js"
}
EOF

cat > "$KWIN_SCRIPT_DIR/contents/code/main.js" <<'EOF'
// The windows Zen's extension opens for Claude, told apart by their exact size. One is
// minimized as soon as it appears, and the keyboard goes back to the window that had it.
// The prefix in its title then says where it belongs:
//   zen-reserve      minimized, out of the task bar and of Alt+Tab;
//   zen-session      minimized, in the task bar;
//   zen-interaction  shown on the user's screen, asking for attention, without the keyboard.
// Only a change of prefix acts: the page's title may change, and the user may open a
// session window without it closing again.
// Minimized rather than sent behind: opened while Zen is active, the window is a child of
// Zen's main window, and always sits above it.
const WIDTH = 1280, HEIGHT = 800, CONFIRM_MS = 2000;

// The title reads "<origin> - <prefix> — <page title> — Zen Browser": the first match is
// the prefix, whatever the page is called.
const stateOf = window => window.caption.match(/zen-(?:reserve|session|interaction)/)?.[0] ?? null;
const isSessionSized = window => window.resourceClass === "zen"
  && Math.round(window.clientGeometry.width) === WIDTH && Math.round(window.clientGeometry.height) === HEIGHT;

let active = workspace.activeWindow, previous = null;
workspace.windowActivated.connect(window => {
  if (window && window !== active) {
    previous = active;
    active = window;
  }
});
workspace.windowRemoved.connect(window => {
  if (window === active) {
    active = null;
  }
  if (window === previous) {
    previous = null;
  }
});

function hide(window, hidden) {
  window.skipTaskbar = hidden;
  window.skipSwitcher = hidden;
  window.skipPager = hidden;
}

function minimize(window) {
  const had = workspace.activeWindow === window ? previous : workspace.activeWindow;
  window.minimized = true;
  if (had && !had.minimized && workspace.activeWindow !== had) {
    workspace.activeWindow = had;
  }
}

function moveToUser(window) {
  window.desktops = [workspace.currentDesktop];
  const output = workspace.activeWindow?.output ?? workspace.activeScreen;
  if (window.output === output) {
    return;
  }
  const area = workspace.clientArea(KWin.PlacementArea, output, workspace.currentDesktop);
  const { width, height } = window.frameGeometry;
  window.frameGeometry = {
    x: area.x + Math.round((area.width - width) / 2),
    y: area.y + Math.round((area.height - height) / 2),
    width,
    height,
  };
}

function apply(window, state) {
  if (state === "zen-interaction") {
    hide(window, false);
    moveToUser(window);
    window.minimized = false;
    workspace.raiseWindow(window);
    window.demandsAttention = true;
    return;
  }
  window.demandsAttention = false;
  hide(window, state === "zen-reserve");
  if (!window.minimized) {
    minimize(window);
  }
}

// Applies each new prefix from now on. Returns whether the window ever had one.
function follow(window, state) {
  const onCaption = () => {
    const next = stateOf(window);
    if (next !== null && next !== state) {
      state = next;
      apply(window, state);
    }
  };
  window.captionChanged.connect(onCaption);
  onCaption();
  return () => state !== null;
}

// Already there when the script is loaded again: left where they are until they change.
workspace.windowList().filter(window => isSessionSized(window) && stateOf(window))
  .forEach(window => follow(window, stateOf(window)));

workspace.windowAdded.connect(window => {
  if (!isSessionSized(window)) {
    return;
  }
  minimize(window);
  hide(window, true);
  const confirmed = follow(window, null);

  // No prefix: a window of the user's own that happens to have this size.
  const timer = new QTimer();
  timer.singleShot = true;
  timer.interval = CONFIRM_MS;
  timer.timeout.connect(() => {
    if (!confirmed()) {
      hide(window, false);
      window.minimized = false;
      workspace.activeWindow = window;
    }
  });
  window.closed.connect(() => timer.stop());
  timer.start();
});
EOF

kwriteconfig6 --file kwinrc --group Plugins --key "${KWIN_SCRIPT}Enabled" --type bool true
# A script already loaded is not read again: unloaded first, reconfigure loads the new one.
busctl --user call org.kde.KWin /Scripting org.kde.kwin.Scripting unloadScript s "$KWIN_SCRIPT" >/dev/null
busctl --user call org.kde.KWin /KWin org.kde.KWin reconfigure
print_ok "Installed and enabled the KWin script $KWIN_SCRIPT"

# =============================================================================
# STEP 5 — Zen at login
# =============================================================================
print_header "Zen at Login"

if [ -e "$AUTOSTART_DIR/zen.desktop" ]; then
  print_ok "Zen already starts with the session ($AUTOSTART_DIR/zen.desktop kept)"
elif [ -f "$ZEN_DESKTOP" ]; then
  # A link, so that the command stays the package's own.
  ln -sfn "$ZEN_DESKTOP" "$AUTOSTART_DIR/zen.desktop"
  print_ok "Zen starts with the session"
else
  print_warn "Zen is not installed ($ZEN_DESKTOP not found): install zen-browser-bin, then run this again."
fi

# =============================================================================
# Done
# =============================================================================
print_header "Setup Complete"
echo -e "  Busy now?  ${CYAN}$("$SCRIPTS_DIR/pc-busy")${NC}"
echo -e "  Over HTTP: ${CYAN}GET http://localhost:7921/busy${NC} (soundbar-status-server, installed by audio.sh)"
