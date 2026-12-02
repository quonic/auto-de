package server

// The X11 window manager (XWM): our client connection to Xwayland on the fd
// passed with `Xwayland -wm`. Everything is asynchronous (see src/x11): a
// blocking round trip could deadlock, because Xwayland may be waiting on our
// Wayland connection at the same time.
//
// Setup: extensions and atoms, SubstructureRedirect on the root, Composite
// RedirectSubwindows (manual: we draw the windows), the EWMH check window, and
// ownership of WM_S0. Xwayland started with -wm accepts no X clients until a
// window manager owns WM_S0, so apps never see the display without us.
// Managed windows (pairing with wl_surfaces, placement, focus) are in
// xwm_window.odin.

import "core:mem"
import "core:reflect"
import "core:sys/linux"
import x11 "autode:x11"

Xwm_Atom :: enum {
	UTF8_STRING,
	WM_PROTOCOLS,
	WM_DELETE_WINDOW,
	WM_TAKE_FOCUS,
	WM_STATE,
	WL_SURFACE_SERIAL,
	_NET_SUPPORTED,
	_NET_SUPPORTING_WM_CHECK,
	_NET_WM_NAME,
	_NET_WM_PID,
	_NET_ACTIVE_WINDOW,
	_NET_CLIENT_LIST,
	_NET_WM_STATE,
	_NET_WM_WINDOW_TYPE,
	_MOTIF_WM_HINTS,
	CLIPBOARD,
	TARGETS,
	INCR,
	WM_S0,
	_NET_WM_CM_S0,
}

Xwm :: struct {
	conn:       ^x11.Connection,
	watch:      Watch,
	polling:    bool, // watch is on the loop
	want_write: bool,
	root:       x11.Window,
	check:      x11.Window, // _NET_SUPPORTING_WM_CHECK window
	atoms:      [Xwm_Atom]x11.Atom,
}

xwm: Xwm

// Connect over our end of the -wm socketpair (non-blocking).
xwm_start :: proc(fd: linux.Fd) {
	xwm = {}
	xwm.conn = x11.connection_create(fd)
	xwm.conn.on_setup = xwm_on_setup
	xwm.conn.on_event = xwm_on_event
	xwm.conn.on_error = proc(conn: ^x11.Connection, err: ^x11.Error) {
		// BadWindow is normal: clients destroy windows while our requests are on the way.
		if err.code == x11.ERROR_WINDOW && !srv.debug {
			return
		}
		log("xwm: X error %d (request %d.%d, value 0x%x)", err.code, err.major_opcode, err.minor_opcode, err.bad_value)
	}
	xwm.watch = Watch{fd = fd, callback = on_xwm_io}
	xwm.polling = loop_add(&srv.loop, &xwm.watch, {.IN})
	xwm_flush()
}

xwm_stop :: proc() {
	if xwm.conn == nil {
		return
	}
	xwm_windows_shutdown()
	xsel_stop()
	xwm_unpoll()
	x11.connection_destroy(xwm.conn) // closes the fd
	xwm.conn = nil
}

// Flush buffered requests; wait for EPOLLOUT while the socket is full.
// Called after every dispatch.
xwm_flush :: proc() {
	if xwm.conn == nil || !xwm.polling {
		return
	}
	ok, pending := x11.connection_flush(xwm.conn)
	if !ok {
		return // the read side sees the error; Xwayland's exit cleans up
	}
	if pending != xwm.want_write {
		xwm.want_write = pending
		loop_modify(&srv.loop, &xwm.watch, pending ? {.IN, .OUT} : {.IN})
	}
}

on_xwm_io :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	// The connection may have been stopped earlier in this epoll batch.
	if xwm.conn == nil {
		return
	}
	if .IN in events {
		ok := x11.connection_read(xwm.conn)
		x11.connection_dispatch(xwm.conn)
		if !ok {
			// Xwayland is gone or broke the protocol. Stop polling; its exit
			// (or session shutdown) frees the connection.
			log("xwm: %s", xwm.conn.error_message)
			xwm_unpoll()
			return
		}
	} else if .HUP in events || .ERR in events {
		xwm_unpoll()
		return
	}
	if .OUT in events {
		xwm_flush()
	}
}

xwm_unpoll :: proc() {
	if xwm.polling {
		loop_remove(&srv.loop, &xwm.watch)
		xwm.polling = false
	}
}

xwm_on_setup :: proc(conn: ^x11.Connection, ok: bool) {
	if !ok {
		log("xwm: X setup failed: %s", conn.error_message)
		return
	}
	xwm.root = x11.default_screen(conn).root
	x11.init_extensions(conn, proc(conn: ^x11.Connection, data: rawptr) {
		if !conn.composite.present {
			log("xwm: Xwayland has no Composite extension")
			return
		}
		names: [len(Xwm_Atom)]string
		for a in Xwm_Atom {
			names[a] = reflect.enum_string(a)
		}
		x11.intern_atoms(conn, names[:], proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
			if err != nil {
				log("xwm: cannot intern atoms (X error %d)", err.code)
				return
			}
			for a in Xwm_Atom {
				xwm.atoms[a] = atoms[int(a)]
			}
			xwm_windows_setup(conn, xwm_setup_root)
		})
	})
}

// Become the window manager and announce it (EWMH).
xwm_setup_root :: proc(conn: ^x11.Connection) {
	A := &xwm.atoms
	x11.change_window_attributes(conn, xwm.root, x11.value_list({x11.CW_EVENT_MASK,
		x11.EVENT_MASK_SUBSTRUCTURE_REDIRECT | x11.EVENT_MASK_SUBSTRUCTURE_NOTIFY | x11.EVENT_MASK_PROPERTY_CHANGE}))
	x11.composite_redirect_subwindows(conn, xwm.root, x11.COMPOSITE_REDIRECT_MANUAL)

	xwm.check = x11.generate_id(conn)
	x11.create_window(conn, xwm.check, xwm.root, -100, -100, 1, 1,
		values = x11.value_list({x11.CW_OVERRIDE_REDIRECT, 1}))
	check := []u32{u32(xwm.check)}
	x11.change_property(conn, x11.PROP_MODE_REPLACE, xwm.root, A[._NET_SUPPORTING_WM_CHECK], x11.ATOM_WINDOW, 32, mem.slice_to_bytes(check))
	x11.change_property(conn, x11.PROP_MODE_REPLACE, xwm.check, A[._NET_SUPPORTING_WM_CHECK], x11.ATOM_WINDOW, 32, mem.slice_to_bytes(check))
	x11.change_property_string(conn, x11.PROP_MODE_REPLACE, xwm.check, A[._NET_WM_NAME], A[.UTF8_STRING], "AutoDE")
	supported := xwm_supported_atoms()
	x11.change_property(conn, x11.PROP_MODE_REPLACE, xwm.root, A[._NET_SUPPORTED], x11.ATOM_ATOM, 32, mem.slice_to_bytes(supported))
	if x_physical() {
		// X native mode: Xft.dpi = 96 × scale, so GTK and Qt scale their content.
		// Merged into the existing resources (none, normally: no client has
		// connected yet). The reply comes asynchronously; WM_S0 is taken after it,
		// so every X client sees the value.
		x11.get_property(conn, xwm.root, x11.ATOM_RESOURCE_MANAGER, proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
			existing := ""
			if err == nil && p.type == x11.ATOM_STRING && p.format == 8 {
				existing = string(p.value)
			}
			res := xft_dpi_resources(existing, xft_dpi(), context.temp_allocator)
			x11.change_property_string(conn, x11.PROP_MODE_REPLACE, xwm.root, x11.ATOM_RESOURCE_MANAGER, x11.ATOM_STRING, res)
			xwm_setup_open(conn)
		})
		return
	}
	xwm_setup_open(conn)
}

// Take WM_S0, which opens the display to X clients, and become ready.
xwm_setup_open :: proc(conn: ^x11.Connection) {
	A := &xwm.atoms
	// ICCCM window manager and EWMH compositing manager. WM_S0 opens the display.
	x11.set_selection_owner(conn, xwm.check, A[.WM_S0])
	x11.set_selection_owner(conn, xwm.check, A[._NET_WM_CM_S0])

	// Ready once the server has processed all of the above.
	x11.get_input_focus(conn, proc(conn: ^x11.Connection, focus: x11.Window, revert_to: u8, err: ^x11.Error, data: rawptr) {
		if xwl.state == .Starting {
			xwl.state = .Ready
			log("Xwayland ready on %s", xwl.name)
		}
	})
	xsel_init(conn)
}

xwm_on_event :: proc(conn: ^x11.Connection, ev: ^x11.Event) {
	// Selection traffic first; everything else is window management.
	if xsel_handle_event(conn, ev) {
		return
	}
	xwm_window_event(conn, ev)
}
