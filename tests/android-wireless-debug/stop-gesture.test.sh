#!/usr/bin/env bash
# Tests for the android-wireless-debug stop gesture: the watcher (stop_watch.sh)
# fed by a fake adb that replays getevent captured on a Galaxy S25, and the
# PreToolUse hook (stop_hook.sh) deciding on Bash tool calls.
# No phone needed. Run: bash tests/android-wireless-debug/stop-gesture.test.sh
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPTS=$ROOT/plugins/bashy-plugins/skills/android-wireless-debug/scripts
FIX=$ROOT/tests/fixtures/android-wireless-debug

TMP=$(mktemp -d)
export AWD_STATE_DIR=$TMP/state FAKE_LOG=$TMP/adb.log AWD_ENABLED_FILE=$TMP/enabled/flag
mkdir -p "$TMP/enabled"; : > "$AWD_ENABLED_FILE"   # this machine has used the skill
trap 'bash "$SCRIPTS/stop_watch.sh" stop >/dev/null 2>&1; rm -rf "$TMP"' EXIT

# Fake adb, first on PATH. getevent -pl lists the S25's devices; getevent -lt
# replays $FAKE_EVENTS, then holds the stream open while $FAKE_HOLD is set
# (a live phone) or ends it (a dropped connection).
mkdir -p "$TMP/bin"
cat > "$TMP/bin/adb" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "\$FAKE_LOG"
case "\$*" in
  *pkill*)           ;;
  *"getevent -pl"*)  cat "\${FAKE_PL:-$FIX/getevent-pl.txt}" ;;
  *"getevent -lt"*)  # like the real one: getevent takes a single device
                     for seg in \$(echo "\$*" | sed 's/&/\\n/g' | tr ' ' '_'); do
                       [ "\$(grep -o /dev/input/ <<<"\$seg" | wc -l)" -gt 1 ] && { echo "Usage: getevent ... [device]"; exit 1; }
                     done
                     sleep "\${FAKE_DELAY:-0}"
                     # -tt: a terminal, so lines end in CRLF, as from a real phone
                     [ -n "\${FAKE_EVENTS:-}" ] && cat \$FAKE_EVENTS | sed 's/\$/\r/'
                     : > "\$FAKE_LOG.replayed" 
                     if [ -n "\${FAKE_HOLD:-}" ]; then
                       trap 'kill \$! 2>/dev/null; exit 143' TERM; sleep 600 & wait
                     fi ;;
  *"input tap"*|*" install "*)
                     trap 'kill \$! 2>/dev/null; exit 143' TERM
                     sleep 30 & wait ;;   # a long on-device batch, or an APK upload
  *get-serialno*)    echo 100.1.2.3:54321 ;;
  *"screencap -p"*)  cat "\$FAKE_PNG" ;;
  *"/proc/uptime"*)  echo "\${FAKE_UPTIME:-57650.00} 1000.00" ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/adb"
# mawk (Debian/Ubuntu's default awk) buffers piped input; when installed, make
# it the plain `awk` so the watcher is tested against it.
command -v mawk >/dev/null 2>&1 && ln -s "$(command -v mawk)" "$TMP/bin/awk"
export PATH="$TMP/bin:$PATH"

fails=0
TAP='adb -t 28 shell input tap 1 1'   # a command that acts on the phone
check() {  # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2], got [$3]"; fails=$((fails+1)); fi
}
watch_() { bash "$SCRIPTS/stop_watch.sh" "$@" >/dev/null 2>&1; }
# hook <command>: the hook's decision for a Bash call: allow, or deny:<reason>.
hook() {  # hook <command> [session_id]
  local out
  out=$(jq -n --arg c "$1" --arg s "${2:-s1}" '{session_id:$s,tool_name:"Bash",tool_input:{command:$c}}' | bash "$SCRIPTS/stop_hook.sh")
  [ -z "$out" ] && { echo allow; return; }
  echo "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out"):$(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$out")"
}
decision() { hook "$1" | cut -d: -f1; }
# settle: let the background watcher drain its input before asserting.
settle() { sleep "${1:-0.6}"; }
# until <test...>: wait up to 10 s for a condition, instead of a fixed sleep
# that a cold start can outrun.
until_() { local i; for i in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
start() {  # start <fixture...>: a fresh session on a live phone replaying fixtures
  watch_ stop; rm -rf "$AWD_STATE_DIR"; rm -f "$FAKE_LOG.replayed"
  FAKE_HOLD=1 FAKE_EVENTS="$*" watch_ start 28
  # Replayed, then a beat for the watcher to act on the last line.
  until_ test -e "$FAKE_LOG.replayed"; settle 0.5
}
# cancelled <command>: the decision for <command> right after a fresh cancel.
cancelled() {
  mkdir -p "$AWD_STATE_DIR"
  printf 'reason=volume-sequence\ntime=12:00:00\nepoch=%s\n' "$(date +%s)" > "$AWD_STATE_DIR/cancel"
  local out; out=$(hook "$1"); rm -f "$AWD_STATE_DIR/cancel"
  # A refusal must be the cancel's, not some other.
  case "$out" in deny:CANCELLED*) echo deny ;; deny*) echo "other-deny" ;; *) echo "${out%%:*}" ;; esac
}

# The power button doesn't cancel: locking the phone must not stop Claude.
start "$FIX/power.txt"
check "power press: adb allowed"         allow "$(decision "$TAP")"

start
check "no presses: adb allowed"          allow "$(decision "$TAP")"
# ps truncates args= to $COLUMNS, and the watcher's command line (the long
# plugin cache path) is wider than a hook's narrow COLUMNS.
check "narrow COLUMNS: status watching"   yes  "$(COLUMNS=40 bash "$SCRIPTS/stop_watch.sh" status 2>&1 | grep -q '^watching' && echo yes)"

start "$FIX/volume-sequence.txt"
out=$(hook "$TAP")
check "volume up-down-up-down refuses the next command" deny "${out%%:*}"
check "reason names the volume sequence"  yes  "$(grep -q 'volume' <<<"$out" && echo yes)"
check "reason says nothing stays blocked" yes  "$(grep -q 'not blocked' <<<"$out" && echo yes)"
check "volume cancel: then allowed"       allow "$(decision "$TAP")"

# Variants of the real volume capture.
VOL=$FIX/volume-sequence.txt
awk '{ if (match($0, /[0-9]+\.[0-9]+/)) { t = substr($0, RSTART, RLENGTH); $0 = substr($0, 1, RSTART-1) sprintf("%.6f", 57650 + (t - 57650) * 3) substr($0, RSTART+RLENGTH) } print }' \
  "$VOL" > "$TMP/slow.txt"                                             # spread over ~4.1s
sed -e 's/KEY_VOLUMEUP/KEY_VOLUMEXX/; s/KEY_VOLUMEDOWN/KEY_VOLUMEUP/; s/KEY_VOLUMEXX/KEY_VOLUMEDOWN/' "$VOL" > "$TMP/reversed.txt"  # down-up-down-up
grep -m1 -B0 'KEY_VOLUMEUP .*DOWN' "$VOL" > "$TMP/single.txt"

for f in slow reversed single; do
  start "$TMP/$f.txt"
  check "volume $f: adb allowed"         allow "$(decision "$TAP")"
done
start "$FIX/touch-and-wake.txt"
check "touches and wake taps: adb allowed" allow "$(decision "$TAP")"

# Which commands a cancel is reported on: phone commands only.
start
check "cancel: non-adb commands allowed"   allow "$(cancelled 'git status')"
check "cancel: \$D batches refused"         deny "$(cancelled 'D="adb -t 28"; $D shell input tap 1 1')"
check "cancel: ui_find.sh refused"          deny "$(cancelled 'scripts/ui_find.sh 28 "Settings"')"
check "cancel: adb_connect.sh allowed"     allow "$(cancelled 'bash scripts/adb_connect.sh')"
check "cancel: stop_watch.sh allowed"      allow "$(cancelled 'scripts/stop_watch.sh status')"
check "cancel: connect then adb refused"    deny "$(cancelled 'scripts/adb_connect.sh && adb -t 28 shell input tap 1 1')"
check "cancel: adb disconnect allowed"     allow "$(cancelled 'adb disconnect 100.115.101.104:54321')"
check "cancel: adb devices allowed"        allow "$(cancelled 'adb devices -l')"
check "cancel: disconnect then tap refused" deny "$(cancelled 'adb disconnect x; adb -t 28 shell input tap 1 1')"
for c in './gradlew installDebug' './gradlew connectedDebugAndroidTest' 'scrcpy -s 100.1.2.3:54321' \
         'flutter run -d 100.1.2.3:54321' 'fastboot reboot' 'npx react-native run-android' 'npx expo run:android'; do
  check "cancel: $c refused"               deny "$(cancelled "$c")"
done
check "cancel: gradle build allowed"       allow "$(cancelled './gradlew assembleDebug')"
check "cancel: plugin paths and names fine" allow "$(cancelled 'cat plugins/bashy-plugins/docs/android-wireless-debug.md; git commit -m "android-wireless-debug 1.3.0"')"
mkdir -p "$AWD_STATE_DIR"; printf 'reason=volume-sequence\ntime=x\nepoch=%s\n' "$(date +%s)" > "$AWD_STATE_DIR/cancel"
decision 'git status' >/dev/null
check "a non-phone command keeps the cancel for the next phone one" deny "$(decision "$TAP")"

# A cancel is news only briefly: one from long ago isn't reported.
mkdir -p "$AWD_STATE_DIR"; printf 'reason=volume-sequence\ntime=x\nepoch=%s\n' "$(( $(date +%s) - 3600 ))" > "$AWD_STATE_DIR/cancel"
check "an hour-old cancel: allowed"        allow "$(decision "$TAP")"
check "an hour-old cancel is cleared"      gone "$([ -f "$AWD_STATE_DIR/cancel" ] && echo kept || echo gone)"
# A cancel from an earlier connection is dropped on reconnect, as is 1.2.x's stop.
printf 'reason=volume-sequence\ntime=x\nepoch=%s\n' "$(( $(date +%s) - 3600 ))" > "$AWD_STATE_DIR/cancel"; : > "$AWD_STATE_DIR/stop"
FAKE_HOLD=1 watch_ start 28; settle
check "reconnect drops a stale cancel"     gone "$([ -f "$AWD_STATE_DIR/cancel" ] && echo kept || echo gone)"
check "after reconnect: allowed"          allow "$(decision "$TAP")"
# Claude may reconnect because the cancel killed its command: it must still hear.
printf 'reason=volume-sequence\ntime=x\nepoch=%s\n' "$(date +%s)" > "$AWD_STATE_DIR/cancel"
FAKE_HOLD=1 watch_ start 28; settle
check "reconnect keeps a fresh cancel"      deny "$(decision "$TAP")"
# 1.3.0 has no lasting stop: a leftover 1.2.x stop file changes nothing.
: > "$AWD_STATE_DIR/stop"
check "a leftover stop file has no effect" allow "$(decision "$TAP")"
rm -f "$AWD_STATE_DIR/stop"
# A malformed cancel file neither crashes the hook nor runs anything.
for e in abc 0099 '1+1' 'FRESH[$(touch '"$TMP"'/pwned)]' ''; do
  printf 'reason=volume-sequence\ntime=x\nepoch=%s\n' "$e" > "$AWD_STATE_DIR/cancel"
  check "malformed epoch [$e]: allowed"     allow "$(decision "$TAP" 2>&1)"
done
check "malformed epoch runs nothing"        none "$([ -e "$TMP/pwned" ] && echo ran || echo none)"
printf 'reason=a"b\\c\ntime=1"2\nepoch=%s\n' "$(date +%s)" > "$AWD_STATE_DIR/cancel"
check "odd reason: still valid JSON"        yes  "$(jq -n --arg c "$TAP" '{session_id:"s1",tool_name:"Bash",tool_input:{command:$c}}' | bash "$SCRIPTS/stop_hook.sh" | jq -e . >/dev/null && echo yes)"
check "reconnect removes the old stop file" gone "$([ -f "$AWD_STATE_DIR/stop" ] && echo kept || echo gone)"

# A stop cuts short a batch that is already running.
watch_ stop; rm -rf "$AWD_STATE_DIR"
FAKE_HOLD=1 FAKE_DELAY=1.5 FAKE_EVENTS="$FIX/volume-sequence.txt" watch_ start 28
adb -t 28 shell 'input tap 1 1; sleep 0.5; input tap 2 2' & batch=$!
bash -c 'sleep 5; : adb -t 28 shell input tap 1 1' & bystander=$!   # only mentions adb
settle 2.5
check "stop spares non-adb processes"      alive "$(kill -0 $bystander 2>/dev/null && echo alive || echo dead)"
kill $bystander 2>/dev/null
check "stop kills the running batch"        dead "$(kill -0 $batch 2>/dev/null && echo alive || echo dead)"
check "stop spares the watcher itself"      yes  "$(kill -0 "$(cat "$AWD_STATE_DIR/watcher.pid")" 2>/dev/null && echo yes)"
kill $batch 2>/dev/null

# Commands that name the phone by serial, or by nothing, are cut short too
# (an `adb -s ip:port install` once ran on after a press); another device's are not.
watch_ stop; rm -rf "$AWD_STATE_DIR"
FAKE_HOLD=1 FAKE_DELAY=1.5 FAKE_EVENTS="$FIX/volume-sequence.txt" watch_ start 28
adb -s 100.1.2.3:54321 install -r app.apk & by_serial=$!
adb install -r app.apk & no_selector=$!
adb -s 10.9.9.9:5555 shell input tap 1 1 & other_device=$!
settle 2.5
check "stop kills an install by serial"        dead  "$(kill -0 $by_serial 2>/dev/null && echo alive || echo dead)"
check "stop kills an install with no selector" dead  "$(kill -0 $no_selector 2>/dev/null && echo alive || echo dead)"
check "stop spares another device's command"   alive "$(kill -0 $other_device 2>/dev/null && echo alive || echo dead)"
kill $by_serial $no_selector $other_device 2>/dev/null

# A stop also ends the script that sent the batch, so its later adb lines
# never run.
watch_ stop; rm -rf "$AWD_STATE_DIR"; : > "$FAKE_LOG"
FAKE_HOLD=1 FAKE_DELAY=1.5 FAKE_EVENTS="$FIX/volume-sequence.txt" watch_ start 28
bash -c 'adb -t 28 shell input tap 1 1; adb -t 28 shell input text after-stop' & script=$!
settle 2.5
check "stop ends the rest of the script"    none "$(grep -q 'after-stop' "$FAKE_LOG" && echo ran || echo none)"
kill $script 2>/dev/null

# shot.sh: a phone command, and a small JPEG with the tap scale.
start
check "cancel: shot.sh refused"             deny "$(cancelled 'bash scripts/shot.sh 28 s.jpg')"
python3 - "$TMP/full.png" <<'PY'
import struct, sys, zlib
w, h = 1080, 2340
row = b"\x00" + bytes(range(256)) * 12 + b"\x00" * (w * 3 - 3072)
raw = row * h
def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                              + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
PY
export FAKE_PNG=$TMP/full.png
if command -v magick >/dev/null 2>&1 || command -v convert >/dev/null 2>&1 || command -v ffmpeg >/dev/null 2>&1; then
  out=$(bash "$SCRIPTS/shot.sh" 28 "$TMP/s.jpg")
  check "shot.sh prints the tap scale"        "$TMP/s.jpg scale 2.000 (device = image x scale)" "$out"
  check "shot.sh writes a JPEG"               jpeg "$(head -c3 "$TMP/s.jpg" | od -An -tx1 | tr -d ' \n' | grep -q '^ffd8ff' && echo jpeg)"
fi
out=$(bash "$SCRIPTS/shot.sh" 28 "$TMP/f.png" full)
check "shot.sh full keeps the PNG"          "$TMP/f.png scale 1 (full 1080px PNG)" "$out"
check "shot.sh full is byte-identical"      same "$(cmp -s "$TMP/f.png" "$FAKE_PNG" && echo same)"

# /proc/uptime counts deep sleep and getevent's clock does not, so on a real
# phone uptime runs far ahead of event stamps (S25: 83567 vs ~60499).
# Presses must still count.
FAKE_UPTIME=83567.29 start "$FIX/volume-sequence.txt"
check "uptime ahead of the event clock: volume still cancels" deny "$(decision "$TAP")"

# No watcher: phone commands are refused until Claude reconnects, which
# restarts it, so the gesture always works.
watch_ stop; rm -rf "$AWD_STATE_DIR"
out=$(hook "$TAP")
check "never started: adb refused"         deny "${out%%:*}"
check "never started: told to reconnect itself" yes "$(grep -q 'without asking the user' <<<"$out" && echo yes)"
check "never started: non-adb allowed"    allow "$(decision 'git status')"
check "never started: adb_connect.sh allowed" allow "$(decision 'bash scripts/adb_connect.sh')"
start; watch_ stop
check "after stop_watch.sh stop: adb refused" deny "$(decision "$TAP")"
watch_ stop; rm -rf "$AWD_STATE_DIR"; FAKE_EVENTS= watch_ start 28; settle
check "stream ended: adb refused"          deny "$(decision "$TAP")"
check "stream ended: status not running"    yes  "$(bash "$SCRIPTS/stop_watch.sh" status 2>&1 | grep -q '^not running' && echo yes)"
check "stream ended: no cancel or stop written" none "$(ls "$AWD_STATE_DIR" | grep -E '^(cancel|stop)$' || echo none)"
out=$(hook "$TAP")
check "watcher down: run the connect on its own" yes "$(grep -q 'on its own' <<<"$out" && echo yes)"
check "watcher down: if connecting fails, tell the user" yes "$(grep -q 'stop and tell the user' <<<"$out" && echo yes)"
FAKE_HOLD=1 watch_ start 28; settle
check "reconnect: adb allowed again"      allow "$(decision "$TAP")"

# A phone without volume input devices: no gesture.
watch_ stop; rm -rf "$AWD_STATE_DIR"
grep -v -E 'KEY_POWER|KEY_VOLUME' "$FIX/getevent-pl.txt" > "$TMP/no-buttons.txt"
out=$(FAKE_PL=$TMP/no-buttons.txt FAKE_HOLD=1 bash "$SCRIPTS/stop_watch.sh" start 28 2>&1); settle
check "no buttons: start says unavailable"  yes  "$(grep -qi 'unavailable' <<<"$out" && echo yes)"
check "no buttons: adb allowed"            allow "$(decision "$TAP")"
watch_ stop
check "no buttons, after stop: adb refused" deny "$(decision "$TAP")"

# A stale pid file whose pid now belongs to an unrelated process.
start; watch_ stop; sleep 60 & other=$!; echo $other > "$AWD_STATE_DIR/watcher.pid"
check "reused pid: adb refused"             deny "$(decision "$TAP")"
watch_ stop
check "reused pid: stop spares that process" alive "$(kill -0 $other 2>/dev/null && echo alive || echo dead)"
kill $other 2>/dev/null

# Some touchscreens declare keys (double-tap-to-wake drivers). They must
# never be watched: their stream would carry every touch.
watch_ stop; rm -rf "$AWD_STATE_DIR"; : > "$FAKE_LOG"
sed 's/KEY_WAKEUP/KEY_VOLUMEUP /' "$FIX/getevent-pl.txt" > "$TMP/touch-volume.txt"
FAKE_PL=$TMP/touch-volume.txt FAKE_HOLD=1 watch_ start 28; settle
check "touchscreen with a volume key not watched" none "$(grep 'getevent -lt' "$FAKE_LOG" | grep -oE 'event[78]' | head -1 | grep . || echo none)"
check "volume devices still watched"        yes  "$(grep 'getevent -lt' "$FAKE_LOG" | grep -q 'event0 .*event4\|event4 .*event0' && echo yes)"
check "power-only device not watched"       none "$(grep 'getevent -lt' "$FAKE_LOG" | grep -q 'event3' && echo watched || echo none)"

# One watcher per state dir: stopping one leaves another session's alone.
start; other_state=$TMP/other-state
AWD_STATE_DIR=$other_state FAKE_HOLD=1 watch_ start 28; settle
watch_ stop; settle 0.3
check "stop spares another state dir's watcher" yes "$(AWD_STATE_DIR=$other_state bash "$SCRIPTS/stop_watch.sh" status 2>&1 | grep -q '^watching' && echo yes)"
AWD_STATE_DIR=$other_state watch_ stop

# Session end stops the watcher, but only for the session that connected.
start; hook 'bash scripts/adb_connect.sh' sess-A >/dev/null
end_session() { jq -n --arg s "$1" '{session_id:$s,hook_event_name:"SessionEnd"}' | bash "$SCRIPTS/stop_hook.sh" session-end; settle 0.3; }
end_session sess-B
check "another session ending: still watching" yes "$(bash "$SCRIPTS/stop_watch.sh" status 2>&1 | grep -q '^watching' && echo yes)"
end_session sess-A
check "connecting session ending: watcher stopped" yes "$(bash "$SCRIPTS/stop_watch.sh" status 2>&1 | grep -q '^not running' && echo yes)"

start; kill -9 "$(cat "$AWD_STATE_DIR/watcher.pid")"; settle 0.3   # SIGKILL: no trap runs
check "SIGKILLed watcher: adb refused"      deny "$(decision "$TAP")"
watch_ stop; settle 0.3
check "stop leaves nothing running"         0    "$(pgrep -f "_run $AWD_STATE_DIR |$TMP/bin/adb" | wc -l | tr -d ' ')"

# Opt-in: on a machine that never ran adb_connect.sh, a missing watcher refuses nothing.
rm -rf "$AWD_STATE_DIR" "$TMP/enabled"
check "never connected here: adb allowed"   allow "$(decision "$TAP")"
check "never connected here: flutter allowed" allow "$(decision 'flutter run')"
hook "bash $SCRIPTS/adb_connect.sh" >/dev/null
check "running adb_connect.sh opts in"      yes  "$([ -f "$AWD_ENABLED_FILE" ] && echo yes)"
check "opted in, no watcher: adb refused"   deny "$(decision "$TAP")"

echo; [ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
