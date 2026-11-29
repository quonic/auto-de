package server_test

// spawn, system children, per-client globals, abstract sockets, X display locks.

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "autode:server"
import wl "autode:wl"

read_all :: proc(fd: linux.Fd, allocator := context.temp_allocator) -> string {
	out: [dynamic]u8
	out.allocator = allocator
	buf: [256]u8
	for {
		n, err := linux.read(fd, buf[:])
		if err == .EINTR { continue }
		if err != .NONE || n == 0 { break }
		append(&out, ..buf[:n])
	}
	return string(out[:])
}

@(test)
spawn_keeps_fds :: proc(t: ^testing.T) {
	moved, same, hidden: [2]linux.Fd
	testing.expect(t, linux.pipe2(&moved, {.CLOEXEC}) == .NONE)
	testing.expect(t, linux.pipe2(&same, {.CLOEXEC}) == .NONE)
	testing.expect(t, linux.pipe2(&hidden, {.CLOEXEC}) == .NONE)
	// A single-digit target (for sh) that no fd above uses; sources may still collide with it.
	target := linux.Fd(9)
	for target == same[1] || target == hidden[1] { target -= 1 }
	script := fmt.tprintf("echo moved >&%d; echo same >&%d; test -e /dev/fd/%d || echo closed; echo out",
		target, same[1], hidden[1])
	res, ok := server.spawn("/bin/sh", {"sh", "-c", script}, nil, server.Spawn_Options {
		stdout = .Capture,
		keep_fds = {{fd = moved[1], target = target}, {fd = same[1], target = -1}},
	})
	testing.expect(t, ok)
	for fd in ([]linux.Fd{moved[1], same[1], hidden[1]}) { linux.close(fd) }
	if !ok { return }
	testing.expect_value(t, read_all(moved[0]), "moved\n")
	testing.expect_value(t, read_all(same[0]), "same\n")
	testing.expect_value(t, read_all(res.stdout), "closed\nout\n")
	testing.expect_value(t, res.stderr, linux.Fd(-1))
	for fd in ([]linux.Fd{moved[0], same[0], hidden[0], res.stdout}) { linux.close(fd) }
	status: u32
	linux.wait4(res.pid, &status, {}, nil) // may already be reaped by system_child_exit
}

exit_pid: linux.Pid
exit_code: int
exit_calls: int

@(test)
system_child_exit :: proc(t: ^testing.T) {
	on_exit :: proc(pid: linux.Pid, code: int) {
		exit_pid = pid
		exit_code = code
		exit_calls += 1
	}
	wait_exit :: proc(calls: int) -> bool {
		deadline := time.tick_now()
		for exit_calls < calls {
			server.reap_children()
			if time.tick_since(deadline) > 5 * time.Second { return false }
			time.sleep(5 * time.Millisecond)
		}
		return true
	}
	defer { delete(server.system_children); server.system_children = nil }

	pid, ok := server.spawn_system("test-helper", "/bin/sh", {"sh", "-c", "exit 3"}, nil, {}, on_exit)
	testing.expect(t, ok)
	testing.expect(t, server.find_child(int(pid)) == nil) // not an app: hidden from processes/kill
	testing.expect_value(t, len(server.system_children), 1)
	testing.expect(t, wait_exit(1))
	testing.expect_value(t, exit_pid, pid)
	testing.expect_value(t, exit_code, 3)
	testing.expect_value(t, len(server.system_children), 0)

	// Session exit kills system children too.
	pid, ok = server.spawn_system("sleeper", "/bin/sleep", {"sleep", "30"}, nil, {}, on_exit)
	testing.expect(t, ok)
	server.kill_children()
	testing.expect(t, wait_exit(2))
	testing.expect_value(t, exit_pid, pid)
	testing.expect_value(t, exit_code, -int(linux.Signal.SIGTERM))
}

// ---------------------------------------------------------------------------
// Per-client globals
// ---------------------------------------------------------------------------

seen_globals: [dynamic]string

registry_events := wl.Wl_Registry_Events {
	global = proc(obj: ^wl.Object, name: u32, interface: string, version: u32) {
		append(&seen_globals, strings.clone(interface, context.temp_allocator))
	},
}

// Send what the client queued, let the server answer, read the answer.
pump :: proc(c: ^server.Client, client: ^wl.Connection) {
	wl.connection_flush(client)
	wl.connection_read(c.conn, blocking = true)
	wl.connection_dispatch(c.conn)
	wl.connection_flush(c.conn)
	if !c.conn.dead {
		wl.connection_read(client, blocking = true)
		wl.connection_dispatch(client)
	}
}

@(test)
global_visibility :: proc(t: ^testing.T) {
	testing.expect(t, server.loop_init(&server.srv.loop))
	defer linux.close(server.srv.loop.epfd)
	only_xwayland :: proc(c: ^server.Client) -> bool { return c.is_xwayland }
	noop_bind :: proc(c: ^server.Client, obj: ^wl.Object) {}
	server.add_global(&wl.wl_compositor_interface, 6, noop_bind)
	hidden := server.add_global(&wl.wl_shm_interface, 1, noop_bind, only_xwayland)
	defer { delete(server.srv.globals); server.srv.globals = nil }
	defer { delete(server.srv.clients); server.srv.clients = nil }
	defer { delete(seen_globals); seen_globals = nil }

	list := proc(xwayland: bool, bind_hidden: u32) -> (seen: []string, error_message: string, pid: i32) {
		ours, theirs, ok := server.make_socketpair()
		if !ok { return }
		c := server.client_create(ours, 4242)
		c.is_xwayland = xwayland
		conn := wl.connection_create(theirs, .Client)
		clear(&seen_globals)
		registry := wl.wl_display_get_registry(conn.display)
		registry.handlers = &registry_events
		wl.wl_display_sync(conn.display)
		pump(c, conn)
		if bind_hidden != 0 {
			wl.wl_registry_bind(registry, bind_hidden, &wl.wl_shm_interface, 1)
			pump(c, conn)
		}
		seen = seen_globals[:]
		error_message = strings.clone(c.conn.error_message, context.temp_allocator)
		pid = c.pid
		server.loop_remove(&server.srv.loop, &c.watch)
		wl.connection_destroy(c.conn)
		wl.connection_destroy(conn)
		free(c)
		return
	}

	seen, err, pid := list(false, 0)
	testing.expect_value(t, pid, i32(4242))
	testing.expect_value(t, len(seen), 1)
	testing.expect(t, len(seen) == 1 && seen[0] == "wl_compositor")
	testing.expect_value(t, err, "")

	seen, err, _ = list(true, 0)
	testing.expect_value(t, len(seen), 2)

	// Binding a hidden global fails like binding one that does not exist.
	_, err, _ = list(false, hidden)
	testing.expect(t, strings.contains(err, fmt.tprintf("invalid global %d", hidden)), err)
}

// ---------------------------------------------------------------------------
// Sockets
// ---------------------------------------------------------------------------

@(test)
abstract_socket :: proc(t: ^testing.T) {
	name := fmt.tprintf("autode-test/X%d", linux.getpid())
	fd, ok := server.listen_unix_abstract(name)
	testing.expect(t, ok)
	if !ok { return }
	defer linux.close(fd)

	// The bound address is exactly "\0" + name: no padding.
	addr: linux.Sock_Addr_Un
	addr_len := u32(size_of(addr))
	intrinsics.syscall(linux.SYS_getsockname, uintptr(fd), uintptr(&addr), uintptr(&addr_len))
	testing.expect_value(t, addr_len, u32(2 + 1 + len(name)))
	testing.expect_value(t, addr.sun_path[0], u8(0))
	testing.expect_value(t, string(addr.sun_path[1:][:len(name)]), name)

	c, err := server.connect_unix(name, true)
	testing.expect_value(t, err, linux.Errno.NONE)
	peer, aerr := linux.accept(fd, &addr, {.CLOEXEC})
	testing.expect_value(t, aerr, linux.Errno.NONE)
	linux.close(peer)
	linux.close(c)

	_, again := server.listen_unix_abstract(name) // EADDRINUSE
	testing.expect(t, !again)
	_, err = server.connect_unix(fmt.tprintf("%s-other", name), true)
	testing.expect_value(t, err, linux.Errno.ECONNREFUSED)
}

write_file :: proc(path, text: string) {
	_ = os.write_entire_file(path, transmute([]u8)text)
}

@(test)
x_display_lock :: proc(t: ^testing.T) {
	base := fmt.tprintf("/tmp/autode-xlock-%d", linux.getpid())
	os.make_directory_all(fmt.tprintf("%s/.X11-unix", base))
	defer os.remove_all(base)

	write_file(fmt.tprintf("%s/.X1-lock", base), fmt.tprintf("%10d\n", 99999999)) // dead pid: stale
	write_file(fmt.tprintf("%s/.X2-lock", base), fmt.tprintf("%10d\n", linux.getpid())) // alive
	write_file(fmt.tprintf("%s/.X3-lock", base), "garbage\n") // unreadable: leave it alone
	live, ok := server.listen_unix(fmt.tprintf("%s/.X11-unix/X4", base)) // no lock, but listening
	testing.expect(t, ok)
	defer linux.close(live)
	// Socket file left behind. Bound but never listening: a child forked by a
	// parallel test may hold the fd for a moment, and must not make it look live.
	stale, _ := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .UNSPECIFIED)
	stale_addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	copy(stale_addr.sun_path[:], fmt.tprintf("%s/.X11-unix/X5", base))
	testing.expect_value(t, linux.bind(stale, &stale_addr), linux.Errno.NONE)
	linux.close(stale)

	d1, got1 := server.x_display_acquire(base)
	testing.expect(t, got1)
	testing.expect_value(t, d1.display, 1)
	data, _ := os.read_entire_file(d1.lock_path, context.temp_allocator)
	testing.expect_value(t, string(data), fmt.tprintf("%10d\n", linux.getpid()))
	testing.expect_value(t, len(data), 11)
	testing.expect_value(t, d1.socket_path, fmt.tprintf("%s/.X11-unix/X1", base))

	d2, got2 := server.x_display_acquire(base)
	testing.expect(t, got2)
	testing.expect_value(t, d2.display, 5)
	testing.expect(t, !os.exists(d2.socket_path)) // stale socket removed
	testing.expect(t, os.exists(fmt.tprintf("%s/.X3-lock", base)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/.X4-lock", base)))

	_, none := server.x_display_acquire(base, 2, 5)
	testing.expect(t, !none)

	lock1 := d1.lock_path
	lock1 = strings.clone(lock1, context.temp_allocator)
	server.x_display_release(&d1)
	server.x_display_release(&d2)
	testing.expect(t, !os.exists(lock1))
	testing.expect_value(t, d1.display, 0)

	d3, got3 := server.x_display_acquire(base)
	testing.expect(t, got3)
	testing.expect_value(t, d3.display, 1)
	server.x_display_release(&d3)
}
