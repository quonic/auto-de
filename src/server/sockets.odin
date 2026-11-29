package server

// Socket and lock-file helpers for the X display (Xwayland). Nothing here is
// wired into the session yet.
//   listen_unix_abstract(name)        listening socket at "@name"
//   connect_unix(name, abstract)      blocking client socket
//   make_socketpair()                 a connected pair for a child's WAYLAND_SOCKET
//   x_display_acquire(base, first, last), x_display_release(d)

import "base:intrinsics"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

SOCK_CLOEXEC :: 0o2000000
SOCK_NONBLOCK :: 0o4000
SOCK_STREAM :: 1
AF_UNIX :: 1

// sockaddr_un with the length the kernel needs. For an abstract name the path
// starts with NUL and the length covers only the name (no padding, no
// terminator), which is why linux.bind (always size_of(T)) cannot be used.
unix_addr :: proc(name: string, abstract: bool) -> (addr: linux.Sock_Addr_Un, addr_len: u32, ok: bool) {
	addr.sun_family = .UNIX
	off := abstract ? 1 : 0
	room := len(addr.sun_path) - (abstract ? 0 : 1) // a path needs its NUL
	if off + len(name) > room {
		return {}, 0, false
	}
	copy(addr.sun_path[off:], name)
	addr_len = u32(int(offset_of(linux.Sock_Addr_Un, sun_path)) + off + len(name))
	if !abstract {
		addr_len += 1
	}
	return addr, addr_len, true
}

socket_bind :: proc(fd: linux.Fd, addr: ^linux.Sock_Addr_Un, addr_len: u32) -> linux.Errno {
	ret := intrinsics.syscall(linux.SYS_bind, uintptr(fd), uintptr(addr), uintptr(addr_len))
	return linux.Errno(-int(ret))
}

socket_connect :: proc(fd: linux.Fd, addr: ^linux.Sock_Addr_Un, addr_len: u32) -> linux.Errno {
	ret := intrinsics.syscall(linux.SYS_connect, uintptr(fd), uintptr(addr), uintptr(addr_len))
	return linux.Errno(-int(ret))
}

// Listen on the abstract socket "@name" (non-blocking, CLOEXEC).
listen_unix_abstract :: proc(name: string) -> (linux.Fd, bool) {
	addr, addr_len, ok := unix_addr(name, true)
	if !ok {
		log("socket name too long: @%s", name)
		return -1, false
	}
	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .UNSPECIFIED)
	if err != .NONE {
		log("socket: %v", err)
		return -1, false
	}
	if e := socket_bind(fd, &addr, addr_len); e != .NONE {
		log("bind @%s: %v", name, e)
		linux.close(fd)
		return -1, false
	}
	if e := linux.listen(fd, 128); e != .NONE {
		log("listen @%s: %v", name, e)
		linux.close(fd)
		return -1, false
	}
	return fd, true
}

// Connect to a Unix socket path, or to "@name" if abstract. Blocking, CLOEXEC.
connect_unix :: proc(name: string, abstract: bool) -> (linux.Fd, linux.Errno) {
	addr, addr_len, ok := unix_addr(name, abstract)
	if !ok {
		return -1, .ENAMETOOLONG
	}
	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .UNSPECIFIED)
	if err != .NONE {
		return -1, err
	}
	if e := socket_connect(fd, &addr, addr_len); e != .NONE {
		linux.close(fd)
		return -1, e
	}
	return fd, .NONE
}

// A connected stream pair. ours is non-blocking; both are CLOEXEC, so pass
// theirs to spawn in keep_fds.
make_socketpair :: proc() -> (ours, theirs: linux.Fd, ok: bool) {
	pair: [2]linux.Fd
	ret := intrinsics.syscall(linux.SYS_socketpair, AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, uintptr(&pair))
	if int(ret) < 0 {
		return -1, -1, false
	}
	flags, _ := linux.fcntl(pair[0], linux.F_GETFL)
	linux.fcntl(pair[0], linux.F_SETFL, flags + {.NONBLOCK})
	return pair[0], pair[1], true
}

// ---------------------------------------------------------------------------
// X display numbers
// ---------------------------------------------------------------------------

// A reserved X display :N. The lock file exists and holds our pid; the socket
// path is free (nothing listens on it or on its abstract twin).
X_Display :: struct {
	display:     int,
	lock_path:   string, // <base>/.X<N>-lock
	socket_path: string, // <base>/.X11-unix/X<N>, also the abstract name
}

// Reserve the lowest free display in first..<last. base_dir is "/tmp" outside
// tests; it is shared with every X server on the machine, so this follows the
// usual rules: O_EXCL lock file, "%10d\n" pid, stale if that pid is gone.
x_display_acquire :: proc(base_dir := "/tmp", first := 1, last := 32) -> (X_Display, bool) {
	n := first
	retries := 0
	for n < last {
		lock_path := fmt.tprintf("%s/.X%d-lock", base_dir, n)
		sock_path := fmt.tprintf("%s/.X11-unix/X%d", base_dir, n)
		lock_c := strings.clone_to_cstring(lock_path, context.temp_allocator)

		fd, err := linux.open(lock_c, {.WRONLY, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IRGRP, .IROTH})
		if err == .EEXIST {
			// Stale: remove it and try the same N again (bounded, in case of a race).
			if retries < 3 && x_lock_stale(lock_c) && linux.unlink(lock_c) == .NONE {
				retries += 1
				continue
			}
			n += 1
			retries = 0
			continue
		}
		if err != .NONE {
			log("cannot create %s: %v", lock_path, err)
			return {}, false
		}
		text := fmt.tprintf("%10d\n", linux.getpid())
		written, werr := linux.write(fd, transmute([]u8)text)
		linux.close(fd)
		if werr != .NONE || written != len(text) {
			linux.unlink(lock_c)
			log("cannot write %s: %v", lock_path, werr)
			return {}, false
		}

		// A server may listen without a lock file (or have lost it).
		sock_c := strings.clone_to_cstring(sock_path, context.temp_allocator)
		in_use := x_socket_in_use(sock_path, false) || x_socket_in_use(sock_path, true)
		if !in_use {
			e := linux.unlink(sock_c) // stale socket file
			in_use = e != .NONE && e != .ENOENT
		}
		if in_use {
			linux.unlink(lock_c)
			n += 1
			retries = 0
			continue
		}
		return X_Display{display = n, lock_path = strings.clone(lock_path), socket_path = strings.clone(sock_path)}, true
	}
	log("no free X display :%d..:%d", first, last - 1)
	return {}, false
}

// Remove the lock file and the socket file, and free the paths.
x_display_release :: proc(d: ^X_Display) {
	if d.lock_path != "" {
		linux.unlink(strings.clone_to_cstring(d.lock_path, context.temp_allocator))
	}
	if d.socket_path != "" {
		linux.unlink(strings.clone_to_cstring(d.socket_path, context.temp_allocator))
	}
	delete(d.lock_path)
	delete(d.socket_path)
	d^ = {}
}

// True only if the lock is well formed and its pid no longer exists. Anything
// else (unreadable, short, garbage, a live pid) means the display is taken.
x_lock_stale :: proc(lock_c: cstring) -> bool {
	fd, err := linux.open(lock_c, {.CLOEXEC})
	if err != .NONE {
		return false
	}
	buf: [11]u8
	n, rerr := linux.read(fd, buf[:])
	linux.close(fd)
	if rerr != .NONE || n != len(buf) {
		return false
	}
	pid, ok := strconv.parse_int(strings.trim_space(string(buf[:])), 10)
	if !ok || pid <= 0 || pid > int(max(i32)) {
		return false
	}
	return linux.kill(linux.Pid(pid), linux.Signal(0)) == .ESRCH
}

// Something accepts connections on this socket. ENOENT and ECONNREFUSED mean
// no; any other error (e.g. another user's socket) counts as yes.
x_socket_in_use :: proc(name: string, abstract: bool) -> bool {
	fd, err := connect_unix(name, abstract)
	if err == .NONE {
		linux.close(fd)
		return true
	}
	return err != .ENOENT && err != .ECONNREFUSED
}
