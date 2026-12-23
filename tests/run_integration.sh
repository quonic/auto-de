#!/usr/bin/env bash
# Integration tests: run a headless Auto DE session, drive it via `autode ctl`,
# and compare screenshots against golden images in tests/golden/.
#   UPDATE_GOLDEN=1 tests/run_integration.sh   # accept new screenshots
set -euo pipefail
cd "$(dirname "$0")/.."

AUTODE=./build/autode
CLIENT=./build/test_client
GOLDEN=tests/golden
WORK=$(mktemp -d)
export XDG_RUNTIME_DIR=$WORK/run   # isolated: always autode-0, no clash with real sessions
mkdir -m 700 "$XDG_RUNTIME_DIR"
SERVER_PID=

cleanup() {
	[[ -n $SERVER_PID ]] && kill "$SERVER_PID" 2>/dev/null && wait "$SERVER_PID" 2>/dev/null || true
	rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; echo "--- server log" >&2; cat "$WORK/server.log" >&2; exit 1; }
ctl() { "$AUTODE" ctl "$@"; }

# Assert a Python expression over get_state (d = state, win(id) = window dict).
state_is() {
	ctl get_state | python3 -I -c "
import json, sys
d = json.load(sys.stdin)
def win(i): return next(w for w in d['windows'] if w['id'] == i)
sys.exit(0 if ($1) else 1)"
}

# Poll get_state until a jq-free grep matches.
wait_for() {
	local pattern=$1 tries=50
	while (( tries-- > 0 )); do
		ctl get_state 2>/dev/null | grep -q -- "$pattern" && return 0
		sleep 0.1
	done
	fail "timed out waiting for $pattern"
}

# check_golden NAME [screenshot params...]
check_golden() {
	local name=$1 shot=$WORK/$1.png
	ctl --out "$shot" screenshot "${@:2}" >/dev/null || fail "screenshot $name"
	if [[ ${UPDATE_GOLDEN:-} == 1 || ! -f $GOLDEN/$name.png ]]; then
		cp "$shot" "$GOLDEN/$name.png"
		echo "  updated golden $name.png"
	elif ! cmp -s "$shot" "$GOLDEN/$name.png"; then
		cp "$shot" "/tmp/autode-$name.actual.png"
		fail "$name differs from golden (actual: /tmp/autode-$name.actual.png)"
	fi
}

cat > "$WORK/autode.ini" <<INI
[session]
clock = 12:00
[app.1]
name = Test Client
exec = $CLIENT --title "From Menu"
[app.2]
name = Second Item
exec = /bin/true
INI
"$AUTODE" run --size 1024x768 --quiet --config "$WORK/autode.ini" > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q AUTODE_READY "$WORK/server.out" || fail "server did not start"

echo "test: ping"
[[ $(ctl ping) == '"pong"' ]] || fail "ping"

echo "test: empty desktop"
check_golden desktop_empty

echo "test: test client window (wait_for_window, wait_for_idle)"
ctl launch "{\"command\":[\"$CLIENT\"]}" >/dev/null
ctl wait_for_window title="Auto DE Test Client" match=exact timeout_ms=5000 | grep -q '"mapped":true' || fail "wait_for_window"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle"
check_golden test_client_window

echo "test: wait timeouts and wait_for_change"
ctl wait_for_window title=NoSuchWindow timeout_ms=200 >/dev/null 2>&1 && fail "wait_for_window should time out"
ctl wait_for_change timeout_ms=200 >/dev/null 2>&1 && fail "wait_for_change should time out on a static screen"
( sleep 0.2; ctl start_menu open=true >/dev/null ) &
BG=$!
ctl wait_for_change timeout_ms=3000 | grep -q '"changed":true' || fail "wait_for_change"
wait "$BG"
ctl start_menu open=false >/dev/null
ctl wait_for_stable quiet_ms=100 timeout_ms=3000 >/dev/null || fail "wait_for_stable"

echo "test: window screenshot size"
ctl screenshot window_id=1 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'])==(328,267) else 1)" || fail "window screenshot (frame 328x267)"

echo "test: pointer and keyboard input reach the client"
CPID=$(ctl processes | grep -o '"pid":[0-9]*' | head -1 | cut -d: -f2)
ctl mouse_click x=100 y=100 >/dev/null   # content starts at (20,39)
ctl scroll dy=1 >/dev/null
ctl key combo=ctrl+a >/dev/null
ctl type_text text='A!' >/dev/null
sleep 0.3
OUT=$(ctl app_output pid=$CPID stream=stdout)
for expect in 'pointer_enter 80 61' 'button 272 pressed' 'button 272 released' 'axis 0 15' \
		'key 29 pressed' 'modifiers 4 0' 'key 30 pressed' 'key 42 pressed' 'key 2 pressed'; do
	grep -q "$expect" <<< "$OUT" || fail "client did not receive: $expect"
done
state_is "d['keyboard']['window_id'] == 1" || fail "keyboard focus"

echo "test: non-ASCII type_text swaps the keymap"
keymaps() { ctl app_output pid=$CPID stream=stdout | grep -o 'keymap 1 ' | wc -l; }
presses() { ctl app_output pid=$CPID stream=stdout | grep -o 'key [0-9]* pressed' | wc -l; }
K0=$(keymaps)
ctl type_text text='aé€😀b' | grep -q '"typed":5' || fail "type_text non-ASCII count"
sleep 0.3
OUT=$(ctl app_output pid=$CPID stream=stdout)
for expect in 'key 30 pressed keysym 0x61' 'key 89 pressed keysym 0xe9' 'key 95 pressed keysym 0x10020ac' \
		'key 112 pressed keysym 0x101f600' 'key 48 pressed keysym 0x62'; do
	grep -q "$expect" <<< "$OUT" || fail "client did not receive: $expect"
done
[[ $(keymaps) == $((K0 + 1)) ]] || fail "expected one keymap swap"
ctl type_text text='€é' >/dev/null   # same characters, new order: a new map
ctl type_text text='€é' >/dev/null   # same map again: no swap
sleep 0.2
[[ $(keymaps) == $((K0 + 2)) ]] || fail "keymap swapped for an unchanged map"
# 14 different characters: the 14th does not fit and starts a second map.
ctl type_text text='àáâãäåæçèéêëìí' >/dev/null
sleep 0.3
[[ $(keymaps) == $((K0 + 4)) ]] || fail "expected two keymap swaps for 14 characters"
ctl app_output pid=$CPID stream=stdout | grep -q 'key 89 pressed keysym 0xed' || fail "14th character on the first extra key"
N=$(presses)
OUT=$(ctl type_text '{"text":"ab\u0001"}' 2>&1) && fail "control character should be rejected"
grep -q 'control character' <<< "$OUT" || fail "control character error: $OUT"
ctl type_text '{"text":"a\r"}' >/dev/null 2>&1 && fail "carriage return should be rejected"
sleep 0.2
[[ $(presses) == "$N" ]] || fail "a rejected type_text typed keys"

echo "test: second window takes focus, click refocuses first"
ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Second\"]}" >/dev/null
wait_for '"title":"Second"'
sleep 0.2
state_is "win(2)['focused']" || fail "second window not focused"
ctl mouse_click x=30 y=60 >/dev/null   # visible part of window 1's content
state_is "d['keyboard']['window_id'] == 1 and win(1)['focused']" || fail "click did not refocus window 1"
check_golden two_windows_focus

echo "test: shell elements"
STATE=$(ctl get_state)
for id in taskbar.start taskbar.clock taskbar.window.1 taskbar.window.2 window.1.titlebar window.1.close window.2.maximize; do
	grep -q "\"id\":\"$id\"" <<< "$STATE" || fail "missing element $id"
done
grep -q '"clock":"12:00"' <<< "$STATE" || fail "frozen clock"

echo "test: start menu"
ctl mouse_click target=taskbar.start >/dev/null
ctl mouse_move target=startmenu.item.1 >/dev/null
ctl get_state | grep -q '"start_menu_open":true' || fail "start menu did not open"
check_golden start_menu
ctl mouse_click target=startmenu.item.0 >/dev/null
wait_for '"title":"From Menu"'
ctl get_state | grep -q '"start_menu_open":false' || fail "start menu did not close"

echo "test: title bar drag moves the window"
ctl mouse_drag x1=60 y1=28 x2=460 y2=328 >/dev/null
state_is "(win(1)['x'], win(1)['y']) == (416, 316)" || fail "window 1 not at 416,316 after drag"

echo "test: minimize via taskbar, close via title bar"
ctl mouse_click target=taskbar.window.2 >/dev/null   # focus/restore second
ctl mouse_click target=taskbar.window.2 >/dev/null   # focused -> minimize
state_is "win(2)['minimized']" || fail "minimize"
ctl mouse_click target=window.3.close >/dev/null
for _ in $(seq 30); do ctl get_state | grep -q '"title":"From Menu"' || break; sleep 0.1; done
ctl get_state | grep -q '"title":"From Menu"' && fail "close button did not close window 3"
check_golden after_shell_ops

echo "test: clipboard"
ctl clipboard_set text='hello clipboard' >/dev/null
ctl clipboard_get | grep -q '"text":"hello clipboard"' || fail "clipboard round trip"

echo "test: large clipboard is written asynchronously"
# More than the 64 KiB pipe buffer: a blocking write would stall the compositor.
BIG=$(python3 -I -c "print('0123456789' * 10000, end='')")
ctl clipboard_set text="$BIG" >/dev/null
ctl clipboard_get | python3 -I -c "import json,sys; sys.exit(0 if len(json.load(sys.stdin)['text']) == 100000 else 1)" \
	|| fail "large clipboard round trip"
# Poll a client's stdout for a line.
wait_output() {
	local pid=$1 pattern=$2 tries=50
	while (( tries-- > 0 )); do
		ctl app_output pid="$pid" stream=stdout | grep -q -- "$pattern" && return 0
		sleep 0.1
	done
	return 1
}
PPID_READ=$(ctl launch "{\"command\":[\"$CLIENT\",\"--paste\",\"read\",\"--title\",\"PasteRead\",\"--size\",\"120x80\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=PasteRead >/dev/null || fail "paste read window"
wait_output "$PPID_READ" 'paste 100000' || fail "client did not receive all 100000 clipboard bytes"
# xdg_toplevel v5: wm_capabilities comes before the initial configure.
ctl app_output pid="$PPID_READ" stream=stdout | python3 -I -c "
import json, sys
lines = [l for l in json.load(sys.stdin)['stdout'].splitlines() if l.split(' ')[0] in ('wm_capabilities', 'configure')]
sys.exit(0 if lines[0] == 'wm_capabilities [maximize,fullscreen,minimize]' else 1)" || fail "no wm_capabilities before the initial configure"
PPID_STALL=$(ctl launch "{\"command\":[\"$CLIENT\",\"--paste\",\"stall\",\"--title\",\"PasteStall\",\"--size\",\"120x80\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=PasteStall >/dev/null || fail "paste stall window"
wait_output "$PPID_STALL" 'paste_stall' || fail "stalling client did not receive the selection"
timeout 2 "$AUTODE" ctl get_state >/dev/null || fail "get_state blocked by a client that does not read the clipboard pipe"
for t in PasteRead PasteStall; do
	ID=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='$t'][0])")
	ctl close window_id=$ID >/dev/null
done
ctl clipboard_set text='hello clipboard' >/dev/null

echo "test: drag-and-drop between clients (start_drag, icon, actions, finish)"
launch_pid() { ctl launch "$1" | grep -o '"pid":[0-9]*' | cut -d: -f2; }
win_id() { ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='$1'][0])"; }
DSRC=$(launch_pid "{\"command\":[\"$CLIENT\",\"--drag\",\"drag me\",\"--title\",\"DragSrc\",\"--size\",\"160x120\"]}")
ctl wait_for_window title=DragSrc >/dev/null || fail "drag source window"
DDST=$(launch_pid "{\"command\":[\"$CLIENT\",\"--drop\",\"accept\",\"--title\",\"DropDst\",\"--size\",\"160x120\"]}")
ctl wait_for_window title=DropDst >/dev/null || fail "drop target window"
SWIN=$(win_id DragSrc); DWIN=$(win_id DropDst)
ctl move window_id=$SWIN x=500 y=20 >/dev/null   # content 504,43 160x120
ctl move window_id=$DWIN x=700 y=20 >/dev/null   # content 704,43 160x120
ctl wait_for_idle quiet_ms=200 >/dev/null
ctl mouse_down x=540 y=80 >/dev/null
wait_output "$DSRC" drag_start || fail "client did not start its drag"
ctl mouse_move x=545 y=85 >/dev/null
state_is "d['drag'] and d['drag']['source_window_id'] == $SWIN and d['drag']['target_window_id'] == $SWIN" || fail "get_state.drag over the source"
ctl mouse_move x=780 y=100 >/dev/null
wait_output "$DDST" 'drop_enter 76 57 text/plain;charset=utf-8,text/plain,UTF8_STRING actions=3' || fail "target got no enter with the offer"
wait_output "$DSRC" 'drag_target text/plain;charset=utf-8' || fail "source got no target event"
wait_output "$DSRC" 'drag_action 1' || fail "source got no copy action"
ctl mouse_move x=781 y=101 >/dev/null
wait_output "$DDST" 'drop_motion 77 58' || fail "target got no motion"
state_is "d['drag']['target_window_id'] == $DWIN and d['drag']['accepted_mime'] == 'text/plain;charset=utf-8' and d['drag']['action'] == 'copy'" \
	|| fail "get_state.drag over the target"
# The 16x16 icon at offset (-8,-8) from the pointer, above the target window.
ctl --out "$WORK/dnd_icon.png" screenshot '{"region":{"x":761,"y":81,"width":40,"height":40}}' >/dev/null
if [[ ${UPDATE_GOLDEN:-} == 1 || ! -f $GOLDEN/dnd_icon.png ]]; then cp "$WORK/dnd_icon.png" "$GOLDEN/dnd_icon.png"; echo "  updated golden dnd_icon.png"
else cmp -s "$WORK/dnd_icon.png" "$GOLDEN/dnd_icon.png" || { cp "$WORK/dnd_icon.png" /tmp/autode-dnd_icon.actual.png; fail "drag icon differs from golden"; }; fi
ctl mouse_up >/dev/null
wait_output "$DDST" 'drop_data text/plain;charset=utf-8 drag me' || fail "target did not get the dropped data"
wait_output "$DSRC" drag_finished || fail "source did not get dnd_finished"
OUT=$(ctl app_output pid=$DSRC stream=stdout)
for expect in pointer_leave drag_drop_performed 'drag_send text/plain;charset=utf-8'; do
	grep -q "$expect" <<< "$OUT" || fail "drag source did not get: $expect"
done
state_is "d['drag'] is None and d['last_drop'] == {'source': 'wayland', 'source_window_id': $SWIN, 'target_window_id': $DWIN, 'mime': 'text/plain;charset=utf-8', 'action': 'copy', 'result': 'finished'}" \
	|| fail "get_state.last_drop after a finished drop"
# Dropped on the desktop: nobody accepts, the source is cancelled.
ctl mouse_drag x1=540 y1=80 x2=950 y2=450 >/dev/null
wait_output "$DSRC" drag_cancelled || fail "a drop on the desktop must cancel the source"
state_is "d['last_drop']['result'] == 'cancelled' and d['last_drop']['target_window_id'] == 0" || fail "last_drop after a cancelled drag"

echo "test: drag modifiers (shift moves, ctrl copies) and escape"
out_count() { ctl app_output pid="$1" stream=stdout | { grep -o -- "$2" || true; } | wc -l; }
drag_to_target() {
	ctl mouse_down x=540 y=80 >/dev/null
	wait_for '"drag":{'
	ctl mouse_move x=780 y=100 >/dev/null
	for _ in $(seq 50); do state_is "d['drag'] and d['drag']['action'] == '$1'" && break; sleep 0.1; done
	state_is "d['drag']['action'] == '$1'" || fail "drag action is not $1"
}
drag_to_target copy
ctl key_down key=shift >/dev/null
state_is "d['drag']['action'] == 'move'" || fail "shift must change the action to move"
wait_output "$DDST" 'drop_offer_action 2' || fail "target got no move action"
wait_output "$DSRC" 'drag_action 2' || fail "source got no move action"
ctl key_down key=ctrl >/dev/null
state_is "d['drag']['action'] == 'copy'" || fail "ctrl+shift must leave the target's preference"
ctl key_up key=ctrl >/dev/null
ctl mouse_up >/dev/null
ctl key_up key=shift >/dev/null
state_is "d['last_drop']['action'] == 'move' and d['last_drop']['result'] in ('dropped', 'finished')" || fail "last_drop of a shift drop"

CANCELLED=$(out_count "$DSRC" drag_cancelled); LEFT=$(out_count "$DDST" drop_leave); DATA=$(out_count "$DDST" drop_data)
drag_to_target copy
ctl key combo=esc >/dev/null
state_is "d['drag'] is None and d['last_drop']['result'] == 'cancelled'" || fail "escape must cancel the drag"
ctl mouse_move x=785 y=105 | grep -q '"window_id":0' || fail "no window gets the pointer while the button is still down"
ctl mouse_up | grep -q "\"window_id\":$DWIN" || fail "the pointer enters the window after the release"
ctl wait_for_idle quiet_ms=200 >/dev/null
[[ $(out_count "$DSRC" drag_cancelled) == $((CANCELLED + 1)) ]] || fail "escape must cancel the source once"
[[ $(out_count "$DDST" drop_leave) == $((LEFT + 1)) && $(out_count "$DDST" drop_data) == "$DATA" ]] || fail "escape must leave the target without a drop"
[[ $(out_count "$DSRC" 'key 1 ') == 0 && $(out_count "$DDST" 'key 1 ') == 0 ]] || fail "escape during a drag must reach no client"
[[ $(out_count "$DDST" 'button 272') == 0 ]] || fail "the target must not get the release"
ctl mouse_click x=780 y=100 >/dev/null
wait_output "$DDST" 'button 272 pressed' || fail "clicks work again after a cancelled drag"
ctl key combo=esc >/dev/null
wait_output "$DDST" 'key 1 pressed' || fail "escape reaches the app without a drag"

DMOV=$(launch_pid "{\"command\":[\"$CLIENT\",\"--drop\",\"move\",\"--title\",\"DropMove\",\"--size\",\"160x120\"]}")
ctl wait_for_window title=DropMove >/dev/null || fail "move target window"
MWIN=$(win_id DropMove)
ctl move window_id=$MWIN x=700 y=220 >/dev/null   # content 704,243 160x120
ctl wait_for_idle quiet_ms=200 >/dev/null
ctl mouse_drag x1=540 y1=80 x2=780 y2=300 >/dev/null
state_is "d['last_drop']['action'] == 'move'" || fail "the target prefers move"
ctl mouse_drag x1=540 y1=80 x2=780 y2=300 drop_modifiers=ctrl >/dev/null
state_is "d['last_drop']['action'] == 'copy' and not d['keyboard']['modifiers']" || fail "mouse_drag drop_modifiers=ctrl must copy"
OUT=$(ctl mouse_drag x1=540 y1=80 x2=780 y2=300 drop_modifiers=a 2>&1) && fail "drop_modifiers=a must fail"
grep -q 'must be modifier keys' <<< "$OUT" || fail "drop_modifiers error: $OUT"
ctl close window_id=$MWIN >/dev/null

echo "test: drop (automation drag-and-drop)"
ctl drop x=780 y=100 text='automated drop' | python3 -I -c "
import json, sys
r = json.load(sys.stdin)
sys.exit(0 if (r['dropped'], r['finished'], r['window_id'], r['mime'], r['action']) == (True, True, $DWIN, 'text/plain;charset=utf-8', 'copy') else 1)" \
	|| fail "drop text"
wait_output "$DDST" 'drop_data text/plain;charset=utf-8 automated drop' || fail "target did not get the automation drop"
ctl drop '{"x":780,"y":100,"files":["/tmp/a b.txt","/tmp/ü"]}' | grep -q '"mime":"text/uri-list"' || fail "drop files"
# app_output is JSON: the client's escaped \r arrives as \\r, matched by \\\\r.
wait_output "$DDST" 'drop_data text/uri-list file:///tmp/a%20b.txt\\\\r\\\\nfile:///tmp/%C3%BC\\\\r\\\\n' || fail "file drop as text/uri-list"
ctl drop '{"x":780,"y":100,"mime":"application/x-autode-test","data":"raw","action":"move"}' | grep -q '"action":"move"' \
	|| fail "drop with action move (the target takes copy and move)"
ctl drop '{"x":780,"y":100,"mime":"application/x-other","data":"raw","timeout_ms":300}' | grep -q '"dropped":false' \
	|| fail "a mime type the target does not accept must not drop"
ctl drop x=540 y=80 text=x timeout_ms=300 | grep -q '"dropped":false' || fail "drop on a window that does not accept"
OUT=$(ctl drop x=950 y=450 text=x 2>&1) && fail "drop on the desktop should fail"
grep -q 'no window at 950,450' <<< "$OUT" || fail "drop on the desktop error: $OUT"
OUT=$(ctl drop x=780 y=100 2>&1) && fail "drop without data should fail"
grep -q 'one of text, files' <<< "$OUT" || fail "drop without data error: $OUT"
state_is "d['drag'] is None and d['last_drop']['source'] == 'automation' and d['last_drop']['result'] == 'cancelled'" || fail "last_drop after drop"
ctl close window_id=$SWIN >/dev/null
ctl close window_id=$DWIN >/dev/null

echo "test: launch sets GSK_RENDERER=gl, env overrides it"
EPID=$(launch_pid '{"command":["sh","-c","env | grep ^GSK_RENDERER="]}')
wait_output "$EPID" '"GSK_RENDERER=gl\\n"' || fail "launched apps do not get GSK_RENDERER=gl"
EPID=$(launch_pid '{"command":["sh","-c","env | grep ^GSK_RENDERER="],"env":{"GSK_RENDERER":"cairo"}}')
wait_output "$EPID" '"GSK_RENDERER=cairo\\n"' || fail "launch env does not override GSK_RENDERER"

echo "test: dmabuf feedback names another device to Vulkan clients"
if compgen -G '/dev/dri/renderD*' >/dev/null; then
	head -c 4096 /dev/zero > "$WORK/libvulkan_test.so"
	EPID=$(launch_pid "{\"command\":[\"$CLIENT\",\"--feedback\",\"--title\",\"FbGL\",\"--size\",\"120x80\"]}")
	wait_output "$EPID" 'main_device [1-9]' || fail "a client without a Vulkan driver must get the real device"
	ctl wait_for_window title=FbGL >/dev/null || fail "FbGL window"
	ctl close window_id=$(win_id FbGL) >/dev/null
	EPID=$(launch_pid "{\"command\":[\"$CLIENT\",\"--feedback\",\"--map-file\",\"$WORK/libvulkan_test.so\",\"--title\",\"FbVk\",\"--size\",\"120x80\"]}")
	wait_output "$EPID" 'main_device 0\\n' || fail "a client with a Vulkan driver must get another device"
	ctl wait_for_window title=FbVk >/dev/null || fail "FbVk window"
	ctl close window_id=$(win_id FbVk) >/dev/null
else
	echo "  skipped: no /dev/dri/renderD*"
fi

echo "test: wait_for_idle ignores blinking carets, not animations"
ctl launch "{\"command\":[\"$CLIENT\",\"--blink\",\"150\",\"--title\",\"Blink\",\"--size\",\"120x80\"]}" >/dev/null
ctl wait_for_window title=Blink >/dev/null || fail "blink window"
# Default first: its wait window must contain (and ignore) at least one blink.
ctl wait_for_idle quiet_ms=400 timeout_ms=3000 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if r['blinks_ignored'] >= 1 else 1)" \
	|| fail "idle with a blinking caret"
# The client commits on every frame callback, so damage is nearly always pending.
for _ in 1 2 3 4 5; do
	ctl wait_for_idle quiet_ms=400 timeout_ms=300 >/dev/null || fail "idle must not wait for a moment without damage"
done
ctl wait_for_idle quiet_ms=400 strict=true timeout_ms=1000 >/dev/null 2>&1 && fail "strict idle should see the blinking caret"
ctl launch "{\"command\":[\"$CLIENT\",\"--animate\",\"--title\",\"Anim\",\"--size\",\"120x80\"]}" >/dev/null
ctl wait_for_window title=Anim >/dev/null || fail "anim window"
ctl wait_for_idle quiet_ms=400 timeout_ms=1000 >/dev/null 2>&1 && fail "animation must block idle"
for t in Blink Anim; do
	ID=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='$t'][0])")
	ctl close window_id=$ID >/dev/null
done
ctl wait_for_idle quiet_ms=300 timeout_ms=3000 >/dev/null || fail "idle after closing"

echo "test: subsurfaces, viewporter, single-pixel buffers, input regions"
SPID=$(ctl launch "{\"command\":[\"$CLIENT\",\"--subsurface\",\"--title\",\"Subsurfaces\",\"--size\",\"200x150\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Subsurfaces >/dev/null || fail "subsurface window"
ctl wait_for_idle quiet_ms=200 >/dev/null
SWIN=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='Subsurfaces'][0])")
ctl --out "$WORK/sub.png" screenshot window_id=$SWIN >/dev/null
if [[ ${UPDATE_GOLDEN:-} == 1 || ! -f $GOLDEN/subsurfaces.png ]]; then cp "$WORK/sub.png" "$GOLDEN/subsurfaces.png"; echo "  updated golden subsurfaces.png"
else cmp -s "$WORK/sub.png" "$GOLDEN/subsurfaces.png" || { cp "$WORK/sub.png" /tmp/autode-subsurfaces.actual.png; fail "subsurfaces differ from golden"; }; fi
# Subsurface 1 (20,20 60x40) has an empty input region, subsurface 2 (60,40 40x40) takes
# input on its right half only: the pointer goes to the surface below where they refuse it.
read -r SX SY < <(ctl get_state | python3 -I -c "import json,sys; c=[w for w in json.load(sys.stdin)['windows'] if w['title']=='Subsurfaces'][0]['content']; print(c['x'], c['y'])")
ctl mouse_move x=$((SX - 2)) y=$((SY + 30)) >/dev/null   # the frame: no client surface
ctl mouse_move x=$((SX + 30)) y=$((SY + 30)) >/dev/null
wait_output "$SPID" 'pointer_enter 30 30\\n' || fail "input region: empty region must pass the pointer to the parent"
ctl mouse_move x=$((SX + 90)) y=$((SY + 70)) >/dev/null
wait_output "$SPID" 'pointer_enter 30 30 sub2' || fail "input region: subsurface 2 right half"
ctl mouse_move x=$((SX + 65)) y=$((SY + 70)) >/dev/null
wait_output "$SPID" 'pointer_enter 65 70\\n' || fail "input region: subsurface 2 left half must go to the parent"

echo "test: synchronized subsurfaces wait for the parent's commit"
ctl mouse_move x=$((SX + 150)) y=$((SY + 120)) >/dev/null
ctl focus window_id=$SWIN >/dev/null
STEPS=0
# step N same|changed MESSAGE: run a client step (test_client sub_step) and compare the window with the last shot.
step() {
	local tries=50 result=changed
	ctl key "{\"combo\":\"$1\"}" >/dev/null
	STEPS=$((STEPS + 1))
	while (( $(out_count "$SPID" sub_step) < STEPS )); do (( tries-- > 0 )) || fail "client did not run step $1"; sleep 0.1; done
	ctl wait_for_idle quiet_ms=100 strict=true >/dev/null
	ctl --out "$WORK/step.png" screenshot window_id=$SWIN >/dev/null
	cmp -s "$WORK/step.png" "$WORK/last.png" && result=same
	[[ $result == "$2" ]] || fail "step $1: window is $result, $3"
	mv "$WORK/step.png" "$WORK/last.png"
}
ctl --out "$WORK/last.png" screenshot window_id=$SWIN >/dev/null
step 1 same "a synchronized commit must wait for the parent"
[[ $(out_count "$SPID" sub_frame) == 0 ]] || fail "frame callback of a commit that is not shown"
step 2 changed "the parent's commit must apply it"
[[ $(out_count "$SPID" sub_frame) == 1 ]] || fail "no frame callback after the parent's commit"
step 1 same "a synchronized commit must wait for the parent"
step 3 changed "set_desync must apply the waiting commit"
step 1 changed "a desynchronized commit applies at once"
step 4 same "set_sync changes nothing by itself"
step 7 same "removing the content must wait for the parent"
step 2 changed "the parent's commit must remove the content"
step 1 same "a synchronized commit must wait for the parent"
step 2 changed "the parent's commit must show the content again"
step 5 same "place_above must wait for the parent"
step 2 changed "the parent's commit must apply the new order"
# A desynchronized child of a synchronized subsurface is synchronized too.
step 6 same "a new subsurface must wait for its parent"
step 2 same "the window's commit must not show a child whose parent did not commit"
step 1 same "the child's parent waits for the window"
step 2 changed "the window's commit must apply both"
step 8 same "a desynchronized child of a synchronized parent must wait"
step 3 changed "set_desync on the parent must apply the child's commit"
step 8 changed "all ancestors desynchronized: the child's commit applies at once"
check_golden subsurfaces_sync window_id=$SWIN
ctl close window_id=$SWIN >/dev/null

echo "test: recording (y4m, and mp4 when ffmpeg is installed)"
ctl record_start path="$WORK/rec.y4m" fps=20 window_id=1 >/dev/null || fail "record_start y4m"
ctl mouse_move x=500 y=500 >/dev/null; sleep 0.3
ctl record_stop | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if r['frames'] >= 3 else 1)" || fail "record_stop y4m"
head -c 9 "$WORK/rec.y4m" | grep -q YUV4MPEG2 || fail "y4m header"
if command -v ffmpeg >/dev/null; then
	ctl record_start path="$WORK/rec.mp4" fps=30 >/dev/null || fail "record_start mp4"
	sleep 0.4
	ctl record_stop | grep -q '"dropped":0' || fail "record_stop mp4"
	[[ -s $WORK/rec.mp4 ]] || fail "mp4 is empty"
fi

echo "test: nested session inside this one"
WAYLAND_DISPLAY=autode-0 "$AUTODE" run --size 320x240 --interactive --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
NESTED_PID=$!
ctl wait_for_window title="Auto DE (autode-1, AUTODE-1)" match=exact timeout_ms=5000 >/dev/null || fail "nested window"
NWIN=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['app_id']=='autode'][0])")
ctl mouse_click target=window.$NWIN >/dev/null   # forwarded into the nested session
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl get_state | grep -q '"buttons":0' || fail "nested session state"
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl quit >/dev/null
wait "$NESTED_PID" || fail "nested exit"

echo "test: launch x11=true needs Xwayland"
OUT=$(ctl launch '{"command":["true"],"x11":true}' 2>&1) && fail "x11 launch without Xwayland must fail"
grep -q 'needs Xwayland' <<< "$OUT" || fail "x11 launch error message: $OUT"

echo "test: primary selection (select, then middle-click)"
# Set and read from automation; the clipboard is separate.
ctl clipboard_get primary=true | grep -q '"text":null' || fail "the primary selection is not empty at first"
ctl clipboard_set text='on the clipboard' >/dev/null
ctl clipboard_set text='from automation' primary=true >/dev/null
ctl clipboard_get primary=true | grep -q '"text":"from automation"' || fail "clipboard_set primary=true"
ctl clipboard_get | grep -q '"text":"on the clipboard"' || fail "the primary selection changed the clipboard"
PRIM_IN=$(launch_pid "{\"command\":[\"$CLIENT\",\"--primary\",\"--paste\",\"print\",\"--title\",\"PrimIn\",\"--size\",\"120x80\"]}")
ctl wait_for_window title=PrimIn >/dev/null || fail "primary paste window"
wait_output "$PRIM_IN" 'paste_text from automation' || fail "client did not get the primary selection"
# Another client takes it, then goes away: the selection is empty.
PRIM_OUT=$(launch_pid "{\"command\":[\"$CLIENT\",\"--primary\",\"--copy\",\"from a client\",\"--title\",\"PrimOut\",\"--size\",\"120x80\"]}")
ctl wait_for_window title=PrimOut >/dev/null || fail "primary copy window"
wait_output "$PRIM_OUT" 'copy_set' || fail "client did not set the primary selection"
ctl clipboard_get primary=true | grep -q '"text":"from a client"' || fail "clipboard_get primary=true from a client"
ctl clipboard_get | grep -q '"text":"on the clipboard"' || fail "a client's primary selection changed the clipboard"
ctl close window_id=$(win_id PrimOut) >/dev/null
wait_output "$PRIM_IN" 'paste_none' || fail "the primary selection was kept after its owner exited"
ctl clipboard_get primary=true | grep -q '"text":null' || fail "clipboard_get primary=true after the owner exited"
# An unfocused window gets no offer until a click focuses it, and then the offer
# comes before the button press, so a middle click pastes the new text.
ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"PrimTop\",\"--size\",\"120x80\"]}" >/dev/null
ctl wait_for_window title=PrimTop >/dev/null || fail "window on top"
PTOP=$(win_id PrimTop); PIN=$(win_id PrimIn)
state_is "win($PTOP)['focused'] and not win($PIN)['focused']" || fail "PrimTop did not take the focus"
ctl clipboard_set text='set later' primary=true >/dev/null
ctl app_output pid="$PRIM_IN" stream=stdout | grep -q 'set later' && fail "an unfocused client got the primary selection"
ctl move window_id=$PIN x=300 y=200 >/dev/null
ctl move window_id=$PTOP x=20 y=20 >/dev/null
ctl mouse_click target=window.$PIN button=middle >/dev/null
wait_output "$PRIM_IN" 'button 274 released' || fail "no middle click"
ctl app_output pid="$PRIM_IN" stream=stdout | python3 -I -c "
import json, sys
lines = json.load(sys.stdin)['stdout'].splitlines()
sys.exit(0 if lines.index('paste_text set later') < lines.index('button 274 pressed') else 1)" \
	|| fail "the primary selection was not offered before the middle click"
ctl close window_id=$PIN >/dev/null
ctl close window_id=$PTOP >/dev/null

echo "test: quit"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status"
SERVER_PID=

echo "test: output scale 2 (logical API, physical pixels)"
"$AUTODE" run --size 640x480 --scale 2 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q 'AUTODE_READY .* scale=2' "$WORK/server.out" || fail "no scale=2 in the ready line"
state_is "d['output'] == {'width': 640, 'height': 480, 'scale': 2.0, 'physical_width': 1280, 'physical_height': 960}" || fail "get_state output at scale 2"
"$AUTODE" run --scale 5 > /dev/null 2>&1 && fail "--scale 5 must fail"
S1=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale1\",\"--size\",\"160x120\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Scale1 >/dev/null || fail "scale-1 client window"
S2=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale2\",\"--size\",\"160x120\",\"--scale\",\"2\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Scale2 >/dev/null || fail "scale-2 client window"
for pid in "$S1" "$S2"; do
	for expect in 'output_mode 1280 960' 'output_scale 2' 'surface_enter' 'preferred_buffer_scale 2'; do
		wait_output "$pid" "$expect" || fail "client $pid did not receive: $expect"
	done
done
ctl move window_id=2 x=240 y=16 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle at scale 2"
state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 160, 'height': 120} and win(2)['content'] == {'x': 244, 'y': 39, 'width': 160, 'height': 120}" \
	|| fail "window geometry at scale 2 is not logical"
# Scale-1 client magnified (pixel-doubled), scale-2 client 1:1 (sharp 1px checkerboard).
check_golden scale2_desktop
ctl screenshot | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(1280,960,2.0) else 1)" || fail "full screenshot at scale 2"
ctl screenshot window_id=2 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['x'],r['y'],r['width'],r['height'],r['scale'])==(240,16,336,294,2.0) else 1)" || fail "window screenshot at scale 2"
ctl screenshot '{"region":{"x":244,"y":39,"width":80,"height":60},"scale":0.5}' | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['x'],r['y'],r['width'],r['height'],r['scale'])==(244,39,80,60,1.0) else 1)" || fail "downscaled region screenshot at scale 2"
ctl screenshot logical=true | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(640,480,1.0) else 1)" || fail "logical screenshot at scale 2"
# A click at a logical point arrives at the logical surface-local position.
ctl mouse_click x=264 y=60 >/dev/null
wait_output "$S2" 'pointer_enter 20 21' || fail "scale-2 client: click position"
wait_output "$S2" 'button 272 released' || fail "scale-2 client: button"
ctl mouse_click x=120 y=100 >/dev/null
wait_output "$S1" 'pointer_enter 100 61' || fail "scale-1 client: click position"
# wait_for_change with a logical region (window 2's title bar changes when window 1 is focused).
ctl wait_for_change '{"region":{"x":240,"y":16,"width":168,"height":20},"timeout_ms":200}' >/dev/null 2>&1 && fail "wait_for_change: static region at scale 2"
( sleep 0.2; ctl focus window_id=2 >/dev/null ) &
BG=$!
ctl wait_for_change '{"region":{"x":240,"y":16,"width":168,"height":20},"timeout_ms":3000}' | grep -q '"changed":true' || fail "wait_for_change with a logical region at scale 2"
wait "$BG"
ctl record_start "{\"path\":\"$WORK/rec2.y4m\",\"region\":{\"x\":10,\"y\":20,\"width\":100,\"height\":50}}" | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['x'],r['y'],r['width'],r['height'],r['scale'])==(10,20,200,100,2.0) else 1)" || fail "record_start at scale 2"
sleep 0.2
ctl record_stop >/dev/null || fail "record_stop at scale 2"
head -c 22 "$WORK/rec2.y4m" | grep -q 'YUV4MPEG2 W200 H100' || fail "recording at scale 2 is not physical"
# A nested session at scale 2: physical host buffer with buffer scale 2, logical window size.
WAYLAND_DISPLAY=autode-0 "$AUTODE" run --size 320x240 --scale 2 --nested --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
NESTED_PID=$!
ctl wait_for_window title="Auto DE (autode-1, AUTODE-1)" match=exact timeout_ms=5000 >/dev/null || fail "nested window at scale 2"
state_is "[w for w in d['windows'] if w['app_id'] == 'autode'][0]['content']['width'] == 320" || fail "nested window is not the logical size"
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl quit >/dev/null
wait "$NESTED_PID" || fail "nested exit at scale 2"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status at scale 2"
SERVER_PID=

echo "test: fractional output scale 1.5 (wp_fractional_scale_v1, area-average reduction)"
"$AUTODE" run --scale 4.5 > /dev/null 2>&1 && fail "--scale 4.5 must fail"
# Run twice: the screenshots must be byte-identical. The second run gives 1.5004, which
# rounds to the nearest 1/120 (180).
for RUN in 1 2; do
	SCALE_ARG=$([[ $RUN == 1 ]] && echo 1.5 || echo 1.5004)
	"$AUTODE" run --size 640x480 --scale "$SCALE_ARG" --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	grep -q 'AUTODE_READY .* scale=1.5$' "$WORK/server.out" || fail "no scale=1.5 in the ready line (run $RUN)"
	state_is "d['output'] == {'width': 640, 'height': 480, 'scale': 1.5, 'physical_width': 960, 'physical_height': 720}" || fail "get_state output at scale 1.5"
	S1=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale1\",\"--size\",\"160x120\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Scale1 >/dev/null || fail "scale-1 client window at 1.5"
	S2=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale2\",\"--size\",\"160x120\",\"--scale\",\"2\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Scale2 >/dev/null || fail "scale-2 client window at 1.5"
	SF=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Frac\",\"--size\",\"160x120\",\"--fractional\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Frac >/dev/null || fail "fractional client window"
	# Integer-only clients get ceil(1.5) = 2; the fractional client gets 180 (120ths).
	for pid in "$S1" "$S2" "$SF"; do
		for expect in 'output_mode 960 720' 'output_scale 2' 'surface_enter' 'preferred_buffer_scale 2'; do
			wait_output "$pid" "$expect" || fail "client $pid did not receive at 1.5: $expect"
		done
	done
	wait_output "$SF" 'fractional_scale 180' || fail "fractional client did not receive fractional_scale 180"
	ctl move window_id=2 x=240 y=16 >/dev/null
	ctl move window_id=3 x=128 y=200 >/dev/null
	ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle at scale 1.5"
	state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 160, 'height': 120} and win(2)['content'] == {'x': 244, 'y': 39, 'width': 160, 'height': 120} and win(3)['content'] == {'x': 132, 'y': 223, 'width': 160, 'height': 120}" \
		|| fail "window geometry at scale 1.5 is not logical"
	ctl --out "$WORK/frac$RUN.png" screenshot >/dev/null || fail "screenshot at scale 1.5"
	if [[ $RUN == 1 ]]; then
		# Fractional client 1:1 (sharp 1px checkerboard), scale-2 client reduced by area
		# average (grey), scale-1 client magnified.
		check_golden scale15_desktop
		ctl screenshot | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(960,720,1.5) else 1)" || fail "full screenshot at scale 1.5"
		ctl screenshot logical=true | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(640,480,1.0) else 1)" || fail "logical screenshot at scale 1.5"
		# Clicks at logical points arrive at logical surface-local positions.
		ctl mouse_click x=152 y=244 >/dev/null
		wait_output "$SF" 'pointer_enter 20 21' || fail "fractional client: click position"
		wait_output "$SF" 'button 272 released' || fail "fractional client: button"
		ctl mouse_click x=399 y=158 >/dev/null
		wait_output "$S2" 'pointer_enter 155 119' || fail "scale-2 client at 1.5: click position"
		ctl mouse_click x=21 y=40 >/dev/null
		wait_output "$S1" 'pointer_enter 1 1' || fail "scale-1 client at 1.5: click position"
		# A nested session at 1.5: physical host buffer, a host viewport gives the logical size.
		WAYLAND_DISPLAY=autode-0 "$AUTODE" run --size 320x240 --scale 1.5 --nested --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
		NESTED_PID=$!
		ctl wait_for_window title="Auto DE (autode-1, AUTODE-1)" match=exact timeout_ms=5000 >/dev/null || fail "nested window at scale 1.5: $(cat "$WORK/nested.log")"
		state_is "[w for w in d['windows'] if w['app_id'] == 'autode'][0]['content']['width'] == 320" || fail "nested window at 1.5 is not the logical size"
		AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl quit >/dev/null
		wait "$NESTED_PID" || fail "nested exit at scale 1.5"
	fi
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status at scale 1.5"
	SERVER_PID=
done
cmp -s "$WORK/frac1.png" "$WORK/frac2.png" || fail "two runs at scale 1.5 give different screenshots"

echo "test: set_scale 1 -> 2 -> 1.5 -> 1 (live scale change)"
"$AUTODE" run --size 640x480 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q AUTODE_READY "$WORK/server.out" || fail "server did not start (set_scale)"
# The output and the screenshot size after a scale change: $1 scale, $2 $3 physical size.
scale_is() {
	state_is "d['output'] == {'width': 640, 'height': 480, 'scale': $1, 'physical_width': $2, 'physical_height': $3}" || fail "get_state output after set_scale $1"
	ctl screenshot | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==($2,$3,$1) else 1)" || fail "screenshot size after set_scale $1"
}
# set_scale reply: $1 scale argument, $2 reply scale, $3 $4 physical size.
set_scale() {
	ctl set_scale scale="$1" | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['scale'],r['physical_width'],r['physical_height'])==($2,$3,$4) else 1)" || fail "set_scale $1 reply"
}
# The windows keep their logical geometry at every scale.
GEOMETRY="win(1)['content'] == {'x': 20, 'y': 39, 'width': 160, 'height': 120} and win(2)['content'] == {'x': 244, 'y': 39, 'width': 160, 'height': 120}"
S1=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale1\",\"--size\",\"160x120\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Scale1 >/dev/null || fail "scale-1 client window (set_scale)"
S2=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Scale2\",\"--size\",\"160x120\",\"--scale\",\"2\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Scale2 >/dev/null || fail "scale-2 client window (set_scale)"
ctl move window_id=2 x=240 y=16 >/dev/null
wait_output "$S1" 'preferred_buffer_scale 1' || fail "scale-1 client: preferred_buffer_scale 1 at scale 1"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle before set_scale"
scale_is 1.0 640 480
# Errors, and the current scale is a no-op (no new output events).
for bad in 0.5 5 4.01; do
	OUT=$(ctl set_scale scale=$bad 2>&1) && fail "set_scale $bad must fail"
	grep -q 'scale must be from 1 to 4' <<< "$OUT" || fail "set_scale $bad error: $OUT"
done
OUT=$(ctl set_scale 2>&1) && fail "set_scale without scale must fail"
grep -q 'set_scale needs' <<< "$OUT" || fail "set_scale without scale error: $OUT"
OUT=$(ctl set_scale scale=two 2>&1) && fail "set_scale with a string must fail"
set_scale 1 1.0 640 480
sleep 0.2
[[ $(ctl app_output pid="$S1" stream=stdout | grep -o 'output_mode' | wc -l) == 1 ]] || fail "set_scale to the current scale sent output events"
# A running wait_for_change fires: every pixel changes (a desktop area with no window).
( sleep 0.2; set_scale 2 2.0 1280 960 ) &
BG=$!
ctl wait_for_change '{"region":{"x":500,"y":300,"width":40,"height":40},"timeout_ms":3000}' | grep -q '"changed":true' || fail "wait_for_change did not fire on set_scale"
wait "$BG" || fail "set_scale 2"
for pid in "$S1" "$S2"; do
	for expect in 'output_mode 1280 960' 'output_scale 2' 'preferred_buffer_scale 2'; do
		wait_output "$pid" "$expect" || fail "client $pid did not receive after set_scale 2: $expect"
	done
done
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle after set_scale 2"
scale_is 2.0 1280 960
state_is "$GEOMETRY" || fail "window geometry changed with set_scale 2"
# The same image as a session started with --scale 2 and the same clients.
check_golden scale2_desktop
# Clicks keep their logical positions.
ctl mouse_click x=264 y=60 >/dev/null
wait_output "$S2" 'pointer_enter 20 21' || fail "scale-2 client: click position after set_scale 2"
# 2 -> 1.5: ceil(scale) stays 2, so only the mode changes for integer clients; a fractional
# client gets preferred_scale 180 and draws again at the new size.
SF=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Frac\",\"--size\",\"160x120\",\"--fractional\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Frac >/dev/null || fail "fractional client window (set_scale)"
wait_output "$SF" 'fractional_scale 240' || fail "fractional client did not receive fractional_scale 240"
ctl move window_id=3 x=128 y=200 >/dev/null
set_scale 1.5 1.5 960 720
wait_output "$SF" 'fractional_scale 180' || fail "fractional client did not receive fractional_scale 180 after set_scale"
for pid in "$S1" "$S2" "$SF"; do
	wait_output "$pid" 'output_mode 960 720' || fail "client $pid did not receive output_mode 960 720"
done
[[ $(ctl app_output pid="$S1" stream=stdout | grep -c 'preferred_buffer_scale 2') == 1 ]] || fail "preferred_buffer_scale sent again although ceil(scale) is still 2"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle after set_scale 1.5"
scale_is 1.5 960 720
state_is "$GEOMETRY and win(3)['content'] == {'x': 132, 'y': 223, 'width': 160, 'height': 120}" || fail "window geometry changed with set_scale 1.5"
# The same image as a session started with --scale 1.5 (the fractional client drew again).
check_golden scale15_desktop
# Back to 1 with a client that follows preferred_buffer_scale (it draws at 2, then at 1).
SA=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Auto\",\"--size\",\"160x120\",\"--auto-scale\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=Auto >/dev/null || fail "auto-scale client window"
wait_output "$SA" 'preferred_buffer_scale 2' || fail "auto-scale client: preferred_buffer_scale 2"
ctl move window_id=4 x=400 y=200 >/dev/null
set_scale 1 1.0 640 480
for pid in "$S1" "$S2" "$SF" "$SA"; do
	for expect in 'output_mode 640 480' 'output_scale 1' 'preferred_buffer_scale 1'; do
		wait_output "$pid" "$expect" || fail "client $pid did not receive after set_scale 1: $expect"
	done
done
wait_output "$SF" 'fractional_scale 120' || fail "fractional client did not receive fractional_scale 120"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null || fail "wait_for_idle after set_scale 1"
scale_is 1.0 640 480
state_is "$GEOMETRY and win(4)['content'] == {'x': 404, 'y': 223, 'width': 160, 'height': 120}" || fail "window geometry changed with set_scale 1"
# Scale-1, fractional and auto-scale clients 1:1 at buffer scale 1, scale-2 client reduced.
check_golden set_scale_back_to_1
# Refused while recording (the video frame size is fixed); the current scale is still ok.
ctl record_start "{\"path\":\"$WORK/rec_scale.y4m\"}" >/dev/null || fail "record_start (set_scale)"
OUT=$(ctl set_scale scale=2 2>&1) && fail "set_scale while recording must fail"
grep -q 'cannot change scale while recording' <<< "$OUT" || fail "set_scale while recording error: $OUT"
set_scale 1 1.0 640 480
ctl record_stop >/dev/null || fail "record_stop (set_scale)"
# Nested: the host buffers are made again at the new size (buffer scale, then a viewport, then
# neither); the host window keeps the logical size and gets a new frame each time. The host
# runs at 2 and the nested session has a scale-2 client, so every change is visible on the
# host (its 1-physical-pixel checkerboard is grey at 1 and 1.5, sharp at 2).
set_scale 2 2.0 1280 960
WAYLAND_DISPLAY=autode-0 "$AUTODE" run --size 320x240 --nested --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
NESTED_PID=$!
NWIN=$(ctl wait_for_window title="Auto DE (autode-1, AUTODE-1)" match=exact timeout_ms=5000 | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
[[ -n $NWIN ]] || fail "nested window (set_scale)"
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl launch "{\"command\":[\"$CLIENT\",\"--size\",\"120x80\",\"--scale\",\"2\"]}" >/dev/null
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl wait_for_window title="Auto DE Test Client" timeout_ms=5000 >/dev/null || fail "client in the nested session"
ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
for n in 2 1.5 1; do
	( sleep 0.2; AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl set_scale scale=$n >/dev/null ) &
	BG=$!
	ctl wait_for_change "{\"window_id\":$NWIN,\"timeout_ms\":3000}" | grep -q '"changed":true' || fail "nested window did not change after set_scale $n"
	wait "$BG" || fail "nested set_scale $n"
	state_is "[w for w in d['windows'] if w['app_id'] == 'autode'][0]['content']['width'] == 320" || fail "nested window is not the logical size after set_scale $n"
done
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl quit >/dev/null
wait "$NESTED_PID" || fail "nested exit (set_scale): $(cat "$WORK/nested.log")"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (set_scale)"
SERVER_PID=

echo "test: two outputs (layout, enter/leave, placement, maximize, fullscreen, popups, captures)"
for bad in "--output 640x480 --output 320x240+100+0:overlaps" "--output 640x480+10+0:start at x 0" \
		"--output 640x480 --output 320x240+700+-5:negative" "--size 640x480 --output 320x240:not both" \
		"--output 64x48:invalid output"; do
	OUT=$("$AUTODE" run ${bad%%:*} 2>&1) && fail "layout ${bad%%:*} must fail"
	grep -q "${bad#*:}" <<< "$OUT" || fail "layout ${bad%%:*}: $OUT"
done
"$AUTODE" run --output 640x480 --output 320x240 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q 'AUTODE_READY .* outputs=2' "$WORK/server.out" || fail "no outputs=2 in the ready line"
state_is "[(o['name'], o['x'], o['y'], o['width'], o['height'], o['primary']) for o in d['outputs']] == [('AUTODE-1', 0, 0, 640, 480, True), ('AUTODE-2', 640, 0, 320, 240, False)] and d['output']['width'] == 640" \
	|| fail "get_state outputs"
state_is "[(e['x'], e['y'], e['width'], e['height']) for e in d['elements'] if e['id'] == 'desktop.AUTODE-2'] == [(640, 0, 320, 240)]" || fail "desktop.AUTODE-2 element"
# A new window opens on the output with the pointer (the primary output's center at first).
MA=$(launch_pid "{\"command\":[\"$CLIENT\",\"--popup\",\"--title\",\"MonA\"]}")
ctl wait_for_window title=MonA match=exact >/dev/null || fail "MonA window"
wait_output "$MA" 'surface_enter AUTODE-1' || fail "MonA did not enter AUTODE-1"
[[ $(ctl app_output pid="$MA" stream=stdout | grep -o 'output_mode' | wc -l) == 2 ]] || fail "MonA did not get two wl_outputs"
ctl mouse_move x=800 y=100 >/dev/null
MB=$(launch_pid "{\"command\":[\"$CLIENT\",\"--size\",\"200x150\",\"--title\",\"MonB\"]}")
ctl wait_for_window title=MonB match=exact >/dev/null || fail "MonB window"
wait_output "$MB" 'surface_enter AUTODE-2' || fail "MonB did not enter AUTODE-2"
state_is "(win(1)['x'], win(1)['y'], win(1)['output']) == (16, 16, 'AUTODE-1') and (win(2)['x'], win(2)['y'], win(2)['output']) == (656, 16, 'AUTODE-2')" \
	|| fail "per-output cascade placement"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
# The whole desktop: both outputs, black beside the smaller one.
check_golden outputs_two_desktop
ctl screenshot output=AUTODE-2 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['x'],r['y'],r['width'],r['height'])==(640,0,320,240) else 1)" || fail "screenshot of AUTODE-2"
OUT=$(ctl screenshot output=AUTODE-9 2>&1) && fail "unknown output must fail"
grep -q 'no output AUTODE-9' <<< "$OUT" || fail "unknown output error: $OUT"
OUT=$(ctl screenshot '{"output":"AUTODE-2","window_id":1}' 2>&1) && fail "output with window_id must fail"
grep -q 'output cannot be combined' <<< "$OUT" || fail "output with window_id error: $OUT"
ctl wait_for_change '{"output":"AUTODE-2","timeout_ms":200}' >/dev/null 2>&1 && fail "wait_for_change: static output"
ctl record_start "{\"path\":\"$WORK/rec_out.y4m\",\"output\":\"AUTODE-2\"}" | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['x'],r['y'],r['width'],r['height'])==(640,0,320,240) else 1)" || fail "record_start output"
sleep 0.2
ctl record_stop >/dev/null || fail "record_stop output"
# Across both outputs: enter AUTODE-2 too; moved to AUTODE-2: leave AUTODE-1.
ctl move window_id=1 x=500 y=16 >/dev/null
wait_output "$MA" 'surface_enter AUTODE-2' || fail "MonA across both outputs did not enter AUTODE-2"
ctl move window_id=1 output=AUTODE-2 x=0 y=0 >/dev/null
wait_output "$MA" 'surface_leave AUTODE-1' || fail "MonA moved to AUTODE-2 did not leave AUTODE-1"
state_is "(win(1)['x'], win(1)['y'], win(1)['output']) == (640, 0, 'AUTODE-2')" || fail "move to output"
ctl move window_id=1 x=300 y=16 >/dev/null
# Maximize uses the window's output: the work area above the taskbar on the primary.
ctl maximize window_id=1 >/dev/null
ctl maximize window_id=2 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "(win(1)['x'], win(1)['y'], win(1)['width'], win(1)['height']) == (0, 0, 640, 452) and (win(2)['x'], win(2)['y'], win(2)['width'], win(2)['height']) == (640, 0, 320, 240)" \
	|| fail "maximize per output"
ctl move window_id=2 output=AUTODE-1 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "(win(2)['x'], win(2)['y'], win(2)['width'], win(2)['height'], win(2)['maximized']) == (0, 0, 640, 452, True)" || fail "maximized window moved to the primary"
ctl restore window_id=1 >/dev/null
ctl restore window_id=2 >/dev/null
# Fullscreen on a given output; on the primary it hides the taskbar.
MF=$(launch_pid "{\"command\":[\"$CLIENT\",\"--fullscreen\",\"AUTODE-2\",\"--title\",\"MonF\"]}")
ctl wait_for_window title=MonF match=exact >/dev/null || fail "MonF window"
wait_output "$MF" 'configure 320 240 \[fullscreen' || fail "MonF fullscreen configure"
state_is "(win(3)['x'], win(3)['y'], win(3)['width'], win(3)['height'], win(3)['fullscreen'], win(3)['output']) == (640, 0, 320, 240, True, 'AUTODE-2')" || fail "fullscreen on AUTODE-2"
state_is "'taskbar' in [e['id'] for e in d['elements']]" || fail "taskbar hidden by a fullscreen window on another output"
launch_pid "{\"command\":[\"$CLIENT\",\"--fullscreen\",\"AUTODE-1\",\"--title\",\"MonF1\"]}" >/dev/null
ctl wait_for_window title=MonF1 match=exact >/dev/null || fail "MonF1 window"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "(win(4)['x'], win(4)['y'], win(4)['width'], win(4)['height']) == (0, 0, 640, 480) and 'taskbar' not in [e['id'] for e in d['elements']]" || fail "fullscreen on the primary"
ctl restore window_id=4 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "not win(4)['fullscreen'] and (win(4)['x'], win(4)['y']) == (40, 40) and 'taskbar' in [e['id'] for e in d['elements']]" || fail "restore from fullscreen"
ctl close window_id=4 >/dev/null
ctl close window_id=3 >/dev/null
# The pointer cannot get lost below the smaller output: nearest point of the nearest output.
ctl mouse_move x=900 y=400 >/dev/null
state_is "(d['pointer']['x'], d['pointer']['y']) == (900, 239)" || fail "pointer clamp to the nearest output"
# A popup near the right edge of AUTODE-1 flips instead of crossing onto AUTODE-2.
ctl move window_id=1 x=300 y=16 >/dev/null
ctl focus window_id=1 >/dev/null
ctl mouse_click x=600 y=100 button=right >/dev/null
wait_output "$MA" 'popup_configure 176 62 120 90' || fail "popup not flipped at the edge of its output"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (two outputs)"
SERVER_PID=

echo "test: output hotplug (output_add, output_remove, output_configure)"
"$AUTODE" run --size 640x480 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
HA=$(launch_pid "{\"command\":[\"$CLIENT\",\"--title\",\"HotA\"]}")
ctl wait_for_window title=HotA match=exact >/dev/null || fail "HotA window"
wait_output "$HA" 'output_done AUTODE-1 0 0' || fail "HotA output_done AUTODE-1"
# A new output goes right of the rightmost one; running clients bind its new global.
ctl output_add width=320 height=240 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['name'],r['x'],r['y'],r['width'],r['height'],r['primary'])==('AUTODE-2',640,0,320,240,False) else 1)" \
	|| fail "output_add reply"
wait_output "$HA" 'output_done AUTODE-2 640 0' || fail "HotA did not bind the new output"
state_is "[o['name'] for o in d['outputs']] == ['AUTODE-1', 'AUTODE-2'] and 'desktop.AUTODE-2' in [e['id'] for e in d['elements']]" || fail "get_state after output_add"
for bad in "width=320 height=240 x=100 y=0:AUTODE-3 overlaps AUTODE-1" "width=32 height=24:size must be" \
		"width=320 height=240 x=1000:give both x and y"; do
	OUT=$(ctl output_add ${bad%%:*} 2>&1) && fail "output_add ${bad%%:*} must fail"
	grep -q "${bad#*:}" <<< "$OUT" || fail "output_add ${bad%%:*}: $OUT"
done
OUT=$(ctl output_remove output=AUTODE-1 2>&1) && fail "removing the primary must fail"
grep -q 'cannot remove the primary output' <<< "$OUT" || fail "remove primary error: $OUT"
OUT=$(ctl output_configure output=AUTODE-2 x=600 2>&1) && fail "overlapping output_configure must fail"
grep -q 'AUTODE-2 overlaps AUTODE-1' <<< "$OUT" || fail "output_configure overlap error: $OUT"
# A window opens on the new output; maximized there, it follows the output's new size
# and position, and its restore rect moves along.
ctl mouse_move x=700 y=100 >/dev/null
HB=$(launch_pid "{\"command\":[\"$CLIENT\",\"--size\",\"200x150\",\"--title\",\"HotB\"]}")
ctl wait_for_window title=HotB match=exact >/dev/null || fail "HotB window"
wait_output "$HB" 'surface_enter AUTODE-2' || fail "HotB did not enter AUTODE-2"
state_is "(win(2)['x'], win(2)['y'], win(2)['output']) == (656, 16, 'AUTODE-2')" || fail "HotB on the new output"
ctl maximize window_id=2 >/dev/null
ctl output_configure output=AUTODE-2 width=400 height=300 y=100 | grep -q '"width":400' || fail "output_configure reply"
wait_output "$HA" 'output_done AUTODE-2 640 100' || fail "no new wl_output geometry after output_configure"
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "(win(2)['x'], win(2)['y'], win(2)['width'], win(2)['height'], win(2)['maximized']) == (640, 100, 400, 300, True)" || fail "maximized window after output_configure"
ctl restore window_id=2 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
state_is "(win(2)['x'], win(2)['y']) == (656, 116)" || fail "restore rect moved with the output"
ctl mouse_move x=1000 y=350 >/dev/null
# Removed: the window moves to the primary output at the same place relative to the
# output's corner, surfaces leave, clients get global_remove, the pointer stays inside.
ctl output_remove output=AUTODE-2 | grep -q '"ok":true' || fail "output_remove"
wait_output "$HB" 'surface_leave AUTODE-2' || fail "HotB did not leave the removed output"
wait_output "$HB" 'surface_enter AUTODE-1' || fail "HotB did not enter the primary output"
wait_output "$HA" 'output_removed AUTODE-2' || fail "HotA did not get global_remove"
state_is "(win(2)['x'], win(2)['y'], win(2)['output']) == (16, 16, 'AUTODE-1') and len(d['outputs']) == 1" || fail "window moved to the primary output"
state_is "(d['pointer']['x'], d['pointer']['y']) == (639, 350)" || fail "pointer moved off the removed output"
# Names are not reused; a removal that breaks the layout rules is refused.
ctl output_add width=320 height=240 | grep -q '"name":"AUTODE-3"' || fail "output names reused"
ctl output_configure output=AUTODE-1 y=240 >/dev/null || fail "move the primary below AUTODE-3's top"
OUT=$(ctl output_remove output=AUTODE-3 2>&1) && fail "a removal that breaks the layout must fail"
grep -q 'the layout must start at x 0 and y 0' <<< "$OUT" || fail "remove layout error: $OUT"
ctl output_configure output=AUTODE-1 y=0 >/dev/null || fail "move the primary back"
ctl record_start "{\"path\":\"$WORK/rec_hot.y4m\"}" >/dev/null || fail "record_start (hotplug)"
OUT=$(ctl output_add width=320 height=240 2>&1) && fail "output_add while recording must fail"
grep -q 'cannot change outputs while recording' <<< "$OUT" || fail "output_add while recording: $OUT"
ctl record_stop >/dev/null
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (output hotplug)"
SERVER_PID=

echo "test: mixed scales (a scale per output, preferred scales follow the window, captures)"
OUT=$("$AUTODE" run --output 640x480 --output 320x240@2 --xwayland-native 2>&1) && fail "X native mode with mixed scales must fail"
grep -q 'X native mode needs one scale on all outputs' <<< "$OUT" || fail "X native mixed scales: $OUT"
"$AUTODE" run --output 640x480 --output 320x240@2 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
state_is "[(o['name'], o['scale'], o['physical_width'], o['physical_height']) for o in d['outputs']] == [('AUTODE-1', 1.0, 640, 480), ('AUTODE-2', 2.0, 640, 480)]" \
	|| fail "get_state outputs with mixed scales"
XA=$(launch_pid "{\"command\":[\"$CLIENT\",\"--auto-scale\",\"--size\",\"160x120\",\"--title\",\"MixA\"]}")
ctl wait_for_window title=MixA match=exact >/dev/null || fail "MixA window"
wait_output "$XA" 'preferred_buffer_scale 1' || fail "MixA on AUTODE-1: preferred_buffer_scale 1"
XF=$(launch_pid "{\"command\":[\"$CLIENT\",\"--fractional\",\"--size\",\"160x120\",\"--title\",\"MixF\"]}")
ctl wait_for_window title=MixF match=exact >/dev/null || fail "MixF window"
wait_output "$XF" 'fractional_scale 120' || fail "MixF on AUTODE-1: fractional_scale 120"
# Moved to the scale-2 output, both learn the new scale and draw again.
ctl move window_id=1 output=AUTODE-2 x=10 y=10 >/dev/null
wait_output "$XA" 'preferred_buffer_scale 2' || fail "MixA on AUTODE-2: preferred_buffer_scale 2"
ctl move window_id=2 output=AUTODE-2 x=10 y=100 >/dev/null
wait_output "$XF" 'fractional_scale 240' || fail "MixF on AUTODE-2: fractional_scale 240"
# Across both outputs (most of it on AUTODE-1): its scale is AUTODE-1's, each output
# draws its part at its own scale.
ctl move window_id=2 x=500 y=100 >/dev/null
for _ in $(seq 30); do [[ $(ctl app_output pid="$XF" stream=stdout | grep -o 'fractional_scale 120' | wc -l) == 2 ]] && break; sleep 0.1; done
[[ $(ctl app_output pid="$XF" stream=stdout | grep -o 'fractional_scale 120' | wc -l) == 2 ]] || fail "MixF across both outputs: back to fractional_scale 120"
state_is "win(2)['output'] == 'AUTODE-1'" || fail "MixF main output"
ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
# Captures over both outputs have the highest scale; AUTODE-1 is magnified into them.
ctl screenshot | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(1920,960,2.0) else 1)" || fail "whole-desktop capture at mixed scales"
ctl screenshot output=AUTODE-1 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['width'],r['height'],r['scale'])==(640,480,1.0) else 1)" || fail "capture of the scale-1 output"
check_golden mixed_scale_desktop
check_golden mixed_scale_window window_id=2
# set_scale with output changes one output.
ctl set_scale scale=1.5 output=AUTODE-2 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if (r['scale'],r['physical_width'],r['physical_height'])==(1.5,480,360) else 1)" \
	|| fail "set_scale output=AUTODE-2"
state_is "[o['scale'] for o in d['outputs']] == [1.0, 1.5]" || fail "outputs after set_scale output"
ctl move window_id=2 output=AUTODE-2 x=10 y=100 >/dev/null
wait_output "$XF" 'fractional_scale 180' || fail "MixF on AUTODE-2 at 1.5"
[[ $(ctl app_output pid="$XA" stream=stdout | grep -o 'preferred_buffer_scale 2' | wc -l) == 1 ]] || fail "preferred_buffer_scale sent again although ceil(1.5) is 2"
ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
check_golden mixed_scale15_desktop
OUT=$(ctl set_scale scale=2 output=AUTODE-9 2>&1) && fail "set_scale on an unknown output must fail"
grep -q 'no output AUTODE-9' <<< "$OUT" || fail "set_scale unknown output: $OUT"
ctl output_add width=320 height=240 scale=2 | grep -q '"scale":2' || fail "output_add with its own scale"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (mixed scales)"
SERVER_PID=

echo "test: nested views (a host window per output, strip, fit, input toggle, view, hotplug)"
"$AUTODE" run --size 1024x768 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
OUT=$(ctl view 2>&1) && fail "view must fail in a headless session"
grep -q 'no nested view' <<< "$OUT" || fail "headless view error: $OUT"
# AUTODE-2 at scale 2: its host window shows a physical buffer through the viewport.
WAYLAND_DISPLAY=autode-0 "$AUTODE" run --output 320x240 --output 400x300@2 --interactive --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
NESTED_PID=$!
gctl() { AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl "$@"; }
gstate_is() {
	gctl get_state | python3 -I -c "
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if ($1) else 1)"
}
# Poll the host (or nested) state until a Python expression holds.
until_state() {
	local tries=30
	while (( tries-- > 0 )); do state_is "$1" && return 0; sleep 0.1; done
	return 1
}
until_gstate() {
	local tries=30
	while (( tries-- > 0 )); do gstate_is "$1" && return 0; sleep 0.1; done
	return 1
}
for o in AUTODE-1 AUTODE-2; do
	ctl wait_for_window title="Auto DE (autode-1, $o)" match=exact timeout_ms=5000 >/dev/null || fail "host window of $o: $(cat "$WORK/nested.log")"
done
# Each window: the output's logical size plus the 24-pixel strip.
until_state "[(w['title'], w['content']['width'], w['content']['height']) for w in d['windows']] == [('Auto DE (autode-1, AUTODE-1)', 320, 264), ('Auto DE (autode-1, AUTODE-2)', 400, 324)]" \
	|| fail "host window sizes"
gstate_is "d['view'] == {'mode': 'windows', 'output': '', 'input': True, 'strip': True, 'zoom': 1.0, 'outputs': [{'output': 'AUTODE-1', 'width': 320, 'height': 264, 'zoom': 1.0}, {'output': 'AUTODE-2', 'width': 400, 'height': 324, 'zoom': 1.0}]}" \
	|| fail "get_state.view: $(gctl view)"
ctl move window_id=2 x=400 y=16 >/dev/null   # off window 1, whose screenshot is the golden
gctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
check_golden nested_view_window window_id=1
# A host resize: the image fits, aspect ratio kept (600x150 below the strip -> 200x150,
# centered at x 200), and a click on it arrives at the right session position.
ctl resize window_id=2 width=600 height=174 >/dev/null
until_state "win(2)['content']['width'] == 600" || fail "host resize"
until_gstate "d['view']['outputs'][1] == {'output': 'AUTODE-2', 'width': 600, 'height': 174, 'zoom': 0.5}" || fail "fit after a host resize: $(gctl view)"
read -r CX CY < <(ctl get_state | python3 -I -c "import json,sys; w=[w for w in json.load(sys.stdin)['windows'] if w['id']==2][0]['content']; print(w['x'], w['y'])")
ctl mouse_click x=$((CX + 300)) y=$((CY + 24 + 75)) >/dev/null
until_gstate "(d['pointer']['x'], d['pointer']['y']) == (520, 150)" || fail "click on the scaled image: $(gctl get_state | grep -o '"pointer":{[^}]*}')"
# The Input button turns forwarding off: a click on the image no longer reaches the session.
ctl mouse_click x=$((CX + 101)) y=$((CY + 12)) >/dev/null
until_gstate "not d['view']['input']" || fail "Input button did not turn input off"
ctl mouse_click x=$((CX + 250)) y=$((CY + 24 + 50)) >/dev/null
sleep 0.3
gstate_is "(d['pointer']['x'], d['pointer']['y']) == (520, 150)" || fail "a click reached the session with input off"
gctl view input=true | grep -q '"input":true' || fail "view input=true"
# view: zoom sizes every window, strip hides the strip.
gctl view zoom=0.5 >/dev/null || fail "view zoom=0.5"
until_state "[(w['content']['width'], w['content']['height']) for w in d['windows']] == [(160, 144), (200, 174)]" || fail "host windows after zoom 0.5"
OUT=$(gctl view zoom=5 2>&1) && fail "zoom 5 must fail"
grep -q 'zoom must be from 0.1 to 4' <<< "$OUT" || fail "zoom range error: $OUT"
gctl view strip=false | grep -q '"strip":false' || fail "view strip=false"
until_state "win(1)['content']['height'] == 120" || fail "host window without the strip"
gctl view strip=true zoom=1 >/dev/null
OUT=$(gctl view output=AUTODE-2 2>&1) && fail "view output in windows mode must fail"
grep -q 'every output has its own window' <<< "$OUT" || fail "view output in windows mode: $OUT"
until_state "[(w['content']['width'], w['content']['height']) for w in d['windows']] == [(320, 264), (400, 324)]" || fail "host windows after zoom 1"
# Hotplug opens and closes host windows.
gctl output_add width=320 height=240 >/dev/null || fail "output_add (nested)"
ctl wait_for_window title="Auto DE (autode-1, AUTODE-3)" match=exact timeout_ms=5000 >/dev/null || fail "host window of an added output"
gctl output_remove output=AUTODE-3 >/dev/null || fail "output_remove (nested)"
until_state "'Auto DE (autode-1, AUTODE-3)' not in [w['title'] for w in d['windows']]" || fail "host window of a removed output"
# Closing any host window ends the session.
ctl close window_id=2 >/dev/null
wait "$NESTED_PID" || fail "nested exit after closing a host window"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (nested views)"
SERVER_PID=

echo "test: nested single view (one host window, output switcher)"
printf '[session]\nview = bogus\n' > "$WORK/view.ini"
OUT=$("$AUTODE" run --config "$WORK/view.ini" 2>&1) && fail "view = bogus must fail"
grep -q 'view must be windows or single' <<< "$OUT" || fail "view = bogus: $OUT"
"$AUTODE" run --size 1024x768 --quiet --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
SERVER_PID=$!
for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
WAYLAND_DISPLAY=autode-0 "$AUTODE" run --output 320x240 --output 400x300 --interactive=single --quiet --clock 09:30 > "$WORK/nested.out" 2> "$WORK/nested.log" &
NESTED_PID=$!
ctl wait_for_window title="Auto DE (autode-1, AUTODE-1)" match=exact timeout_ms=5000 >/dev/null || fail "single view window: $(cat "$WORK/nested.log")"
until_state "[(w['title'], w['content']['width'], w['content']['height']) for w in d['windows']] == [('Auto DE (autode-1, AUTODE-1)', 320, 264)]" || fail "one host window for two outputs"
gstate_is "(d['view']['mode'], d['view']['output'], len(d['view']['outputs'])) == ('single', 'AUTODE-1', 1)" || fail "get_state.view in single mode: $(gctl view)"
# view {output}: the window shows AUTODE-2 at its size; the strip names the pointer's
# output (still the primary's center).
gctl view output=AUTODE-2 >/dev/null || fail "view output=AUTODE-2"
until_state "[(w['title'], w['content']['width'], w['content']['height']) for w in d['windows']] == [('Auto DE (autode-1, AUTODE-2)', 400, 324)]" || fail "single view after view output=AUTODE-2"
gctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
check_golden nested_single_view window_id=1
# Input maps to the shown output.
read -r CX CY < <(ctl get_state | python3 -I -c "import json,sys; w=json.load(sys.stdin)['windows'][0]['content']; print(w['x'], w['y'])")
ctl mouse_click x=$((CX + 200)) y=$((CY + 24 + 150)) >/dev/null
until_gstate "(d['pointer']['x'], d['pointer']['y']) == (520, 150)" || fail "click on the shown second output"
# The strip's arrows switch (wrapping around).
ctl mouse_click x=$((CX + 157)) y=$((CY + 12)) >/dev/null
until_gstate "d['view']['output'] == 'AUTODE-1'" || fail "next output button"
read -r CX CY < <(ctl get_state | python3 -I -c "import json,sys; w=json.load(sys.stdin)['windows'][0]['content']; print(w['x'], w['y'])")
ctl mouse_click x=$((CX + 137)) y=$((CY + 12)) >/dev/null
until_gstate "d['view']['output'] == 'AUTODE-2'" || fail "previous output button"
OUT=$(gctl view output=AUTODE-9 2>&1) && fail "view output=AUTODE-9 must fail"
grep -q 'no output AUTODE-9' <<< "$OUT" || fail "view unknown output: $OUT"
# Hotplug: an added output opens no window; removing the shown one shows the primary.
gctl output_add width=320 height=240 >/dev/null || fail "output_add (single)"
sleep 0.3
state_is "len(d['windows']) == 1" || fail "output_add opened a window in single mode"
gctl output_remove output=AUTODE-2 >/dev/null || fail "output_remove of the shown output"
until_gstate "d['view']['output'] == 'AUTODE-1'" || fail "single view after its output was removed"
until_state "d['windows'][0]['title'] == 'Auto DE (autode-1, AUTODE-1)'" || fail "single view title after output_remove"
gctl quit >/dev/null
wait "$NESTED_PID" || fail "nested exit (single view)"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status (nested single view)"
SERVER_PID=

# X handshake on display :$1; prints the setup status (1 = accepted), or EOF/TIMEOUT.
x_hello() {
	python3 -I - "$1" "${2:-fs}" <<'PY'
import socket, struct, sys
n, kind = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(f"/tmp/.X11-unix/X{n}" if kind == "fs" else f"\0/tmp/.X11-unix/X{n}")
try:
    s.sendall(b"l\0" + struct.pack("<HHHH", 11, 0, 0, 0) + b"\0\0")
    h = s.recv(8)
    print(h[0] if h else "EOF")
except (BrokenPipeError, ConnectionResetError):  # refused: closed before our request, or with it unread
    print("EOF")
except socket.timeout:
    print("TIMEOUT")
PY
}
xwl_state() { ctl get_state | python3 -I -c "import json,sys; print(json.load(sys.stdin)['xwayland']['state'])"; }

if command -v Xwayland >/dev/null; then
	echo "test: Xwayland (lazy start, DISPLAY, restart, cleanup)"
	"$AUTODE" run --size 640x480 --quiet --xwayland > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XN=$(grep -o 'xdisplay=:[0-9]*' "$WORK/server.out" | cut -d: -f2)
	[[ -n $XN ]] || fail "no xdisplay in the ready line"
	[[ -f /tmp/.X$XN-lock ]] || fail "no lock file for :$XN"
	[[ $(xwl_state) == listening ]] || fail "Xwayland started before any X client"
	[[ $(x_hello "$XN" fs) == 1 ]] || fail "X client on :$XN not accepted (lazy start)"
	[[ $(xwl_state) == ready ]] || fail "Xwayland not ready after the first X client"
	[[ $(x_hello "$XN" abs) == 1 ]] || fail "X client on the abstract socket not accepted"
	if command -v xprop >/dev/null; then
		DISPLAY=:$XN xprop -root _NET_SUPPORTING_WM_CHECK | grep -q 'window id' || fail "no _NET_SUPPORTING_WM_CHECK"
	fi
	EPID=$(ctl launch '{"command":["sh","-c","echo display=$DISPLAY"]}' | grep -o '"pid":[0-9]*' | cut -d: -f2)
	wait_output "$EPID" "display=:$XN" || fail "launched apps do not get DISPLAY=:$XN"
	XPID=$(pgrep -f "^Xwayland :$XN ") || fail "no Xwayland process"
	kill -9 "$XPID"
	for _ in $(seq 50); do [[ $(xwl_state) == listening ]] && break; sleep 0.1; done
	[[ $(xwl_state) == listening ]] || fail "not listening again after Xwayland died"
	[[ $(x_hello "$XN" fs) == 1 ]] || fail "Xwayland did not restart"

	echo "test: X11 selection bridge (CLIPBOARD, PRIMARY, INCR, UTF-8)"
	X11_CLIENT=./build/x11_client
	CLIP_PIDS=()
	# Poll a file for a line.
	wait_file() {
		local file=$1 pattern=$2 tries=50
		while (( tries-- > 0 )); do
			grep -qa -- "$pattern" "$file" 2>/dev/null && return 0
			sleep 0.1
		done
		return 1
	}
	# Poll clipboard_get until its text equals the contents of a file ("null": no
	# selection). The other arguments go to clipboard_get.
	wait_clip() {
		local tries=50
		while (( tries-- > 0 )); do
			ctl clipboard_get "${@:2}" | python3 -I -c "
import json, sys
t = json.load(sys.stdin).get('text')
want = None if sys.argv[1] == 'null' else open(sys.argv[1], encoding='utf-8').read()
sys.exit(0 if t == want else 1)" "$1" && return 0
			sleep 0.1
		done
		return 1
	}
	# The "<prefix> <text>" line of a client equals the file (\n and \\ escaped).
	line_is() {
		python3 -I - "$1" "$2" "$3" <<'PY'
import sys
out, prefix, want = sys.argv[1], sys.argv[2] + " ", open(sys.argv[3], encoding="utf-8").read()
esc = want.replace("\\", "\\\\").replace("\n", "\\n")
lines = [l for l in open(out, encoding="utf-8").read().split("\n") if l.startswith(prefix)]
sys.exit(0 if lines and lines[-1][len(prefix):] == esc else 1)
PY
	}
	# clipboard_set from a file (too big for one argv entry).
	clip_set_file() {
		python3 -I - "$XDG_RUNTIME_DIR/autode-0.ctl" "$1" <<'PY' | grep -q '"ok":true'
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
text = open(sys.argv[2], encoding="utf-8").read()
s.sendall((json.dumps({"id": 1, "method": "clipboard_set", "params": {"text": text}}) + "\n").encode())
buf = b""
while not buf.endswith(b"\n"):
    d = s.recv(65536)
    if not d:
        break
    buf += d
print(buf.decode())
PY
	}
	# Start an X or Wayland client with stdout in $WORK/$1.out; its pid in $LAST_PID.
	start_x() {
		local name=$1; shift
		DISPLAY=:$XN "$X11_CLIENT" "$@" > "$WORK/$name.out" 2>&1 &
		LAST_PID=$!; CLIP_PIDS+=("$LAST_PID")
	}
	start_wl() {
		local name=$1; shift
		WAYLAND_DISPLAY=autode-0 "$CLIENT" --size 120x80 "$@" > "$WORK/$name.out" 2>&1 &
		LAST_PID=$!; CLIP_PIDS+=("$LAST_PID")
	}
	printf 'héllo wörld ✓ "x"' > "$WORK/small.txt"
	python3 -I -c "import sys; open(sys.argv[1], 'w', encoding='utf-8').write('0123456789é\n' * 30000)" "$WORK/big.txt"
	(( $(stat -c %s "$WORK/big.txt") > 262144 )) || fail "big.txt is not larger than 256 KiB"

	# X owner -> clipboard_get and a Wayland client.
	start_x xown --set-clipboard "$(cat "$WORK/small.txt")"
	XOWN=$LAST_PID
	wait_file "$WORK/xown.out" clipboard_owner || fail "x11_client did not take CLIPBOARD"
	wait_clip "$WORK/small.txt" || fail "clipboard_get does not return the X owner's text"
	start_wl wpaste --paste print
	wait_file "$WORK/wpaste.out" paste_text || fail "Wayland client got no paste from X"
	line_is "$WORK/wpaste.out" paste_text "$WORK/small.txt" || fail "Wayland client pasted other text than X offered"
	kill "$XOWN"; wait "$XOWN" 2>/dev/null || true
	wait_clip null || fail "selection kept after the X owner exited"

	# A large X owner (INCR), with a Wayland client that never reads its pipe.
	start_x xbig --set-clipboard-file "$WORK/big.txt"
	XBIG=$LAST_PID
	wait_file "$WORK/xbig.out" clipboard_owner || fail "x11_client (big) did not take CLIPBOARD"
	start_wl wstall --paste stall
	wait_file "$WORK/wstall.out" paste_stall || fail "stalling client got no selection"
	ctl clipboard_get > "$WORK/bigget.json" &
	BGPID=$!
	timeout 2 "$AUTODE" ctl get_state >/dev/null || fail "get_state blocked during a large X transfer"
	wait "$BGPID" || fail "clipboard_get (big X owner)"
	wait_file "$WORK/xbig.out" incr_done || fail "no INCR transfer from the X owner"
	wait_clip "$WORK/big.txt" || fail "clipboard_get does not return the large X selection"
	kill "$XBIG"; wait "$XBIG" 2>/dev/null || true

	# clipboard_set -> X client (small, then INCR).
	ctl clipboard_set text="$(cat "$WORK/small.txt")" >/dev/null
	start_x xget1 --get-clipboard
	wait_file "$WORK/xget1.out" '^clipboard: ' || fail "x11_client got no clipboard"
	line_is "$WORK/xget1.out" clipboard: "$WORK/small.txt" || fail "X client read other text than clipboard_set"
	clip_set_file "$WORK/big.txt" || fail "clipboard_set (big)"
	start_x xget2 --get-clipboard
	wait_file "$WORK/xget2.out" '^clipboard: ' || fail "x11_client got no large clipboard"
	grep -q "clipboard_bytes $(stat -c %s "$WORK/big.txt")" "$WORK/xget2.out" || fail "X client read a wrong size (INCR)"
	line_is "$WORK/xget2.out" clipboard: "$WORK/big.txt" || fail "X client read other text than the large clipboard_set"

	# Wayland client -> X client.
	printf 'wayland → x ✓' > "$WORK/wl.txt"
	start_wl wcopy --copy "$(cat "$WORK/wl.txt")"
	wait_file "$WORK/wcopy.out" copy_set || fail "test_client did not set the selection"
	wait_clip "$WORK/wl.txt" || fail "clipboard_get does not return the Wayland client's text"
	start_x xget3 --get-clipboard
	wait_file "$WORK/xget3.out" '^clipboard: ' || fail "x11_client got no clipboard from Wayland"
	line_is "$WORK/xget3.out" clipboard: "$WORK/wl.txt" || fail "X client read other text than the Wayland client offered"
	# An X owner replaces the Wayland selection.
	start_x xown2 --set-clipboard 'back to x'
	wait_file "$WORK/wcopy.out" copy_cancelled || fail "Wayland source not cancelled when X took CLIPBOARD"
	ctl clipboard_get | grep -q '"text":"back to x"' || fail "clipboard_get after X took CLIPBOARD back"
	# PRIMARY is bridged the same way and does not touch CLIPBOARD.
	start_x xprim --primary --set-clipboard-file "$WORK/big.txt"
	XPRIM=$LAST_PID
	wait_file "$WORK/xprim.out" clipboard_owner || fail "x11_client did not take PRIMARY"
	wait_clip "$WORK/big.txt" primary=true || fail "clipboard_get primary=true does not return the X owner's text"
	ctl clipboard_get | grep -q '"text":"back to x"' || fail "an X PRIMARY owner changed the clipboard"
	start_wl wprim --primary --paste print
	wait_file "$WORK/wprim.out" paste_text || fail "Wayland client got no primary selection from X"
	line_is "$WORK/wprim.out" paste_text "$WORK/big.txt" || fail "Wayland client read other text than the X PRIMARY owner offered"
	start_wl wprimset --primary --copy "$(cat "$WORK/wl.txt")"
	wait_file "$WORK/xprim.out" clipboard_lost || fail "the X owner kept PRIMARY after a Wayland client took it"
	kill "$XPRIM"; wait "$XPRIM" 2>/dev/null || true
	start_x xprimget --primary --get-clipboard
	wait_file "$WORK/xprimget.out" '^clipboard: ' || fail "x11_client got no PRIMARY"
	line_is "$WORK/xprimget.out" clipboard: "$WORK/wl.txt" || fail "X client read other PRIMARY text than the Wayland client offered"
	start_x xclipget --get-clipboard
	wait_file "$WORK/xclipget.out" '^clipboard: ' || fail "x11_client got no CLIPBOARD beside PRIMARY"
	grep -q '^clipboard: back to x$' "$WORK/xclipget.out" || fail "CLIPBOARD changed with PRIMARY"
	timeout 2 "$AUTODE" ctl get_state >/dev/null || fail "get_state after the clipboard tests"
	for p in "${CLIP_PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
	for p in "${CLIP_PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (xwayland)"
	SERVER_PID=
	[[ ! -e /tmp/.X$XN-lock && ! -e /tmp/.X11-unix/X$XN ]] || fail "lock or socket of :$XN left behind"
	pgrep -f "^Xwayland :$XN " >/dev/null && fail "Xwayland :$XN still running"

	echo "test: managed X windows (frame, placement, get_state, input)"
	X11CLIENT=./build/x11_client
	"$AUTODE" run --size 640x480 --clock 12:00 --quiet --xwayland > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XN=$(grep -o 'xdisplay=:[0-9]*' "$WORK/server.out" | cut -d: -f2)
	EPID=$(ctl launch '{"command":["sh","-c","echo wl=${WAYLAND_DISPLAY:-none} gdk=$GDK_BACKEND qt=$QT_QPA_PLATFORM sdl=$SDL_VIDEODRIVER"],"x11":true}' | grep -o '"pid":[0-9]*' | cut -d: -f2)
	wait_output "$EPID" "wl=none gdk=x11 qt=xcb sdl=x11" || fail "launch x11=true environment"
	XA=$(ctl launch "{\"command\":[\"$X11CLIENT\"],\"x11\":true}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Auto DE X11 Client" match=exact timeout_ms=10000 | grep -q '"mapped":true' || fail "wait_for_window by title (X11)"
	ctl wait_for_window app_id=autode.x11 match=exact timeout_ms=1000 >/dev/null || fail "wait_for_window by app_id (WM_CLASS)"
	wait_output "$XA" 'drawn 320 240' || fail "X client did not draw"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null || fail "wait_for_idle (X11)"
	state_is "win(1)['backend'] == 'x11' and win(1)['pid'] == $XA and win(1)['focused'] and win(1)['decorations'] == 'server'" \
		|| fail "X window in get_state (backend, pid, focus)"
	state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 320, 'height': 240} and (win(1)['x'], win(1)['y']) == (16, 16)" \
		|| fail "X window not placed by the cascade"
	wait_output "$XA" 'configure 320 240 20 39 synthetic' || fail "no synthetic ConfigureNotify with the screen position"
	wait_output "$XA" 'keyboard_enter' || fail "X window did not get the X input focus"
	check_golden x11_client_window
	if command -v xprop >/dev/null; then
		XID=$(DISPLAY=:$XN xprop -root _NET_ACTIVE_WINDOW | grep -o '0x[0-9a-f]*')
		DISPLAY=:$XN xprop -id "$XID" WM_STATE | grep -q 'Normal' || fail "WM_STATE is not Normal"
		DISPLAY=:$XN xprop -root _NET_CLIENT_LIST | grep -q "$XID" || fail "_NET_CLIENT_LIST"
	fi

	ctl mouse_click x=100 y=100 >/dev/null   # content starts at (20,39)
	ctl type_text text='A!' >/dev/null
	ctl key combo=ctrl+alt+x >/dev/null
	for expect in 'button 1 pressed 80 61' 'button 1 released 80 61' 'key 42 pressed keycode 50 state 0' \
			'key 30 pressed keycode 38 state 1' 'key 2 pressed keycode 10 state 1' 'key 45 pressed keycode 53 state 12'; do
		wait_output "$XA" "$expect" || fail "X client did not receive: $expect"
	done
	ctl type_text text='ñ' >/dev/null
	wait_output "$XA" 'keysym 89 0xf1' || fail "X client did not get the non-ASCII keysym"
	ctl type_text text='Ж' >/dev/null
	wait_output "$XA" 'keysym 89 0x1000416' || fail "X client did not get the new keymap"
	ctl key_down key=b >/dev/null; sleep 0.7; ctl key_up key=b >/dev/null
	wait_output "$XA" 'key 48 released' || fail "X client did not receive key b"
	[[ $(ctl app_output pid="$XA" stream=stdout | grep -o 'key 48 pressed' | wc -l) == 1 ]] || fail "key repeat in the X client"

	echo "test: focus between X and Wayland windows"
	WP=$(ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Way\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Way timeout_ms=5000 >/dev/null || fail "Wayland window next to X"
	state_is "win(2)['focused'] and not win(1)['focused'] and d['keyboard']['window_id'] == 2" || fail "Wayland window not focused"
	wait_output "$XA" 'keyboard_leave detail 3' || fail "X window kept the X input focus"
	ctl mouse_click x=30 y=100 >/dev/null   # window 1 only (window 2's frame starts at x=40)
	state_is "win(1)['focused'] and d['keyboard']['window_id'] == 1" || fail "click did not focus the X window"
	ctl type_text text=z >/dev/null
	wait_output "$XA" 'key 44 pressed' || fail "X window did not get keys after refocus"
	ctl mouse_click x=355 y=295 >/dev/null   # window 2 only (window 1 is on top and ends at 344,283)
	ctl type_text text=q >/dev/null
	wait_output "$WP" 'key 16 pressed' || fail "Wayland window did not get keys"
	ctl app_output pid="$XA" stream=stdout | grep -q 'key 16 pressed' && fail "X window got keys while a Wayland window was focused"
	ctl close window_id=2 >/dev/null
	for _ in $(seq 30); do state_is "len(d['windows']) == 1" && break; sleep 0.1; done
	state_is "win(1)['focused']" || fail "X window not refocused after the Wayland window closed"

	echo "test: move, resize, maximize, minimize X windows"
	ctl move window_id=1 x=100 y=50 >/dev/null
	wait_output "$XA" 'configure 320 240 104 73 synthetic' || fail "move did not reach the X client"
	ctl resize window_id=1 width=200 height=150 >/dev/null
	wait_output "$XA" 'drawn 200 150' || fail "resize did not reach the X client"
	state_is "win(1)['content'] == {'x': 104, 'y': 73, 'width': 200, 'height': 150}" || fail "X window size after resize"
	ctl maximize window_id=1 >/dev/null
	wait_output "$XA" 'configure 632 425 4 23' || fail "maximize did not reach the X client"
	state_is "win(1)['maximized'] and win(1)['content'] == {'x': 4, 'y': 23, 'width': 632, 'height': 425}" || fail "maximized X window"
	if command -v xprop >/dev/null; then
		DISPLAY=:$XN xprop -id "$XID" _NET_WM_STATE | grep -q '_NET_WM_STATE_MAXIMIZED_VERT' || fail "_NET_WM_STATE not maximized"
	fi
	ctl restore window_id=1 >/dev/null
	state_is "not win(1)['maximized'] and win(1)['content'] == {'x': 104, 'y': 73, 'width': 200, 'height': 150}" || fail "restored X window"
	ctl minimize window_id=1 >/dev/null
	state_is "win(1)['minimized'] and not win(1)['focused']" || fail "minimize X window"
	if command -v xprop >/dev/null; then
		DISPLAY=:$XN xprop -id "$XID" WM_STATE | grep -q 'Iconic' || fail "WM_STATE is not Iconic when minimized"
	fi
	ctl focus window_id=1 >/dev/null
	state_is "not win(1)['minimized'] and win(1)['focused']" || fail "restore from minimize"
	if command -v xprop >/dev/null; then
		DISPLAY=:$XN xprop -id "$XID" WM_STATE | grep -q 'Normal' || fail "WM_STATE is not Normal after restore"
	fi

	# Interactive resize from the bottom-right frame corner (frame 100,50 to 308,227).
	ctl mouse_drag x1=306 y1=225 x2=346 y2=255 >/dev/null
	wait_output "$XA" 'configure 240 180 104 73' || fail "frame resize did not reach the X client"
	state_is "win(1)['content'] == {'x': 104, 'y': 73, 'width': 240, 'height': 180}" || fail "X window size after frame resize"

	echo "test: close X window (WM_DELETE_WINDOW), WM_TAKE_FOCUS, no decorations"
	ctl close window_id=1 >/dev/null
	wait_output "$XA" 'close' || fail "X client did not get WM_DELETE_WINDOW"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done
	state_is "len(d['windows']) == 0" || fail "closed X window still listed"
	XT=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--take-focus\",\"--no-decorations\",\"--title\",\"TF\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=TF timeout_ms=5000 >/dev/null || fail "take-focus window"
	wait_output "$XT" 'take_focus' || fail "no WM_TAKE_FOCUS"
	state_is "win(3)['decorations'] == 'client' and win(3)['x'] == win(3)['content']['x']" || fail "_MOTIF_WM_HINTS without decorations"
	ctl close window_id=3 >/dev/null

	echo "test: _NET_WM_MOVERESIZE moves an X window"
	XM=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--drag-move\",\"--title\",\"Mover\",\"--size\",\"160x120\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	MOVER=$(ctl wait_for_window title=Mover timeout_ms=5000) || fail "drag-move window"
	read -r MX MY < <(python3 -I -c "import json,sys; c=json.loads(sys.argv[1])['content']; print(c['x'], c['y'])" "$MOVER")
	ctl mouse_drag x1=$((MX + 50)) y1=$((MY + 50)) x2=$((MX + 150)) y2=$((MY + 80)) >/dev/null
	wait_output "$XM" 'moveresize' || fail "client did not send _NET_WM_MOVERESIZE"
	state_is "[w for w in d['windows'] if w['title'] == 'Mover'][0]['content']['x'] == $((MX + 100))" || fail "_NET_WM_MOVERESIZE did not move the window"
	ctl close window_id="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "$MOVER")" >/dev/null

	echo "test: override-redirect X windows (menus) are drawn on top"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done
	# The popup (120x80 at 300,400) overlaps the taskbar: overlays are drawn above it.
	XO=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Menu Owner\",\"--size\",\"160x120\",\"--override-redirect\",\"300,400\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Menu Owner" timeout_ms=5000 >/dev/null || fail "override-redirect owner window"
	wait_output "$XO" 'popup_drawn 120 80' || fail "override-redirect popup not drawn by the client"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
	state_is "len(d['windows']) == 1" || fail "override-redirect window listed as a window"
	check_golden x11_override_redirect
	ctl mouse_click x=320 y=420 >/dev/null
	wait_output "$XO" 'popup_button 1 pressed 20 20' || fail "click did not reach the override-redirect window"
	state_is "d['pointer']['window_id'] == 0 and d['windows'][0]['focused']" || fail "override-redirect window took focus"
	ctl close window_id="$(ctl get_state | python3 -I -c "import json,sys; print(json.load(sys.stdin)['windows'][0]['id'])")" >/dev/null
	wait_output "$XO" 'close' || fail "override-redirect owner did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
	check_golden x11_override_redirect_gone

	echo "test: a click outside an open X menu closes it"
	XG=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Menu Grab\",\"--size\",\"160x120\",\"--override-redirect\",\"300,300\",\"--popup-menu\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Menu Grab" timeout_ms=5000 >/dev/null || fail "menu owner window"
	wait_output "$XG" 'popup_grab 0' || fail "X menu did not grab the pointer"
	ctl mouse_click target=taskbar.start >/dev/null
	wait_output "$XG" 'popup_dismissed' || fail "click outside the X menu did not reach it"
	state_is "not d['start_menu_open']" || fail "click outside an open X menu also reached the taskbar"
	wait_output "$XG" 'popup_unmap' || fail "X menu did not close"
	ctl mouse_click target=taskbar.start >/dev/null
	state_is "d['start_menu_open']" || fail "taskbar click after the X menu closed"
	ctl start_menu open=false >/dev/null
	ctl close window_id="$(ctl get_state | python3 -I -c "import json,sys; print(json.load(sys.stdin)['windows'][0]['id'])")" >/dev/null
	wait_output "$XG" 'close' || fail "menu owner did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	echo "test: an X window resized right before its map keeps that size"
	XR=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Resized\",\"--size\",\"300x220\",\"--resize-before-map\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	RWIN=$(ctl wait_for_window title=Resized timeout_ms=5000) || fail "resize-before-map window"
	wait_output "$XR" 'drawn 300 220' || fail "resize-before-map client did not draw at 300x220"
	python3 -I -c "import json,sys; c=json.loads(sys.argv[1])['content']; sys.exit(0 if (c['width'], c['height']) == (300, 220) else 1)" "$RWIN" \
		|| fail "X window resized before its map shown at the wrong size: $RWIN"
	ctl close window_id="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "$RWIN")" >/dev/null
	wait_output "$XR" 'close' || fail "resize-before-map client did not close"

	echo "test: X windows go away with Xwayland"
	ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Second X\"]}" >/dev/null
	SECOND=$(ctl wait_for_window title="Second X" timeout_ms=5000) || fail "second X window"
	ctl launch "{\"command\":[\"$CLIENT\",\"--title\",\"Stays\"]}" >/dev/null
	ctl wait_for_window title=Stays timeout_ms=5000 >/dev/null || fail "Wayland window"
	ctl focus window_id="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "$SECOND")" >/dev/null   # focused X window goes away
	kill -9 "$(pgrep -f "^Xwayland :$XN ")"
	for _ in $(seq 50); do state_is "len(d['windows']) == 1" && break; sleep 0.1; done
	state_is "len(d['windows']) == 1 and d['windows'][0]['title'] == 'Stays' and d['windows'][0]['focused']" \
		|| fail "X windows still listed after Xwayland died"
	echo "test: _GTK_FRAME_EXTENTS (the shadow margin is not content)"
	# A 200x150 X window with a margin of 10, 20, 30, 40 (left, right, top, bottom): 170x80 content.
	XG=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--gtk-extents\",\"10,20,30,40\",\"--min-size\",\"170x120\",\"--max-size\",\"270x220\",\"--title\",\"Shadow\",\"--size\",\"200x150\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Shadow timeout_ms=5000 >/dev/null || fail "window with a margin"
	GWIN=$(win_id Shadow)
	shadow_is() { for _ in $(seq 30); do state_is "win($GWIN)['content'] == {'x': $1, 'y': $2, 'width': $3, 'height': $4}" && return 0; sleep 0.1; done; fail "content of the window with a margin is not $*: $5"; }
	ctl move window_id=$GWIN x=100 y=50 >/dev/null
	shadow_is 100 50 170 80 "after the map and a move"
	wait_output "$XG" 'configure 200 150 90 20 synthetic' || fail "the X position must include the margin"
	ctl mouse_click x=100 y=50 >/dev/null
	wait_output "$XG" 'button 1 pressed 10 30' || fail "click position in a window with a margin"
	ctl mouse_click x=95 y=60 | grep -q "\"window_id\":$GWIN" && fail "the margin must not take clicks"
	# The size limits include the margin: 140x50 to 240x150 content.
	ctl resize window_id=$GWIN width=200 height=100 >/dev/null
	shadow_is 100 50 200 100 "resize within the limits"
	ctl resize window_id=$GWIN width=900 height=900 >/dev/null
	shadow_is 100 50 240 150 "resize above the maximum size"
	ctl resize window_id=$GWIN width=10 height=10 >/dev/null
	shadow_is 100 50 140 50 "resize below the minimum size"
	wait_output "$XG" 'drawn 170 120' || fail "the X size must include the margin"
	ctl maximize window_id=$GWIN >/dev/null
	shadow_is 0 0 640 452 "maximized"
	wait_output "$XG" 'configure 670 522 -10 -30' || fail "the margin of a maximized window must be outside the screen"
	ctl mouse_click x=300 y=300 button=right >/dev/null   # the margin goes away
	wait_output "$XG" 'drawn 640 452' || fail "without the margin the X window is the content"
	shadow_is 0 0 640 452 "maximized without the margin"
	ctl restore window_id=$GWIN >/dev/null
	shadow_is 100 50 140 50 "restored without the margin"
	wait_output "$XG" 'drawn 140 50' || fail "X size without the margin"
	ctl mouse_click x=120 y=60 button=middle >/dev/null   # margin and size change together
	wait_output "$XG" 'drawn 190 130' || fail "X size with the margin again"
	shadow_is 100 50 160 60 "a new margin and a new size at the same time"
	ctl close window_id=$GWIN >/dev/null
	wait_output "$XG" close || fail "window with a margin did not close"

	echo "test: drag-and-drop between X and Wayland windows (XDND)"
	# 120x80 windows; the content is at +4,+23 from the frame.
	dnd_win() { # title x y client args...
		local title=$1 x=$2 y=$3 client=$4; shift 4
		DND_PID=$(launch_pid "$(python3 -I -c "import json,sys; print(json.dumps({'command': sys.argv[1:]}))" "$client" --title "$title" --size 120x80 "$@")")
		ctl wait_for_window title="$title" match=exact timeout_ms=5000 >/dev/null || fail "window $title"
		DND_WIN=$(win_id "$title")
		ctl move window_id="$DND_WIN" x="$x" y="$y" >/dev/null
	}
	last_drop_is() { # source target mime action result
		for _ in $(seq 40); do
			state_is "d['drag'] is None and d['last_drop'] and [str(d['last_drop'][k]) for k in ('source', 'target_window_id', 'mime', 'action', 'result')] == '$1|$2|$3|$4|$5'.split('|')" && return
			sleep 0.1
		done
		ctl get_state | grep -o '"last_drop":[^}]*}' >&2
		fail "last_drop is not $*"
	}
	U8='text/plain;charset=utf-8'
	dnd_win XSrc 10 10 "$X11CLIENT" --drag 'from x ✓'; XSRC=$DND_PID XSRC_W=$DND_WIN
	dnd_win WSrc 10 200 "$CLIENT" --drag 'from wl ✓'; WSRC=$DND_PID
	dnd_win XDst 300 200 "$X11CLIENT" --drop accept; XDST=$DND_PID XDST_W=$DND_WIN
	dnd_win WDst 300 10 "$CLIENT" --drop accept; WDST=$DND_PID WDST_W=$DND_WIN
	ctl wait_for_idle quiet_ms=200 >/dev/null

	# X -> Wayland. While the button is down the X client keeps the pointer.
	ctl mouse_down x=50 y=60 >/dev/null
	wait_output "$XSRC" xdrag_start || fail "X client did not start its drag"
	ctl mouse_move x=348 y=68 >/dev/null
	ctl mouse_move x=350 y=70 >/dev/null
	wait_output "$WDST" 'drop_enter .* text/plain;charset=utf-8,text/plain,UTF8_STRING,TEXT,STRING actions=1' || fail "Wayland target got no enter from an X drag"
	wait_output "$XSRC" 'xdrag_status 1 copy' || fail "X source got no accepting status"
	state_is "d['drag'] and d['drag']['source'] == 'x11' and d['drag']['source_window_id'] == $XSRC_W and d['drag']['target_window_id'] == $WDST_W and d['drag']['action'] == 'copy'" \
		|| fail "get_state.drag of an X drag"
	ctl app_output pid="$WDST" stream=stdout | grep -q pointer_enter && fail "the target got the pointer during an X drag"
	ctl mouse_up >/dev/null
	wait_output "$WDST" "drop_data $U8 from x ✓" || fail "Wayland target did not get the data of the X drag"
	wait_output "$XSRC" 'xdrag_finished 1 copy' || fail "X source got no finished"
	last_drop_is x11 "$WDST_W" "$U8" copy finished

	# Shift is read by the X client: it asks for move.
	ctl mouse_drag x1=50 y1=60 x2=350 y2=70 drop_modifiers=shift >/dev/null
	wait_output "$XSRC" 'xdrag_finished 1 move' || fail "shift did not make an X drag a move"
	last_drop_is x11 "$WDST_W" "$U8" move finished

	# Nobody takes it on the desktop, and Escape is for the X client.
	ctl mouse_drag x1=50 y1=60 x2=500 y2=380 >/dev/null
	last_drop_is x11 0 '' none cancelled
	ctl mouse_down x=50 y=60 >/dev/null
	ctl mouse_move x=348 y=68 >/dev/null
	wait_for '"drag":{' || fail "no X drag before escape"
	ctl key combo=esc >/dev/null
	last_drop_is x11 "$WDST_W" "$U8" copy cancelled
	wait_output "$XSRC" 'key 1 pressed' || fail "the X client did not get escape during its drag"
	ctl mouse_up >/dev/null
	state_is "d['drag'] is None and d['pointer']['window_id'] == $WDST_W" || fail "pointer after a cancelled X drag"

	# X -> X stays between the X clients, also past a minimized window that was on top.
	dnd_win XTop 300 200 "$X11CLIENT" --drop accept; XTOP=$DND_PID
	ctl minimize window_id="$DND_WIN" >/dev/null
	ctl mouse_drag x1=50 y1=60 x2=350 y2=260 >/dev/null
	wait_output "$XDST" 'xdrop_data UTF8_STRING from x ✓' || fail "X to X drop"
	ctl app_output pid="$XTOP" stream=stdout | grep -q xdrop_enter && fail "a minimized X window got the drag"
	last_drop_is x11 "$WDST_W" "$U8" copy cancelled   # not ours to see

	# Wayland -> X.
	ctl mouse_down x=50 y=260 >/dev/null
	wait_output "$WSRC" drag_start || fail "Wayland client did not start its drag"
	ctl mouse_move x=348 y=258 >/dev/null
	ctl mouse_move x=350 y=260 >/dev/null
	wait_output "$XDST" "xdrop_enter $U8,text/plain,UTF8_STRING,STRING,TEXT" || fail "X target got no enter from a Wayland drag"
	wait_output "$XDST" 'xdrop_position 350 260 copy' || fail "X target got no position"
	wait_output "$WSRC" 'drag_action 1' || fail "Wayland source got no action from the X target"
	ctl key_down key=shift >/dev/null
	wait_output "$XDST" 'xdrop_position 350 260 move' || fail "shift did not ask the X target for a move"
	wait_output "$WSRC" 'drag_action 2' || fail "Wayland source got no move from the X target"
	ctl mouse_up >/dev/null
	ctl key_up key=shift >/dev/null
	wait_output "$XDST" 'xdrop_data UTF8_STRING from wl ✓' || fail "X target did not get the data of the Wayland drag"
	wait_output "$WSRC" drag_finished || fail "Wayland source got no finished from the X target"
	last_drop_is wayland "$XDST_W" "$U8" move finished

	# The drop method, and X targets that refuse or do not answer.
	ctl drop '{"x":350,"y":260,"files":["/tmp/a b.txt"]}' | grep '"dropped":true' | grep -q '"finished":true' || fail "drop of a file onto an X window"
	wait_output "$XDST" 'xdrop_data text/uri-list file:///tmp/a%20b.txt' || fail "X target did not get the file URI"
	{ ctl drop x=50 y=60 text=no 2>&1 || true; } | grep -q 'takes no drops' || fail "drop onto an X window without XdndAware"
	ctl close window_id="$XDST_W" >/dev/null
	dnd_win XNo 300 200 "$X11CLIENT" --drop reject; XNO=$DND_PID
	ctl drop x=350 y=260 text=no timeout_ms=300 | grep -q '"dropped":false' || fail "an X target that refuses got a drop"
	wait_output "$XNO" xdrop_leave || fail "refusing X target got no leave"
	ctl close window_id="$DND_WIN" >/dev/null
	dnd_win XMute 300 200 "$X11CLIENT" --drop silent; XNO=$DND_PID
	ctl mouse_drag x1=50 y1=260 x2=350 y2=260 >/dev/null
	last_drop_is wayland "$DND_WIN" '' none cancelled
	wait_output "$XNO" xdrop_leave || fail "silent X target got no leave"
	# XdndProxy: the messages go to the proxy window, unless it does not name itself.
	for kind in valid stale; do
		ctl close window_id="$DND_WIN" >/dev/null
		dnd_win "XProxy $kind" 300 200 "$X11CLIENT" --drop accept --drop-proxy $kind
		ctl wait_for_idle quiet_ms=200 >/dev/null
		ctl drop x=350 y=260 text="by $kind proxy" | grep '"dropped":true' | grep -q '"finished":true' || fail "drop onto an X window with a $kind XdndProxy"
		wait_output "$DND_PID" "xdrop_data UTF8_STRING by $kind proxy" || fail "X target with a $kind XdndProxy did not get the data"
	done
	ctl close window_id="$DND_WIN" >/dev/null
	ctl close window_id="$XSRC_W" >/dev/null
	dnd_win XShort 10 10 "$X11CLIENT" --drag 'three types' --short-types
	ctl mouse_drag x1=50 y1=60 x2=350 y2=70 >/dev/null
	wait_output "$WDST" "drop_data $U8 three types" || fail "X drag with the types in the message"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (managed X windows)"
	SERVER_PID=

	echo "test: X windows at output scale 2 (logical X screen, magnified)"
	"$AUTODE" run --size 640x480 --scale 2 --clock 12:00 --quiet --xwayland > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XN=$(grep -o 'xdisplay=:[0-9]*' "$WORK/server.out" | cut -d: -f2)
	XA=$(ctl launch "{\"command\":[\"$X11CLIENT\"],\"x11\":true}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Auto DE X11 Client" match=exact timeout_ms=10000 >/dev/null || fail "X window at scale 2"
	state_is "d['xwayland']['mode'] == 'magnified'" || fail "get_state.xwayland.mode is not magnified"
	wait_output "$XA" 'xft_dpi none' || fail "Xft.dpi set in magnified mode"
	# Xwayland sizes its root from xdg_output (logical) and its scale-1 wl_output.
	wait_output "$XA" 'screen 640 480' || fail "X root is not the logical size at scale 2"
	wait_output "$XA" 'drawn 320 240' || fail "X client did not draw at scale 2"
	wait_output "$XA" 'configure 320 240 20 39 synthetic' || fail "X window position at scale 2 is not logical"
	state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 320, 'height': 240} and (win(1)['x'], win(1)['y']) == (16, 16)" \
		|| fail "X window geometry at scale 2 is not logical"
	if command -v xrandr >/dev/null; then
		DISPLAY=:$XN xrandr 2>/dev/null | grep -q 'current 640 x 480' || fail "RandR screen at scale 2 is not logical"
		DISPLAY=:$XN xrandr 2>/dev/null | grep -q '^AUTODE-1 connected 640x480+0+0' || fail "RandR output at scale 2 is not logical"
	fi
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null || fail "wait_for_idle (X11, scale 2)"
	check_golden scale2_x11_window   # the 320x240 X buffer pixel-doubled to 640x480
	ctl mouse_click x=100 y=100 >/dev/null   # content starts at (20,39)
	ctl type_text text='A' >/dev/null
	for expect in 'button 1 pressed 80 61' 'button 1 released 80 61' 'key 30 pressed keycode 38 state 1'; do
		wait_output "$XA" "$expect" || fail "X client at scale 2 did not receive: $expect"
	done
	ctl move window_id=1 x=100 y=50 >/dev/null
	wait_output "$XA" 'configure 320 240 104 73 synthetic' || fail "move at scale 2 did not reach the X client"
	ctl close window_id=1 >/dev/null
	wait_output "$XA" 'close' || fail "X client at scale 2 did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	XM=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--drag-move\",\"--title\",\"Mover\",\"--size\",\"160x120\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	MOVER=$(ctl wait_for_window title=Mover timeout_ms=5000) || fail "drag-move window at scale 2"
	read -r MX MY < <(python3 -I -c "import json,sys; c=json.loads(sys.argv[1])['content']; print(c['x'], c['y'])" "$MOVER")
	ctl mouse_drag x1=$((MX + 50)) y1=$((MY + 50)) x2=$((MX + 150)) y2=$((MY + 80)) >/dev/null
	wait_output "$XM" "moveresize $((MX + 50)) $((MY + 50))" || fail "_NET_WM_MOVERESIZE at scale 2 not sent at the logical root position"
	state_is "[w for w in d['windows'] if w['title'] == 'Mover'][0]['content'] == {'x': $((MX + 100)), 'y': $((MY + 30)), 'width': 160, 'height': 120}" \
		|| fail "_NET_WM_MOVERESIZE at scale 2 did not move the window by the logical distance"
	ctl close window_id="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "$MOVER")" >/dev/null
	wait_output "$XM" 'close' || fail "drag-move client at scale 2 did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	# Override-redirect popup at the X root position (300,400): the same logical screen point.
	XO=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Menu Owner\",\"--size\",\"160x120\",\"--override-redirect\",\"300,400\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Menu Owner" timeout_ms=5000 >/dev/null || fail "override-redirect owner at scale 2"
	wait_output "$XO" 'popup_drawn 120 80' || fail "override-redirect popup at scale 2 not drawn"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
	check_golden scale2_x11_override_redirect
	ctl mouse_click x=320 y=420 >/dev/null
	wait_output "$XO" 'popup_button 1 pressed 20 20' || fail "click at scale 2 did not reach the override-redirect window at its logical position"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (X at scale 2)"
	SERVER_PID=

	echo "test: X native mode at output scale 2 (physical X screen, 1:1)"
	"$AUTODE" run --size 640x480 --scale 2 --clock 12:00 --quiet --xwayland-native > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XN=$(grep -o 'xdisplay=:[0-9]*' "$WORK/server.out" | cut -d: -f2)
	state_is "d['xwayland']['mode'] == 'native'" || fail "get_state.xwayland.mode is not native"
	# 640x480 X pixels: 320x240 logical, the same frame as the magnified test.
	XA=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--size\",\"640x480\",\"--checker\"],\"x11\":true}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Auto DE X11 Client" match=exact timeout_ms=10000 >/dev/null || fail "X window in native mode at scale 2"
	wait_output "$XA" 'screen 1280 960' || fail "X root is not physical in native mode at scale 2"
	wait_output "$XA" 'xft_dpi 192' || fail "Xft.dpi is not 192 in native mode at scale 2"
	OUT=$(ctl output_add width=320 height=240 scale=1 2>&1) && fail "a second scale in X native mode must fail"
	grep -q 'X native mode needs one scale on all outputs' <<< "$OUT" || fail "output_add scale in X native mode: $OUT"
	wait_output "$XA" 'drawn 640 480' || fail "X client did not draw in native mode at scale 2"
	wait_output "$XA" 'configure 640 480 40 78 synthetic' || fail "X window position in native mode at scale 2 is not physical"
	state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 320, 'height': 240} and (win(1)['x'], win(1)['y']) == (16, 16)" \
		|| fail "X window geometry in native mode at scale 2 is not logical"
	if command -v xrandr >/dev/null; then
		DISPLAY=:$XN xrandr 2>/dev/null | grep -q 'current 1280 x 960' || fail "RandR screen in native mode is not physical"
		DISPLAY=:$XN xrandr 2>/dev/null | grep -q '^AUTODE-1 connected 1280x960+0+0' || fail "RandR output in native mode is not physical"
	fi
	if command -v xprop >/dev/null; then
		XID=$(DISPLAY=:$XN xprop -root _NET_ACTIVE_WINDOW | grep -o '0x[0-9a-f]*')
		DISPLAY=:$XN xprop -id "$XID" _NET_FRAME_EXTENTS | grep -q '= 8, 8, 46, 8$' || fail "_NET_FRAME_EXTENTS in native mode are not physical"
	fi
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null || fail "wait_for_idle (X native, scale 2)"
	check_golden native2_x11_window   # the 640x480 X buffer copied 1:1 (1-pixel checkerboard)
	OUT=$(ctl set_scale scale=1.5 2>&1) && fail "set_scale should be refused in X native mode"
	grep -q 'cannot change scale in X native mode' <<< "$OUT" || fail "set_scale in X native mode error: $OUT"
	ctl set_scale scale=2 >/dev/null || fail "set_scale to the current scale should be a no-op in X native mode"
	ctl mouse_click x=100 y=100 >/dev/null   # content starts at (20,39): X (40,78)
	ctl type_text text='A' >/dev/null
	for expect in 'button 1 pressed 160 122' 'button 1 released 160 122' 'key 30 pressed keycode 38 state 1'; do
		wait_output "$XA" "$expect" || fail "X client in native mode at scale 2 did not receive: $expect"
	done
	ctl move window_id=1 x=100 y=50 >/dev/null
	wait_output "$XA" 'configure 640 480 208 146 synthetic' || fail "move in native mode at scale 2 did not reach the X client"
	ctl resize window_id=1 width=200 height=150 >/dev/null
	wait_output "$XA" 'drawn 400 300' || fail "resize in native mode at scale 2 is not physical"
	state_is "win(1)['content'] == {'x': 104, 'y': 73, 'width': 200, 'height': 150}" || fail "X window size after resize in native mode"
	ctl close window_id=1 >/dev/null
	wait_output "$XA" 'close' || fail "X client in native mode at scale 2 did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	XM=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--drag-move\",\"--title\",\"Mover\",\"--size\",\"320x240\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	MOVER=$(ctl wait_for_window title=Mover timeout_ms=5000) || fail "drag-move window in native mode"
	read -r MX MY < <(python3 -I -c "import json,sys; c=json.loads(sys.argv[1])['content']; print(c['x'], c['y'])" "$MOVER")
	ctl mouse_drag x1=$((MX + 50)) y1=$((MY + 50)) x2=$((MX + 150)) y2=$((MY + 80)) >/dev/null
	wait_output "$XM" "moveresize $((2 * (MX + 50))) $((2 * (MY + 50)))" || fail "_NET_WM_MOVERESIZE in native mode not sent at the physical root position"
	state_is "[w for w in d['windows'] if w['title'] == 'Mover'][0]['content'] == {'x': $((MX + 100)), 'y': $((MY + 30)), 'width': 160, 'height': 120}" \
		|| fail "_NET_WM_MOVERESIZE in native mode did not move the window by the logical distance"
	ctl close window_id="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "$MOVER")" >/dev/null
	wait_output "$XM" 'close' || fail "drag-move client in native mode did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	# Override-redirect popup at the X root position (600,800): logical (300,400).
	XO=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Menu Owner\",\"--size\",\"320x240\",\"--override-redirect\",\"600,800\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Menu Owner" timeout_ms=5000 >/dev/null || fail "override-redirect owner in native mode"
	wait_output "$XO" 'popup_drawn 120 80' || fail "override-redirect popup in native mode not drawn"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
	check_golden native2_x11_override_redirect
	ctl mouse_click x=320 y=420 >/dev/null
	wait_output "$XO" 'popup_button 1 pressed 40 40' || fail "click in native mode did not reach the override-redirect window at physical (40,40)"
	# _GTK_FRAME_EXTENTS is physical: 340x260 with a margin of 20 is 150x110 logical.
	XG=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--gtk-extents\",\"20,20,20,20\",\"--title\",\"Shadow\",\"--size\",\"340x260\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title=Shadow timeout_ms=5000 >/dev/null || fail "window with a margin in native mode"
	GWIN=$(win_id Shadow)
	ctl move window_id=$GWIN x=100 y=50 >/dev/null
	state_is "win($GWIN)['content'] == {'x': 100, 'y': 50, 'width': 150, 'height': 110}" || fail "content of a window with a margin in native mode"
	wait_output "$XG" 'configure 340 260 180 80 synthetic' || fail "X position of a window with a margin in native mode"
	ctl mouse_click x=100 y=50 >/dev/null
	wait_output "$XG" 'button 1 pressed 20 20' || fail "click position in a window with a margin in native mode"
	ctl close window_id=$GWIN >/dev/null
	wait_output "$XG" close || fail "window with a margin in native mode did not close"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (X native at scale 2)"
	SERVER_PID=

	echo "test: X native mode at output scale 1.5 (config xwayland_scale = native)"
	printf '[session]\nxwayland_scale = native\n' > "$WORK/native.ini"
	"$AUTODE" run --size 640x480 --scale 1.5 --clock 12:00 --quiet --config "$WORK/native.ini" > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	grep -q 'xdisplay=:' "$WORK/server.out" || fail "xwayland_scale = native does not turn on Xwayland"
	state_is "d['xwayland']['mode'] == 'native'" || fail "get_state.xwayland.mode is not native (config)"
	XA=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--size\",\"480x360\",\"--checker\",\"--min-size\",\"300x210\"],\"x11\":true}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Auto DE X11 Client" match=exact timeout_ms=10000 >/dev/null || fail "X window in native mode at scale 1.5"
	wait_output "$XA" 'screen 960 720' || fail "X root is not physical in native mode at scale 1.5"
	wait_output "$XA" 'xft_dpi 144' || fail "Xft.dpi is not 144 in native mode at scale 1.5"
	# Content (20,39) is X (30,59): phys(39) = 58.5 rounded half up.
	wait_output "$XA" 'configure 480 360 30 59 synthetic' || fail "X window position in native mode at scale 1.5 is not physical"
	state_is "win(1)['content'] == {'x': 20, 'y': 39, 'width': 320, 'height': 240}" || fail "X window geometry in native mode at scale 1.5 is not logical"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null || fail "wait_for_idle (X native, scale 1.5)"
	check_golden native15_x11_window   # the 480x360 X buffer copied 1:1
	ctl mouse_click x=100 y=100 >/dev/null   # X (150,150) - (30,59)
	wait_output "$XA" 'button 1 pressed 120 91' || fail "click in native mode at scale 1.5 is not at the physical X position"
	ctl resize window_id=1 width=201 height=151 >/dev/null
	wait_output "$XA" 'drawn 302 227' || fail "resize in native mode at scale 1.5 is not phys of the logical size"
	state_is "win(1)['content']['width'] == 201 and win(1)['content']['height'] == 151" || fail "logical size after resize at scale 1.5"
	# Min size 300x210 X pixels = 200x140 logical: a frame drag cannot go below it.
	read -r FX FY FW FH < <(ctl get_state | python3 -I -c "import json,sys; w=json.load(sys.stdin)['windows'][0]; print(w['x'], w['y'], w['width'], w['height'])")
	ctl mouse_drag x1=$((FX + FW - 2)) y1=$((FY + FH - 2)) x2=$((FX + 20)) y2=$((FY + 20)) >/dev/null
	wait_output "$XA" 'drawn 300 210' || fail "WM_NORMAL_HINTS min size in native mode at scale 1.5"
	state_is "win(1)['content']['width'] == 200 and win(1)['content']['height'] == 140" || fail "logical min size at scale 1.5"
	ctl close window_id=1 >/dev/null
	wait_output "$XA" 'close' || fail "X client in native mode at scale 1.5 did not close"
	for _ in $(seq 30); do state_is "len(d['windows']) == 0" && break; sleep 0.1; done

	# A size that no logical size maps to (481 X pixels) becomes phys of the next one
	# (321 logical = 482), and a popup at an X position between two logical pixels
	# (301) is still drawn at exactly that physical position.
	XO=$(ctl launch "{\"command\":[\"$X11CLIENT\",\"--title\",\"Menu Owner\",\"--size\",\"481x361\",\"--override-redirect\",\"301,400\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
	ctl wait_for_window title="Menu Owner" timeout_ms=5000 >/dev/null || fail "override-redirect owner at scale 1.5"
	wait_output "$XO" 'configure 482 362 66 95 synthetic' || fail "odd X size in native mode at scale 1.5 not rounded to a logical size"
	state_is "win(2)['content'] == {'x': 44, 'y': 63, 'width': 321, 'height': 241}" || fail "logical size of an odd X size at scale 1.5"
	wait_output "$XO" 'popup_drawn 120 80' || fail "override-redirect popup at scale 1.5 not drawn"
	ctl wait_for_idle quiet_ms=300 timeout_ms=5000 >/dev/null
	check_golden native15_x11_override_redirect
	# Below the owner window (X y 95 to 457), which X stacks above the popup once focused.
	ctl mouse_click x=220 y=314 >/dev/null   # X (330,471) - (301,400)
	wait_output "$XO" 'popup_button 1 pressed 29 71' || fail "click at scale 1.5 did not reach the override-redirect window at physical (29,50)"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (X native at scale 1.5)"
	SERVER_PID=

	printf '[session]\nxwayland_scale = sharp\n' > "$WORK/bad.ini"
	BAD=$("$AUTODE" run --config "$WORK/bad.ini" 2>&1) && fail "invalid xwayland_scale accepted"
	grep -q 'xwayland_scale must be native or magnified' <<< "$BAD" || fail "no error for an invalid xwayland_scale"

	echo "test: Xwayland with two outputs (RandR monitors, placement, fullscreen)"
	# AUTODE-2 at scale 2: magnified mode keeps the X screen logical at mixed scales.
	"$AUTODE" run --output 640x480 --output 320x240@2 --quiet --xwayland --clock 12:00 > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XR=$(launch_pid '{"command":["./build/x11_client","--randr","--title","XMon1"],"x11":true}')
	ctl wait_for_window title=XMon1 match=exact timeout_ms=10000 >/dev/null || fail "XMon1 window"
	for expect in 'screen 960 480' 'monitor AUTODE-1 0 0 640 480' 'monitor AUTODE-2 640 0 320 240'; do
		wait_output "$XR" "$expect" || fail "x11_client --randr: $expect"
	done
	ctl mouse_move x=800 y=100 >/dev/null
	launch_pid '{"command":["./build/x11_client","--size","200x150","--title","XMon2"],"x11":true}' >/dev/null
	ctl wait_for_window title=XMon2 match=exact timeout_ms=5000 >/dev/null || fail "XMon2 window"
	state_is "(win(2)['x'], win(2)['y'], win(2)['output']) == (656, 16, 'AUTODE-2')" || fail "X window placed on the output with the pointer"
	launch_pid '{"command":["./build/x11_client","--fullscreen","--title","XMonF"],"x11":true}' >/dev/null
	ctl wait_for_window title=XMonF match=exact timeout_ms=5000 >/dev/null || fail "XMonF window"
	ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
	state_is "(win(3)['x'], win(3)['y'], win(3)['width'], win(3)['height'], win(3)['fullscreen'], win(3)['output']) == (640, 0, 320, 240, True, 'AUTODE-2')" || fail "X fullscreen on the output with the pointer"
	# Hotplug: Xwayland adds a RandR monitor for a new output; a removed output's X
	# windows move to the primary output.
	ctl output_add width=400 height=300 >/dev/null || fail "output_add (Xwayland)"
	XR2=$(launch_pid '{"command":["./build/x11_client","--randr","--title","XMon3"],"x11":true}')
	ctl wait_for_window title=XMon3 match=exact timeout_ms=5000 >/dev/null || fail "XMon3 window"
	for expect in 'screen 1360 480' 'monitor AUTODE-3 960 0 400 300'; do
		wait_output "$XR2" "$expect" || fail "x11_client --randr after output_add: $expect"
	done
	ctl output_remove output=AUTODE-2 >/dev/null || fail "output_remove (Xwayland)"
	ctl wait_for_idle quiet_ms=200 timeout_ms=5000 >/dev/null
	state_is "(win(2)['x'], win(2)['y'], win(2)['output']) == (16, 16, 'AUTODE-1')" || fail "X window moved off the removed output"
	state_is "(win(3)['x'], win(3)['y'], win(3)['width'], win(3)['height'], win(3)['fullscreen']) == (0, 0, 640, 480, True)" || fail "X fullscreen window moved to the primary output"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (Xwayland with two outputs)"
	SERVER_PID=

	echo "test: Xwayland that fails to start"
	mkdir -p "$WORK/fakebin"
	printf '#!/bin/sh\nexit 1\n' > "$WORK/fakebin/Xwayland"
	chmod +x "$WORK/fakebin/Xwayland"
	PATH="$WORK/fakebin:$PATH" "$AUTODE" run --size 640x480 --quiet --xwayland > "$WORK/server.out" 2> "$WORK/server.log" &
	SERVER_PID=$!
	for _ in $(seq 50); do grep -q AUTODE_READY "$WORK/server.out" 2>/dev/null && break; sleep 0.1; done
	XN=$(grep -o 'xdisplay=:[0-9]*' "$WORK/server.out" | cut -d: -f2)
	[[ $(x_hello "$XN" fs) == EOF ]] || fail "X client not refused after a failed start"
	[[ $(xwl_state) == failed ]] || fail "state is not failed"
	[[ $(x_hello "$XN" fs) == EOF ]] || fail "later X client not refused"
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (failed xwayland)"
	SERVER_PID=
else
	echo "skip: Xwayland tests (Xwayland not installed)"
fi
echo "all integration tests passed"
