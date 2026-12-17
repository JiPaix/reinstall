#!/bin/bash
# PreToolUse trigger of this project's skills: `android-tablet`, `screen`, `audio`.
#
# Each skill holds what CLAUDE.md used to say about one part of the repo. A
# skill loaded from its `description:` is best-effort; this makes it certain: a
# shell command or a file access that names that part (`define` below) tells the
# model to load the skill, on every such call until the skill is loaded.
#
# It sends an order to load the skill, not the skill's body: a hook's context is
# capped at 10 000 characters and a body is longer, and a skill loaded through
# the Skill tool is carried across a compaction, which hook text is not.
#
# The order lands WITH the call it rides on: that call still runs. The traps a
# first call could spring are therefore in CLAUDE.md, not in the skills.
#
# What silences it is the skill being loaded, never the order having been sent:
# a model that rightly ignored it for other work must get it again when that
# work comes. The one exception is a skill's `weak` match, a word other work
# uses all day (a bare `adb` for the Android TV, `pactl` on a tablet): that
# match alone sends the order once per context (the `warned` stamp).
#
# "Loaded" is the Skill tool's call having run: PostToolUse writes the `loaded`
# stamp, not PreToolUse, since a call can still be refused or fail. That
# PostToolUse fires for the Skill tool is not documented, though it does.
#
# A context is a session, or a subagent of one: a subagent shares its parent's
# session id while starting from an empty context, so its stamps carry its agent
# id too. A /clear empties a context whose id lives on: `--forget`, run from
# SessionStart, drops that session's stamps. A compaction keeps a loaded skill,
# but only its first 5 000 tokens, and the oldest ones not at all once the
# loaded skills outgrow their shared budget; it loses every hook text.
# `--compacted` drops the `warned` stamps and turns each `loaded`
# stamp into `recheck`: the next match asks, once, to look whether the body is
# still there, down to its `last` bullet.
#
# It never blocks: every failure path exits 0.

input=$(cat)
skills='android-tablet screen audio'
stamps="${XDG_STATE_HOME:-$HOME/.local/state}/reinstall-skill-hook"

# define <skill>: what names it — `strong`, ordered on every match, and `weak`,
# once per context — the words of its order, and how its body's last bullet
# starts (skill-order.test.sh checks it against the skill). Wide on purpose: a false match costs one short message,
# a miss costs a session working on that part without its traps.
define() {
  strong='' weak='' names='' work='' holds='' other='' last=''
  # A directory's name: after `cd` or `-C` it is one, and counts as strong; as
  # a bare word, maybe in quotes, it may be prose, and counts as weak.
  local dir='(cd|-C)[[:space:]]+["'"'"']?([^[:space:]]*/)?' word='(^|[[:space:]/"'"'"'])'
  local end='([[:space:];&|)"'"'"']|$)'
  case $1 in
    android-tablet)
      # 8022 is Termux's SSH port, 7923 tablet-server's, 8554 LensCast's RTSP,
      # 4713 PulseAudio's; LensCast's API is on 8080, too common a port to name,
      # so the addresses of the tablets this PC plays to (their PC-side outputs'
      # files) count too, as whole numbers.
      strong='android\.sh|8022|7923|8554|4713|tablet|lenscast|squeezelite|termux'
      local ip
      while read -r ip; do
        ip=${ip#tcp:}
        strong+="|(^|[^0-9.])${ip//./\\.}($|[^0-9])"
      done < <(grep -hoE 'tcp:[0-9]+(\.[0-9]+){3}' "$HOME"/.config/tablet-sink/*.conf 2>/dev/null | sort -u)
      weak='(^|[^[:alnum:]_])adb($|[^[:alnum:]_])'
      names='android.sh, adb or an Android tablet'
      work='on android.sh, on tablet/ or on a tablet'
      holds="the adb, Termux and SSH channels, tablet-server, the camera, PulseAudio's watchdog"
      other='the Android TV (Input Home: the `screen` skill)'
      last='Bash traps in `android.sh`'
      ;;
    screen)
      strong="screen\\.sh|(^|[^[:alnum:]_.-])screen/|${dir}screen$end"
      strong+='|swapscreen|kscreen|gdctl|sunshine|inputhome|ddcutil|kwinoutputconfig'
      strong+='|tv_input|TvActivity|enabled_accessibility_services'
      # A connector's own files, where a TV's pin is set and can be undone.
      strong+='|/sys/class/drm|debug/dri|edid'
      # Input Home is set up on the Android TV over adb.
      weak="(^|[^[:alnum:]_])adb(\$|[^[:alnum:]_])|${word}screen$end"
      names='screen.sh, screen/, adb or a display tool'
      work="on screen.sh, on screen/ or on this PC's monitor, TV or stream picture"
      holds='the two backends, the pinned TV connectors, HDR and WCG, Sunshine, Input Home on the Android TV, ddcutil'
      other="a tablet's screen"
      last='ddcutil ≥ 3.0.0 probes I2C buses'
      ;;
    audio)
      strong="audio\\.sh|(^|[^[:alnum:]_.-])audio/|${dir}audio$end"
      strong+='|soundbar|audio-watch|audio-eq|mic-wake|bt-autoconnect|wpctl|(^|[^[:alnum:]_-])pw-[a-z]+|wireplumber|pipewire'
      weak="(^|[^[:alnum:]_-])(pactl|bluetoothctl)(\$|[^[:alnum:]_-])|${word}audio$end"
      names='audio.sh, audio/ or a sound tool'
      work="on audio.sh, on audio/ or on this PC's sound"
      holds='the filter graphs, audio-eq, audio-watch, the microphones, restarting PipeWire, bt-autoconnect'
      other="a tablet's own PulseAudio"
      last='`bt-autoconnect` (optional) is a root system unit'
      ;;
    *) return 1 ;;
  esac
}

# A stamp is a file named after the session, after the agent for a subagent,
# and after the skill: an id that is not a plain token names no file.
sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
aid=$(printf '%s' "$input" | jq -r '.agent_id // empty' 2>/dev/null)
[[ $sid =~ ^[A-Za-z0-9_-]+$ ]] || sid=''
[[ -z $aid || $aid =~ ^[A-Za-z0-9_-]+$ ]] || sid=''

if [ "$1" = --forget ]; then
  [ -z "$sid" ] || rm -f "$stamps/$sid".* 2>/dev/null
  exit 0
fi
if [ "$1" = --compacted ]; then
  [ -n "$sid" ] || exit 0
  for f in "$stamps/$sid".*; do
    case $f in
      *.warned) rm -f "$f" 2>/dev/null ;;
      *.loaded) mv -f "$f" "${f%.loaded}.recheck" 2>/dev/null ;;
    esac
  done
  exit 0
fi

# Without a usable id there are no stamps, and the order comes on every match.
context=''
if [ -n "$sid" ]; then
  mkdir -p "$stamps" 2>/dev/null || exit 0
  # Stamps older than 7 days belong to sessions long gone.
  find "$stamps" -maxdepth 1 -type f -mtime +7 -delete 2>/dev/null
  context="$stamps/$sid${aid:+.$aid}"
fi

event=$(printf '%s' "$input" | jq -r '.hook_event_name // "PreToolUse"' 2>/dev/null)
case $(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null) in
  Skill)
    # A plugin's skill is named `plugin:skill`; these have no prefix.
    name=$(printf '%s' "$input" | jq -r '.tool_input.skill // empty' 2>/dev/null)
    define "$name" && [ -n "$context" ] && [ "$event" = PostToolUse ] || exit 0
    { : >"$context.$name.loaded" && rm -f "$context.$name.recheck"; } 2>/dev/null
    exit 0
    ;;
  Bash) subject=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) ;;
  Edit | Write | Read) subject=$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null) ;;
  *) exit 0 ;;
esac
[ "$event" = PreToolUse ] && [ -n "$subject" ] || exit 0

# One message for every skill the call names; what each stamp becomes once the
# message is out is kept for after, so a failed message is tried again.
msg='' after=()
for skill in $skills; do
  define "$skill"
  c=${context:+$context.$skill}
  [ -z "$c" ] || [ ! -e "$c.loaded" ] || continue
  once=''
  if ! printf '%s' "$subject" | grep -qiE "$strong"; then
    [ -n "$weak" ] && printf '%s' "$subject" | grep -qiE "$weak" || continue
    [ -z "$c" ] || [ ! -e "$c.warned" ] || continue
    once=1
  fi
  [ -r "$(dirname "$0")/../skills/$skill/SKILL.md" ] || continue

  if [ -n "$c" ] && [ -e "$c.recheck" ]; then
    one="The context was compacted since this project's \`$skill\` skill was loaded, and a compaction keeps only the start of a long skill, or drops an old one. If its body is not in your context down to the bullet that starts '$last', load it again with the Skill tool before the next step $work."
    after+=("recheck $c")
  else
    one="This call names $names. If the work is $work, load this project's \`$skill\` skill with the Skill tool before the next step, unless its body is already in your context: it holds the design and the traps ($holds). Ignore this for other work, such as $other."
    [ -z "$once" ] || [ -z "$c" ] || after+=("warned $c")
  fi
  msg+="${msg:+$'\n\n'}$one"
done
[ -n "$msg" ] || exit 0

jq -nc --arg m "$msg" \
  '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$m}}' 2>/dev/null \
  || exit 0
for a in "${after[@]}"; do
  c=${a#* }
  case ${a%% *} in
    recheck) mv -f "$c.recheck" "$c.loaded" ;;
    warned) : >"$c.warned" ;;
  esac 2>/dev/null
done

exit 0
