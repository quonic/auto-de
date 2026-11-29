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

check_golden() {
	local name=$1 shot=$WORK/$1.png
	ctl --out "$shot" screenshot >/dev/null || fail "screenshot $name"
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
PPID_STALL=$(ctl launch "{\"command\":[\"$CLIENT\",\"--paste\",\"stall\",\"--title\",\"PasteStall\",\"--size\",\"120x80\"]}" | grep -o '"pid":[0-9]*' | cut -d: -f2)
ctl wait_for_window title=PasteStall >/dev/null || fail "paste stall window"
wait_output "$PPID_STALL" 'paste_stall' || fail "stalling client did not receive the selection"
timeout 2 "$AUTODE" ctl get_state >/dev/null || fail "get_state blocked by a client that does not read the clipboard pipe"
for t in PasteRead PasteStall; do
	ID=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='$t'][0])")
	ctl close window_id=$ID >/dev/null
done
ctl clipboard_set text='hello clipboard' >/dev/null

echo "test: wait_for_idle ignores blinking carets, not animations"
ctl launch "{\"command\":[\"$CLIENT\",\"--blink\",\"150\",\"--title\",\"Blink\",\"--size\",\"120x80\"]}" >/dev/null
ctl wait_for_window title=Blink >/dev/null || fail "blink window"
# Default first: its wait window must contain (and ignore) at least one blink.
ctl wait_for_idle quiet_ms=400 timeout_ms=3000 | python3 -I -c "import json,sys; r=json.load(sys.stdin); sys.exit(0 if r['blinks_ignored'] >= 1 else 1)" \
	|| fail "idle with a blinking caret"
ctl wait_for_idle quiet_ms=400 strict=true timeout_ms=1000 >/dev/null 2>&1 && fail "strict idle should see the blinking caret"
ctl launch "{\"command\":[\"$CLIENT\",\"--animate\",\"--title\",\"Anim\",\"--size\",\"120x80\"]}" >/dev/null
ctl wait_for_window title=Anim >/dev/null || fail "anim window"
ctl wait_for_idle quiet_ms=400 timeout_ms=1000 >/dev/null 2>&1 && fail "animation must block idle"
for t in Blink Anim; do
	ID=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='$t'][0])")
	ctl close window_id=$ID >/dev/null
done
ctl wait_for_idle quiet_ms=300 timeout_ms=3000 >/dev/null || fail "idle after closing"

echo "test: subsurfaces, viewporter, single-pixel buffers"
ctl launch "{\"command\":[\"$CLIENT\",\"--subsurface\",\"--title\",\"Subsurfaces\",\"--size\",\"200x150\"]}" >/dev/null
ctl wait_for_window title=Subsurfaces >/dev/null || fail "subsurface window"
ctl wait_for_idle quiet_ms=200 >/dev/null
SWIN=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['title']=='Subsurfaces'][0])")
ctl --out "$WORK/sub.png" screenshot window_id=$SWIN >/dev/null
if [[ ${UPDATE_GOLDEN:-} == 1 || ! -f $GOLDEN/subsurfaces.png ]]; then cp "$WORK/sub.png" "$GOLDEN/subsurfaces.png"; echo "  updated golden subsurfaces.png"
else cmp -s "$WORK/sub.png" "$GOLDEN/subsurfaces.png" || { cp "$WORK/sub.png" /tmp/autode-subsurfaces.actual.png; fail "subsurfaces differ from golden"; }; fi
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
ctl wait_for_window title="Auto DE (autode-1, interactive)" match=exact timeout_ms=5000 >/dev/null || fail "nested window"
NWIN=$(ctl get_state | python3 -I -c "import json,sys; print([w['id'] for w in json.load(sys.stdin)['windows'] if w['app_id']=='autode'][0])")
ctl mouse_click target=window.$NWIN >/dev/null   # forwarded into the nested session
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl get_state | grep -q '"buttons":0' || fail "nested session state"
AUTODE_CTL=$XDG_RUNTIME_DIR/autode-1.ctl "$AUTODE" ctl quit >/dev/null
wait "$NESTED_PID" || fail "nested exit"

echo "test: quit"
ctl quit >/dev/null
wait "$SERVER_PID" || fail "server exit status"
SERVER_PID=

# X handshake on display :$1; prints the setup status (1 = accepted), or EOF/TIMEOUT.
x_hello() {
	python3 -I - "$1" "${2:-fs}" <<'PY'
import socket, struct, sys
n, kind = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(f"/tmp/.X11-unix/X{n}" if kind == "fs" else f"\0/tmp/.X11-unix/X{n}")
s.sendall(b"l\0" + struct.pack("<HHHH", 11, 0, 0, 0) + b"\0\0")
try:
    h = s.recv(8)
    print(h[0] if h else "EOF")
except ConnectionResetError:  # closed with our request unread: refused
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

	echo "test: X11 clipboard bridge (CLIPBOARD, INCR, UTF-8)"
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
	# Poll clipboard_get until its text equals the contents of a file ("null": no selection).
	wait_clip() {
		local tries=50
		while (( tries-- > 0 )); do
			ctl clipboard_get | python3 -I -c "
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
	timeout 2 "$AUTODE" ctl get_state >/dev/null || fail "get_state after the clipboard tests"
	for p in "${CLIP_PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
	for p in "${CLIP_PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
	ctl quit >/dev/null
	wait "$SERVER_PID" || fail "server exit status (xwayland)"
	SERVER_PID=
	[[ ! -e /tmp/.X$XN-lock && ! -e /tmp/.X11-unix/X$XN ]] || fail "lock or socket of :$XN left behind"
	pgrep -f "^Xwayland :$XN " >/dev/null && fail "Xwayland :$XN still running"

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
