---
name: tablet-audio-health
description: Check whether an Android tablet set up by android.sh has had its PulseAudio daemon hang since the fix (idle-suspend disabled + watchdog), and report whether the fix holds over time. Use when the user asks to check the tablet's audio health, the hang fix, the watchdog, or says the tablet stopped playing.
---

# Has the tablet's audio daemon hung again?

## What this is about

On the tablet, squeezelite and the PCs' tunnels all play into PulseAudio's AAudio sink
(`tablet`). On 2026-10-04 that sink deadlocked the whole daemon twice within minutes, both
times while *suspending* after 5 s of silence (its debug log ended on "Sink aaudio idle for
too long, suspending ..."). Symptoms: `pactl` hangs on the tablet, the player goes silent,
a PC's tunnel logs "connection failure: Timeout".

Two things were put in place by `android.sh`:

1. `$PREFIX/etc/pulse/default.pa.d/50-reinstall.pa` unloads `module-suspend-on-idle`, so
   the sink never suspends — this is the actual fix;
2. the boot script `~/.termux/boot/start-squeezelite` has a watchdog: every 30 s, if
   `pactl info` doesn't answer within 10 s, it kills and restarts PulseAudio and squeezelite,
   and appends a line to `~/audio-watchdog.log` — one per outage: `… replaced` once the new
   daemon answers, `… its replacement doesn't answer either` once when it doesn't.

The fix was only observed for a couple of hours. The question to answer: **over days of
normal use, did the daemon hang again?** No hang = fix confirmed. Hangs caught by the
watchdog = the fix is incomplete but the tablet recovers. A hang nobody caught = worst case.

## How to check

The tablet's address is in `~/.config/tablet-sink/*.conf` (`pulse.server.address`); Termux
answers on SSH port 8022 (`ssh -n -p 8022 <ip> '…'`). Everything below is read-only. Put
`timeout` in front of every `pactl`: against a hung daemon it blocks.

1. **Is it answering now?** `timeout 10 pactl info >/dev/null && echo alive`. Then
   `timeout 5 pactl list short sinks` must show `tablet … module-aaudio-sink.c` in state
   `IDLE` or `RUNNING`, never `SUSPENDED`.
2. **Is the fix still in place?** `timeout 5 pactl list short modules | grep -c suspend-on-idle`
   must print `0`, and `cat $PREFIX/etc/pulse/default.pa.d/50-reinstall.pa` must contain
   `unload-module module-suspend-on-idle`. `$PREFIX/etc/pulse/client.conf.d/50-reinstall.conf`
   must say `autospawn = no`.
3. **Did the watchdog fire?** `cat ~/audio-watchdog.log` — one dated line per outage;
   no file = it never fired. A "replaced" line every 30 s is a boot script from before the
   `/proc` lookup (`grep -c /proc ~/.termux/boot/start-squeezelite` prints 0): its
   `pkill -x` missed the daemon, nothing was replaced, and the player was cut each time —
   re-run `android.sh`.
4. **Cross-check with process ages**, which works even without the log:

       uptime
       ps -o etime=,args= -p "$(grep -lx pulseaudio /proc/[0-9]*/comm | cut -d/ -f3)"
       pgrep -af 'boot/[s]tart-squeezelite'      # then ps -o etime= -p <pid> on the oldest

   Run that `pgrep` as an ssh command of its own: on a command line that also contains the
   script's path, it lists the ssh shell itself.

   PulseAudio is started by the boot script, so normally it is as old as the script (give or
   take a second), with the arguments `--start --exit-idle-time=-1`. Arguments `--start
   --log-target=syslog` under a full path = a daemon a client started (autospawn is on
   again: step 2). **PulseAudio clearly younger than the boot script = something restarted
   it**: the watchdog, or a run of `android.sh` (a full run restarts both, so they stay the
   same age; `--rename` restarts only the script, making the script *younger* — harmless).
5. Ask the user whether the tablet went silent or a PC lost the "tablet" output at any point,
   and for how long the tablet has been in normal use since the last restart.

## Reading the result

| Observation | Meaning |
| --- | --- |
| alive, no log, PulseAudio as old as the script, several days of use | fix holds — say so, with the uptime it is based on |
| log lines / PulseAudio younger than the script | the daemon hung and was replaced: fix incomplete. Report dates and frequency |
| `pactl` hangs or is refused right now, a `pulseaudio` process alive | a hang in progress; the watchdog should clear it within ~40 s. If it doesn't, the watchdog isn't running (step 4 shows no script) or predates the `/proc` lookup (step 3) |
| `suspend-on-idle` loaded, or sink `SUSPENDED` | the config was lost or overwritten — re-run `android.sh` |

Less than about two days of real use (music played and stopped many times — each stop used
to be a suspend) is not enough to call it confirmed: say what was seen and for how long.

## If it still hangs

Don't experiment on the live daemon while someone is listening. The fallback is the stock
OpenSL ES sink, which ran for hours before the change without a hang but buffers ~145 ms
instead of ~20: in `android.sh`, squeezelite's `-o tablet` and the tunnel's
`target.object = "tablet"` would point to `OpenSL_ES_sink`, and the `module-aaudio-sink`
line would go. That is a code change to discuss with the user, not something to apply here.
To capture evidence of a new hang first, restart PulseAudio with
`--log-target=file:$HOME/pa-debug.log --log-level=debug` and read the last lines after it
hangs (delete the log afterwards — it grows).

## Baseline (2026-10-04)

Tablet rebooted at 21:44 with the fix in place and the logging watchdog running: player,
PulseAudio (AAudio sink, TCP 4713, no suspend-on-idle) and sshd all came back by
themselves within about a minute. No hang and no watchdog log at that point. Any
`~/audio-watchdog.log`, or a PulseAudio younger than the boot script, dates from after that.

## Checkpoint (2026-10-12)

After 7 days up since that reboot, `~/audio-watchdog.log` didn't exist: no hang caught by
the watchdog over that week. That night `android.sh` then reconfigured the tablet three
times (PulseAudio and the boot script restarted each time) and the tablet was rebooted at
03:15: process ages restart from there, and a tablet without a music player now runs the
same boot script (PulseAudio and the watchdog only).

## Checkpoint (2026-12-15)

From 2026-12-11 20:34 to 12-15 a daemon a client had started stopped answering and the
watchdog of the time, blind to it (`pkill -x`), logged a "replaced" line every 30 s without
replacing anything: `~/audio-watchdog.log` holds ~31 000 such lines up to 2026-12-15
07:05, which count for nothing. Why that daemon stopped answering is not known. Since the
run of v1.24.0 and the reboot of 08:33 that day the `/proc` lookup and `autospawn = no` are
in place; the two lines of 08:32:19 and 08:33:00 are tests (daemon killed, then frozen).
Any line after that is a real outage.
