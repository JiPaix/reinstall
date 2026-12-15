#!/bin/bash
# PreToolUse trigger of the `android-tablet` skill.
#
# The skill holds what CLAUDE.md used to say about android.sh and the tablets. A
# skill loaded from its `description:` is best-effort; this makes it certain: a
# shell command or a file access that names android.sh, a tablet's ports, a
# tablet's address or anything "tablet" tells the model to load the skill, on
# every such call until the skill is loaded.
#
# It sends an order to load the skill, not the skill's body: a hook's context is
# capped at 10 000 characters and the body is longer, and a skill loaded through
# the Skill tool is carried across a compaction, which hook text is not.
#
# The order lands WITH the call it rides on: that call still runs. The two traps
# a first call could spring are therefore in CLAUDE.md, not in the skill.
#
# What silences it is the skill being loaded (the Skill tool's own call writes
# the `loaded` stamp), never the order having been sent: a model that rightly
# ignored it for other work must get it again when tablet work comes. The one
# exception is a bare `adb`, which the Android TV's work uses all day: that
# match alone sends the order once per context (the `warned` stamp).
#
# A context is a session, or a subagent of one: a subagent shares its parent's
# session id while starting from an empty context, so its stamps carry its agent
# id too. A /clear empties a context whose id lives on: `--forget`, run from
# SessionStart, drops that session's stamps. A compaction keeps a loaded skill,
# but only its first 5 000 tokens, which this one's body comes close to:
# `--compacted` turns each `loaded` stamp into `recheck`, and the next match
# asks, once, to look whether the body is still whole.
#
# It never blocks: every failure path exits 0.

input=$(cat)
skill=android-tablet
stamps="${XDG_STATE_HOME:-$HOME/.local/state}/reinstall-skill-hook"

# A stamp is a file named after the session, and after the agent for a subagent:
# an id that is not a plain token names no file.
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
  for f in "$stamps/$sid".loaded "$stamps/$sid".*.loaded; do
    [ ! -e "$f" ] || mv -f "$f" "${f%.loaded}.recheck" 2>/dev/null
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

case $(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null) in
  Skill)
    # A plugin's skill is named `plugin:skill`; this one has no prefix.
    [ "$(printf '%s' "$input" | jq -r '.tool_input.skill // empty' 2>/dev/null)" = "$skill" ] || exit 0
    [ -z "$context" ] || { : >"$context.loaded" && rm -f "$context.recheck"; } 2>/dev/null
    exit 0
    ;;
  Bash) subject=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) ;;
  Edit | Write | Read) subject=$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null) ;;
  *) exit 0 ;;
esac
[ -n "$subject" ] || exit 0
[ -z "$context" ] || [ ! -e "$context.loaded" ] || exit 0

# Wide on purpose: a false match costs one short message, a miss costs a session
# working on a tablet without its traps. 8022 is Termux's SSH port, 7923
# tablet-server's, 8554 LensCast's RTSP, 4713 PulseAudio's; LensCast's API is on
# 8080, too common a port to name, so the addresses of the tablets this PC plays
# to (their PC-side outputs' files) count too, as whole numbers.
pattern='android\.sh|8022|7923|8554|4713|tablet|lenscast|squeezelite|termux'
while read -r ip; do
  ip=${ip#tcp:}
  pattern+="|(^|[^0-9.])${ip//./\\.}($|[^0-9])"
done < <(grep -hoE 'tcp:[0-9]+(\.[0-9]+){3}' "$HOME"/.config/tablet-sink/*.conf 2>/dev/null | sort -u)
once=''
if ! printf '%s' "$subject" | grep -qiE "$pattern"; then
  printf '%s' "$subject" | grep -qiE '(^|[^[:alnum:]_])adb($|[^[:alnum:]_])' || exit 0
  [ -z "$context" ] || [ ! -e "$context.warned" ] || exit 0
  once=1
fi

[ -r "$(dirname "$0")/../skills/$skill/SKILL.md" ] || exit 0

if [ -n "$context" ] && [ -e "$context.recheck" ]; then
  msg="The context was compacted since this project's \`$skill\` skill was loaded, and a compaction keeps only the start of a long skill. If its body in your context does not end with the bullet 'Bash traps in \`android.sh\`', load it again with the Skill tool before the next step on android.sh, tablet/ or a tablet."
  jq -nc --arg m "$msg" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$m}}' 2>/dev/null \
    || exit 0
  mv -f "$context.recheck" "$context.loaded" 2>/dev/null
  exit 0
fi

msg="This call names android.sh, adb or an Android tablet. If the work is on android.sh, on tablet/ or on a tablet, load this project's \`$skill\` skill with the Skill tool before the next step, unless its body is already in your context: it holds the design and the traps (the adb, Termux and SSH channels, tablet-server, the camera, PulseAudio's watchdog). Ignore this for other work, such as the Android TV (Input Home)."

# The stamp is written only once the message is out, so a failed message is
# tried again on the next call.
jq -nc --arg m "$msg" \
  '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$m}}' 2>/dev/null \
  || exit 0
[ -z "$once" ] || [ -z "$context" ] || : >"$context.warned" 2>/dev/null

exit 0
