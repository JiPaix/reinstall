#!/bin/bash
# Tests of android-tablet.sh: ./android-tablet.test.sh (exits 1 on a failure).
hook="$(dirname "$0")/android-tablet.sh"
XDG_STATE_HOME=$(mktemp -d) || exit 1
# A tablet this PC plays to, at 10.1.2.39.
HOME=$XDG_STATE_HOME/home
mkdir -p "$HOME/.config/tablet-sink"
echo '  pulse.server.address = "tcp:10.1.2.39:4713"' >"$HOME/.config/tablet-sink/kitchen.conf"
export XDG_STATE_HOME HOME
trap 'rm -rf "$XDG_STATE_HOME"' EXIT
fails=0

# run <session> <agent> <tool> <command, path or skill> [hook argument]
run() {
  local key=file_path
  case $3 in Bash) key='command' ;; Skill) key='skill' ;; esac
  jq -nc --arg s "$1" --arg a "$2" --arg t "$3" --arg k "$key" --arg v "$4" \
    '{session_id:$s, tool_name:$t, tool_input:{($k):$v}} + (if $a == "" then {} else {agent_id:$a} end)' \
    | "$hook" ${5:+"$5"}
}
# check <name> <fires|recheck|silent> <output>
check() {
  local got=silent
  if [ -n "$3" ]; then
    got=fires
    [[ $3 != *compacted* ]] || got=recheck
    printf '%s' "$3" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"
      and (.hookSpecificOutput.additionalContext | contains("android-tablet"))
      and (.hookSpecificOutput.additionalContext | length < 10000)' >/dev/null || got=malformed
  fi
  if [ "$got" = "$2" ]; then echo "ok    $1"; else echo "FAIL  $1: $got, wanted $2"; fails=$((fails + 1)); fi
}
# one <name> <fires|silent> <tool> <command or path>: a fresh session each time
n=0
one() { n=$((n + 1)); check "$1" "$2" "$(run "one$n" '' "$3" "$4")"; }

one 'adb command'            fires  Bash 'timeout 15 adb connect 192.168.1.39:5555'
one 'adb after a separator'  fires  Bash 'cd /tmp && adb devices'
one 'ssh on 8022'            fires  Bash "ssh -n -p 8022 host 'pactl info'"
one 'tablet-server port'     fires  Bash 'curl -s http://host:7923/state'
one 'running android.sh'     fires  Bash './android.sh --full'
one 'grep in android.sh'     fires  Bash 'grep -n PULSE_KILL android.sh'
one 'go test in tablet/'     fires  Bash 'cd tablet && go test .'
one 'tablet-sink unit'       fires  Bash 'systemctl --user status tablet-sink@x'
one 'uppercase'              fires  Bash 'echo TABLET'
one 'edit android.sh'        fires  Edit /home/u/reinstall/android.sh
one 'read tablet/camera.go'  fires  Read /home/u/reinstall/tablet/camera.go
one 'write a tablet skill'   fires  Write /home/u/reinstall/.claude/skills/tablet-latency/SKILL.md
one 'RTSP port'              fires  Bash 'ffprobe rtsp://host:8554/stream'
one 'PulseAudio port'        fires  Bash 'pactl -s tcp:host:4713 info'
one "a tablet's address"     fires  Bash 'curl -s http://10.1.2.39:8080/api/status'
one 'that address, at the end' fires Bash 'ping -c1 10.1.2.39'
one 'a shorter address'      silent Bash 'curl -s http://10.1.2.3:8080/'
one 'a longer address'       silent Bash 'ping -c1 10.1.2.390'
one 'the address inside another' silent Bash 'ping -c1 110.1.2.39'
one 'dots are dots'          silent Bash 'echo 10x1y2z39'
one 'git status'             silent Bash 'git status --short'
one 'audio.sh'               silent Bash './audio.sh --local'
one 'adb inside a word'      silent Bash 'echo roadblock; ls badbox'
one 'edit audio code'        silent Edit /home/u/reinstall/audio/setup/pactl.go
one 'another tool'           silent Grep 'adb'
one 'empty command'          silent Bash ''

tablet='ssh -n -p 8022 host true'
check 'a tablet match'                fires  "$(run s1 '' Bash "$tablet")"
check 'again, the skill not loaded'   fires  "$(run s1 '' Bash "$tablet")"
check 'a bare adb, first time'        fires  "$(run s1 '' Bash 'adb devices')"
check 'a bare adb, second time'       silent "$(run s1 '' Bash 'adb devices')"
check 'a tablet match after that'     fires  "$(run s1 '' Edit /x/android.sh)"
check 'another skill loaded'          silent "$(run s1 '' Skill review-loop)"
check 'still ordered'                 fires  "$(run s1 '' Bash "$tablet")"
check 'the skill being loaded'        silent "$(run s1 '' Skill android-tablet)"
check 'a tablet match, skill loaded'  silent "$(run s1 '' Bash "$tablet")"
check 'a first bare adb, skill loaded' silent "$(run s4 '' Skill android-tablet)$(run s4 '' Bash 'adb devices')"
check 'a subagent starts unloaded'    fires  "$(run s1 a1 Bash "$tablet")"
check 'the subagent loads it'         silent "$(run s1 a1 Skill android-tablet)$(run s1 a1 Bash "$tablet")"
check 'another session'               fires  "$(run s2 '' Read /x/android.sh)"
check 'no match spends nothing'       silent "$(run s3 '' Bash 'ls')"
check 'then a bare adb fires'         fires  "$(run s3 '' Bash 'adb devices')"
run s2 '' Bash '' --compacted
check 'a compaction, skill never loaded' fires "$(run s2 '' Bash "$tablet")"
run s4 '' Bash '' --compacted
check 'a compaction, skill loaded'    recheck "$(run s4 '' Bash "$tablet")"
check 'asked once'                    silent "$(run s4 '' Bash "$tablet")"
run s1 '' Bash '' --compacted
check 'it reaches the subagents'      recheck "$(run s1 a1 Bash "$tablet")"
check 'loading again settles it'      silent "$(run s1 '' Skill android-tablet)$(run s1 '' Bash "$tablet")"
run s1 '' Bash '' --forget
check 'after --forget'                fires  "$(run s1 '' Bash "$tablet")"
check '--forget drops the bare-adb stamp' fires "$(run s1 '' Bash 'adb devices')"
check '--forget drops the subagent stamps too' fires "$(run s1 a1 Bash "$tablet")"
check '--forget leaves other sessions' silent "$(run s4 '' Bash "$tablet")"
check 'an id that names no file: every match' fires "$(run '../x' '' Bash 'adb devices')"
check 'the same id again'             fires  "$(run '../x' '' Bash 'adb devices')"
check 'loading under such an id'      silent "$(run '../x' '' Skill android-tablet)"
check 'no session id'                 fires  "$(printf '{"tool_name":"Bash","tool_input":{"command":"adb devices"}}' | "$hook")"
check 'input that is not JSON'        silent "$(printf 'not json' | "$hook")"
stray=0
for f in "$XDG_STATE_HOME/reinstall-skill-hook"/*; do
  [[ ${f##*/} =~ ^(one[0-9]+|s[1234])(\.a1)?\.(loaded|warned)$ ]] || stray=1
done
if [ "$stray" = 0 ]; then echo 'ok    only plain stamps on disk'; else echo 'FAIL  stray stamp files'; fails=$((fails + 1)); fi

if [ "$fails" = 0 ]; then echo 'all passed'; else echo "$fails failed"; exit 1; fi
