package server

// Bridge between the X11 (Xwayland) selections CLIPBOARD and PRIMARY and the
// Wayland clipboard and primary selection. Each pair is independent; "the
// selection" below is one of them. XdndSelection (the data of a drag, .Dnd) uses
// the same transfers; xwm_dnd.odin decides what it is.
//
// X owner -> Wayland: XFixes tells us when another X client takes the selection. We
// convert TARGETS into a property of a hidden window, map the targets to mime
// types and make an .X11 Data_Source the Wayland selection. A receive on that
// source (a Wayland paste or clipboard_get) converts the target into one of
// XSEL_PROPS properties, reads it (INCR: one chunk per PropertyNotify) and
// writes the bytes to the fd with pipe_write_async.
//
// Wayland owner -> X: when the Wayland selection changes to a non-X11 source,
// the hidden window takes it in X. A SelectionRequest reads the data from the
// source through a non-blocking pipe (automation text directly), then sets the
// requestor's property (INCR above one request) and sends SelectionNotify.
//
// Text mapping: UTF8_STRING, STRING and TEXT <-> text/plain;charset=utf-8,
// text/plain, UTF8_STRING and TEXT (all UTF-8: STRING data is converted from
// Latin-1). The STRING mime is the raw Latin-1 STRING target. Targets and mime
// types that contain '/' pass through unchanged.
//
// Every X reply is matched by transfer id, never by pointer, and every
// transfer has a deadline (XSEL_TIMEOUT_MS since its last progress).

import "core:reflect"
import "core:strings"
import "core:sys/linux"
import x11 "autode:x11"

XSEL_PROPS      :: 8 // concurrent X -> Wayland transfers; more wait in a queue
XSEL_TIMEOUT_MS :: 5000
XSEL_MAX_BYTES  :: 64 << 20
XSEL_TICK_MS    :: 250

Xsel_Atom :: enum {
	TIMESTAMP,
	TEXT,
	MULTIPLE,
	_AUTODE_SEL_0, // the property pool, XSEL_PROPS entries
	_AUTODE_SEL_1,
	_AUTODE_SEL_2,
	_AUTODE_SEL_3,
	_AUTODE_SEL_4,
	_AUTODE_SEL_5,
	_AUTODE_SEL_6,
	_AUTODE_SEL_7,
}

#assert(int(Xsel_Atom._AUTODE_SEL_7) - int(Xsel_Atom._AUTODE_SEL_0) + 1 == XSEL_PROPS)

Xsel_In_Kind :: enum {
	Targets, // TARGETS of a new X owner, becomes the .X11 source
	Data,    // a receive on the .X11 source
}

Xsel_In_State :: enum {
	Queued,     // waiting for a free property
	Converting, // ConvertSelection sent
	Reading,    // GetProperty sent
	Incr,       // INCR: one GetProperty per new chunk
	Names,      // Targets: GetAtomName for unknown targets
}

// X owner -> us.
Xsel_Incoming :: struct {
	id:         u64,
	kind:       Xsel_In_Kind,
	sel:        Selection_Kind,
	state:      Xsel_In_State,
	owner:      x11.Window, // Targets: the owner it was asked for
	target:     x11.Atom,
	to_utf8:    bool,       // a STRING reply is Latin-1: convert it
	fd:         linux.Fd,   // Data: where the bytes go
	prop:       int,        // pool slot, -1 if none
	type:       x11.Atom,   // type of the received value
	data:       [dynamic]u8,
	names:      [dynamic]x11.Atom, // Names: atoms asked for, in request order
	names_head: int,
	deadline:   i64,
}

Xsel_Out_State :: enum {
	Interning, // TARGETS: waiting for the mime atoms
	Reading,   // reading the Wayland source's pipe
	Incr,      // INCR: one chunk per PropertyDelete of the requestor
}

// Us -> X requestor.
Xsel_Outgoing :: struct {
	id:        u64,
	state:     Xsel_Out_State,
	requestor: x11.Window,
	sel:       Selection_Kind,
	selection: x11.Atom,
	target:    x11.Atom,
	property:  x11.Atom,
	time:      x11.Timestamp,
	type:      x11.Atom, // type of the property we set
	to_latin1: bool,     // STRING target: UTF-8 -> Latin-1
	pipe:      Watch,    // fd -1 when not reading
	data:      [dynamic]u8,
	offset:    int,
	mask_set:  bool,     // we selected PropertyChange on the requestor
	deadline:  i64,
	done:      bool,     // off the loop; freed in xsel_sweep
}

// Ownership of one X selection.
Xsel_Owner :: struct {
	owned:      bool,          // our window owns it
	owner_time: x11.Timestamp, // when it got it (for TIMESTAMP)
	x_owner:    x11.Window,    // latest owner XFixes told us about
	targets_id: u64,           // the TARGETS fetch that may become the source
}

Xsel :: struct {
	active:     bool, // atoms interned, window created
	window:     x11.Window,
	atoms:      [Xsel_Atom]x11.Atom,
	owners:     [Selection_Kind]Xsel_Owner,
	prop_busy:  [XSEL_PROPS]bool,
	next_prop:  int,
	incoming:   [dynamic]^Xsel_Incoming,
	outgoing:   [dynamic]^Xsel_Outgoing,
	timer:      Watch,
	has_timer:  bool, // timer.fd is ours
	timer_on:   bool,
}

xsel: Xsel
xsel_last_id: u64 // never reset: replies of an old connection never match

xsel_atom :: proc(sel: Selection_Kind) -> x11.Atom {
	switch sel {
	case .Clipboard: return xwm.atoms[.CLIPBOARD]
	case .Primary: return x11.ATOM_PRIMARY
	case .Dnd: return xwin.atoms[.XdndSelection]
	}
	return x11.NONE
}

// What our window serves when it owns the selection.
xsel_source :: proc(sel: Selection_Kind) -> ^Data_Source {
	return sel == .Dnd ? xdnd_out.source : selections[sel].source
}

// The selection an X atom names; ok = false for one we do not bridge.
xsel_from_atom :: proc(a: x11.Atom) -> (sel: Selection_Kind, ok: bool) {
	for s in Selection_Kind {
		if xsel_atom(s) == a {
			return s, true
		}
	}
	return
}

// From xwm_setup_root: intern our atoms, then create the hidden window.
xsel_init :: proc(conn: ^x11.Connection) {
	xsel_stop()
	finished := xsel.outgoing // done transfers wait for xsel_sweep
	xsel = {}
	xsel.outgoing = finished
	if !conn.xfixes.present {
		log("xwm: no XFixes extension; the selections are not shared with X")
		return
	}
	names: [len(Xsel_Atom)]string
	for a in Xsel_Atom {
		names[a] = reflect.enum_string(a)
	}
	x11.intern_atoms(conn, names[:], proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
		if err != nil {
			log("xwm: cannot intern selection atoms (X error %d)", err.code)
			return
		}
		for a in Xsel_Atom {
			xsel.atoms[a] = atoms[int(a)]
		}
		xsel.window = x11.generate_id(conn)
		x11.create_window(conn, xsel.window, xwm.root, -100, -100, 1, 1, class = x11.WINDOW_CLASS_INPUT_ONLY,
			values = x11.value_list({x11.CW_OVERRIDE_REDIRECT, 1}, {x11.CW_EVENT_MASK, x11.EVENT_MASK_PROPERTY_CHANGE}))
		for sel in Selection_Kind {
			x11.xfixes_select_selection_input(conn, xsel.window, xsel_atom(sel),
				x11.XFIXES_SET_SELECTION_OWNER_MASK | x11.XFIXES_SELECTION_WINDOW_DESTROY_MASK | x11.XFIXES_SELECTION_CLIENT_CLOSE_MASK)
		}
		tfd, terr := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
		if terr == .NONE {
			xsel.timer = Watch{fd = tfd, callback = on_xsel_timer}
			xsel.has_timer = loop_add(&srv.loop, &xsel.timer, {.IN})
			if !xsel.has_timer {
				linux.close(tfd)
			}
		}
		xsel.active = true
		xdnd_init(conn)
		// Wayland or automation selections made before Xwayland started.
		for sel in Selection_Kind {
			xwm_selection_changed(sel)
		}
	})
}

// From xwm_stop: cancel every transfer and drop the .X11 sources.
xsel_stop :: proc() {
	was_active := xsel.active
	xsel.active = false
	xdnd_stop()
	for inc in xsel.incoming {
		xsel_in_free(inc)
	}
	delete(xsel.incoming)
	xsel.incoming = nil
	// Only finish them: this can run inside an epoll callback (Xwayland's exit
	// is reaped from the SIGCHLD watch), and a later event of the same batch
	// may still point at a transfer's pipe watch. xsel_sweep frees them.
	for out in xsel.outgoing {
		xsel_out_finish(out)
	}
	if xsel.has_timer {
		loop_remove(&srv.loop, &xsel.timer)
		linux.close(xsel.timer.fd)
		xsel.has_timer = false
		xsel.timer_on = false
	}
	for sel in Selection_Kind {
		xsel.owners[sel].owned = false
		if src := selections[sel].source; was_active && src != nil && src.kind == .X11 {
			set_selection(sel, nil)
		}
	}
}

// From set_selection and when a Wayland source goes away: mirror the Wayland
// selection in X. An .X11 source stays with its X owner.
xwm_selection_changed :: proc(sel: Selection_Kind) {
	if !xsel.active || xwm.conn == nil {
		return
	}
	own := &xsel.owners[sel]
	src := selections[sel].source
	switch {
	case src != nil && src.kind == .X11:
		own.owned = false
	case src == nil:
		if own.owned {
			x11.set_selection_owner(xwm.conn, x11.NONE, xsel_atom(sel))
			own.owned = false
		}
	case:
		x11.set_selection_owner(xwm.conn, xsel.window, xsel_atom(sel))
		own.owned = true
	}
}

// From xwm_on_event. Returns true if the event was ours.
xsel_handle_event :: proc(conn: ^x11.Connection, ev: ^x11.Event) -> bool {
	if !xsel.active {
		return false
	}
	#partial switch e in ev.data {
	case x11.XFixes_Selection_Notify_Event:
		if e.window != xsel.window {
			return false
		}
		if sel, ok := xsel_from_atom(e.selection); ok {
			xsel_owner_changed(conn, sel, e)
		}
		return true
	case x11.Selection_Notify_Event:
		if e.requestor != xsel.window {
			return false
		}
		xsel_on_selection_notify(conn, e)
		return true
	case x11.Selection_Request_Event:
		if e.owner != xsel.window {
			return false
		}
		xsel_on_selection_request(conn, e)
		return true
	case x11.Selection_Clear_Event:
		if e.owner != xsel.window {
			return false
		}
		// The new owner's XFixes notification replaces the Wayland selection.
		if sel, ok := xsel_from_atom(e.selection); ok {
			xsel.owners[sel].owned = false
		}
		return true
	case x11.Client_Message_Event:
		return xdnd_client_message(conn, e)
	case x11.Property_Notify_Event:
		if e.window == xsel.window {
			if e.state == x11.PROPERTY_NEW_VALUE {
				xsel_on_new_chunk(conn, e.atom)
			}
			return true
		}
		if e.state == x11.PROPERTY_DELETE {
			return xsel_on_requestor_delete(conn, e.window, e.atom)
		}
	}
	return false
}

// Sweep finished outgoing transfers (after every dispatch) and stop the
// timer when nothing is in flight.
xsel_sweep :: proc() {
	for i := len(xsel.outgoing) - 1; i >= 0; i -= 1 {
		if out := xsel.outgoing[i]; out.done {
			unordered_remove(&xsel.outgoing, i)
			xsel_out_free(out)
		}
	}
	if xsel.timer_on && len(xsel.incoming) == 0 && len(xsel.outgoing) == 0 && !xdnd_busy() {
		xsel_timer_set(false)
	}
}

// ---------------------------------------------------------------------------
// X owner -> Wayland
// ---------------------------------------------------------------------------

xsel_owner_changed :: proc(conn: ^x11.Connection, sel: Selection_Kind, e: x11.XFixes_Selection_Notify_Event) {
	own := &xsel.owners[sel]
	own.x_owner = e.owner
	if e.owner == xsel.window {
		own.owner_time = e.selection_timestamp
		return
	}
	if sel == .Dnd {
		own.owned = false
		xdnd_owner_changed(e.owner)
		return
	}
	if e.owner == x11.NONE {
		// The X owner cleared it or went away. Ours never reaches here with a
		// Wayland source: we only give up ownership when it is gone.
		own.targets_id = 0
		if src := selections[sel].source; src != nil && src.kind == .X11 {
			set_selection(sel, nil)
		}
		return
	}
	own.owned = false
	inc := xsel_in_new(.Targets, sel, xwm.atoms[.TARGETS])
	inc.owner = e.owner
	own.targets_id = inc.id
	xsel_in_start(conn, inc)
}

// Data_Source .X11 send: convert `mime`'s target and write the bytes to fd.
xsel_receive :: proc(src: ^Data_Source, mime: string, fd: linux.Fd) {
	if !xsel.active || xwm.conn == nil {
		linux.close(fd)
		return
	}
	for m, i in src.mimes {
		if m == mime && i < len(src.targets) {
			inc := xsel_in_new(.Data, src.sel, x11.Atom(src.targets[i]))
			inc.fd = fd
			inc.to_utf8 = mime != "STRING"
			xsel_in_start(xwm.conn, inc)
			return
		}
	}
	linux.close(fd)
}

xsel_in_new :: proc(kind: Xsel_In_Kind, sel: Selection_Kind, target: x11.Atom) -> ^Xsel_Incoming {
	xsel_last_id += 1
	inc := new(Xsel_Incoming)
	inc^ = Xsel_Incoming{id = xsel_last_id, kind = kind, sel = sel, target = target, fd = -1, prop = -1}
	xsel_touch_in(inc)
	append(&xsel.incoming, inc)
	xsel_timer_set(true)
	return inc
}

xsel_prop_atom :: proc(slot: int) -> x11.Atom {
	return xsel.atoms[Xsel_Atom(int(Xsel_Atom._AUTODE_SEL_0) + slot)]
}

// Take a free property (round robin, so a late event of a timed-out transfer
// rarely meets the next user) and send ConvertSelection; else stay queued.
xsel_in_start :: proc(conn: ^x11.Connection, inc: ^Xsel_Incoming) {
	for k in 0 ..< XSEL_PROPS {
		slot := (xsel.next_prop + k) % XSEL_PROPS
		if xsel.prop_busy[slot] {
			continue
		}
		xsel.prop_busy[slot] = true
		xsel.next_prop = (slot + 1) % XSEL_PROPS
		inc.prop = slot
		inc.state = .Converting
		xsel_touch_in(inc)
		x11.convert_selection(conn, xsel.window, xsel_atom(inc.sel), inc.target, xsel_prop_atom(slot),
			inc.sel == .Dnd ? xdnd_in.time : x11.CURRENT_TIME)
		return
	}
	inc.state = .Queued
}

xsel_in_find :: proc(id: u64) -> ^Xsel_Incoming {
	for inc in xsel.incoming {
		if inc.id == id {
			return inc
		}
	}
	return nil
}

xsel_touch_in :: proc(inc: ^Xsel_Incoming) {
	inc.deadline = now_ns() + XSEL_TIMEOUT_MS * 1_000_000
}

xsel_on_selection_notify :: proc(conn: ^x11.Connection, e: x11.Selection_Notify_Event) {
	sel, known := xsel_from_atom(e.selection)
	if !known {
		return
	}
	// A refusal (property None) names only the selection and the target: the owner
	// answers in order, so it is the oldest such conversion.
	inc: ^Xsel_Incoming
	for x in xsel.incoming {
		if x.state != .Converting || x.sel != sel {
			continue
		}
		if e.property != x11.NONE ? xsel_prop_atom(x.prop) == e.property : x.target == e.target {
			inc = x
			break
		}
	}
	if inc == nil {
		return
	}
	if e.property == x11.NONE {
		xsel_in_done(conn, inc, false)
		return
	}
	inc.state = .Reading
	xsel_touch_in(inc)
	x11.get_property(conn, xsel.window, e.property, on_xsel_in_property, rawptr(uintptr(inc.id)), delete = true)
}

on_xsel_in_property :: proc(conn: ^x11.Connection, prop: x11.Property, err: ^x11.Error, data: rawptr) {
	inc := xsel_in_find(u64(uintptr(data)))
	if inc == nil || inc.state != .Reading {
		return
	}
	if err != nil || prop.type == x11.NONE {
		xsel_in_done(conn, inc, false)
		return
	}
	if prop.type == xwm.atoms[.INCR] {
		// Deleting the INCR property (delete = true) asked for the first chunk.
		inc.state = .Incr
		inc.type = x11.NONE
		xsel_touch_in(inc)
		return
	}
	inc.type = prop.type
	append(&inc.data, ..prop.value)
	xsel_in_done(conn, inc, true)
}

xsel_on_new_chunk :: proc(conn: ^x11.Connection, property: x11.Atom) {
	for inc in xsel.incoming {
		if inc.state == .Incr && inc.prop >= 0 && xsel_prop_atom(inc.prop) == property {
			x11.get_property(conn, xsel.window, property, on_xsel_in_chunk, rawptr(uintptr(inc.id)), delete = true)
			return
		}
	}
}

on_xsel_in_chunk :: proc(conn: ^x11.Connection, prop: x11.Property, err: ^x11.Error, data: rawptr) {
	inc := xsel_in_find(u64(uintptr(data)))
	if inc == nil || inc.state != .Incr {
		return
	}
	if err != nil || len(inc.data) + len(prop.value) > XSEL_MAX_BYTES {
		xsel_in_done(conn, inc, false)
		return
	}
	if len(prop.value) == 0 {
		if prop.type != x11.NONE {
			xsel_in_done(conn, inc, true) // the zero-length chunk ends the transfer
		}
		return
	}
	if inc.type == x11.NONE {
		inc.type = prop.type
	}
	append(&inc.data, ..prop.value)
	xsel_touch_in(inc)
}

xsel_in_release_prop :: proc(inc: ^Xsel_Incoming) {
	if inc.prop >= 0 {
		xsel.prop_busy[inc.prop] = false
		inc.prop = -1
	}
}

// A transfer is over: hand the result on, free it and start a queued one.
xsel_in_done :: proc(conn: ^x11.Connection, inc: ^Xsel_Incoming, ok: bool) {
	xsel_in_release_prop(inc)
	switch inc.kind {
	case .Data:
		if ok {
			bytes := inc.data[:]
			if inc.to_utf8 && inc.type == x11.ATOM_STRING {
				bytes = latin1_to_utf8(bytes)
			}
			pipe_write_async(inc.fd, bytes)
		} else {
			linux.close(inc.fd)
		}
		inc.fd = -1
	case .Targets:
		current := xsel_in_current(inc)
		if current && ok && xsel_targets_names(conn, inc) {
			return // continues in on_xsel_target_name
		}
		if current {
			xsel.owners[inc.sel].targets_id = 0
			if ok {
				xsel_make_source(conn, inc)
			} else if inc.sel != .Dnd {
				// The new X owner gives no targets: nothing to paste.
				set_selection(inc.sel, nil)
			}
		}
	}
	xsel_in_remove(inc)
	xsel_in_pump(conn)
}

// A TARGETS fetch still belongs to the latest owner of its selection.
xsel_in_current :: proc(inc: ^Xsel_Incoming) -> bool {
	own := &xsel.owners[inc.sel]
	return inc.id == own.targets_id && own.x_owner == inc.owner
}

xsel_in_remove :: proc(inc: ^Xsel_Incoming) {
	for x, i in xsel.incoming {
		if x == inc {
			ordered_remove(&xsel.incoming, i)
			break
		}
	}
	xsel_in_free(inc)
}

xsel_in_free :: proc(inc: ^Xsel_Incoming) {
	if inc.fd >= 0 {
		linux.close(inc.fd)
	}
	xsel_in_release_prop(inc)
	delete(inc.data)
	delete(inc.names)
	free(inc)
}

xsel_in_pump :: proc(conn: ^x11.Connection) {
	for inc in xsel.incoming {
		if inc.state == .Queued {
			xsel_in_start(conn, inc)
			if inc.state == .Queued {
				return // still no free property
			}
		}
	}
}

// The TARGETS value as atoms (format 32).
xsel_target_atoms :: proc(inc: ^Xsel_Incoming) -> []x11.Atom {
	n := len(inc.data) / 4
	out := make([]x11.Atom, n, context.temp_allocator)
	for i in 0 ..< n {
		b := inc.data[i * 4:]
		out[i] = x11.Atom(u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24)
	}
	return out
}

// Ask for the names of targets that are not cached. Returns false if all are.
xsel_targets_names :: proc(conn: ^x11.Connection, inc: ^Xsel_Incoming) -> bool {
	if inc.type != x11.ATOM_ATOM {
		return false
	}
	for a in xsel_target_atoms(inc) {
		if _, known := x11.atom_name(conn, a); known || a == x11.NONE {
			continue
		}
		append(&inc.names, a)
		x11.get_atom_name(conn, a, on_xsel_target_name, rawptr(uintptr(inc.id)))
	}
	if len(inc.names) == 0 {
		return false
	}
	inc.state = .Names
	xsel_touch_in(inc)
	return true
}

on_xsel_target_name :: proc(conn: ^x11.Connection, name: string, err: ^x11.Error, data: rawptr) {
	inc := xsel_in_find(u64(uintptr(data)))
	if inc == nil || inc.state != .Names || inc.names_head >= len(inc.names) {
		return
	}
	// Replies come in request order: this one is for the next atom asked.
	a := inc.names[inc.names_head]
	inc.names_head += 1
	if err == nil && name != "" {
		x11.atom_cache_add(&conn.atoms, name, a)
	}
	if inc.names_head < len(inc.names) {
		return
	}
	if xsel_in_current(inc) {
		xsel.owners[inc.sel].targets_id = 0
		xsel_make_source(conn, inc)
	}
	xsel_in_remove(inc)
	xsel_in_pump(conn)
}

// Turn the owner's TARGETS into an .X11 source and make it the selection.
xsel_make_source :: proc(conn: ^x11.Connection, inc: ^Xsel_Incoming) {
	A := &xwm.atoms
	targets := inc.type == x11.ATOM_ATOM ? xsel_target_atoms(inc) : nil
	has_utf8, has_string, has_text: bool
	for a in targets {
		switch a {
		case A[.UTF8_STRING]: has_utf8 = true
		case x11.ATOM_STRING: has_string = true
		case xsel.atoms[.TEXT]: has_text = true
		}
	}
	src := new(Data_Source)
	src.kind = .X11
	src.sel = inc.sel
	add :: proc(src: ^Data_Source, mime: string, target: x11.Atom) {
		for m in src.mimes {
			if m == mime {
				return
			}
		}
		append(&src.mimes, strings.clone(mime))
		append(&src.targets, u32(target))
	}
	text := has_utf8 ? A[.UTF8_STRING] : has_string ? x11.ATOM_STRING : has_text ? xsel.atoms[.TEXT] : x11.NONE
	if text != x11.NONE {
		add(src, "text/plain;charset=utf-8", text)
		add(src, "text/plain", text)
		add(src, "UTF8_STRING", text)
		add(src, "TEXT", text)
		if has_string {
			add(src, "STRING", x11.ATOM_STRING)
		}
	}
	for a in targets {
		if name, ok := x11.atom_name(conn, a); ok && strings.contains_rune(name, '/') {
			add(src, name, a)
		}
	}
	if inc.sel == .Dnd {
		xdnd_in_source_ready(src)
		return
	}
	set_selection(inc.sel, src)
}

// ---------------------------------------------------------------------------
// Wayland owner -> X
// ---------------------------------------------------------------------------

// The mime to read for an X text target, "" if the source has no text.
xsel_text_mime :: proc(src: ^Data_Source) -> string {
	for want in TEXT_MIMES {
		if want == "STRING" {
			continue // Latin-1, not UTF-8
		}
		for m in src.mimes {
			if m == want {
				return m
			}
		}
	}
	return ""
}

xsel_on_selection_request :: proc(conn: ^x11.Connection, e: x11.Selection_Request_Event) {
	A := &xwm.atoms
	// Obsolete requestors pass property None: use the target as the property.
	property := e.property != x11.NONE ? e.property : e.target
	sel, known := xsel_from_atom(e.selection)
	src := xsel_source(sel)
	if !known || !xsel.owners[sel].owned || src == nil || src.kind == .X11 || e.requestor == xsel.window {
		xsel_notify(conn, e.requestor, e.selection, e.target, x11.NONE, e.time)
		return
	}
	xsel_last_id += 1
	out := new(Xsel_Outgoing)
	out^ = Xsel_Outgoing {
		id        = xsel_last_id,
		requestor = e.requestor,
		sel       = sel,
		selection = e.selection,
		target    = e.target,
		property  = property,
		time      = e.time,
		type      = e.target,
	}
	out.pipe.fd = -1
	xsel_touch_out(out)
	append(&xsel.outgoing, out)
	xsel_timer_set(true)

	mime := ""
	switch e.target {
	case A[.TARGETS]:
		out.state = .Interning
		names := make([dynamic]string, context.temp_allocator)
		for m in src.mimes {
			if strings.contains_rune(m, '/') {
				append(&names, m)
			}
		}
		x11.intern_atoms(conn, names[:], on_xsel_targets_interned, rawptr(uintptr(out.id)))
		return
	case xsel.atoms[.TIMESTAMP]:
		t := [1]u32{xsel.owners[sel].owner_time}
		x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, out.requestor, property, x11.ATOM_INTEGER, t[:])
		xsel_out_reply(conn, out, true)
		return
	case A[.UTF8_STRING], xsel.atoms[.TEXT]:
		mime = xsel_text_mime(src)
		out.type = A[.UTF8_STRING]
	case x11.ATOM_STRING:
		mime = xsel_text_mime(src)
		out.to_latin1 = true
	case xsel.atoms[.MULTIPLE]:
		// Not supported: refused.
	case:
		if name, ok := x11.atom_name(conn, e.target); ok {
			for m in src.mimes {
				if m == name {
					mime = m
				}
			}
		}
	}
	if mime == "" {
		xsel_out_reply(conn, out, false)
		return
	}
	if sel == .Dnd {
		xdnd_out_read(src, mime)
	}
	out.state = .Reading
	if src.kind == .Automation {
		append(&out.data, ..transmute([]u8)src.text)
		xsel_out_deliver(conn, out)
		return
	}
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC, .NONBLOCK}) != .NONE {
		xsel_out_reply(conn, out, false)
		return
	}
	out.pipe = Watch{fd = fds[0], data = out, callback = on_xsel_out_pipe}
	if !loop_add(&srv.loop, &out.pipe, {.IN}) {
		linux.close(fds[0])
		linux.close(fds[1])
		out.pipe.fd = -1
		xsel_out_reply(conn, out, false)
		return
	}
	data_source_send(src, mime, fds[1])
}

on_xsel_targets_interned :: proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
	out := xsel_out_find(u64(uintptr(data)))
	if out == nil || out.state != .Interning {
		return
	}
	A := &xwm.atoms
	list := make([dynamic]u32, context.temp_allocator)
	append(&list, u32(A[.TARGETS]), u32(xsel.atoms[.TIMESTAMP]))
	if src := xsel_source(out.sel); src != nil && src.kind != .X11 && xsel_text_mime(src) != "" {
		append(&list, u32(A[.UTF8_STRING]), u32(x11.ATOM_STRING), u32(xsel.atoms[.TEXT]))
	}
	outer: for a in atoms {
		if a == x11.NONE {
			continue
		}
		for b in list {
			if b == u32(a) {
				continue outer
			}
		}
		append(&list, u32(a))
	}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, out.requestor, out.property, x11.ATOM_ATOM, list[:])
	xsel_out_reply(conn, out, true)
}

on_xsel_out_pipe :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	out := (^Xsel_Outgoing)(w.data)
	if out.done || xwm.conn == nil {
		return
	}
	buf: [16384]u8
	for {
		n, err := linux.read(w.fd, buf[:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			xsel_touch_out(out)
			return
		}
		if err != .NONE || len(out.data) + n > XSEL_MAX_BYTES {
			xsel_out_reply(xwm.conn, out, false)
			return
		}
		if n == 0 {
			xsel_out_close_pipe(out)
			xsel_out_deliver(xwm.conn, out)
			return
		}
		append(&out.data, ..buf[:n])
	}
}

// Largest property chunk that fits in one ChangeProperty, with headroom.
xsel_chunk_size :: proc(conn: ^x11.Connection) -> int {
	return x11.max_request_bytes(conn) - 64
}

// We have the data: set the property, directly or as INCR.
xsel_out_deliver :: proc(conn: ^x11.Connection, out: ^Xsel_Outgoing) {
	if out.to_latin1 {
		l := utf8_to_latin1(out.data[:])
		clear(&out.data)
		append(&out.data, ..l)
		out.type = x11.ATOM_STRING
	}
	if len(out.data) <= xsel_chunk_size(conn) {
		x11.change_property(conn, x11.PROP_MODE_REPLACE, out.requestor, out.property, out.type, 8, out.data[:])
		xsel_out_reply(conn, out, true)
		return
	}
	// INCR (ICCCM 2.7.2): announce the size, then one chunk each time the
	// requestor deletes the property. Its PropertyNotify tells us when.
	x11.change_window_attributes(conn, out.requestor, x11.value_list({x11.CW_EVENT_MASK,
		xsel_base_event_mask(out.requestor) | x11.EVENT_MASK_PROPERTY_CHANGE}))
	out.mask_set = true
	size := [1]u32{u32(len(out.data))}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, out.requestor, out.property, xwm.atoms[.INCR], size[:])
	xsel_notify(conn, out.requestor, out.selection, out.target, out.property, out.time)
	out.state = .Incr
	xsel_touch_out(out)
}

xsel_on_requestor_delete :: proc(conn: ^x11.Connection, window: x11.Window, property: x11.Atom) -> bool {
	for out in xsel.outgoing {
		if out.done || out.state != .Incr || out.requestor != window || out.property != property {
			continue
		}
		n := min(xsel_chunk_size(conn), len(out.data) - out.offset)
		x11.change_property(conn, x11.PROP_MODE_REPLACE, out.requestor, out.property, out.type, 8, out.data[out.offset:out.offset + n])
		out.offset += n
		xsel_touch_out(out)
		if n == 0 {
			xsel_out_finish(out) // the zero-length chunk ends the transfer
		}
		return true
	}
	return false
}

// The event mask the XWM itself keeps on a client window, restored after an
// INCR transfer: XWM_MANAGED_EVENT_MASK on managed windows, none otherwise.
xsel_base_event_mask :: proc(w: x11.Window) -> u32 {
	if xw := xwm_find(w); xw != nil && xw.window != nil {
		return XWM_MANAGED_EVENT_MASK
	}
	return 0
}

// Send SelectionNotify (ok = false: property None, refused) and end the transfer.
xsel_out_reply :: proc(conn: ^x11.Connection, out: ^Xsel_Outgoing, ok: bool) {
	xsel_notify(conn, out.requestor, out.selection, out.target, ok ? out.property : x11.NONE, out.time)
	xsel_out_finish(out)
}

xsel_notify :: proc(conn: ^x11.Connection, requestor: x11.Window, sel, target, property: x11.Atom, time: x11.Timestamp) {
	x11.send_event(conn, false, requestor, 0, x11.Selection_Notify_Event {
		time      = time,
		requestor = requestor,
		selection = sel,
		target    = target,
		property  = property,
	})
}

xsel_out_find :: proc(id: u64) -> ^Xsel_Outgoing {
	for out in xsel.outgoing {
		if out.id == id && !out.done {
			return out
		}
	}
	return nil
}

xsel_touch_out :: proc(out: ^Xsel_Outgoing) {
	out.deadline = now_ns() + XSEL_TIMEOUT_MS * 1_000_000
}

xsel_out_close_pipe :: proc(out: ^Xsel_Outgoing) {
	if out.pipe.fd >= 0 {
		loop_remove(&srv.loop, &out.pipe)
		linux.close(out.pipe.fd)
		out.pipe.fd = -1
	}
}

// Off the loop and done; xsel_sweep frees it.
xsel_out_finish :: proc(out: ^Xsel_Outgoing) {
	if out.done {
		return
	}
	out.done = true
	xsel_out_close_pipe(out)
	if out.mask_set && xwm.conn != nil && xsel.active {
		out.mask_set = false
		still := false
		for o in xsel.outgoing {
			if o != out && !o.done && o.mask_set && o.requestor == out.requestor {
				still = true
			}
		}
		if !still {
			x11.change_window_attributes(xwm.conn, out.requestor, x11.value_list({x11.CW_EVENT_MASK, xsel_base_event_mask(out.requestor)}))
		}
	}
}

xsel_out_free :: proc(out: ^Xsel_Outgoing) {
	delete(out.data)
	free(out)
}

// ---------------------------------------------------------------------------
// Timeouts
// ---------------------------------------------------------------------------

xsel_timer_set :: proc(on: bool) {
	if !xsel.has_timer || xsel.timer_on == on {
		return
	}
	xsel.timer_on = on
	spec: linux.ITimer_Spec
	if on {
		tick := linux.Time_Spec{time_nsec = XSEL_TICK_MS * 1_000_000}
		spec = linux.ITimer_Spec{value = tick, interval = tick}
	}
	linux.timerfd_settime(xsel.timer.fd, {}, &spec, nil)
}

on_xsel_timer :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	buf: [8]u8
	linux.read(w.fd, buf[:])
	conn := xwm.conn
	if conn == nil || !xsel.active {
		return
	}
	now := now_ns()
	xdnd_tick(now)
	for i := 0; i < len(xsel.incoming); {
		inc := xsel.incoming[i]
		if now < inc.deadline {
			i += 1
			continue
		}
		if inc.state == .Names {
			// Use the names we got so far.
			inc.names_head = len(inc.names)
			if xsel_in_current(inc) {
				xsel.owners[inc.sel].targets_id = 0
				xsel_make_source(conn, inc)
			}
			xsel_in_remove(inc)
		} else {
			if srv.debug {
				log("xwm: selection transfer from X timed out")
			}
			xsel_in_done(conn, inc, false) // removes it
		}
		i = 0 // the list changed
	}
	for out in xsel.outgoing {
		if out.done || now < out.deadline {
			continue
		}
		if out.state == .Incr {
			xsel_out_finish(out) // the requestor stopped reading
		} else {
			xsel_out_reply(conn, out, false)
		}
	}
	xsel_in_pump(conn)
}

// ---------------------------------------------------------------------------
// Text conversion
// ---------------------------------------------------------------------------

latin1_to_utf8 :: proc(b: []u8, allocator := context.temp_allocator) -> []u8 {
	sb := strings.builder_make(0, len(b), allocator)
	for c in b {
		strings.write_rune(&sb, rune(c))
	}
	return sb.buf[:]
}

// Characters above U+00FF become '?'.
utf8_to_latin1 :: proc(b: []u8, allocator := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(b), allocator)
	for r in string(b) {
		append(&out, r <= 0xff ? u8(r) : '?')
	}
	return out[:]
}
