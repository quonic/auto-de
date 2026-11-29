// Client side: connect to an X display (":N" from $DISPLAY) over its Unix
// socket in /tmp/.X11-unix. No authentication: Xwayland under autode runs
// without an auth file. Used by test clients, not by the window manager
// (which gets its fd from Xwayland -wm).
package x11

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

// The display number of ":N" or ":N.S"; -1 if `display` is not a local display.
parse_display :: proc(display: string) -> int {
	s := display
	if strings.has_prefix(s, "unix:") {
		s = s[4:]
	}
	if !strings.has_prefix(s, ":") {
		return -1
	}
	s = s[1:]
	if i := strings.index_byte(s, '.'); i >= 0 {
		s = s[:i]
	}
	n, ok := strconv.parse_int(s, 10)
	if !ok || n < 0 {
		return -1
	}
	return n
}

// Connect (non-blocking) and queue the setup request. `display` defaults to $DISPLAY.
connect_display :: proc(display := "") -> (^Connection, bool) {
	name := display
	if name == "" {
		name = os.get_env("DISPLAY", context.temp_allocator)
	}
	n := parse_display(name)
	if n < 0 {
		return nil, false
	}
	path := fmt.tprintf("/tmp/.X11-unix/X%d", n)
	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .UNSPECIFIED)
	if err != .NONE {
		return nil, false
	}
	addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	copy(addr.sun_path[:len(addr.sun_path) - 1], path)
	// A local stream connect completes or fails at once, even non-blocking.
	if e := linux.connect(fd, &addr); e != .NONE && e != .EINPROGRESS {
		linux.close(fd)
		return nil, false
	}
	return connection_create(fd), true
}
