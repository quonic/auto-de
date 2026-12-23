package server

// Drag-and-drop between X11 and Wayland windows (XDND version 5). A drag between
// two X windows needs nothing from us: the X apps talk to each other.
//
// Into an X window (xdnd_out): a Wayland drag, or the drop method, is over an X
// window with XdndAware. We are the XDND source: Enter, Position (one at a time,
// each waits for its Status) and Drop or Leave, sent from the selection bridge's
// window, which owns XdndSelection. The target converts XdndSelection to get the
// data (xsel_on_selection_request). Its Status is the accept and action of the
// drag, and its Finished ends the drop. A release while a Status is on the way waits
// for it (drop_wanted). A target with XdndProxy gets its messages through that window.
//
// Out of an X window (xdnd_in): an X client that takes XdndSelection while a
// button is down on an X window starts a drag. It keeps the pointer (the button
// grab stays on its surface) and looks for the X window under the pointer, but X
// does not know about Wayland windows. So while the pointer is not over an X
// window, an invisible window that takes XDND covers the X screen (proxy), and what
// the client tells it becomes a drag of kind .X11 in dnd.odin, with an .X11
// source. The keys stay with the X client too: it changes the action (Position)
// and cancels on Escape (Leave).

import "core:strings"
import x11 "autode:x11"

XDND_VERSION :: 5
XDND_WAIT_MS :: 2000 // for the X client's next message once the button is released
XDND_FINISH_MS :: 3000 // for finish from a Wayland target, before the X source is told

Xdnd_Out :: struct {
	id:          u64, // of this visit; an interning reply for an older one is ignored
	target:      x11.Window, // 0 = not over an X window that takes drops
	dest:        x11.Window, // where its messages go: its XdndProxy, else the target
	version:     u32,
	source:      ^Data_Source, // nil once it is freed
	entered:     bool, // Enter sent
	waiting:     bool, // Position sent, its Status is on the way
	dirty:       bool, // the pointer or the modifiers changed since
	drop_wanted: bool, // the button was released before the Status
	dropped:     bool, // Drop sent, waiting for Finished
	deadline:    i64,  // of drop_wanted
}

Xdnd_In :: struct {
	active:        bool, // an X client drags: it owns XdndSelection, and the proxy is in use
	proxy_mapped:  bool,
	origin:        ^X11_Window, // may be gone: only compared (xdnd_window_gone)
	source_window: x11.Window, // from Enter, 0 = none
	action:        u32,        // the action it asks for (DND_*), from Position
	has_position:  bool,
	time:          x11.Timestamp, // of its last Position or Drop; Qt finds the drag by it
	source:        ^Data_Source, // ours; nil until the types are known
	dropped:       bool,       // Drop received, waiting for finish from the Wayland target
	deadline:      i64,        // 0 = none
}

xdnd_out: Xdnd_Out
xdnd_in: Xdnd_In
xdnd_proxy: x11.Window // created once per connection

// From xsel_init, once the atoms and xsel.window exist.
xdnd_init :: proc(conn: ^x11.Connection) {
	screen := x11.default_screen(conn)
	// InputOnly: no wl_surface, nothing to draw.
	xdnd_proxy = x11.generate_id(conn)
	x11.create_window(conn, xdnd_proxy, xwm.root, 0, 0, screen.width, screen.height, class = x11.WINDOW_CLASS_INPUT_ONLY,
		values = x11.value_list({x11.CW_OVERRIDE_REDIRECT, 1}))
	// Chromium only sees windows that have a name.
	x11.change_property_string(conn, x11.PROP_MODE_REPLACE, xdnd_proxy, x11.ATOM_WM_NAME, x11.ATOM_STRING, "autode-xdnd")
	version := [1]u32{XDND_VERSION}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, xdnd_proxy, xwin.atoms[.XdndAware], x11.ATOM_ATOM, version[:])
}

// From xsel_stop: Xwayland is gone (xsel.active is false, so nothing is sent).
xdnd_stop :: proc() {
	if drag.kind == .X11 || xdnd_out.drop_wanted {
		drag_cancel()
	}
	out_source := xdnd_out.source
	dropped := xdnd_out.dropped
	xdnd_out = {}
	if out_source != nil && dropped {
		source_dnd_cancelled(out_source)
	}
	xdnd_in_reset()
	xdnd_in = {}
	xdnd_proxy = 0
}

// Something waits for a deadline: keeps the selection timer running.
xdnd_busy :: proc() -> bool {
	return xdnd_out.drop_wanted || xdnd_in.deadline != 0
}

// From on_xsel_timer.
xdnd_tick :: proc(now: i64) {
	if xdnd_out.drop_wanted && now >= xdnd_out.deadline {
		// The target does not answer: no drop.
		drag_cancel()
	}
	if xdnd_in.deadline == 0 || now < xdnd_in.deadline {
		return
	}
	if !xdnd_in.dropped {
		xdnd_in.deadline = 0
		if drag.kind == .X11 {
			drag_cancel()
		}
		xdnd_in_reset()
		return
	}
	for inc in xsel.incoming {
		if inc.sel == .Dnd {
			xdnd_in.deadline = now + XDND_FINISH_MS * 1_000_000 // still reading
			return
		}
	}
	// Some Wayland apps never call finish. The X source would wait for minutes.
	xdnd_in_finish(true)
}

@(private = "file")
xdnd_deadline :: proc(ms: i64) -> i64 {
	xsel_timer_set(true)
	return now_ns() + ms * 1_000_000
}

@(private = "file")
xdnd_send :: proc(to: x11.Window, type: Xwm_Win_Atom, words: [5]u32) {
	if xsel.active && xwm.conn != nil {
		x11.send_event(xwm.conn, false, to, 0, x11.client_message_from_u32(to, xwin.atoms[type], words))
	}
}

// To the X window under our drag. The message names the target, also when a proxy gets it.
@(private = "file")
xdnd_out_send :: proc(type: Xwm_Win_Atom, words: [5]u32) {
	if xsel.active && xwm.conn != nil {
		x11.send_event(xwm.conn, false, xdnd_out.dest, 0, x11.client_message_from_u32(xdnd_out.target, xwin.atoms[type], words))
	}
}

@(private = "file")
xdnd_action_atom :: proc(action: u32) -> u32 {
	A := &xwin.atoms
	switch action {
	case DND_COPY: return u32(A[.XdndActionCopy])
	case DND_MOVE: return u32(A[.XdndActionMove])
	case DND_ASK:  return u32(A[.XdndActionAsk])
	}
	return x11.NONE
}

// An X window went away (DestroyNotify).
xdnd_window_gone :: proc(xw: ^X11_Window) {
	if xdnd_out.target == xw.xid {
		src := xdnd_out.source
		if xdnd_out.dropped {
			xdnd_out = {}
			if src != nil {
				source_dnd_cancelled(src)
			}
		} else {
			xdnd_out_target_lost()
		}
	}
	if xdnd_in.origin == xw {
		xdnd_in.origin = nil
	}
}

// ---------------------------------------------------------------------------
// Into an X window
// ---------------------------------------------------------------------------

// The X window of a surface, if it takes drops.
xdnd_target :: proc(s: ^Surface) -> ^X11_Window {
	root := surface_root(s)
	if !xsel.active || root == nil || root.xwl_window == nil {
		return nil
	}
	xw := root.xwl_window
	_, version := xdnd_dest(xw)
	return version >= 3 ? xw : nil // older versions are extinct
}

// The window that gets the XDND messages for xw, and the XDND version it has.
@(private = "file")
xdnd_dest :: proc(xw: ^X11_Window) -> (dest: x11.Window, version: int) {
	if xw.xdnd_proxy_ok {
		return xw.xdnd_proxy, xw.xdnd_proxy_version
	}
	return xw.xid, xw.xdnd_version
}

// XdndProxy of xw was read. The proxy must name itself as its proxy: otherwise the
// property is left over from a dead client, and the XID may be another window by now.
// The callback data packs the proxy and xw.
xdnd_read_proxy :: proc(conn: ^x11.Connection, xw: ^X11_Window, proxy: x11.Window) {
	xw.xdnd_proxy = proxy
	xw.xdnd_proxy_ok = false
	if proxy == x11.NONE {
		return
	}
	key := u64(proxy) << 32 | u64(xw.xid)
	x11.get_property(conn, proxy, xwin.atoms[.XdndProxy], proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
		proxy := x11.Window(u64(uintptr(data)) >> 32)
		if err != nil || p.type != x11.ATOM_WINDOW || x11.property_u32(p, 0) != u32(proxy) {
			return
		}
		x11.get_property(conn, proxy, xwin.atoms[.XdndAware], proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
			key := u64(uintptr(data))
			xw := xwm_find(x11.Window(key & 0xffff_ffff))
			if err != nil || xw == nil || xw.xdnd_proxy != x11.Window(key >> 32) {
				return // gone, or the property changed since
			}
			xw.xdnd_proxy_ok = true
			xw.xdnd_proxy_version = int(min(x11.property_u32(p, 0), 255))
		}, data)
	}, rawptr(uintptr(key)))
}

xdnd_out_enter :: proc(xw: ^X11_Window, src: ^Data_Source) {
	conn := xwm.conn
	if xdnd_out.dropped && xdnd_out.source != nil {
		// The last target never sent Finished; there is only one XdndSelection.
		old := xdnd_out.source
		xdnd_out = {}
		source_dnd_cancelled(old)
	}
	dest, version := xdnd_dest(xw)
	xsel_last_id += 1
	xdnd_out = Xdnd_Out {
		id      = xsel_last_id,
		target  = xw.xid,
		dest    = dest,
		version = u32(min(version, XDND_VERSION)),
		source  = src,
	}
	if !xsel.owners[.Dnd].owned {
		x11.set_selection_owner(conn, xsel.window, xsel_atom(.Dnd))
		xsel.owners[.Dnd].owned = true
	}
	names := make([dynamic]string, context.temp_allocator)
	for m in src.mimes {
		if strings.contains_rune(m, '/') {
			append(&names, m)
		}
	}
	x11.intern_atoms(conn, names[:], on_xdnd_types, rawptr(uintptr(xdnd_out.id)))
}

@(private = "file")
on_xdnd_types :: proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
	src := xdnd_out.source
	if xdnd_out.id != u64(uintptr(data)) || xdnd_out.target == 0 || src == nil || !xsel.active {
		return
	}
	types := make([dynamic]u32, context.temp_allocator)
	for a in atoms {
		if a != x11.NONE {
			append(&types, u32(a))
		}
	}
	if xsel_text_mime(src) != "" {
		append(&types, u32(xwm.atoms[.UTF8_STRING]), u32(x11.ATOM_STRING), u32(xsel.atoms[.TEXT]))
	}
	words := [5]u32{0 = u32(xsel.window), 1 = xdnd_out.version << 24}
	for t, i in types {
		if i < 3 {
			words[2 + i] = t
		}
	}
	if len(types) > 3 {
		words[1] |= 1
		x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, xsel.window, xwin.atoms[.XdndTypeList], x11.ATOM_ATOM, types[:])
	}
	xdnd_out_send(.XdndEnter, words)
	xdnd_out.entered = true
	xdnd_out_position()
}

// The pointer moved, or a modifier changed.
xdnd_out_update :: proc() {
	switch {
	case xdnd_out.target == 0 || xdnd_out.dropped || !xdnd_out.entered:
	case xdnd_out.waiting: xdnd_out.dirty = true
	case: xdnd_out_position()
	}
}

@(private = "file")
xdnd_out_position :: proc() {
	src := xdnd_out.source
	if src == nil {
		return
	}
	x, y := seat.px, seat.py
	if x_physical() {
		x, y = x_phys_point(x), x_phys_point(y)
	}
	xdnd_out.waiting = true
	xdnd_out.dirty = false
	xdnd_out_send(.XdndPosition, {
		u32(xsel.window), 0, (u32(int(x)) & 0xffff) << 16 | u32(int(y)) & 0xffff, x11.CURRENT_TIME,
		xdnd_action_atom(xdnd_out_action(src)),
	})
}

// In XDND the source proposes the action: the modifier's, else copy.
@(private = "file")
xdnd_out_action :: proc(src: ^Data_Source) -> u32 {
	if m := drag_modifier_action(seat.mods_depressed); m & src.dnd_actions != 0 {
		return m
	}
	for a in ([]u32{DND_COPY, DND_MOVE, DND_ASK}) {
		if src.dnd_actions & a != 0 {
			return a
		}
	}
	return 0
}

// A Status or the Enter is still on the way: too early to decide on a drop.
xdnd_out_undecided :: proc() -> bool {
	return xdnd_out.target != 0 && !xdnd_out.dropped && (!xdnd_out.entered || xdnd_out.waiting)
}

// The button was released while undecided: on_status or the timer goes on.
xdnd_out_want_drop :: proc() {
	if !xdnd_out.drop_wanted {
		xdnd_out.drop_wanted = true
		xdnd_out.deadline = xdnd_deadline(XDND_WAIT_MS)
	}
}

// The target's surface or window is going away. A drop that waits for its Status is
// cancelled by the timer: too early to look for a new pointer focus here.
xdnd_out_target_lost :: proc() {
	wanted := xdnd_out.drop_wanted
	xdnd_out_leave()
	if wanted {
		xdnd_out.drop_wanted = true
	}
}

xdnd_out_leave :: proc() {
	if xdnd_out.dropped {
		return
	}
	if xdnd_out.target != 0 && xdnd_out.entered {
		xdnd_out_send(.XdndLeave, {0 = u32(xsel.window)})
	}
	xdnd_out = {}
}

xdnd_out_drop :: proc() {
	xdnd_out.drop_wanted = false
	xdnd_out.dropped = true
	xdnd_out_send(.XdndDrop, {0 = u32(xsel.window), 2 = x11.CURRENT_TIME})
}

// The target asked for data after the drop: the type it reads is the one that
// counts (XDND does not say which one was accepted).
xdnd_out_read :: proc(src: ^Data_Source, mime: string) {
	if !xdnd_out.dropped {
		return
	}
	if src == last_drop_source {
		delete(last_drop.mime)
		last_drop.mime = strings.clone(mime)
	}
	if src == auto_drop.source {
		delete(auto_drop.mime)
		auto_drop.mime = strings.clone(mime)
	}
}

// ---------------------------------------------------------------------------
// Out of an X window
// ---------------------------------------------------------------------------

// XFixes: XdndSelection has a new owner (not us), or none.
xdnd_owner_changed :: proc(owner: x11.Window) {
	if owner == x11.NONE && drag.kind == .X11 {
		drag_cancel() // the X client is gone
		xdnd_in_reset()
		return
	}
	origin := surface_root(seat.grab_surface)
	if owner == x11.NONE || len(seat.buttons_down) == 0 || origin == nil || origin.xwl_window == nil {
		return
	}
	if drag.kind == .X11 {
		return // took it again during its drag
	}
	xdnd_in_finish(true) // the last drop, if its target never finished
	xdnd_in_reset()
	xdnd_in.active = true
	xdnd_in.origin = origin.xwl_window
	xdnd_pointer_moved(true)
}

// The pointer moved, a window changed under it (moved = false). X
// windows see the drag themselves; everything else is behind the proxy.
xdnd_pointer_moved :: proc(moved: bool) {
	if !xdnd_in.active {
		return
	}
	under := surface_root(surface_at(seat.px, seat.py))
	over_x := under != nil && under.xwl_window != nil
	xdnd_proxy_map(!over_x)
	if drag.kind == .X11 {
		if moved {
			drag_update()
		} else {
			drag_refresh()
		}
	}
}

@(private = "file")
xdnd_proxy_map :: proc(on: bool) {
	if on == xdnd_in.proxy_mapped || !xsel.active || xwm.conn == nil {
		return
	}
	xdnd_in.proxy_mapped = on
	if !on {
		x11.unmap_window(xwm.conn, xdnd_proxy)
		return
	}
	d := desktop_rect()
	x11.configure_window(xwm.conn, xdnd_proxy, x11.value_list(
		{x11.CONFIG_WIDTH, u32(x_from_logical(d.x + d.w))}, {x11.CONFIG_HEIGHT, u32(x_from_logical(d.y + d.h))},
		{x11.CONFIG_STACK_MODE, x11.STACK_ABOVE}))
	x11.map_window(xwm.conn, xdnd_proxy)
}

// The last button was released. The X client decides now: Drop or Leave. Its Enter
// may still be on the way.
xdnd_released :: proc() {
	if !xdnd_in.active {
		return
	}
	if drag.kind == .X11 || xdnd_in.proxy_mapped {
		xdnd_in.deadline = xdnd_deadline(XDND_WAIT_MS)
	} else {
		xdnd_in_reset()
	}
}

// The drag is over, or never reached a Wayland window: forget its data.
@(private = "file")
xdnd_in_reset :: proc() {
	src := xdnd_in.source
	xdnd_proxy_map(false)
	xsel.owners[.Dnd].targets_id = 0
	xdnd_in = {}
	if src != nil {
		data_source_free(src)
	}
}

// Tell the X source that the drop is done. Does nothing without a drop.
@(private = "file")
xdnd_in_finish :: proc(ok: bool) {
	if !xdnd_in.dropped {
		return
	}
	action := ok && xdnd_in.source != nil ? xdnd_action_atom(xdnd_in.source.action) : x11.NONE
	xdnd_send(xdnd_in.source_window, .XdndFinished, {u32(xdnd_proxy), ok ? 1 : 0, action, 0, 0})
	xdnd_in_reset()
}

// From source_dnd_finished / source_dnd_cancelled of our source.
xdnd_in_source_done :: proc(src: ^Data_Source, ok: bool) {
	if src == xdnd_in.source {
		xdnd_in_finish(ok)
	}
}

// The Wayland target's accept or action changed, or a Position wants its answer.
xdnd_in_send_status :: proc() {
	src := xdnd_in.source
	if xdnd_in.source_window == 0 || xdnd_in.dropped {
		return
	}
	accepted := drag.kind == .X11 && src != nil && src.accepted && src.action != 0
	// Bit 1: send a Position for every motion (no rectangle).
	xdnd_send(xdnd_in.source_window, .XdndStatus, {
		u32(xdnd_proxy), accepted ? 3 : 2, 0, 0, accepted ? xdnd_action_atom(src.action) : x11.NONE,
	})
}

// The types of the drag are known (xsel_make_source). Takes src.
xdnd_in_source_ready :: proc(src: ^Data_Source) {
	if !xdnd_in.active || xdnd_in.source_window == 0 || xdnd_in.source != nil {
		data_source_free(src)
		return
	}
	xdnd_in.source = src
	xdnd_in_begin()
}

// Start the drag on the Wayland side once the types and the action are known.
@(private = "file")
xdnd_in_begin :: proc() {
	src := xdnd_in.source
	if src == nil || !xdnd_in.has_position {
		return
	}
	if drag.kind == .X11 {
		if src.dnd_wanted != xdnd_in.action {
			xdnd_in_set_action()
			drag_source_actions_changed()
		}
		return
	}
	if drag.kind != .None {
		return
	}
	xdnd_in_set_action()
	drag_begin(.X11, src)
	if xdnd_in.origin != nil {
		drag.origin = xdnd_in.origin.surface
	}
	if len(seat.buttons_down) == 0 {
		pointer_set_focus(nil)
		xdnd_in.deadline = xdnd_deadline(XDND_WAIT_MS)
	}
	drag_update()
}

// The target may answer with the action the source asks for, or copy (XDND).
@(private = "file")
xdnd_in_set_action :: proc() {
	src := xdnd_in.source
	src.dnd_wanted = xdnd_in.action
	src.dnd_actions = xdnd_in.action | DND_COPY
	src.dnd_actions_set = true
}

@(private = "file")
xdnd_in_enter :: proc(conn: ^x11.Connection, d: [5]u32) {
	if !xdnd_in.active || xdnd_in.dropped || drag.kind == .X11 {
		return
	}
	if src := xdnd_in.source; src != nil {
		xdnd_in.source = nil
		data_source_free(src)
	}
	xdnd_in.source_window = d[0]
	xdnd_in.has_position = false
	if d[1] & 1 == 0 {
		types := [3]u32{d[2], d[3], d[4]}
		xdnd_in_types(conn, types[:])
		return
	}
	x11.get_property(conn, d[0], xwin.atoms[.XdndTypeList], proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
		if err == nil && p.type == x11.ATOM_ATOM && xdnd_in.source_window == u32(uintptr(data)) {
			xdnd_in_types(conn, x11.property_u32s(p))
		}
	}, rawptr(uintptr(d[0])))
}

// Turn the type atoms into a source, the way a TARGETS reply of a selection owner
// is handled: it looks up the names and ends in xdnd_in_source_ready.
@(private = "file")
xdnd_in_types :: proc(conn: ^x11.Connection, types: []u32) {
	own := &xsel.owners[.Dnd]
	inc := xsel_in_new(.Targets, .Dnd, xwm.atoms[.TARGETS])
	inc.owner = own.x_owner
	inc.type = x11.ATOM_ATOM
	for t in types {
		if t != x11.NONE {
			append(&inc.data, u8(t), u8(t >> 8), u8(t >> 16), u8(t >> 24))
		}
	}
	own.targets_id = inc.id
	xsel_in_done(conn, inc, true)
}

// ---------------------------------------------------------------------------
// XDND messages to our two windows. Returns true if the message was one.
// ---------------------------------------------------------------------------

xdnd_client_message :: proc(conn: ^x11.Connection, e: x11.Client_Message_Event) -> bool {
	if e.format != 32 || (e.window != xsel.window && e.window != xdnd_proxy) {
		return false
	}
	A := &xwin.atoms
	d := x11.client_message_u32(e)
	// Some proxies answer with their own window instead of the target.
	from_target := xdnd_out.target != 0 && (d[0] == u32(xdnd_out.target) || d[0] == u32(xdnd_out.dest))
	from_source := xdnd_in.source_window != 0 && d[0] == u32(xdnd_in.source_window)
	switch e.type {
	case A[.XdndStatus]:
		if !from_target || xdnd_out.dropped || !xdnd_out.waiting {
			break
		}
		src := xdnd_out.source
		xdnd_out.waiting = false
		if src == nil {
			break
		}
		action: u32
		if d[1] & 1 != 0 {
			switch x11.Atom(d[4]) {
			case A[.XdndActionCopy]: action = DND_COPY
			case A[.XdndActionMove]: action = DND_MOVE
			case A[.XdndActionAsk]:  action = DND_ASK
			case: action = xdnd_out_action(src) // private: the target does what it wants
			}
			action &= src.dnd_actions
		}
		mime := ""
		if action != 0 {
			mime = xsel_text_mime(src)
			if mime == "" && len(src.mimes) > 0 {
				mime = src.mimes[0]
			}
		}
		source_set_accepted(src, mime)
		source_set_action(src, action)
		if xdnd_out.dirty {
			xdnd_out_position()
		} else if xdnd_out.drop_wanted {
			xdnd_out.drop_wanted = false
			drag_drop()
		}
	case A[.XdndFinished]:
		if !from_target || !xdnd_out.dropped {
			break
		}
		src := xdnd_out.source
		ok := xdnd_out.version < 5 || d[1] & 1 != 0
		xdnd_out = {}
		if src != nil {
			if ok {
				source_dnd_finished(src)
			} else {
				source_dnd_cancelled(src)
			}
		}
	case A[.XdndEnter]:
		xdnd_in_enter(conn, d)
	case A[.XdndPosition]:
		if !from_source || xdnd_in.dropped {
			break
		}
		switch x11.Atom(d[4]) {
		case A[.XdndActionMove]: xdnd_in.action = DND_MOVE
		case A[.XdndActionAsk]:  xdnd_in.action = DND_ASK
		case: xdnd_in.action = DND_COPY // also for link, which Wayland does not have
		}
		xdnd_in.has_position = true
		xdnd_in.time = d[3]
		xdnd_in_begin()
		xdnd_in_send_status()
	case A[.XdndLeave]:
		if !from_source || xdnd_in.dropped {
			break
		}
		if drag.kind == .X11 {
			if xdnd_in.proxy_mapped {
				drag_cancel() // Escape, or released where nobody accepts it
			} else {
				drag_send_leave() // it moved on to an X window
				drag_end()
			}
		}
		if len(seat.buttons_down) == 0 {
			xdnd_in_reset()
		} else if src := xdnd_in.source; src != nil {
			xdnd_in.source = nil
			xdnd_in.source_window = 0
			data_source_free(src)
		}
	case A[.XdndDrop]:
		if !from_source || xdnd_in.dropped {
			break
		}
		xdnd_in.dropped = true
		xdnd_in.time = d[2]
		if drag.kind == .X11 {
			xdnd_in.deadline = xdnd_deadline(XDND_FINISH_MS)
			drag_drop() // not accepted: cancels, which answers the X source
		} else {
			xdnd_in_finish(false)
		}
	case:
		return false
	}
	return true
}
