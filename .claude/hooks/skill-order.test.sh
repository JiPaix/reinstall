#!/bin/bash
# Tests of skill-order.sh: ./skill-order.test.sh (exits 1 on a failure).
hook="$(dirname "$0")/skill-order.sh"
XDG_STATE_HOME=$(mktemp -d) || exit 1
# A tablet this PC plays to, at 10.1.2.39.
HOME=$XDG_STATE_HOME/home
mkdir -p "$HOME/.config/tablet-sink"
echo '  pulse.server.address = "tcp:10.1.2.39:4713"' >"$HOME/.config/tablet-sink/kitchen.conf"
export XDG_STATE_HOME HOME
trap 'rm -rf "$XDG_STATE_HOME"' EXIT
fails=0

# run <session> <agent> <tool> <command, path or skill> [hook argument | Post]
# "Post" sends the call as PostToolUse; without it the event is PreToolUse.
run() {
  local key=file_path event=PreToolUse arg=${5:-}
  case $3 in Bash) key='command' ;; Skill) key='skill' ;; esac
  [ "$arg" != Post ] || { event=PostToolUse arg=''; }
  jq -nc --arg s "$1" --arg a "$2" --arg t "$3" --arg k "$key" --arg v "$4" --arg e "$event" \
    '{session_id:$s, hook_event_name:$e, tool_name:$t, tool_input:{($k):$v}} + (if $a == "" then {} else {agent_id:$a} end)' \
    | "$hook" ${arg:+"$arg"}
}
# load <session> <agent> <skill>: the Skill tool's call, before and after it ran.
load() { run "$1" "$2" Skill "$3"; run "$1" "$2" Skill "$3" Post; }
# check <name> <silent | skill[+skill] | recheck:skill> <output>: which skills
# the message orders, in the hook's own order.
check() {
  local got=silent s
  if [ -n "$3" ]; then
    got=''
    for s in android-tablet screen audio; do
      [[ $3 != *"this project's \`$s\` skill"* ]] || got+="${got:++}$s"
    done
    [[ $3 != *compacted* ]] || got="recheck:$got"
    printf '%s' "$3" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"
      and (.hookSpecificOutput.additionalContext | length > 0 and length < 10000)' >/dev/null || got=malformed
  fi
  if [ "$got" = "$2" ]; then echo "ok    $1"; else echo "FAIL  $1: $got, wanted $2"; fails=$((fails + 1)); fi
}
# one <name> <expected> <tool> <command or path>: a fresh session each time
n=0
one() { n=$((n + 1)); check "$1" "$2" "$(run "one$n" '' "$3" "$4")"; }
T=android-tablet

one 'adb command'            $T+screen Bash 'timeout 15 adb connect 192.168.1.39:5555'
one 'adb after a separator'  $T+screen Bash 'cd /tmp && adb devices'
one 'ssh on 8022'            $T     Bash 'ssh -n -p 8022 host true'
one 'pactl on a tablet'      $T+audio Bash "ssh -n -p 8022 host 'pactl info'"
one 'tablet-server port'     $T     Bash 'curl -s http://host:7923/state'
one 'running android.sh'     $T     Bash './android.sh --full'
one 'grep in android.sh'     $T     Bash 'grep -n PULSE_KILL android.sh'
one 'go test in tablet/'     $T     Bash 'cd tablet && go test .'
one 'tablet-sink unit'       $T     Bash 'systemctl --user status tablet-sink@x'
one 'uppercase'              $T     Bash 'echo TABLET'
one 'edit android.sh'        $T     Edit /home/u/reinstall/android.sh
one 'read tablet/camera.go'  $T     Read /home/u/reinstall/tablet/camera.go
one 'write a tablet skill'   $T     Write /home/u/reinstall/.claude/skills/tablet-latency/SKILL.md
one 'RTSP port'              $T     Bash 'ffprobe rtsp://host:8554/stream'
one 'PulseAudio port'        $T+audio Bash 'pactl -s tcp:host:4713 info'
one "a tablet's address"     $T     Bash 'curl -s http://10.1.2.39:8080/api/status'
one 'that address, at the end' $T   Bash 'ping -c1 10.1.2.39'
one 'a shorter address'      silent Bash 'curl -s http://10.1.2.3:8080/'
one 'a longer address'       silent Bash 'ping -c1 10.1.2.390'
one 'the address inside another' silent Bash 'ping -c1 110.1.2.39'
one 'dots are dots'          silent Bash 'echo 10x1y2z39'
one 'git status'             silent Bash 'git status --short'
one 'adb inside a word'      silent Bash 'echo roadblock; ls badbox'
one 'another tool'           silent Grep 'adb'
one 'empty command'          silent Bash ''

one 'running audio.sh'       audio  Bash './audio.sh --local'
one 'edit audio code'        audio  Edit /home/u/reinstall/audio/setup/pactl.go
one 'go test in audio/'      audio  Bash 'cd audio && go test ./setup/'
one 'the wizard'             audio  Bash 'cd /x/audio; go run ./setup -apply'
one 'wpctl'                  audio  Bash 'wpctl status'
one 'a pw- tool'             audio  Bash 'pw-cli info 52'
one 'restarting PipeWire'    audio  Bash 'systemctl --user restart pipewire wireplumber'
one 'audio-watch unit'       audio  Bash 'journalctl --user -u audio-watch -n 20'
one 'pactl on this PC'       audio  Bash 'pactl list short sinks'
one 'bluetoothctl'           audio  Bash 'bluetoothctl devices Connected'
one 'the tablet audio skill is no audio/' $T Read /x/.claude/skills/tablet-audio-health/SKILL.md
one 'audio inside a word'    silent Bash 'ls ~/audiobooks; cd audiolab'
one 'pw- inside a word'      silent Bash 'ls xpw-cli'
one 'pactl inside a word'    silent Bash 'echo impactl'

one 'running screen.sh'      screen Bash './screen.sh --local'
one 'read screen code'       screen Read /home/u/reinstall/screen/setup/kscreen.go
one 'go vet in screen/'      screen Bash 'cd screen && go vet ./setup/'
one 'kscreen-doctor'         screen Bash 'kscreen-doctor -o'
one 'the installed engine'   screen Bash 'grep -n TV_CONNECTORS ~/.local/bin/swapscreen'
one "Sunshine's journal"     screen Bash 'journalctl --user -u sunshine -n 50'
one 'ddcutil'                screen Bash 'ddcutil --verbose --version'
one 'Input Home and adbwifi' $T+screen Bash 'screen/inputhome/build.sh tablet/adbwifi'
one 'the word in a phrase'    screen Bash 'grep -rn "on screen" notes.txt; ls ~/screenshots'
one 'screen inside a word'   $T     Bash 'curl -s http://host:7923/state | grep screen_on'
one 'go -C screen'           screen Bash 'go -C screen test ./setup/'
one 'git log of audio'       audio  Bash 'git log --oneline -- audio'
one 'both directories'       screen+audio Bash 'grep -rn foo screen audio'
one 'a path ending there'    audio  Bash 'ls /home/u/reinstall/audio'
one 'a quoted directory'     audio  Bash 'cd "/home/u/reinstall/audio" && go test ./setup/'
one 'in single quotes'       screen Bash "git -C '/home/u/reinstall/screen' log"
one "a connector's status"   screen Bash 'cat /sys/class/drm/card1-HDMI-A-1/status'
one 'the EDID override'      screen Bash 'sudo cat /sys/kernel/debug/dri/0000:03:00.0/HDMI-A-1/edid_override'
one 'a quoted phrase'        screen+audio Bash 'grep -rn "on screen" notes.txt; echo "no audio here"'
one 'the TV over adb'        $T+screen Bash 'adb -s tv:5555 shell dumpsys tv_input'
one "the TV's accessibility list" screen Bash 'settings get secure enabled_accessibility_services'

tablet='ssh -n -p 8022 host true'
check 'a tablet match'                $T     "$(run s1 '' Bash "$tablet")"
check 'again, the skill not loaded'   $T     "$(run s1 '' Bash "$tablet")"
check 'a bare adb, first time'        $T+screen "$(run s1 '' Bash 'adb devices')"
check 'a bare adb, second time'       silent "$(run s1 '' Bash 'adb devices')"
check 'a tablet match after that'     $T     "$(run s1 '' Edit /x/android.sh)"
check 'another skill loaded'          silent "$(load s1 '' review-loop)"
check 'still ordered'                 $T     "$(run s1 '' Bash "$tablet")"
check 'the skill being loaded'        silent "$(load s1 '' $T)"
check 'a tablet match, skill loaded'  silent "$(run s1 '' Bash "$tablet")"
check 'the other skills are not'      audio  "$(run s1 '' Bash 'wpctl status')"
check 'each skill has its own stamp'  silent "$(load s1 '' audio)$(run s1 '' Bash 'wpctl status')"
check 'a first bare adb, skill loaded' screen "$(load s4 '' $T)$(run s4 '' Bash 'adb devices')"
check 'a subagent starts unloaded'    $T     "$(run s1 a1 Bash "$tablet")"
check 'the subagent loads it'         silent "$(load s1 a1 $T)$(run s1 a1 Bash "$tablet")"
check 'another session'               $T     "$(run s2 '' Read /x/android.sh)"
check 'no match spends nothing'       silent "$(run s3 '' Bash 'ls')"
check 'then a bare adb fires'         $T+screen "$(run s3 '' Bash 'adb devices')"
check 'a weak match per skill'        audio  "$(run s3 '' Bash 'pactl info')"
check 'that one, second time'         silent "$(run s3 '' Bash 'pactl info')"
check 'the bare word, once too'       silent "$(run s3 '' Bash 'git log --oneline -- audio')"
check 'its directory, every time'     audio  "$(run s3 '' Bash 'cd audio && go vet ./setup/')$(run s3 '' Bash 'git -C audio status')"

# A Skill call that never ran (refused, failed): no PostToolUse.
check 'a call that was refused'       silent "$(run s5 '' Skill $T)"
check 'is ordered once more'          $T     "$(run s5 '' Bash "$tablet")"
check 'and again, until it is loaded' $T     "$(run s5 '' Bash "$tablet")"
check 'a refused call, then a bare adb' $T+screen "$(run s6 '' Skill $T)$(run s6 '' Bash 'adb devices')"
check 'PostToolUse of another tool'   silent "$(run s7 '' Bash "$tablet" Post)"

run s2 '' Bash '' --compacted
check 'a compaction, skill never loaded' $T  "$(run s2 '' Bash "$tablet")"
run s3 '' Bash '' --compacted
check 'a compaction forgets the bare-adb order' $T+screen "$(run s3 '' Bash 'adb devices')"
check 'and the pactl one'             audio  "$(run s3 '' Bash 'pactl info')"
run s4 '' Bash '' --compacted
check 'a compaction, skill loaded'    recheck:$T "$(run s4 '' Bash "$tablet")"
check 'asked once'                    silent "$(run s4 '' Bash "$tablet")"
run s1 '' Bash '' --compacted
check 'it reaches the subagents'      recheck:$T "$(run s1 a1 Bash "$tablet")"
check 'a short skill is asked about too' recheck:audio "$(run s1 '' Bash 'wpctl status')"
check 'loading again settles it'      silent "$(load s1 '' $T)$(run s1 '' Bash "$tablet")"
run s1 '' Bash '' --compacted
check 'a refused reload leaves the question' recheck:$T "$(run s1 '' Skill $T)$(run s1 '' Bash "$tablet")"
check 'which is asked once'           silent "$(run s1 '' Bash "$tablet")"
run s1 '' Bash '' --forget
check 'after --forget'                $T     "$(run s1 '' Bash "$tablet")"
check '--forget drops the bare-adb stamp' $T+screen "$(run s1 '' Bash 'adb devices')"
check '--forget drops the subagent stamps too' $T "$(run s1 a1 Bash "$tablet")"
check '--forget drops every skill'    audio  "$(run s1 '' Bash 'wpctl status')"
check '--forget leaves other sessions' silent "$(run s4 '' Bash "$tablet")"
check 'an id that names no file: every match' $T+screen "$(run '../x' '' Bash 'adb devices')"
check 'the same id again'             $T+screen "$(run '../x' '' Bash 'adb devices')"
check 'loading under such an id'      silent "$(load '../x' '' $T)"
check 'no session id'                 $T+screen "$(printf '{"tool_name":"Bash","tool_input":{"command":"adb devices"}}' | "$hook")"
check 'input that is not JSON'        silent "$(printf 'not json' | "$hook")"
# Each order names how the skill's last bullet starts: checked against the skill.
for s in android-tablet screen audio; do
  load "last-$s" '' "$s"
  run "last-$s" '' Bash '' --compacted
  cmd='adb devices'; [ "$s" != audio ] || cmd='pactl info'
  out=$(run "last-$s" '' Bash "$cmd" | jq -r '.hookSpecificOutput.additionalContext')
  named=${out#*starts \'}; named=${named%%\', load it again*}
  real=$(grep '^- ' "$(dirname "$hook")/../skills/$s/SKILL.md" | tail -n 1)
  if [ -n "$named" ] && [[ $real == "- $named"* ]]; then echo "ok    the last bullet of $s"
  else echo "FAIL  the last bullet of $s: '$named' against '${real:0:60}'"; fails=$((fails + 1)); fi
done
stray=0
for f in "$XDG_STATE_HOME/reinstall-skill-hook"/*; do
  [[ ${f##*/} =~ ^(one[0-9]+|s[1-7]|last-[a-z-]+)(\.a1)?\.(android-tablet|screen|audio)\.(loaded|warned|recheck)$ ]] || stray=1
done
if [ "$stray" = 0 ]; then echo 'ok    only plain stamps on disk'; else echo 'FAIL  stray stamp files'; fails=$((fails + 1)); fi

if [ "$fails" = 0 ]; then echo 'all passed'; else echo "$fails failed"; exit 1; fi
