package server

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"

OUTPUT_CAP :: 256 * 1024 // keep the last 256 KiB of each stream

Output_Stream :: struct {
	watch: Watch,
	child: ^Child,
	data:  [dynamic]u8,
	open:  bool,
}

Child :: struct {
	pid:       linux.Pid,
	command:   []string,
	stdout:    Output_Stream,
	stderr:    Output_Stream,
	exited:    bool,
	exit_code: int, // exit status, or -signal if killed
	home:      string, // isolated HOME, if any
}

isolate_home_default: bool
session_dir: string // $XDG_RUNTIME_DIR/<display>.d, removed on exit
home_counter: int

// Create a fresh HOME (with XDG dirs) under the session directory.
make_isolated_home :: proc() -> (string, bool) {
	if session_dir == "" {
		session_dir = fmt.aprintf("%s/%s.d", srv.runtime_dir, srv.display_name)
	}
	home_counter += 1
	home := fmt.aprintf("%s/home-%d", session_dir, home_counter)
	for sub in ([]string{"", "/.config", "/.local/share", "/.local/state", "/.cache"}) {
		if err := os.make_directory_all(strings.concatenate({home, sub}, context.temp_allocator)); err != nil {
			log("cannot create %s%s: %v", home, sub, err)
			delete(home)
			return "", false
		}
	}
	return home, true
}

children: [dynamic]^Child
echo_app_output := true

// Environment variables that steer toolkits onto our display.
APP_ENV := []string {
	"GDK_BACKEND=wayland",
	"QT_QPA_PLATFORM=wayland",
	"SDL_VIDEODRIVER=wayland",
	"CLUTTER_BACKEND=wayland",
	"MOZ_ENABLE_WAYLAND=1",
	"ELECTRON_OZONE_PLATFORM_HINT=wayland",
	"_JAVA_AWT_WM_NONREPARENTING=1",
	"XDG_CURRENT_DESKTOP=AutoDE",
	"XDG_SESSION_TYPE=wayland",
	// GTK 4 defaults to Vulkan, whose linear dmabufs the CPU cannot map on some drivers (amdgpu)
	"GSK_RENDERER=gl",
}

// Toolkit settings for `launch x11=true` (they replace APP_ENV entries).
X11_APP_ENV := []string {
	"GDK_BACKEND=x11",
	"QT_QPA_PLATFORM=xcb",
	"SDL_VIDEODRIVER=x11",
	"CLUTTER_BACKEND=x11",
	"MOZ_ENABLE_WAYLAND=0",
	"ELECTRON_OZONE_PLATFORM_HINT=x11",
}

// Variables removed from the inherited environment.
STRIP_ENV := []string {
	"WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY", "GDK_BACKEND", "GSK_RENDERER", "QT_QPA_PLATFORM",
	"SDL_VIDEODRIVER", "CLUTTER_BACKEND", "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE",
	"XDG_SESSION_DESKTOP", "DESKTOP_SESSION",
	// leaked from whatever launched autode (IDEs, launchers, terminals)
	"CHROME_DESKTOP", "ELECTRON_RUN_AS_NODE", "ELECTRON_NO_ATTACH_CONSOLE", "GIO_LAUNCHED_DESKTOP_FILE",
	"GIO_LAUNCHED_DESKTOP_FILE_PID", "BAMF_DESKTOP_FILE_HINT", "DESKTOP_STARTUP_ID", "XDG_ACTIVATION_TOKEN",
	"AUTODE_CTL", "XAUTHORITY", // our Xwayland needs no auth
	// the host's HiDPI settings: apps take the scale from our wl_output (launch env can set them)
	"GDK_SCALE", "GDK_DPI_SCALE", "QT_SCALE_FACTOR", "QT_SCREEN_SCALE_FACTORS", "QT_AUTO_SCREEN_SCALE_FACTOR",
	"ELM_SCALE",
}

env_key :: proc(kv: string) -> string {
	i := strings.index_byte(kv, '=')
	return i < 0 ? kv : kv[:i]
}

// x11: the app gets no WAYLAND_DISPLAY, so it can only use Xwayland.
build_env :: proc(extra: []string, allocator := context.temp_allocator, x11 := false) -> []string {
	out: [dynamic]string
	out.allocator = allocator
	inherited, _ := os.environ(allocator)
	outer: for kv in inherited {
		k := env_key(kv)
		for s in STRIP_ENV {
			if k == s { continue outer }
		}
		for e in extra {
			if env_key(e) == k { continue outer }
		}
		append(&out, kv)
	}
	if !x11 {
		append(&out, strings.concatenate({"WAYLAND_DISPLAY=", srv.display_name}, allocator))
	}
	if d := xwayland_display_env(); d != "" {
		has_display := false
		for e in extra {
			if env_key(e) == "DISPLAY" { has_display = true }
		}
		if !has_display {
			append(&out, strings.clone(d, allocator))
		}
	}
	base: for kv in APP_ENV {
		for e in extra {
			if env_key(e) == env_key(kv) { continue base }
		}
		append(&out, kv)
	}
	append(&out, ..extra)
	return out[:]
}

find_executable :: proc(name: string, allocator := context.temp_allocator) -> (string, bool) {
	if strings.contains_rune(name, '/') {
		return name, os.exists(name)
	}
	path, _ := os.lookup_env("PATH", allocator)
	for dir in strings.split(path, ":", allocator) {
		if dir == "" { continue }
		full := strings.concatenate({dir, "/", name}, allocator)
		if os.exists(full) && !os.is_dir(full) {
			return full, true
		}
	}
	return "", false
}

to_cstrings :: proc(list: []string, allocator := context.temp_allocator) -> [^]cstring {
	out := make([]cstring, len(list) + 1, allocator)
	for s, i in list {
		out[i] = strings.clone_to_cstring(s, allocator)
	}
	out[len(list)] = nil
	return raw_data(out)
}

// Start an app on our display. stdout/stderr are captured (see app_output).
// x11: force X11 toolkits and hide the Wayland display (needs Xwayland).
launch_app :: proc(command: []string, extra_env: []string, isolate_home := false, cwd := "", x11 := false) -> (pid: int, ok: bool) {
	exe, found := find_executable(command[0])
	if !found {
		log("launch: %s not found", command[0])
		return 0, false
	}
	env_extra: [dynamic]string
	env_extra.allocator = context.temp_allocator
	home := ""
	if isolate_home {
		h, made := make_isolated_home()
		if !made {
			return 0, false
		}
		home = h
		append(&env_extra,
			strings.concatenate({"HOME=", h}, context.temp_allocator),
			strings.concatenate({"XDG_CONFIG_HOME=", h, "/.config"}, context.temp_allocator),
			strings.concatenate({"XDG_DATA_HOME=", h, "/.local/share"}, context.temp_allocator),
			strings.concatenate({"XDG_STATE_HOME=", h, "/.local/state"}, context.temp_allocator),
			strings.concatenate({"XDG_CACHE_HOME=", h, "/.cache"}, context.temp_allocator))
	}
	if x11 {
		// Before extra_env, so the caller's env still wins.
		outer: for kv in X11_APP_ENV {
			for e in extra_env {
				if env_key(e) == env_key(kv) { continue outer }
			}
			append(&env_extra, kv)
		}
	}
	append(&env_extra, ..extra_env)

	res, spawned := spawn(exe, command, build_env(env_extra[:], x11 = x11), Spawn_Options {
		cwd = cwd,
		stdout = .Capture,
		stderr = .Capture,
		own_group = true, // so kill() reaches helpers too
	})
	if !spawned {
		return 0, false
	}
	c := new(Child)
	c.pid = res.pid
	c.home = home
	c.command = make([]string, len(command))
	for s, i in command {
		c.command[i] = strings.clone(s)
	}
	stream_init(&c.stdout, c, res.stdout)
	stream_init(&c.stderr, c, res.stderr)
	append(&children, c)
	log("launched pid %d: %v", res.pid, command)
	return int(res.pid), true
}

// ---------------------------------------------------------------------------
// spawn: fork + exec, shared by apps, system children and ffmpeg
// ---------------------------------------------------------------------------

Spawn_Stdio :: enum {
	Null,    // /dev/null
	Inherit, // our own fd
	Capture, // a pipe; the read end is returned in Spawn_Result
}

// An fd that stays open across exec. target < 0 keeps its number, otherwise it
// is dup2-ed to target (a target may be another entry's source number).
Spawn_Fd :: struct {
	fd:     linux.Fd,
	target: linux.Fd,
}

Spawn_Options :: struct {
	cwd:       string, // "" = ours
	stdin:     Spawn_Stdio, // .Capture is treated as .Null
	stdout:    Spawn_Stdio,
	stderr:    Spawn_Stdio,
	keep_fds:  []Spawn_Fd, // at most MAX_KEEP_FDS; applied after stdio, so a target of 0..2 overrides it
	own_group: bool, // setpgid(0, 0): kill(-pid) reaches the whole tree
}

MAX_KEEP_FDS :: 16

Spawn_Result :: struct {
	pid:    linux.Pid,
	stdout: linux.Fd, // read end (CLOEXEC, blocking) if captured, else -1
	stderr: linux.Fd,
}

// Fork and exec exe with argv/envp. All inputs are converted before fork, so the
// child only makes async-signal-safe syscalls. The caller reaps the pid.
spawn :: proc(exe: string, argv: []string, envp: []string, opts: Spawn_Options) -> (res: Spawn_Result, ok: bool) {
	exe_c := strings.clone_to_cstring(exe, context.temp_allocator)
	argv_c := to_cstrings(argv)
	envp_c := to_cstrings(envp)
	cwd_c := opts.cwd != "" ? strings.clone_to_cstring(opts.cwd, context.temp_allocator) : nil
	if len(opts.keep_fds) > MAX_KEEP_FDS {
		return {}, false
	}
	// Sources are first moved above every target, so no dup2 clobbers a later source.
	above := linux.Fd(3)
	for k in opts.keep_fds {
		above = max(above, k.target + 1)
	}

	pipes := [2][2]linux.Fd{{-1, -1}, {-1, -1}} // stdout, stderr
	close_pipes :: proc(pipes: ^[2][2]linux.Fd) {
		for &p in pipes {
			for fd in p {
				if fd >= 0 { linux.close(fd) }
			}
		}
	}
	modes := [2]Spawn_Stdio{opts.stdout, opts.stderr}
	for m, i in modes {
		if m == .Capture && linux.pipe2(&pipes[i], {.CLOEXEC}) != .NONE {
			close_pipes(&pipes)
			return {}, false
		}
	}

	// Block every signal across fork, so none reaches a handler we inherited
	// before the child resets it (a SIGTERM there would be lost).
	all, old: linux.Sig_Set
	for &w in all { w = ~uint(0) }
	linux.rt_sigprocmask(.SIG_SETMASK, &all, &old)
	pid, ferr := linux.fork()
	if pid != 0 || ferr != .NONE {
		linux.rt_sigprocmask(.SIG_SETMASK, &old, nil)
	}
	if ferr != .NONE {
		close_pipes(&pipes)
		return {}, false
	}
	if pid == 0 {
		// Child: only async-signal-safe syscalls from here on.
		dfl := linux.Sig_Action{special = .SIG_DFL}
		for sig in 1 ..< 32 { // incl. SIGPIPE: we ignore it, the app should not
			linux.rt_sigaction(linux.Signal(sig), &dfl, nil) // fails harmlessly for KILL/STOP
		}
		empty: linux.Sig_Set
		linux.rt_sigprocmask(.SIG_SETMASK, &empty, nil)
		if opts.own_group {
			linux.setpgid(0, 0)
		}
		devnull, _ := linux.open("/dev/null", {.RDWR, .CLOEXEC})
		if opts.stdin != .Inherit {
			linux.dup2(devnull, 0)
		}
		for m, i in modes {
			target := linux.Fd(i + 1)
			switch m {
			case .Null:    linux.dup2(devnull, target)
			case .Capture: linux.dup2(pipes[i][1], target)
			case .Inherit:
			}
		}
		moved: [MAX_KEEP_FDS]linux.Fd
		for k, i in opts.keep_fds {
			moved[i] = k.fd
			if k.target >= 0 && k.target != k.fd {
				moved[i], _ = linux.fcntl(k.fd, linux.F_DUPFD_CLOEXEC, above)
			}
		}
		for k, i in opts.keep_fds {
			if k.target < 0 || k.target == k.fd {
				linux.fcntl(k.fd, linux.F_SETFD, linux.Fd(0)) // clear FD_CLOEXEC
			} else {
				linux.dup2(moved[i], k.target) // the new fd has no FD_CLOEXEC
			}
		}
		if cwd_c != nil && linux.chdir(cwd_c) != .NONE {
			linux.exit(126)
		}
		linux.execve(exe_c, argv_c, envp_c)
		linux.exit(127)
	}

	res = {pid = pid, stdout = pipes[0][0], stderr = pipes[1][0]}
	for p in pipes {
		if p[1] >= 0 { linux.close(p[1]) }
	}
	return res, true
}

// ---------------------------------------------------------------------------
// System children: helpers the session runs itself (Xwayland). They are not
// listed in `processes`, `kill` cannot reach them, and on_exit runs when they
// are reaped. They are killed on session exit like apps.
// ---------------------------------------------------------------------------

System_Child :: struct {
	pid:       linux.Pid,
	name:      string,
	own_group: bool,
	on_exit:   proc(pid: linux.Pid, code: int), // code: exit status, or -signal
}

system_children: [dynamic]^System_Child

spawn_system :: proc(name: string, exe: string, argv: []string, envp: []string, opts: Spawn_Options,
	on_exit: proc(pid: linux.Pid, code: int) = nil) -> (pid: linux.Pid, ok: bool) {
	o := opts
	if o.stdout == .Capture { o.stdout = .Inherit } // nobody would read the pipe
	if o.stderr == .Capture { o.stderr = .Inherit }
	res, spawned := spawn(exe, argv, envp, o)
	if !spawned {
		log("%s: spawn %s failed", name, exe)
		return 0, false
	}
	sc := new(System_Child)
	sc^ = {pid = res.pid, name = strings.clone(name), own_group = o.own_group, on_exit = on_exit}
	append(&system_children, sc)
	log("started %s (pid %d)", name, res.pid)
	return res.pid, true
}

find_system_child :: proc(pid: linux.Pid) -> (int, ^System_Child) {
	for sc, i in system_children {
		if sc.pid == pid {
			return i, sc
		}
	}
	return -1, nil
}

stream_init :: proc(s: ^Output_Stream, c: ^Child, fd: linux.Fd) {
	flags, _ := linux.fcntl(fd, linux.F_GETFL)
	linux.fcntl(fd, linux.F_SETFL, flags + {.NONBLOCK})
	s.child = c
	s.open = true
	s.watch = Watch{fd = fd, data = s, callback = on_child_output}
	loop_add(&srv.loop, &s.watch, {.IN})
}

stream_close :: proc(s: ^Output_Stream) {
	if s.open {
		loop_remove(&srv.loop, &s.watch)
		linux.close(s.watch.fd)
		s.open = false
	}
}

on_child_output :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	s := (^Output_Stream)(w.data)
	buf: [8192]u8
	for {
		n, err := linux.read(w.fd, buf[:])
		if err == .EAGAIN {
			return
		}
		if err != .NONE || n == 0 {
			stream_close(s)
			return
		}
		append(&s.data, ..buf[:n])
		if len(s.data) > OUTPUT_CAP {
			remove_range(&s.data, 0, len(s.data) - OUTPUT_CAP)
		}
		if echo_app_output {
			linux.write(2, buf[:n])
		}
	}
}

find_child :: proc(pid: int) -> ^Child {
	for c in children {
		if int(c.pid) == pid {
			return c
		}
	}
	return nil
}

reap_children :: proc() {
	for {
		status: u32
		pid, err := linux.wait4(-1, &status, {.WNOHANG}, nil)
		if err != .NONE || pid <= 0 {
			return
		}
		code := status & 0x7f == 0 ? int((status >> 8) & 0xff) : -int(status & 0x7f)
		if c := find_child(int(pid)); c != nil {
			c.exited = true
			c.exit_code = code
			log("pid %d exited (%d)", pid, c.exit_code)
		} else if i, sc := find_system_child(pid); sc != nil {
			ordered_remove(&system_children, i)
			log("%s (pid %d) exited (%d)", sc.name, pid, code)
			if sc.on_exit != nil {
				sc.on_exit(pid, code)
			}
			delete(sc.name)
			free(sc)
		} else {
			record_child_exited(pid, code)
		}
	}
}

kill_children :: proc() {
	for c in children {
		if !c.exited {
			linux.kill(-c.pid, .SIGTERM) // whole process group
		}
		stream_close(&c.stdout)
		stream_close(&c.stderr)
	}
	for sc in system_children {
		linux.kill(sc.own_group ? -sc.pid : sc.pid, .SIGTERM)
	}
}
