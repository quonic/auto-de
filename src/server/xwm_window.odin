package server

// Managed X11 windows: the X11_Window backend of Window (the X counterpart of
// xdg.odin), and the X events and client messages of the window manager.
//
// Life of a managed window:
//   CreateNotify     a record (X11_Window) for every top-level X window
//   MapRequest       manage: create the Window, fetch the properties, WM_STATE
//                    Normal, map it on the X side, _NET_CLIENT_LIST
//   WL_SURFACE_SERIAL / xwayland_surface_v1.set_serial
//                    pair the X window with its wl_surface (either order)
//   first commit     shown (window_map: cascade placement, focus) once it is
//                    paired, has content and its properties have arrived
//   UnmapNotify      unmanage (ICCCM withdrawal): the Window goes away; a new
//                    MapRequest makes a new Window
//   DestroyNotify    the record goes away
// X root coordinates are screen coordinates: the X window's position is the
// window content origin (w.x, w.y), minus the shadow margin that a GTK window with
// its own title bar draws around its content (_GTK_FRAME_EXTENTS). X11_Window fields are X units, Window fields
// logical; they differ in X native mode at scale > 1, where X units are physical
// (x_from_logical / logical_from_x, see xwm_scale.odin). Override-redirect windows (menus,
// tooltips) are not managed: while mapped they are overlays (srv.overlays),
// drawn at their own X position above windows and the taskbar, and never focused.

import "core:reflect"
import "core:strings"
import "autode:render"
import x11 "autode:x11"

// Atoms of the managed-window code (the core ones are Xwm_Atom in xwm.odin).
Xwm_Win_Atom :: enum {
	WM_CHANGE_STATE,
	_NET_WM_STATE_MAXIMIZED_VERT,
	_NET_WM_STATE_MAXIMIZED_HORZ,
	_NET_WM_STATE_HIDDEN,
	_NET_WM_STATE_FOCUSED,
	_NET_WM_STATE_FULLSCREEN,
	_NET_WM_MOVERESIZE,
	_NET_CLOSE_WINDOW,
	_NET_FRAME_EXTENTS,
	_GTK_FRAME_EXTENTS,
	_NET_WM_WINDOW_TYPE_MENU,
	_NET_WM_WINDOW_TYPE_DROPDOWN_MENU,
	_NET_WM_WINDOW_TYPE_POPUP_MENU,
	_NET_WM_WINDOW_TYPE_COMBO,
	_NET_WM_WINDOW_TYPE_DND,
	// Drag-and-drop (xwm_dnd.odin)
	XdndAware,
	XdndProxy,
	XdndSelection,
	XdndTypeList,
	XdndEnter,
	XdndPosition,
	XdndStatus,
	XdndLeave,
	XdndDrop,
	XdndFinished,
	XdndActionCopy,
	XdndActionMove,
	XdndActionAsk,
}

// Window backend for an X11 window. Exists for every top-level X window
// (CreateNotify to DestroyNotify); `window` is set while it is managed.
X11_Window :: struct {
	xid:               x11.Window,
	window:            ^Window,  // nil while not managed (withdrawn, override-redirect)
	surface:           ^Surface, // paired wl_surface, nil until paired
	serial:            u64,      // WL_SURFACE_SERIAL, 0 = none yet
	x, y:              int,      // X geometry (root = screen coordinates, X units)
	width, height:     int,
	extents:           Insets,   // _GTK_FRAME_EXTENTS: invisible margin inside the X window (X units)
	extents_reads:     int,      // reads of it on the way: ConfigureRequests wait for them
	waiting_request:   Maybe(x11.Configure_Request_Event),
	override_redirect: bool,
	in_overlays:       bool,     // override-redirect and mapped: in srv.overlays
	props_ready:       bool,     // the properties asked for at MapRequest have arrived
	// last geometry sent with ConfigureWindow (skip unchanged ones)
	sent:              render.Rect,
	sent_valid:        bool,
	net_state:         [5]x11.Atom, // last _NET_WM_STATE written
	net_state_len:     int,
	net_state_valid:   bool,
	// properties
	net_name:          string, // _NET_WM_NAME
	wm_name:           string, // WM_NAME
	class:             string, // WM_CLASS class part (app_id)
	pid:               i32,    // _NET_WM_PID, else from X-Resource (0 = unknown)
	delete_window:     bool,   // WM_PROTOCOLS has WM_DELETE_WINDOW
	take_focus:        bool,   // WM_PROTOCOLS has WM_TAKE_FOCUS
	input:             bool,   // WM_HINTS input (true when absent)
	transient_for:     x11.Window,
	window_type:       x11.Atom, // first _NET_WM_WINDOW_TYPE entry
	xdnd_version:      int,      // XdndAware, 0 = takes no drops
	xdnd_proxy:        x11.Window, // XdndProxy, 0 = none; counts once xdnd_proxy_ok
	xdnd_proxy_ok:     bool,     // the proxy window names itself as its proxy
	xdnd_proxy_version: int,     // XdndAware of the proxy
	hint_min:          [2]int,   // WM_NORMAL_HINTS sizes (X units, with the margin), 0 = none
	hint_max:          [2]int,
}

Xwm_Windows :: struct {
	list:    [dynamic]^X11_Window, // creation order
	atoms:   [Xwm_Win_Atom]x11.Atom,
	focused: x11.Window, // X window that has the X input focus from us (0 = none)
}

xwin: Xwm_Windows

// Properties read when a window is managed (and again on PropertyNotify).
xwm_watched_props :: proc() -> [14]x11.Atom {
	A := &xwm.atoms
	return {
		x11.ATOM_WM_NAME, A[._NET_WM_NAME], x11.ATOM_WM_CLASS, A[._NET_WM_PID], A[.WM_PROTOCOLS],
		x11.ATOM_WM_HINTS, x11.ATOM_WM_NORMAL_HINTS, A[._MOTIF_WM_HINTS], x11.ATOM_WM_TRANSIENT_FOR,
		// Before _NET_WM_STATE: an initial maximize needs the content size.
		A[._NET_WM_WINDOW_TYPE], xwin.atoms[._GTK_FRAME_EXTENTS], A[._NET_WM_STATE],
		xwin.atoms[.XdndAware], xwin.atoms[.XdndProxy],
	}
}

// Intern our atoms, then continue the XWM setup with `next`.
xwm_windows_setup :: proc(conn: ^x11.Connection, next: proc(conn: ^x11.Connection)) {
	names: [len(Xwm_Win_Atom)]string
	for a in Xwm_Win_Atom {
		names[a] = reflect.enum_string(a)
	}
	x11.intern_atoms(conn, names[:], proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
		if err != nil {
			log("xwm: cannot intern atoms (X error %d)", err.code)
			return
		}
		for a in Xwm_Win_Atom {
			xwin.atoms[a] = atoms[int(a)]
		}
		(proc(conn: ^x11.Connection))(data)(conn)
	}, rawptr(next))
}

// _NET_SUPPORTED: what the window manager implements.
xwm_supported_atoms :: proc() -> []u32 {
	A := &xwm.atoms
	B := &xwin.atoms
	list := []x11.Atom {
		A[._NET_SUPPORTING_WM_CHECK], A[._NET_WM_NAME], A[._NET_WM_PID], A[._NET_ACTIVE_WINDOW],
		A[._NET_CLIENT_LIST], A[._NET_WM_STATE], A[._NET_WM_WINDOW_TYPE],
		B[._NET_WM_STATE_MAXIMIZED_VERT], B[._NET_WM_STATE_MAXIMIZED_HORZ], B[._NET_WM_STATE_HIDDEN],
		B[._NET_WM_STATE_FOCUSED], B[._NET_WM_STATE_FULLSCREEN], B[._NET_WM_MOVERESIZE], B[._NET_CLOSE_WINDOW], B[._NET_FRAME_EXTENTS],
		B[._GTK_FRAME_EXTENTS], // GTK draws shadows only when it is listed here
	}
	out := make([]u32, len(list), context.temp_allocator)
	for a, i in list {
		out[i] = u32(a)
	}
	return out
}

// Every X window goes away (Xwayland exited or the session ends). Called
// before the connection is destroyed; nothing is sent.
xwm_windows_shutdown :: proc() {
	refocus := false
	for xw in xwin.list {
		xwm_overlay_hide(xw)
		if xw.surface != nil {
			xw.surface.xwl_window = nil
			xw.surface = nil
		}
		if xw.window != nil {
			refocus = refocus || xw.window.activated
			xwm_window_free(xw)
		}
		xwm_record_free(xw)
	}
	delete(xwin.list)
	xwin = {}
	if refocus {
		focus_topmost()
	}
	damage_all()
}

// Our event mask on a managed X window. The clipboard bridge adds PropertyChange
// for INCR transfers and restores this mask afterwards (xsel_base_event_mask).
XWM_MANAGED_EVENT_MASK :: x11.EVENT_MASK_PROPERTY_CHANGE | x11.EVENT_MASK_FOCUS_CHANGE

xwm_find :: proc(xid: x11.Window) -> ^X11_Window {
	for xw in xwin.list {
		if xw.xid == xid {
			return xw
		}
	}
	return nil
}

@(private = "file")
xwm_record :: proc(xid: x11.Window) -> ^X11_Window {
	if xw := xwm_find(xid); xw != nil {
		return xw
	}
	xw := new(X11_Window)
	xw.xid = xid
	xw.input = true
	append(&xwin.list, xw)
	return xw
}

@(private = "file")
xwm_record_free :: proc(xw: ^X11_Window) {
	delete(xw.net_name)
	delete(xw.wm_name)
	delete(xw.class)
	free(xw)
}

// ---------------------------------------------------------------------------
// Backend procedures (called from the window_* dispatch in wm.odin)
// ---------------------------------------------------------------------------

xwm_window_geometry :: proc(xw: ^X11_Window) -> render.Rect {
	e := xw.extents
	return {
		logical_from_x(e.l), logical_from_x(e.t),
		logical_from_x(max(xw.width - e.l - e.r, 1)), logical_from_x(max(xw.height - e.t - e.b, 1)),
	}
}

// X position of a managed window: its content position minus the margin.
xwm_window_x_pos :: proc(xw: ^X11_Window) -> (int, int) {
	return x_from_logical(xw.window.x) - xw.extents.l, x_from_logical(xw.window.y) - xw.extents.t
}

// Set the X size from a logical content size (0 = keep).
@(private = "file")
xwm_set_content_size :: proc(xw: ^X11_Window, w, h: int) {
	if w > 0 { xw.width = max(x_from_logical(w), 1) + xw.extents.l + xw.extents.r }
	if h > 0 { xw.height = max(x_from_logical(h), 1) + xw.extents.t + xw.extents.b }
}

// Apply the requested size (req_w/req_h, 0 = keep) and the current position,
// and update _NET_WM_STATE. `force` always sends the synthetic ConfigureNotify
// (the answer to a ConfigureRequest).
xwm_window_configure :: proc(xw: ^X11_Window, force := false) {
	w := xw.window
	if w == nil || xwm.conn == nil {
		return
	}
	xwm_set_content_size(xw, w.req_w, w.req_h)
	shell_window_committed(w) // keeps the opposite edge fixed in left/top resizes
	xwm_send_geometry(xw, force)
	xwm_update_net_state(xw)
	damage_all()
}

// ConfigureWindow with the window's screen position and size, plus the
// synthetic ConfigureNotify ICCCM asks for (4.1.5), so the client always knows
// its root position.
xwm_send_geometry :: proc(xw: ^X11_Window, force := false) {
	w := xw.window
	conn := xwm.conn
	if w == nil || conn == nil {
		return
	}
	// The size goes through the logical size, so an X size that no logical size
	// maps to (native mode at a fractional scale) becomes phys of the logical one.
	g := xwm_window_geometry(xw)
	xwm_set_content_size(xw, g.w, g.h)
	x, y := xwm_window_x_pos(xw)
	r := render.Rect{x, y, xw.width, xw.height}
	if !force && xw.sent_valid && xw.sent == r {
		return
	}
	xw.sent = r
	xw.sent_valid = true
	xw.x, xw.y = r.x, r.y
	x11.configure_window(conn, xw.xid, x11.value_list(
		{x11.CONFIG_X, u32(i32(r.x))}, {x11.CONFIG_Y, u32(i32(r.y))},
		{x11.CONFIG_WIDTH, u32(r.w)}, {x11.CONFIG_HEIGHT, u32(r.h)}, {x11.CONFIG_BORDER_WIDTH, 0}))
	x11.send_event(conn, false, xw.xid, x11.EVENT_MASK_STRUCTURE_NOTIFY, x11.Configure_Notify_Event {
		event  = xw.xid,
		window = xw.xid,
		x      = i16(r.x),
		y      = i16(r.y),
		width  = u16(r.w),
		height = u16(r.h),
	})
}

xwm_window_close :: proc(xw: ^X11_Window) {
	conn := xwm.conn
	if conn == nil {
		return
	}
	if xw.delete_window {
		msg := x11.client_message_from_u32(xw.xid, xwm.atoms[.WM_PROTOCOLS], {u32(xwm.atoms[.WM_DELETE_WINDOW]), x11.CURRENT_TIME, 0, 0, 0})
		x11.send_event(conn, false, xw.xid, 0, msg)
	} else {
		x11.kill_client(conn, xw.xid)
	}
}

// WM_STATE Iconic while minimized, Normal otherwise.
xwm_window_minimized :: proc(xw: ^X11_Window) {
	if xw.window == nil || xwm.conn == nil {
		return
	}
	xwm_set_wm_state(xw, xw.window.minimized ? x11.WM_STATE_ICONIC : x11.WM_STATE_NORMAL)
	xwm_update_net_state(xw)
	if xw.window.minimized {
		// It stays mapped in X: an X client that looks for a drop target must not
		// find it above the windows on the screen.
		x11.configure_window(xwm.conn, xw.xid, x11.value_list({x11.CONFIG_STACK_MODE, x11.STACK_BELOW}))
	}
}

// The focused window changed (window_focus, srv_focus_lost): give the X input
// focus to the focused X window (ICCCM 4.1.7 input models), or to nobody when a
// Wayland window or nothing is focused, and update _NET_ACTIVE_WINDOW.
xwm_focus_changed :: proc() {
	conn := xwm.conn
	if conn == nil {
		return
	}
	xw: ^X11_Window
	if w := focused_window(); w != nil {
		xw, _ = w.backend.(^X11_Window)
	}
	target := xw != nil ? xw.xid : x11.NONE
	if target == xwin.focused {
		return
	}
	xwin.focused = target
	if xw != nil {
		if xw.input {
			x11.set_input_focus(conn, xw.xid, x11.REVERT_TO_POINTER_ROOT)
		}
		if xw.take_focus {
			msg := x11.client_message_from_u32(xw.xid, xwm.atoms[.WM_PROTOCOLS], {u32(xwm.atoms[.WM_TAKE_FOCUS]), x11.CURRENT_TIME, 0, 0, 0})
			x11.send_event(conn, false, xw.xid, 0, msg)
		}
		x11.configure_window(conn, xw.xid, x11.value_list({x11.CONFIG_STACK_MODE, x11.STACK_ABOVE}))
	} else {
		x11.set_input_focus(conn, x11.NONE, x11.REVERT_TO_NONE)
	}
	active := []u32{u32(target)}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, xwm.root, xwm.atoms[._NET_ACTIVE_WINDOW], x11.ATOM_WINDOW, active)
}

// ---------------------------------------------------------------------------
// Surface pairing (WL_SURFACE_SERIAL <-> xwayland_surface_v1.set_serial)
// ---------------------------------------------------------------------------

// A wl_surface of Xwayland got its serial: pair it with the X window that
// announced the same serial, if that message has arrived already.
xwm_surface_serial :: proc(s: ^Surface) {
	for xw in xwin.list {
		if xw.serial == s.xwl_serial {
			xwm_pair(xw, s)
			return
		}
	}
}

// Override-redirect windows: shown on top while mapped on the X side. Drawing
// waits for the paired surface's content (overlay_surface), so the order of
// MapNotify, pairing and the first commit does not matter.
xwm_overlay_show :: proc(xw: ^X11_Window) {
	if xw.in_overlays {
		return
	}
	xw.in_overlays = true
	append(&srv.overlays, xw)
	outputs_sweep()
	damage_all()
}

// An X app holds a pointer grab while one of its menus is open, but Xwayland
// only gets events on its own surfaces, so a click on the desktop, the taskbar
// or a Wayland window would never close the menu. While an X menu is open,
// such a press goes to the menu's surface instead: X delivers it to the
// grabbing app outside the menu, and the app closes the menu, as on an X
// desktop. Returns that surface, or nil (no menu open, or the press is on an
// Xwayland surface, which X routes itself). Tooltips are not menus.
xwm_menu_outside_click :: proc() -> ^Surface {
	menu: ^Surface
	for i := len(srv.overlays) - 1; i >= 0 && menu == nil; i -= 1 {
		if xw, is_x11 := srv.overlays[i].(^X11_Window); is_x11 && xwm_is_menu(xw) {
			menu = overlay_surface(xw)
		}
	}
	if menu == nil {
		return nil
	}
	if under := surface_root(surface_at(seat.px, seat.py)); under != nil && under.role == .Xwayland {
		return nil
	}
	return menu
}

xwm_is_menu :: proc(xw: ^X11_Window) -> bool {
	A := &xwin.atoms
	switch xw.window_type {
	case A[._NET_WM_WINDOW_TYPE_MENU], A[._NET_WM_WINDOW_TYPE_DROPDOWN_MENU],
	     A[._NET_WM_WINDOW_TYPE_POPUP_MENU], A[._NET_WM_WINDOW_TYPE_COMBO]:
		return xw.window_type != x11.NONE
	}
	return false
}

// The image an X client drags along: the pointer is meant for what is below it.
xwm_is_drag_icon :: proc(xw: ^X11_Window) -> bool {
	return xw.window_type != x11.NONE && xw.window_type == xwin.atoms[._NET_WM_WINDOW_TYPE_DND]
}

xwm_overlay_hide :: proc(xw: ^X11_Window) {
	if !xw.in_overlays {
		return
	}
	xw.in_overlays = false
	for o, i in srv.overlays {
		if v, is_x11 := o.(^X11_Window); is_x11 && v == xw {
			ordered_remove(&srv.overlays, i)
			break
		}
	}
	damage_all()
}

// From xwayland_surface_commit: the first content commit shows the window, a
// NULL buffer hides it.
xwm_surface_committed :: proc(s: ^Surface) {
	xw := s.xwl_window
	if xw == nil || xw.window == nil {
		return
	}
	if s.has_content {
		xwm_try_show(xw)
	} else if xw.window.mapped {
		window_unmap(xw.window)
	}
}

// From surface_destroyed (Xwayland unrealized the window).
xwm_surface_destroyed :: proc(s: ^Surface) {
	xw := s.xwl_window
	s.xwl_window = nil
	if xw == nil {
		return
	}
	xw.surface = nil
	if xw.window != nil && xw.window.mapped {
		window_unmap(xw.window)
	}
}

@(private = "file")
xwm_pair :: proc(xw: ^X11_Window, s: ^Surface) {
	if xw.surface == s {
		return
	}
	if xw.surface != nil {
		xw.surface.xwl_window = nil
	}
	if s.xwl_window != nil {
		s.xwl_window.surface = nil
	}
	xw.surface = s
	s.xwl_window = xw
	if xw.in_overlays {
		outputs_sweep()
	}
	xwm_try_show(xw)
}

// Show a managed window once it is paired, has content and its properties
// have arrived (so title, frame and size hints are known before placement).
@(private = "file")
xwm_try_show :: proc(xw: ^X11_Window) {
	w := xw.window
	if w == nil || w.mapped || !xw.props_ready || xw.surface == nil || !xw.surface.has_content {
		return
	}
	window_map(w)
}

// ---------------------------------------------------------------------------
// Manage / unmanage
// ---------------------------------------------------------------------------

@(private = "file")
xwm_manage :: proc(xw: ^X11_Window) {
	conn := xwm.conn
	if xw.window != nil {
		return
	}
	srv.next_window_id += 1
	w := new(Window)
	w.id = srv.next_window_id
	w.backend = xw
	w.ssd = true
	w.x, w.y = logical_from_x(xw.x), logical_from_x(xw.y)
	xw.window = w
	xw.props_ready = false
	xw.sent_valid = false
	xw.net_state_valid = false
	xw.extents = {}
	xw.waiting_request = nil
	append(&srv.windows, w)

	x11.change_window_attributes(conn, xw.xid, x11.value_list({x11.CW_EVENT_MASK, XWM_MANAGED_EVENT_MASK}))
	for p in xwm_watched_props() {
		xwm_fetch_property(xw.xid, p, true)
	}
	// Replies come in request order: this one marks the end of the batch.
	x11.get_input_focus(conn, proc(conn: ^x11.Connection, focus: x11.Window, revert_to: u8, err: ^x11.Error, data: rawptr) {
		xw := xwm_find(x11.Window(uintptr(data)))
		if xw == nil || xw.window == nil {
			return
		}
		xw.props_ready = true
		xwm_try_show(xw)
	}, rawptr(uintptr(xw.xid)))
	xwm_set_wm_state(xw, x11.WM_STATE_NORMAL)
	x11.map_window(conn, xw.xid)
	xwm_update_client_list()
}

// The window was withdrawn or destroyed: drop its Window.
@(private = "file")
xwm_unmanage :: proc(xw: ^X11_Window, destroyed: bool) {
	if xw.window == nil {
		return
	}
	was_focused := xw.window.activated
	xwm_window_free(xw)
	if !destroyed && xwm.conn != nil {
		xwm_set_wm_state(xw, x11.WM_STATE_WITHDRAWN)
		x11.delete_property(xwm.conn, xw.xid, xwm.atoms[._NET_WM_STATE])
	}
	if xwin.focused == xw.xid {
		xwin.focused = x11.NONE
	}
	xwm_update_client_list()
	if was_focused {
		focus_topmost()
	}
	damage_all()
}

// Remove and free the Window of xw (like toplevel_destroyed).
@(private = "file")
xwm_window_free :: proc(xw: ^X11_Window) {
	w := xw.window
	xw.window = nil
	for x, i in srv.windows {
		if x == w {
			ordered_remove(&srv.windows, i)
			break
		}
	}
	shell_window_destroyed(w)
	delete(w.title)
	delete(w.app_id)
	free(w)
}

@(private = "file")
xwm_set_wm_state :: proc(xw: ^X11_Window, state: u32) {
	A := xwm.atoms[.WM_STATE]
	v := []u32{state, x11.NONE}
	x11.change_property_u32s(xwm.conn, x11.PROP_MODE_REPLACE, xw.xid, A, A, v)
}

@(private = "file")
xwm_update_client_list :: proc() {
	if xwm.conn == nil {
		return
	}
	ids: [dynamic]u32
	ids.allocator = context.temp_allocator
	for xw in xwin.list {
		if xw.window != nil {
			append(&ids, u32(xw.xid))
		}
	}
	x11.change_property_u32s(xwm.conn, x11.PROP_MODE_REPLACE, xwm.root, xwm.atoms[._NET_CLIENT_LIST], x11.ATOM_WINDOW, ids[:])
}

// _NET_WM_STATE and _NET_FRAME_EXTENTS, written only when they change.
@(private = "file")
xwm_update_net_state :: proc(xw: ^X11_Window) {
	w := xw.window
	if w == nil || xwm.conn == nil {
		return
	}
	B := &xwin.atoms
	state: [5]x11.Atom
	n := 0
	if w.fullscreen {
		state[n] = B[._NET_WM_STATE_FULLSCREEN]
		n += 1
	}
	if w.maximized {
		state[n] = B[._NET_WM_STATE_MAXIMIZED_VERT]
		state[n + 1] = B[._NET_WM_STATE_MAXIMIZED_HORZ]
		n += 2
	}
	if w.minimized {
		state[n] = B[._NET_WM_STATE_HIDDEN]
		n += 1
	}
	if w.activated {
		state[n] = B[._NET_WM_STATE_FOCUSED]
		n += 1
	}
	if xw.net_state_valid && xw.net_state_len == n && xw.net_state == state {
		return
	}
	first := !xw.net_state_valid
	// The fullscreen state is always first in the list: a change drops the frame.
	was_fs := xw.net_state_len > 0 && xw.net_state[0] == B[._NET_WM_STATE_FULLSCREEN]
	xw.net_state = state
	xw.net_state_len = n
	xw.net_state_valid = true
	vals: [5]u32
	for i in 0 ..< n {
		vals[i] = u32(state[i])
	}
	x11.change_property_u32s(xwm.conn, x11.PROP_MODE_REPLACE, xw.xid, xwm.atoms[._NET_WM_STATE], x11.ATOM_ATOM, vals[:n])
	if first || was_fs != w.fullscreen {
		xwm_update_frame_extents(xw)
	}
}

@(private = "file")
xwm_update_frame_extents :: proc(xw: ^X11_Window) {
	if xw.window == nil || xwm.conn == nil {
		return
	}
	ins := decor_insets(xw.window)
	v := []u32{u32(x_from_logical(ins.l)), u32(x_from_logical(ins.r)), u32(x_from_logical(ins.t)), u32(x_from_logical(ins.b))}
	x11.change_property_u32s(xwm.conn, x11.PROP_MODE_REPLACE, xw.xid, xwin.atoms[._NET_FRAME_EXTENTS], x11.ATOM_CARDINAL, v)
}

// ---------------------------------------------------------------------------
// Properties
// ---------------------------------------------------------------------------

// The callback data packs the window, the property and whether this is the
// initial read at MapRequest (bit 63).
@(private = "file")
INITIAL_READ :: u64(1) << 63

@(private = "file")
xwm_fetch_property :: proc(xid: x11.Window, prop: x11.Atom, initial: bool) {
	key := u64(prop) << 32 | u64(xid)
	if initial {
		key |= INITIAL_READ
	}
	if prop == xwin.atoms[._GTK_FRAME_EXTENTS] {
		if xw := xwm_find(xid); xw != nil {
			xw.extents_reads += 1
		}
	}
	x11.get_property(xwm.conn, xid, prop, xwm_on_property, rawptr(uintptr(key)))
}

@(private = "file")
xwm_on_property :: proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
	key := u64(uintptr(data))
	initial := key & INITIAL_READ != 0
	xid := x11.Window(key & 0xffff_ffff)
	prop := x11.Atom((key &~ INITIAL_READ) >> 32)
	xw := xwm_find(xid)
	if xw == nil {
		return
	}
	if prop == xwin.atoms[._GTK_FRAME_EXTENTS] {
		xwm_on_extents(conn, xw, p, initial)
		return
	}
	if err != nil {
		return
	}
	A := &xwm.atoms
	w := xw.window
	switch prop {
	case xwin.atoms[.XdndAware]:
		xw.xdnd_version = int(min(x11.property_u32(p, 0), 255))
	case xwin.atoms[.XdndProxy]:
		xdnd_read_proxy(conn, xw, p.type == x11.ATOM_WINDOW ? x11.property_u32(p, 0) : x11.NONE)
	case x11.ATOM_WM_NAME:
		delete(xw.wm_name)
		xw.wm_name = x11.property_text(p, A[.UTF8_STRING])
		xwm_update_title(xw)
	case A[._NET_WM_NAME]:
		delete(xw.net_name)
		xw.net_name = x11.property_text(p, A[.UTF8_STRING])
		xwm_update_title(xw)
	case x11.ATOM_WM_CLASS:
		_, class, _ := x11.property_wm_class(p)
		delete(xw.class)
		xw.class = strings.clone(class)
		if w != nil {
			delete(w.app_id)
			w.app_id = strings.clone(class)
		}
	case A[._NET_WM_PID]:
		if p.type == x11.ATOM_CARDINAL && x11.property_u32_count(p) >= 1 {
			xw.pid = i32(x11.property_u32(p, 0))
		} else if initial && xw.pid == 0 {
			x11.xres_query_client_pid(conn, xw.xid, proc(conn: ^x11.Connection, pid: i32, err: ^x11.Error, data: rawptr) {
				if xw := xwm_find(x11.Window(uintptr(data))); xw != nil && err == nil && pid > 0 && xw.pid == 0 {
					xw.pid = pid
				}
			}, rawptr(uintptr(xw.xid)))
		}
	case A[.WM_PROTOCOLS]:
		xw.delete_window = x11.property_has_atom(p, A[.WM_DELETE_WINDOW])
		xw.take_focus = x11.property_has_atom(p, A[.WM_TAKE_FOCUS])
	case x11.ATOM_WM_HINTS:
		h, ok := x11.property_wm_hints(p)
		xw.input = !ok || h.flags & x11.WM_HINT_INPUT == 0 || h.input
	case x11.ATOM_WM_NORMAL_HINTS:
		if w == nil {
			break
		}
		h, ok := x11.property_size_hints(p)
		xw.hint_min, xw.hint_max = {}, {}
		if ok && h.flags & x11.SIZE_HINT_P_MIN_SIZE != 0 {
			xw.hint_min = {int(h.min_width), int(h.min_height)}
		}
		if ok && h.flags & x11.SIZE_HINT_P_MAX_SIZE != 0 {
			xw.hint_max = {int(h.max_width), int(h.max_height)}
		}
		xwm_update_size_limits(xw)
	case A[._MOTIF_WM_HINTS]:
		if w == nil {
			break
		}
		h, ok := x11.property_motif_hints(p)
		ssd := !(ok && h.flags & x11.MOTIF_HINT_DECORATIONS != 0 && h.decorations == 0)
		if ssd != w.ssd {
			w.ssd = ssd
			xwm_update_frame_extents(xw)
			damage_all()
		}
	case x11.ATOM_WM_TRANSIENT_FOR:
		xw.transient_for = x11.property_u32(p, 0)
	case A[._NET_WM_WINDOW_TYPE]:
		xw.window_type = x11.property_u32(p, 0)
	case A[._NET_WM_STATE]:
		// Only the state a window asks for before it is mapped (EWMH); later
		// changes come as client messages, and we write this property ourselves.
		B := &xwin.atoms
		if initial && w != nil && x11.property_has_atom(p, B[._NET_WM_STATE_MAXIMIZED_VERT]) &&
		   x11.property_has_atom(p, B[._NET_WM_STATE_MAXIMIZED_HORZ]) {
			window_set_maximized(w, true)
		}
		if initial && w != nil && x11.property_has_atom(p, B[._NET_WM_STATE_FULLSCREEN]) {
			window_set_fullscreen(w, true)
		}
	}
}

// Window sizes are logical content sizes: the X size of a minimum is at least it,
// that of a maximum at most it. The hints include the margin.
@(private = "file")
xwm_update_size_limits :: proc(xw: ^X11_Window) {
	w := xw.window
	e := xw.extents
	w.min_w = logical_from_x(max(xw.hint_min.x - e.l - e.r, 0))
	w.min_h = logical_from_x(max(xw.hint_min.y - e.t - e.b, 0))
	w.max_w = xw.hint_max.x > 0 ? max(logical_from_x_max(xw.hint_max.x - e.l - e.r), 1) : 0
	w.max_h = xw.hint_max.y > 0 ? max(logical_from_x_max(xw.hint_max.y - e.t - e.b), 1) : 0
}

// _GTK_FRAME_EXTENTS arrived: left, right, top, bottom; {} without the property.
@(private = "file")
xwm_on_extents :: proc(conn: ^x11.Connection, xw: ^X11_Window, p: x11.Property, initial: bool) {
	xw.extents_reads -= 1
	if xw.window == nil {
		return
	}
	e: Insets
	if p.type == x11.ATOM_CARDINAL && x11.property_u32_count(p) >= 4 {
		MAX :: 1024 // far more than any shadow: keeps the sizes sane
		v: [4]int
		for i in 0 ..< 4 {
			v[i] = int(min(x11.property_u32(p, i), MAX))
		}
		e = {l = v[0], r = v[1], t = v[2], b = v[3]}
	}
	if e != xw.extents {
		// At first the X window has its margin already. Later (GTK drops the shadow
		// of a maximized window) the content keeps its size and place, and the X
		// window changes around it.
		g := xwm_window_geometry(xw)
		xw.extents = e
		xwm_update_size_limits(xw)
		if !initial {
			xwm_set_content_size(xw, g.w, g.h)
			xwm_window_configure(xw)
		}
		damage_all()
	}
	if req, waiting := xw.waiting_request.?; waiting && xw.extents_reads == 0 {
		xw.waiting_request = nil
		xwm_configure_request(conn, req)
	}
}

@(private = "file")
xwm_update_title :: proc(xw: ^X11_Window) {
	w := xw.window
	if w == nil {
		return
	}
	title := xw.net_name != "" ? xw.net_name : xw.wm_name
	if title != w.title {
		delete(w.title)
		w.title = strings.clone(title)
		damage_all()
	}
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

// X events of the window manager connection that concern windows.
xwm_window_event :: proc(conn: ^x11.Connection, ev: ^x11.Event) {
	#partial switch e in ev.data {
	case x11.Create_Notify_Event:
		if e.parent != xwm.root || e.window == xwm.check || e.window == xsel.window || e.window == xdnd_proxy {
			break
		}
		xw := xwm_record(e.window)
		xw.x, xw.y = int(e.x), int(e.y)
		xw.width, xw.height = int(e.width), int(e.height)
		xw.override_redirect = e.override_redirect
	case x11.Map_Request_Event:
		xw := xwm_record(e.window)
		xw.override_redirect = false
		xwm_manage(xw)
	case x11.Map_Notify_Event:
		if xw := xwm_find(e.window); xw != nil {
			xw.override_redirect = e.override_redirect
			if xw.override_redirect && xw.window == nil {
				xwm_overlay_show(xw)
				// Menus are told apart from tooltips by their type.
				xwm_fetch_property(xw.xid, xwm.atoms[._NET_WM_WINDOW_TYPE], false)
			}
		}
	case x11.Unmap_Notify_Event:
		// Real ones come from the root (SubstructureNotify); a withdrawing
		// client also sends a synthetic one (ICCCM 4.1.4).
		if xw := xwm_find(e.window); xw != nil {
			xwm_overlay_hide(xw)
			if xw.surface != nil {
				xw.surface.xwl_window = nil
				xw.surface = nil
			}
			xw.serial = 0
			xwm_unmanage(xw, false)
		}
	case x11.Destroy_Notify_Event:
		for xw, i in xwin.list {
			if xw.xid != e.window {
				continue
			}
			xwm_overlay_hide(xw)
			if xw.surface != nil {
				xw.surface.xwl_window = nil
				xw.surface = nil
			}
			xwm_unmanage(xw, true)
			xdnd_window_gone(xw)
			ordered_remove(&xwin.list, i)
			xwm_record_free(xw)
			break
		}
	case x11.Configure_Notify_Event:
		// Managed windows are only moved by us; keep our own (newer) values.
		if xw := xwm_find(e.window); xw != nil && xw.window == nil && !ev.sent {
			xw.x, xw.y = int(e.x), int(e.y)
			xw.width, xw.height = int(e.width), int(e.height)
			if xw.in_overlays {
				damage_all() // a menu moved or resized itself
			}
		}
	case x11.Configure_Request_Event:
		xwm_configure_request(conn, e)
	case x11.Property_Notify_Event:
		xw := xwm_find(e.window)
		if xw == nil || xw.window == nil || e.atom == xwm.atoms[._NET_WM_STATE] {
			break
		}
		for p in xwm_watched_props() {
			if p == e.atom {
				xwm_fetch_property(xw.xid, p, false)
			}
		}
	case x11.Focus_In_Event:
		// A client took the X focus to another top-level window: give it back
		// to the focused one (focus follows our focus, not the client).
		NOTIFY_NORMAL :: 0
		NOTIFY_POINTER :: 5
		if e.mode != NOTIFY_NORMAL || e.detail == NOTIFY_POINTER || xwin.focused == x11.NONE || e.event == xwin.focused {
			break
		}
		if xw := xwm_find(e.event); xw != nil && xw.window != nil {
			x11.set_input_focus(conn, xwin.focused, x11.REVERT_TO_POINTER_ROOT)
		}
	case x11.Client_Message_Event:
		xwm_client_message(conn, e)
	}
}

@(private = "file")
xwm_configure_request :: proc(conn: ^x11.Connection, e: x11.Configure_Request_Event) {
	m := u32(e.value_mask)
	xw := xwm_find(e.window)
	if xw == nil || xw.window == nil {
		// Not managed (yet): do what the client asked.
		v: x11.Value_List
		x11.value_list_set(&v, m & x11.CONFIG_X, u32(i32(e.x)))
		x11.value_list_set(&v, m & x11.CONFIG_Y, u32(i32(e.y)))
		x11.value_list_set(&v, m & x11.CONFIG_WIDTH, u32(e.width))
		x11.value_list_set(&v, m & x11.CONFIG_HEIGHT, u32(e.height))
		x11.value_list_set(&v, m & x11.CONFIG_BORDER_WIDTH, u32(e.border_width))
		x11.value_list_set(&v, m & x11.CONFIG_SIBLING, u32(e.sibling))
		x11.value_list_set(&v, m & x11.CONFIG_STACK_MODE, u32(e.stack_mode))
		x11.configure_window(conn, e.window, v)
		// Record it now: the MapRequest can arrive before the ConfigureNotify, and
		// a managed window ignores that notify (zenity mapped at 1x1 otherwise).
		if xw != nil {
			if m & x11.CONFIG_X != 0 { xw.x = int(e.x) }
			if m & x11.CONFIG_Y != 0 { xw.y = int(e.y) }
			if m & x11.CONFIG_WIDTH != 0 { xw.width = int(e.width) }
			if m & x11.CONFIG_HEIGHT != 0 { xw.height = int(e.height) }
		}
		return
	}
	// Managed: honor the size within the hints, never the position (the
	// cascade places windows deterministically). Always answer (ICCCM 4.1.5).
	w := xw.window
	if xw.extents_reads > 0 {
		// The size may belong to a margin we do not know yet: answer after the read.
		req := e
		if old, waiting := xw.waiting_request.?; waiting {
			if m & x11.CONFIG_WIDTH == 0 { req.width = old.width }
			if m & x11.CONFIG_HEIGHT == 0 { req.height = old.height }
			req.value_mask |= old.value_mask
		}
		xw.waiting_request = req
		return
	}
	if !w.maximized && !w.fullscreen && m & (x11.CONFIG_WIDTH | x11.CONFIG_HEIGHT) != 0 {
		ext := xw.extents
		nw := logical_from_x((m & x11.CONFIG_WIDTH != 0 ? int(e.width) : xw.width) - ext.l - ext.r)
		nh := logical_from_x((m & x11.CONFIG_HEIGHT != 0 ? int(e.height) : xw.height) - ext.t - ext.b)
		w.req_w, w.req_h = window_limit_size(w, nw, nh)
	}
	xwm_window_configure(xw, true)
}

// EWMH _NET_WM_MOVERESIZE directions to xdg resize edge bits.
@(private = "file")
MOVERESIZE_EDGES := [8]u32 {
	EDGE_TOP | EDGE_LEFT, EDGE_TOP, EDGE_TOP | EDGE_RIGHT, EDGE_RIGHT,
	EDGE_BOTTOM | EDGE_RIGHT, EDGE_BOTTOM, EDGE_BOTTOM | EDGE_LEFT, EDGE_LEFT,
}

@(private = "file")
xwm_client_message :: proc(conn: ^x11.Connection, e: x11.Client_Message_Event) {
	if e.format != 32 {
		return
	}
	A := &xwm.atoms
	B := &xwin.atoms
	d := x11.client_message_u32(e)
	if e.type == A[.WL_SURFACE_SERIAL] {
		xw := xwm_record(e.window)
		xw.serial = u64(d[1]) << 32 | u64(d[0])
		if srv.debug {
			log("xwm: window 0x%x has surface serial %d", xw.xid, xw.serial)
		}
		for s in srv.surfaces {
			if s.client == xwl.client && s.xwl_serial == xw.serial {
				xwm_pair(xw, s)
				break
			}
		}
		return
	}
	xw := xwm_find(e.window)
	if xw == nil || xw.window == nil {
		return
	}
	w := xw.window
	switch e.type {
	case A[._NET_WM_STATE]:
		ACTION_REMOVE :: 0
		ACTION_ADD :: 1
		ACTION_TOGGLE :: 2
		maxv, maxh := B[._NET_WM_STATE_MAXIMIZED_VERT], B[._NET_WM_STATE_MAXIMIZED_HORZ]
		if d[1] == maxv || d[1] == maxh || d[2] == maxv || d[2] == maxh {
			want := w.maximized
			switch d[0] {
			case ACTION_REMOVE: want = false
			case ACTION_ADD:    want = true
			case ACTION_TOGGLE: want = !w.maximized
			}
			window_set_maximized(w, want)
		}
		if fs := B[._NET_WM_STATE_FULLSCREEN]; d[1] == fs || d[2] == fs {
			want := w.fullscreen
			switch d[0] {
			case ACTION_REMOVE: want = false
			case ACTION_ADD:    want = true
			case ACTION_TOGGLE: want = !w.fullscreen
			}
			window_set_fullscreen(w, want)
		}
	case B[._NET_WM_MOVERESIZE]:
		// The root position (d[0], d[1]; X units) is not used: the move or resize
		// starts at the pointer, which is where the client saw the press.
		// A CANCEL while the button is still down is ignored: the grab takes the
		// pointer from Xwayland, which then reports a release to the app, and GTK
		// answers that with CANCEL. The grab ends on the real release anyway.
		MOVE :: 8
		CANCEL :: 11
		dir := d[2]
		if srv.debug {
			log("xwm: window 0x%x _NET_WM_MOVERESIZE %d, buttons down %d", xw.xid, dir, len(seat.buttons_down))
		}
		if dir < 8 {
			shell_begin_resize(w, MOVERESIZE_EDGES[dir])
		} else if dir == MOVE {
			shell_begin_move(w)
		} else if dir == CANCEL && len(seat.buttons_down) == 0 && shell.grab_window == w.id && (shell.grab == .Move || shell.grab == .Resize) {
			shell.grab = .None
		}
	case A[._NET_ACTIVE_WINDOW]:
		if w.mapped {
			window_focus(w)
		}
	case B[.WM_CHANGE_STATE]:
		if d[0] == x11.WM_STATE_ICONIC && w.mapped {
			window_minimize(w)
		}
	case B[._NET_CLOSE_WINDOW]:
		window_close(w)
	}
}

