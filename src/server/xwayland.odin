package server

// Xwayland: X11 apps through a rootless Xwayland child (opt-in: --xwayland or
// [session] xwayland = on).
//
// autode reserves an X display :N and listens on its sockets itself. The first
// X connection starts Xwayland (lazy start), which takes over the sockets:
//   WAYLAND_SOCKET  a socketpair; our end is a Client with is_xwayland set
//   -wm FD          the X11 window manager connection (xwm.odin)
//   -listenfd FD    the display sockets; Xwayland accepts the waiting client
//   -displayfd FD   Xwayland writes to it when it is ready
//   -shm            wl_shm buffers only (no glamor): CPU compositing, deterministic
// Xwayland runs until the session ends. If it dies, we listen again; if it dies
// before it was ready, X connections are refused from then on.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import wl "autode:wl"

Xwayland_State :: enum {
	Off,       // not enabled
	Listening, // display reserved, Xwayland not started
	Starting,  // Xwayland spawned, window manager not ready yet
	Ready,     // window manager set up
	Failed,    // Xwayland died before it was ready; X connections are refused
}

Xwayland :: struct {
	state:       Xwayland_State,
	exe:         string,
	display:     X_Display,
	name:        string, // ":N"
	listen:      [2]Watch, // filesystem and abstract socket (fd -1 if absent)
	pid:         linux.Pid,
	client:      ^Client, // Xwayland's Wayland connection
	ready_watch: Watch, // -displayfd pipe (fd -1 when closed)
}

xwl: Xwayland

X11_UNIX_DIR :: "/tmp/.X11-unix"

// Reserve the display, listen on it and advertise xwayland_shell_v1 to Xwayland.
xwayland_init :: proc() -> bool {
	exe, found := find_executable("Xwayland", context.temp_allocator)
	if !found {
		log("--xwayland: Xwayland not found in PATH")
		return false
	}
	xwl.exe = strings.clone(exe)
	// Normally present; it must be world-writable with the sticky bit.
	mode: linux.Mode = {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH, .ISVTX}
	if linux.mkdir(X11_UNIX_DIR, mode) == .NONE {
		linux.chmod(X11_UNIX_DIR, mode) // mkdir applies the umask
	}
	d, ok := x_display_acquire()
	if !ok {
		return false
	}
	xwl.display = d
	xwl.name = fmt.aprintf(":%d", d.display)
	fs_fd, fs_ok := listen_unix(d.socket_path)
	abs_fd, abs_ok := listen_unix_abstract(d.socket_path)
	if !fs_ok && !abs_ok {
		x_display_release(&xwl.display)
		return false
	}
	xwl.listen[0] = Watch{fd = fs_ok ? fs_fd : -1, callback = on_x_listen}
	xwl.listen[1] = Watch{fd = abs_ok ? abs_fd : -1, callback = on_x_listen}
	xwl.ready_watch.fd = -1
	add_global(&wl.xwayland_shell_v1_interface, 1, bind_xwayland_shell, proc(c: ^Client) -> bool {
		return c.is_xwayland
	})
	xwayland_listen()
	log("X display %s (Xwayland starts on the first connection)", xwl.name)
	return true
}

xwayland_shutdown :: proc() {
	if xwl.state == .Off {
		return
	}
	xwm_stop()
	if xwl.ready_watch.fd >= 0 {
		loop_remove(&srv.loop, &xwl.ready_watch)
		linux.close(xwl.ready_watch.fd)
		xwl.ready_watch.fd = -1
	}
	for &w in xwl.listen {
		if w.fd >= 0 {
			loop_remove(&srv.loop, &w)
			linux.close(w.fd)
			w.fd = -1
		}
	}
	x_display_release(&xwl.display) // Xwayland itself is stopped by kill_children
	xwl.state = .Off
}

// Environment entry for launched apps, or "" if Xwayland is off.
xwayland_display_env :: proc() -> string {
	if xwl.state == .Off {
		return ""
	}
	return strings.concatenate({"DISPLAY=", xwl.name}, context.temp_allocator)
}

xwayland_state_name :: proc() -> string {
	switch xwl.state {
	case .Off:       return "off"
	case .Listening: return "listening"
	case .Starting:  return "starting"
	case .Ready:     return "ready"
	case .Failed:    return "failed"
	}
	return ""
}

xwayland_listen :: proc() {
	xwl.state = .Listening
	for &w in xwl.listen {
		if w.fd >= 0 {
			loop_add(&srv.loop, &w, {.IN})
		}
	}
}

xwayland_unlisten :: proc() {
	for &w in xwl.listen {
		if w.fd >= 0 {
			loop_remove(&srv.loop, &w)
		}
	}
}

// A client is waiting on the display socket: start Xwayland, which accepts it.
// In the Failed state, refuse it instead of leaving it hanging.
on_x_listen :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	switch xwl.state {
	case .Listening:
		xwayland_unlisten()
		if !xwayland_start() {
			xwayland_fail()
		}
	case .Failed:
		for {
			addr: linux.Sock_Addr_Un
			fd, err := linux.accept(w.fd, &addr, {.CLOEXEC, .NONBLOCK})
			if err != .NONE {
				return
			}
			linux.close(fd)
		}
	case .Off, .Starting, .Ready:
	}
}

xwayland_fail :: proc() {
	log("Xwayland failed to start; X connections to %s are refused", xwl.name)
	xwl.state = .Failed
	for &w in xwl.listen {
		if w.fd >= 0 {
			loop_add(&srv.loop, &w, {.IN})
		}
	}
}

xwayland_start :: proc() -> bool {
	wl_ours, wl_theirs, ok1 := make_socketpair()
	if !ok1 {
		return false
	}
	wm_ours, wm_theirs, ok2 := make_socketpair()
	if !ok2 {
		linux.close(wl_ours)
		linux.close(wl_theirs)
		return false
	}
	ready: [2]linux.Fd
	if linux.pipe2(&ready, {.CLOEXEC, .NONBLOCK}) != .NONE {
		for fd in ([]linux.Fd{wl_ours, wl_theirs, wm_ours, wm_theirs}) {
			linux.close(fd)
		}
		return false
	}

	argv: [dynamic]string
	argv.allocator = context.temp_allocator
	keep: [dynamic]Spawn_Fd
	keep.allocator = context.temp_allocator
	append(&argv, "Xwayland", xwl.name, "-rootless", "-shm",
		"-wm", fmt.tprint(wm_theirs), "-displayfd", fmt.tprint(ready[1]))
	append(&keep, Spawn_Fd{wl_theirs, -1}, Spawn_Fd{wm_theirs, -1}, Spawn_Fd{ready[1], -1})
	for w in xwl.listen {
		if w.fd >= 0 {
			append(&argv, "-listenfd", fmt.tprint(w.fd))
			append(&keep, Spawn_Fd{w.fd, -1})
		}
	}
	env: [dynamic]string
	env.allocator = context.temp_allocator
	inherited, _ := os.environ(context.temp_allocator)
	for kv in inherited {
		switch env_key(kv) {
		case "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY", "XAUTHORITY":
			continue
		}
		append(&env, kv)
	}
	append(&env, fmt.tprintf("WAYLAND_SOCKET=%d", wl_theirs))

	pid, spawned := spawn_system("Xwayland", xwl.exe, argv[:], env[:], Spawn_Options {
		stdout = .Null,
		// Xwayland and xkbcomp are chatty; their output only helps when debugging.
		stderr = srv.debug ? .Inherit : .Null,
		keep_fds = keep[:],
		own_group = true,
	}, on_xwayland_exit)
	linux.close(wl_theirs)
	linux.close(wm_theirs)
	linux.close(ready[1])
	if !spawned {
		linux.close(wl_ours)
		linux.close(wm_ours)
		linux.close(ready[0])
		return false
	}
	xwl.pid = pid
	xwl.state = .Starting
	xwl.client = client_create(wl_ours, i32(pid))
	xwl.client.is_xwayland = true
	xwl.ready_watch = Watch{fd = ready[0], callback = on_xwayland_displayfd}
	loop_add(&srv.loop, &xwl.ready_watch, {.IN})
	// The setup request waits in the socket until Xwayland reads it.
	xwm_start(wm_ours)
	return true
}

// Xwayland writes the display number when it is ready. Only informative: the
// window manager connection drives the state. The number and its newline are
// two writes, and Xwayland exits if the second one fails, so the pipe stays
// open until the newline or the end of the file.
on_xwayland_displayfd :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	buf: [32]u8
	n, err := linux.read(w.fd, buf[:])
	if err == .EAGAIN || err == .EINTR {
		return
	}
	if n > 0 {
		if buf[n - 1] != '\n' {
			return
		}
		log("Xwayland (pid %d) is up on %s", xwl.pid, xwl.name)
	}
	loop_remove(&srv.loop, w)
	linux.close(w.fd)
	w.fd = -1
}

on_xwayland_exit :: proc(pid: linux.Pid, code: int) {
	if pid != xwl.pid || xwl.state == .Off {
		return
	}
	was_ready := xwl.state == .Ready
	xwl.pid = 0
	xwm_stop()
	if xwl.client != nil {
		xwl.client.conn.dead = true // destroyed in after_dispatch
		xwl.client = nil
	}
	if xwl.ready_watch.fd >= 0 {
		loop_remove(&srv.loop, &xwl.ready_watch)
		linux.close(xwl.ready_watch.fd)
		xwl.ready_watch.fd = -1
	}
	if was_ready {
		log("Xwayland exited (%d); it starts again on the next X connection", code)
		xwayland_listen()
	} else {
		xwayland_fail()
	}
}

// Called when any client goes away.
xwayland_client_destroyed :: proc(c: ^Client) {
	if xwl.client == c {
		xwl.client = nil
	}
}

// ---------------------------------------------------------------------------
// xwayland_shell_v1 (only the Xwayland client sees it)
// ---------------------------------------------------------------------------

bind_xwayland_shell :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &xwayland_shell_requests
}

xwayland_shell_requests := wl.Xwayland_Shell_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_xwayland_surface = proc(obj: ^wl.Object, id: ^wl.Object, surface: ^wl.Object) {
		s := surface_from(surface)
		if (s.role != .None && s.role != .Xwayland) || s.xwl_surface != nil {
			wl.post_error(obj, u32(wl.Xwayland_Shell_V1_Error.role), "surface already has a role")
			return
		}
		s.role = .Xwayland
		s.xwl_surface = id
		id.data = s
		id.handlers = &xwayland_surface_requests
		id.on_destroy = proc(obj: ^wl.Object) {
			if s := (^Surface)(obj.data); s != nil {
				s.xwl_surface = nil
			}
		}
	},
}

xwayland_surface_requests := wl.Xwayland_Surface_V1_Requests {
	// Double-buffered: the serial applies on the next wl_surface.commit.
	set_serial = proc(obj: ^wl.Object, serial_lo: u32, serial_hi: u32) {
		s := (^Surface)(obj.data)
		if s == nil {
			return
		}
		serial := u64(serial_hi) << 32 | u64(serial_lo)
		if serial == 0 {
			wl.post_error(obj, u32(wl.Xwayland_Surface_V1_Error.invalid_serial), "serial 0 is not valid")
			return
		}
		if s.xwl_serial != 0 {
			wl.post_error(obj, u32(wl.Xwayland_Surface_V1_Error.already_associated), "surface already has a serial")
			return
		}
		s.p_xwl_serial = serial
	},
	destroy = proc(obj: ^wl.Object) {},
}

// From surface_commit: apply a pending serial, then let the window manager
// map or unmap the paired X window.
xwayland_surface_commit :: proc(s: ^Surface) {
	if s.p_xwl_serial != 0 {
		s.xwl_serial = s.p_xwl_serial
		s.p_xwl_serial = 0
		xwm_surface_serial(s)
	}
	xwm_surface_committed(s)
}
