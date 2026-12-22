package server

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "autode:render"
import wl "autode:wl"

Options :: struct {
	width:   int, // --size: the one output when outputs is empty
	height:  int,
	outputs: []Output_Spec, // --output or [output.N]
	debug:   bool, // log wayland traffic
	quiet:   bool, // don't echo app output to stderr
	command: []string, // app to launch at startup
	apps:    []App_Entry, // start menu entries
	clock:   string, // fixed clock text ("" = real time)
	isolate_home: bool, // launch every app with a fresh, empty HOME
	nested:      bool, // show the session in a window on the host desktop
	interactive: bool, // nested: forward host input into the session
	view_single: bool, // nested: one host window that shows one output at a time
	xwayland:    bool, // run X11 apps through Xwayland (started on the first X connection)
	xwayland_native: bool, // X native mode: X apps render at the physical size (xwm_scale.odin)
	scale120:    int,  // output scale in 120ths (0 = 1)
}

Global :: struct {
	name:    u32,
	iface:   ^wl.Interface,
	version: u32,
	bind:    proc(client: ^Client, obj: ^wl.Object),
	visible: proc(client: ^Client) -> bool, // nil = every client sees it
	data:    rawptr, // given to the bound object as its data (a wl_output's Output)
	removed: bool,   // withdrawn (remove_global); a late bind gets an inert object
}

Client :: struct {
	conn:       ^wl.Connection,
	watch:      Watch,
	pid:        i32,
	want_write: bool,
	is_xwayland: bool, // our own Xwayland, connected through a socketpair
}

Server :: struct {
	loop:           Loop,
	runtime_dir:    string,
	display_name:   string,
	socket_path:    string,
	lock_path:      string,
	lock_fd:        linux.Fd,
	listen_watch:   Watch,
	signal_watch:   Watch,
	frame_watch:    Watch,
	frame_armed:    bool,
	clients:        [dynamic]^Client,
	globals:        [dynamic]Global, // never shrinks, so global names are not reused
	registries:     [dynamic]^wl.Object, // every client's wl_registry (new and removed globals)
	debug:          bool,

	outputs:        [dynamic]^Output, // the first is the primary output; see output.odin
	xwayland_native: bool, // X native mode (--xwayland-native); see xwm_scale.odin
	frame_count:    u64,
	last_commit_ns: i64,   // any commit
	last_activity_ns: i64, // last commit that changed pixels meaningfully (see activity.odin)
	blinks_ignored: u64,   // caret-blink style toggles seen (not counted as activity)

	surfaces:       [dynamic]^Surface,
	windows:        [dynamic]^Window, // stacking order, bottom first
	overlays:       [dynamic]Overlay, // popups etc., stacking order, bottom first
	next_window_id: u32,
	serial:         u32,

	control:        Control,
	quit:           bool,
}

srv: Server

next_serial :: proc() -> u32 {
	srv.serial += 1
	return srv.serial
}

log :: proc(format: string, args: ..any) {
	fmt.eprintf("[autode] ")
	fmt.eprintfln(format, ..args)
}

// ---------------------------------------------------------------------------
// Startup / shutdown
// ---------------------------------------------------------------------------

run :: proc(opts: Options) -> int {
	specs := opts.outputs
	if len(specs) == 0 {
		specs = []Output_Spec{{w = opts.width, h = opts.height}}
	}
	rects, scales, lerr := output_layout(specs, opts.scale120 > 0 ? opts.scale120 : render.SCALE_1)
	if lerr != "" {
		log("%s", lerr)
		return 2
	}
	if opts.xwayland_native {
		for s in scales {
			if s != scales[0] {
				log("%s", X_NATIVE_ONE_SCALE)
				return 2
			}
		}
	}
	for r, i in rects {
		output_create(r, scales[i])
	}
	srv.debug = opts.debug
	srv.xwayland_native = opts.xwayland_native
	echo_app_output = !opts.quiet

	dir, found := os.lookup_env("XDG_RUNTIME_DIR", context.allocator)
	if !found || dir == "" {
		log("XDG_RUNTIME_DIR is not set")
		return 1
	}
	srv.runtime_dir = dir

	if !loop_init(&srv.loop) {
		log("epoll_create failed")
		return 1
	}
	if !open_display_socket() {
		return 1
	}
	if !setup_signals() || !setup_frame_timer() {
		return 1
	}
	register_globals()
	isolate_home_default = opts.isolate_home
	if !seat_init() || !shell_init(opts.apps, opts.clock) || !jobs_init() || !waits_init() {
		return 1
	}
	if !control_init() {
		cleanup()
		return 1
	}
	if opts.nested && !nested_init(opts.interactive, opts.view_single) {
		cleanup()
		return 1
	}
	if opts.xwayland && !xwayland_init() {
		cleanup()
		return 1
	}

	po := primary_output()
	log("display %s  control %s  output %dx%d scale %s", srv.display_name, srv.control.path, po.rect.w, po.rect.h, scale_text(po.scale120))
	for o in srv.outputs[1:] {
		log("output %s %dx%d+%d+%d scale %s", o.name, o.rect.w, o.rect.h, o.rect.x, o.rect.y, scale_text(o.scale120))
	}
	// Machine-readable line for wrappers (autode mcp, test scripts).
	ready := fmt.tprintf("AUTODE_READY display=%s control=%s", srv.display_name, srv.control.path)
	if xwl.state != .Off {
		ready = fmt.tprintf("%s xdisplay=%s", ready, xwl.name)
	}
	if po.scale120 != render.SCALE_1 {
		ready = fmt.tprintf("%s scale=%s", ready, scale_text(po.scale120))
	}
	if len(srv.outputs) > 1 {
		ready = fmt.tprintf("%s outputs=%d", ready, len(srv.outputs))
	}
	fmt.println(ready)
	os.flush(os.stdout)

	if len(opts.command) > 0 {
		if _, ok := launch_app(opts.command, nil, opts.isolate_home); !ok {
			log("failed to launch %v", opts.command)
		}
	}

	// The first frame: without it a session with no clients shows a black screen.
	damage_all()
	for !srv.quit {
		loop_run_once(&srv.loop, -1)
		after_dispatch()
		free_all(context.temp_allocator)
	}
	cleanup()
	return 0
}

// Flush every client, destroy dead ones, reap children.
after_dispatch :: proc() {
	for i := len(srv.clients) - 1; i >= 0; i -= 1 {
		c := srv.clients[i]
		client_flush(c)
		if c.conn.dead {
			client_destroy(c)
		}
	}
	control_flush_all()
	xwm_flush()
	pipe_writers_sweep()
	xsel_sweep()
	reap_children()
	nested_tick()
}

cleanup :: proc() {
	for len(srv.clients) > 0 {
		client_destroy(srv.clients[len(srv.clients) - 1])
	}
	record_abort()
	pipe_writers_shutdown()
	xwayland_shutdown()
	control_shutdown()
	if srv.socket_path != "" {
		linux.unlink(strings.clone_to_cstring(srv.socket_path, context.temp_allocator))
	}
	if srv.lock_path != "" {
		linux.unlink(strings.clone_to_cstring(srv.lock_path, context.temp_allocator))
	}
	kill_children()
	if session_dir != "" {
		os.remove_all(session_dir)
	}
}

open_display_socket :: proc() -> bool {
	for n in 0 ..< 32 {
		name := fmt.aprintf("autode-%d", n)
		lock_path := fmt.aprintf("%s/%s.lock", srv.runtime_dir, name)
		sock_path := fmt.aprintf("%s/%s", srv.runtime_dir, name)

		lfd, err := linux.open(strings.clone_to_cstring(lock_path, context.temp_allocator),
			{.CREAT, .CLOEXEC, .RDWR}, {.IRUSR, .IWUSR})
		if err != .NONE {
			log("cannot open %s: %v", lock_path, err)
			return false
		}
		if linux.flock(lfd, {.EX, .NB}) != .NONE {
			linux.close(lfd)
			continue // in use
		}
		linux.unlink(strings.clone_to_cstring(sock_path, context.temp_allocator))
		fd, ok := listen_unix(sock_path)
		if !ok {
			linux.close(lfd)
			return false
		}
		srv.display_name = name
		srv.lock_path = lock_path
		srv.lock_fd = lfd
		srv.socket_path = sock_path
		srv.listen_watch = Watch{fd = fd, callback = on_listen}
		loop_add(&srv.loop, &srv.listen_watch, {.IN})
		return true
	}
	log("no free display name autode-0..31")
	return false
}

listen_unix :: proc(path: string) -> (linux.Fd, bool) {
	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .UNSPECIFIED)
	if err != .NONE {
		log("socket: %v", err)
		return -1, false
	}
	addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	if len(path) >= len(addr.sun_path) {
		log("socket path too long: %s", path)
		return -1, false
	}
	copy(addr.sun_path[:], path)
	if e := linux.bind(fd, &addr); e != .NONE {
		log("bind %s: %v", path, e)
		linux.close(fd)
		return -1, false
	}
	if e := linux.listen(fd, 128); e != .NONE {
		log("listen %s: %v", path, e)
		linux.close(fd)
		return -1, false
	}
	return fd, true
}

SIGNALFD_INFO_SIZE :: 128

setup_signals :: proc() -> bool {
	mask: linux.Sig_Set
	for sig in ([]linux.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGCHLD}) {
		bit := uint(sig) - 1
		mask[bit / (8 * size_of(uint))] |= 1 << (bit % (8 * size_of(uint)))
	}
	linux.rt_sigprocmask(.SIG_BLOCK, &mask, nil)
	// SIGPIPE: we always use MSG_NOSIGNAL, but child pipes may still raise it.
	ignore := linux.Sig_Action{special = .SIG_IGN}
	linux.rt_sigaction(.SIGPIPE, &ignore, nil)

	SFD_CLOEXEC :: 0o2000000
	SFD_NONBLOCK :: 0o4000
	ret := intrinsics.syscall(linux.SYS_signalfd4, ~uintptr(0), uintptr(&mask), size_of(linux.Sig_Set), SFD_CLOEXEC | SFD_NONBLOCK)
	if int(ret) < 0 {
		log("signalfd failed")
		return false
	}
	srv.signal_watch = Watch {
		fd = linux.Fd(ret),
		callback = proc(w: ^Watch, events: linux.EPoll_Event_Set) {
			for {
				info: [SIGNALFD_INFO_SIZE]u8
				n, err := linux.read(w.fd, info[:])
				if err != .NONE || n < SIGNALFD_INFO_SIZE {
					return
				}
				signo := (^u32)(&info[0])^ // signalfd_siginfo.ssi_signo
				if signo == u32(linux.Signal.SIGCHLD) {
					reap_children() // also runs after every dispatch
				} else {
					srv.quit = true
				}
			}
		},
	}
	return loop_add(&srv.loop, &srv.signal_watch, {.IN})
}

// ---------------------------------------------------------------------------
// Clients
// ---------------------------------------------------------------------------

on_listen :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	for {
		addr: linux.Sock_Addr_Un
		fd, err := linux.accept(w.fd, &addr, {.CLOEXEC, .NONBLOCK})
		if err != .NONE {
			return
		}
		client_create(fd)
	}
}

Ucred :: struct {
	pid: i32,
	uid: u32,
	gid: u32,
}

// Wrap a connected socket (accepted, or our end of a socketpair) in a client.
// pid != 0 overrides SO_PEERCRED, which reports our own pid for a socketpair.
client_create :: proc(fd: linux.Fd, pid: i32 = 0) -> ^Client {
	flags, _ := linux.fcntl(fd, linux.F_GETFL)
	if .NONBLOCK not_in flags {
		linux.fcntl(fd, linux.F_SETFL, flags + {.NONBLOCK})
	}
	c := new(Client)
	c.conn = wl.connection_create(fd, .Server)
	c.conn.user_data = c
	c.conn.debug = srv.debug
	c.conn.display.handlers = &display_requests
	cred: Ucred
	cred_len := u32(size_of(Ucred))
	intrinsics.syscall(linux.SYS_getsockopt, uintptr(fd), uintptr(linux.SOL_SOCKET), uintptr(linux.Socket_Option.PEERCRED),
		uintptr(&cred), uintptr(&cred_len))
	c.pid = pid != 0 ? pid : cred.pid
	c.watch = Watch{fd = fd, data = c, callback = on_client_event}
	loop_add(&srv.loop, &c.watch, {.IN})
	append(&srv.clients, c)
	return c
}

client_of :: proc(obj: ^wl.Object) -> ^Client {
	return (^Client)(obj.conn.user_data)
}

on_client_event :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	c := (^Client)(w.data)
	if .IN in events {
		if !wl.connection_read(c.conn) {
			c.conn.dead = true
		}
		wl.connection_dispatch(c.conn)
	}
	if .HUP in events || .ERR in events {
		c.conn.dead = true
	}
	// Flushing (and destruction) happens in after_dispatch.
}

client_flush :: proc(c: ^Client) {
	ok, pending := wl.connection_flush(c.conn)
	if !ok {
		c.conn.dead = true
		return
	}
	if pending != c.want_write {
		c.want_write = pending
		loop_modify(&srv.loop, &c.watch, pending ? {.IN, .OUT} : {.IN})
	}
}

client_destroy :: proc(c: ^Client) {
	if c.conn.error_message != "" {
		log("client pid %d: %s", c.pid, c.conn.error_message)
	}
	xwayland_client_destroyed(c)
	loop_remove(&srv.loop, &c.watch)
	wl.connection_destroy(c.conn)
	for cl, i in srv.clients {
		if cl == c {
			ordered_remove(&srv.clients, i)
			break
		}
	}
	free(c)
	damage_all()
}

// ---------------------------------------------------------------------------
// wl_display / wl_registry
// ---------------------------------------------------------------------------

// visible: optional filter, for a global only one client may see (xwayland_shell_v1).
add_global :: proc(iface: ^wl.Interface, version: u32, bind: proc(client: ^Client, obj: ^wl.Object),
	visible: proc(client: ^Client) -> bool = nil, data: rawptr = nil) -> u32 {
	name := u32(len(srv.globals) + 1)
	append(&srv.globals, Global{name = name, iface = iface, version = version, bind = bind, visible = visible, data = data})
	return name
}

global_visible :: proc(g: Global, client: ^Client) -> bool {
	return !g.removed && (g.visible == nil || g.visible(client))
}

// A global added while the session runs (output_add): announce it to every registry.
announce_global :: proc(name: u32) {
	g := srv.globals[name - 1]
	for r in srv.registries {
		if global_visible(g, client_of(r)) {
			wl.wl_registry_send_global(r, g.name, g.iface.name, g.version)
		}
	}
}

// Withdraw a global (output_remove). A client may still bind it before it reads
// global_remove; that bind gets an object without data (bind_output makes it inert).
remove_global :: proc(name: u32) {
	g := &srv.globals[name - 1]
	for r in srv.registries {
		if global_visible(g^, client_of(r)) {
			wl.wl_registry_send_global_remove(r, name)
		}
	}
	g.removed = true
	g.data = nil
}

register_globals :: proc() {
	add_global(&wl.wl_compositor_interface, 6, bind_compositor)
	add_global(&wl.wl_shm_interface, 1, bind_shm)
	for o in srv.outputs {
		output_add_global(o)
	}
	add_global(&wl.xdg_wm_base_interface, 6, bind_xdg_wm_base)
	add_global(&wl.zxdg_decoration_manager_v1_interface, 1, bind_decoration_manager)
	add_global(&wl.wl_data_device_manager_interface, 3, bind_data_device_manager)
	add_global(&wl.zwp_primary_selection_device_manager_v1_interface, 1, bind_primary_selection_manager)
	add_global(&wl.wl_subcompositor_interface, 1, bind_subcompositor)
	add_global(&wl.wp_viewporter_interface, 1, bind_viewporter)
	add_global(&wl.wp_fractional_scale_manager_v1_interface, 1, bind_fractional_scale_manager)
	add_global(&wl.wp_single_pixel_buffer_manager_v1_interface, 1, bind_single_pixel)
	add_global(&wl.wp_cursor_shape_manager_v1_interface, 1, bind_cursor_shape)
	add_global(&wl.zxdg_output_manager_v1_interface, 3, bind_xdg_output_manager)
	if dmabuf_init() {
		add_global(&wl.zwp_linux_dmabuf_v1_interface, 4, bind_dmabuf)
	}
}

display_requests := wl.Wl_Display_Requests {
	sync = proc(obj: ^wl.Object, callback: ^wl.Object) {
		wl.wl_callback_send_done(callback, next_serial())
	},
	get_registry = proc(obj: ^wl.Object, registry: ^wl.Object) {
		registry.handlers = &registry_requests
		registry.on_destroy = proc(obj: ^wl.Object) {
			for r, i in srv.registries {
				if r == obj {
					unordered_remove(&srv.registries, i)
					return
				}
			}
		}
		append(&srv.registries, registry)
		client := client_of(obj)
		for g in srv.globals {
			if !global_visible(g, client) {
				continue
			}
			wl.wl_registry_send_global(registry, g.name, g.iface.name, g.version)
		}
	},
}

registry_requests := wl.Wl_Registry_Requests {
	bind = proc(obj: ^wl.Object, name: u32, id: ^wl.Object) {
		for g in srv.globals {
			if g.name != name {
				continue
			}
			if g.removed {
				if id.iface == g.iface && id.version >= 1 && id.version <= g.version {
					g.bind(client_of(obj), id) // inert: data is nil
					return
				}
				break
			}
			if !global_visible(g, client_of(obj)) {
				break // hidden globals get the same error as unknown ones
			}
			if id.iface != g.iface {
				wl.post_error(obj, wl.ERROR_INVALID_OBJECT, "global %d is %s, not %s", name, g.iface.name, id.iface.name)
				return
			}
			if id.version == 0 || id.version > g.version {
				wl.post_error(obj, wl.ERROR_INVALID_OBJECT, "invalid version %d for %s (max %d)", id.version, g.iface.name, g.version)
				return
			}
			if g.data != nil {
				id.data = g.data
			}
			g.bind(client_of(obj), id)
			return
		}
		wl.post_error(obj, wl.ERROR_INVALID_OBJECT, "invalid global %d", name)
	},
}
