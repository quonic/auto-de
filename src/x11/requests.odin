// Core request encoders. Each returns the request's sequence number (0 if it
// was not sent because it is too large). Requests with a reply take a typed
// callback; it gets the decoded reply, or err != nil and zero values.
// Slices and strings passed to callbacks point into the input buffer and are
// only valid during the callback.
package x11

import "base:intrinsics"

// Values of a value-list request (CreateWindow, ChangeWindowAttributes,
// ConfigureWindow, CreateGC), stored by bit so they can be set in any order.
Value_List :: struct {
	mask:   u32,
	values: [32]u32,
}

// Build a value list from {mask bit, value} pairs, e.g.
// value_list({CW_EVENT_MASK, mask}, {CW_OVERRIDE_REDIRECT, 1}).
value_list :: proc(pairs: ..[2]u32) -> Value_List {
	v: Value_List
	for p in pairs {
		value_list_set(&v, p[0], p[1])
	}
	return v
}

// `bit` is a single mask bit (CW_*, CONFIG_*, GC_*). Signed values (x, y) are
// passed as u32(i32(v)).
value_list_set :: proc(v: ^Value_List, bit: u32, value: u32) {
	if bit == 0 {
		return
	}
	v.mask |= bit
	v.values[intrinsics.count_trailing_zeros(bit)] = value
}

@(private)
put_values :: proc(buf: ^[dynamic]u8, v: Value_List) {
	for i in 0 ..< u32(32) {
		if v.mask & (1 << i) != 0 {
			put_u32(buf, v.values[i])
		}
	}
}

// Start a request: opcode, data byte, length (patched by req_end).
@(private)
req_begin :: proc(conn: ^Connection, opcode: u8, data: u8 = 0) -> int {
	start := len(conn.out_buf)
	append(&conn.out_buf, opcode, data, 0, 0)
	return start
}

// Pad, patch the length and assign the sequence number. A request longer than
// the 16-bit length field is dropped (BIG-REQUESTS is not supported).
@(private)
req_end :: proc(conn: ^Connection, start: int, has_reply: bool) -> u64 {
	put_pad(&conn.out_buf, pad4(len(conn.out_buf) - start))
	units := (len(conn.out_buf) - start) / 4
	if units > 0xffff {
		resize(&conn.out_buf, start)
		return 0
	}
	set_u16(conn.out_buf[:], start + 2, u16(units))
	conn.seq += 1
	seq := conn.seq
	if has_reply {
		conn.last_reply_seq = seq
	} else if conn.seq - conn.last_reply_seq >= SYNC_INTERVAL {
		// Wire sequence numbers are 16 bits. A reply at least every
		// SYNC_INTERVAL requests keeps sequence_widen unambiguous.
		get_input_focus(conn, nil)
	}
	return seq
}

// ---------------------------------------------------------------------------
// Windows
// ---------------------------------------------------------------------------

create_window :: proc(
	conn: ^Connection,
	wid: Window,
	parent: Window,
	x, y: i16,
	width, height: u16,
	border_width: u16 = 0,
	class := WINDOW_CLASS_INPUT_OUTPUT,
	depth: u8 = 0, // 0 = copy from parent
	visual: Visual_Id = 0, // 0 = copy from parent
	values := Value_List{},
) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CREATE_WINDOW, depth)
	put_u32(b, wid)
	put_u32(b, parent)
	put_u16(b, u16(x))
	put_u16(b, u16(y))
	put_u16(b, width)
	put_u16(b, height)
	put_u16(b, border_width)
	put_u16(b, class)
	put_u32(b, visual)
	put_u32(b, values.mask)
	put_values(b, values)
	return req_end(conn, start, false)
}

change_window_attributes :: proc(conn: ^Connection, window: Window, values: Value_List) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CHANGE_WINDOW_ATTRIBUTES)
	put_u32(b, window)
	put_u32(b, values.mask)
	put_values(b, values)
	return req_end(conn, start, false)
}

Window_Attributes :: struct {
	backing_store:         u8,
	visual:                Visual_Id,
	class:                 u16,
	bit_gravity:           u8,
	win_gravity:           u8,
	backing_planes:        u32,
	backing_pixel:         u32,
	save_under:            bool,
	map_is_installed:      bool,
	map_state:             u8,
	override_redirect:     bool,
	colormap:              Colormap,
	all_event_masks:       u32,
	your_event_mask:       u32,
	do_not_propagate_mask: u16,
}

Get_Window_Attributes_Callback :: #type proc(conn: ^Connection, attrs: Window_Attributes, err: ^Error, data: rawptr)

get_window_attributes :: proc(conn: ^Connection, window: Window, cb: Get_Window_Attributes_Callback, data: rawptr = nil) -> u64 {
	start := req_begin(conn, OP_GET_WINDOW_ATTRIBUTES)
	put_u32(&conn.out_buf, window)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_window_attributes, rawptr(cb), data)
	return seq
}

@(private)
decode_window_attributes :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	a: Window_Attributes
	if r != nil && len(r) >= 44 {
		a = Window_Attributes {
			backing_store         = r[1],
			visual                = get_u32(r, 8),
			class                 = get_u16(r, 12),
			bit_gravity           = r[14],
			win_gravity           = r[15],
			backing_planes        = get_u32(r, 16),
			backing_pixel         = get_u32(r, 20),
			save_under            = r[24] != 0,
			map_is_installed      = r[25] != 0,
			map_state             = r[26],
			override_redirect     = r[27] != 0,
			colormap              = get_u32(r, 28),
			all_event_masks       = get_u32(r, 32),
			your_event_mask       = get_u32(r, 36),
			do_not_propagate_mask = get_u16(r, 40),
		}
	}
	(Get_Window_Attributes_Callback)(cb)(conn, a, err, data)
}

destroy_window :: proc(conn: ^Connection, window: Window) -> u64 {
	return window_request(conn, OP_DESTROY_WINDOW, window)
}

map_window :: proc(conn: ^Connection, window: Window) -> u64 {
	return window_request(conn, OP_MAP_WINDOW, window)
}

unmap_window :: proc(conn: ^Connection, window: Window) -> u64 {
	return window_request(conn, OP_UNMAP_WINDOW, window)
}

@(private)
window_request :: proc(conn: ^Connection, opcode: u8, window: Window) -> u64 {
	start := req_begin(conn, opcode)
	put_u32(&conn.out_buf, window)
	return req_end(conn, start, false)
}

reparent_window :: proc(conn: ^Connection, window: Window, parent: Window, x, y: i16) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_REPARENT_WINDOW)
	put_u32(b, window)
	put_u32(b, parent)
	put_u16(b, u16(x))
	put_u16(b, u16(y))
	return req_end(conn, start, false)
}

// `values` uses CONFIG_* bits.
configure_window :: proc(conn: ^Connection, window: Window, values: Value_List) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CONFIGURE_WINDOW)
	put_u32(b, window)
	put_u16(b, u16(values.mask))
	put_u16(b, 0)
	put_values(b, values)
	return req_end(conn, start, false)
}

// Move and resize in one request.
configure_window_geometry :: proc(conn: ^Connection, window: Window, x, y: i32, width, height: u32) -> u64 {
	return configure_window(conn, window, value_list(
		{CONFIG_X, u32(x)}, {CONFIG_Y, u32(y)}, {CONFIG_WIDTH, width}, {CONFIG_HEIGHT, height}))
}

Geometry :: struct {
	depth:        u8,
	root:         Window,
	x, y:         i16,
	width:        u16,
	height:       u16,
	border_width: u16,
}

Get_Geometry_Callback :: #type proc(conn: ^Connection, geometry: Geometry, err: ^Error, data: rawptr)

get_geometry :: proc(conn: ^Connection, drawable: Drawable, cb: Get_Geometry_Callback, data: rawptr = nil) -> u64 {
	start := req_begin(conn, OP_GET_GEOMETRY)
	put_u32(&conn.out_buf, drawable)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_geometry, rawptr(cb), data)
	return seq
}

@(private)
decode_geometry :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	g: Geometry
	if r != nil {
		g = Geometry {
			depth        = r[1],
			root         = get_u32(r, 8),
			x            = get_i16(r, 12),
			y            = get_i16(r, 14),
			width        = get_u16(r, 16),
			height       = get_u16(r, 18),
			border_width = get_u16(r, 20),
		}
	}
	(Get_Geometry_Callback)(cb)(conn, g, err, data)
}

// ---------------------------------------------------------------------------
// Atoms and properties
// ---------------------------------------------------------------------------

Intern_Atom_Callback :: #type proc(conn: ^Connection, atom: Atom, err: ^Error, data: rawptr)

intern_atom :: proc(conn: ^Connection, name: string, only_if_exists: bool, cb: Intern_Atom_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_INTERN_ATOM, only_if_exists ? 1 : 0)
	put_u16(b, u16(len(name)))
	put_u16(b, 0)
	put_padded(b, transmute([]u8)name)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_intern_atom, rawptr(cb), data)
	return seq
}

@(private)
decode_intern_atom :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	(Intern_Atom_Callback)(cb)(conn, r != nil ? get_u32(r, 8) : 0, err, data)
}

Get_Atom_Name_Callback :: #type proc(conn: ^Connection, name: string, err: ^Error, data: rawptr)

get_atom_name :: proc(conn: ^Connection, atom: Atom, cb: Get_Atom_Name_Callback, data: rawptr = nil) -> u64 {
	start := req_begin(conn, OP_GET_ATOM_NAME)
	put_u32(&conn.out_buf, atom)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_atom_name, rawptr(cb), data)
	return seq
}

@(private)
decode_atom_name :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	name := ""
	if r != nil {
		n := int(get_u16(r, 8))
		if 32 + n <= len(r) {
			name = string(r[32:32 + n])
		}
	}
	(Get_Atom_Name_Callback)(cb)(conn, name, err, data)
}

// `data` holds len(data) / (format / 8) items of `format` bits (8, 16 or 32),
// already in little-endian order.
change_property :: proc(conn: ^Connection, mode: u8, window: Window, property, type: Atom, format: u8, data: []u8) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CHANGE_PROPERTY, mode)
	put_u32(b, window)
	put_u32(b, property)
	put_u32(b, type)
	put_u8(b, format)
	put_pad(b, 3)
	unit := max(int(format) / 8, 1)
	put_u32(b, u32(len(data) / unit))
	put_padded(b, data)
	return req_end(conn, start, false)
}

// A format-32 property (CARDINAL, ATOM, WINDOW lists).
change_property_u32s :: proc(conn: ^Connection, mode: u8, window: Window, property, type: Atom, values: []u32) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CHANGE_PROPERTY, mode)
	put_u32(b, window)
	put_u32(b, property)
	put_u32(b, type)
	put_u8(b, 32)
	put_pad(b, 3)
	put_u32(b, u32(len(values)))
	for v in values {
		put_u32(b, v)
	}
	return req_end(conn, start, false)
}

// A format-8 text property (STRING, UTF8_STRING).
change_property_string :: proc(conn: ^Connection, mode: u8, window: Window, property, type: Atom, s: string) -> u64 {
	return change_property(conn, mode, window, property, type, 8, transmute([]u8)s)
}

delete_property :: proc(conn: ^Connection, window: Window, property: Atom) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_DELETE_PROPERTY)
	put_u32(b, window)
	put_u32(b, property)
	return req_end(conn, start, false)
}

// A property value. `value` is only valid during the callback. type == NONE
// means the property does not exist.
Property :: struct {
	type:        Atom,
	format:      u8,  // 0, 8, 16 or 32
	bytes_after: u32, // bytes left past the requested range
	length:      u32, // number of items of `format` bits
	value:       []u8,
}

Get_Property_Callback :: #type proc(conn: ^Connection, prop: Property, err: ^Error, data: rawptr)

// `offset` and `length` are in 32-bit units. The default length asks for all of it.
get_property :: proc(
	conn: ^Connection,
	window: Window,
	property: Atom,
	cb: Get_Property_Callback,
	data: rawptr = nil,
	type := ANY_PROPERTY_TYPE,
	offset: u32 = 0,
	length: u32 = 0x1fffffff,
	delete := false,
) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_GET_PROPERTY, delete ? 1 : 0)
	put_u32(b, window)
	put_u32(b, property)
	put_u32(b, type)
	put_u32(b, offset)
	put_u32(b, length)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_property, rawptr(cb), data)
	return seq
}

@(private)
decode_property :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	p: Property
	if r != nil {
		p.format = r[1]
		p.type = get_u32(r, 8)
		p.bytes_after = get_u32(r, 12)
		p.length = get_u32(r, 16)
		n := int(p.length) * max(int(p.format) / 8, 1)
		if p.format == 0 {
			n = 0
		}
		if 32 + n <= len(r) {
			p.value = r[32:32 + n]
		} else {
			p.length = 0
		}
	}
	(Get_Property_Callback)(cb)(conn, p, err, data)
}

// ---------------------------------------------------------------------------
// Selections
// ---------------------------------------------------------------------------

set_selection_owner :: proc(conn: ^Connection, owner: Window, selection: Atom, time := CURRENT_TIME) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_SET_SELECTION_OWNER)
	put_u32(b, owner)
	put_u32(b, selection)
	put_u32(b, time)
	return req_end(conn, start, false)
}

Get_Selection_Owner_Callback :: #type proc(conn: ^Connection, owner: Window, err: ^Error, data: rawptr)

get_selection_owner :: proc(conn: ^Connection, selection: Atom, cb: Get_Selection_Owner_Callback, data: rawptr = nil) -> u64 {
	start := req_begin(conn, OP_GET_SELECTION_OWNER)
	put_u32(&conn.out_buf, selection)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_selection_owner, rawptr(cb), data)
	return seq
}

@(private)
decode_selection_owner :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	(Get_Selection_Owner_Callback)(cb)(conn, r != nil ? get_u32(r, 8) : 0, err, data)
}

convert_selection :: proc(conn: ^Connection, requestor: Window, selection, target, property: Atom, time := CURRENT_TIME) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CONVERT_SELECTION)
	put_u32(b, requestor)
	put_u32(b, selection)
	put_u32(b, target)
	put_u32(b, property)
	put_u32(b, time)
	return req_end(conn, start, false)
}

// ---------------------------------------------------------------------------
// Events, focus, clients
// ---------------------------------------------------------------------------

// Send a 32-byte encoded event (see encode_event).
send_event_raw :: proc(conn: ^Connection, propagate: bool, destination: Window, event_mask: u32, event: [32]u8) -> u64 {
	b := &conn.out_buf
	ev := event
	start := req_begin(conn, OP_SEND_EVENT, propagate ? 1 : 0)
	put_u32(b, destination)
	put_u32(b, event_mask)
	append(b, ..ev[:])
	return req_end(conn, start, false)
}

// Send a core event (ClientMessage, synthetic ConfigureNotify, SelectionNotify, ...).
send_event :: proc(conn: ^Connection, propagate: bool, destination: Window, event_mask: u32, ev: Event_Data) -> u64 {
	raw, ok := encode_event(ev)
	if !ok {
		return 0
	}
	return send_event_raw(conn, propagate, destination, event_mask, raw)
}

set_input_focus :: proc(conn: ^Connection, focus: Window, revert_to := REVERT_TO_POINTER_ROOT, time := CURRENT_TIME) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_SET_INPUT_FOCUS, revert_to)
	put_u32(b, focus)
	put_u32(b, time)
	return req_end(conn, start, false)
}

Grab_Pointer_Callback :: #type proc(conn: ^Connection, status: u8, err: ^Error, data: rawptr)

// Actively grab the pointer (menus do this while open). `cb` gets the
// GRAB_STATUS_* of the reply; nil ignores it.
grab_pointer :: proc(
	conn: ^Connection,
	grab_window: Window,
	owner_events: bool,
	event_mask: u16,
	cb: Grab_Pointer_Callback = nil,
	data: rawptr = nil,
	pointer_mode := GRAB_MODE_ASYNC,
	keyboard_mode := GRAB_MODE_ASYNC,
	confine_to: Window = NONE,
	cursor: u32 = 0,
	time := CURRENT_TIME,
) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_GRAB_POINTER, owner_events ? 1 : 0)
	put_u32(b, grab_window)
	put_u16(b, event_mask)
	put_u8(b, pointer_mode)
	put_u8(b, keyboard_mode)
	put_u32(b, confine_to)
	put_u32(b, cursor)
	put_u32(b, time)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_grab_pointer, rawptr(cb), data)
	return seq
}

@(private)
decode_grab_pointer :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	status: u8
	if r != nil {
		status = r[1]
	}
	(Grab_Pointer_Callback)(cb)(conn, status, err, data)
}

ungrab_pointer :: proc(conn: ^Connection, time := CURRENT_TIME) -> u64 {
	start := req_begin(conn, OP_UNGRAB_POINTER)
	put_u32(&conn.out_buf, time)
	return req_end(conn, start, false)
}

Translate_Coordinates_Callback :: #type proc(conn: ^Connection, child: Window, x, y: i16, err: ^Error, data: rawptr)

// Position in dst of a point in src, and the mapped child of dst it is in (or NONE).
translate_coordinates :: proc(conn: ^Connection, src, dst: Window, x, y: i16, cb: Translate_Coordinates_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_TRANSLATE_COORDINATES)
	put_u32(b, src)
	put_u32(b, dst)
	put_u16(b, u16(x))
	put_u16(b, u16(y))
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_translate_coordinates, rawptr(cb), data)
	return seq
}

@(private)
decode_translate_coordinates :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	child: Window
	x, y: i16
	if r != nil {
		child = get_u32(r, 8)
		x, y = i16(get_u16(r, 12)), i16(get_u16(r, 14))
	}
	(Translate_Coordinates_Callback)(cb)(conn, child, x, y, err, data)
}

Get_Input_Focus_Callback :: #type proc(conn: ^Connection, focus: Window, revert_to: u8, err: ^Error, data: rawptr)

// Also the cheapest request with a reply: use it as a sync point.
get_input_focus :: proc(conn: ^Connection, cb: Get_Input_Focus_Callback, data: rawptr = nil) -> u64 {
	start := req_begin(conn, OP_GET_INPUT_FOCUS)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_input_focus, rawptr(cb), data)
	return seq
}

@(private)
decode_input_focus :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	focus, revert: u32
	if r != nil {
		focus = get_u32(r, 8)
		revert = u32(r[1])
	}
	(Get_Input_Focus_Callback)(cb)(conn, focus, u8(revert), err, data)
}

// The keysyms of `count` keycodes from `first`: keysyms_per_keycode per keycode,
// NoSymbol (0) where a level is empty. `keysyms` is valid during the callback only.
Get_Keyboard_Mapping_Callback :: #type proc(conn: ^Connection, keysyms_per_keycode: int, keysyms: []u32, err: ^Error, data: rawptr)

get_keyboard_mapping :: proc(conn: ^Connection, first: u8, count: u8, cb: Get_Keyboard_Mapping_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_GET_KEYBOARD_MAPPING)
	append(b, first, count)
	put_u16(b, 0)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_keyboard_mapping, rawptr(cb), data)
	return seq
}

@(private)
decode_keyboard_mapping :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	per := 0
	syms: [dynamic]u32
	syms.allocator = context.temp_allocator
	if r != nil {
		per = int(r[1])
		for off := 32; off + 4 <= len(r); off += 4 {
			append(&syms, get_u32(r, off))
		}
	}
	(Get_Keyboard_Mapping_Callback)(cb)(conn, per, syms[:], err, data)
}

// Disconnect the client that owns `resource`.
kill_client :: proc(conn: ^Connection, resource: u32) -> u64 {
	start := req_begin(conn, OP_KILL_CLIENT)
	put_u32(&conn.out_buf, resource)
	return req_end(conn, start, false)
}

grab_server :: proc(conn: ^Connection) -> u64 {
	return req_end(conn, req_begin(conn, OP_GRAB_SERVER), false)
}

ungrab_server :: proc(conn: ^Connection) -> u64 {
	return req_end(conn, req_begin(conn, OP_UNGRAB_SERVER), false)
}

// ---------------------------------------------------------------------------
// Drawing (for test clients)
// ---------------------------------------------------------------------------

create_gc :: proc(conn: ^Connection, gc: Gcontext, drawable: Drawable, values := Value_List{}) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_CREATE_GC)
	put_u32(b, gc)
	put_u32(b, drawable)
	put_u32(b, values.mask)
	put_values(b, values)
	return req_end(conn, start, false)
}

free_gc :: proc(conn: ^Connection, gc: Gcontext) -> u64 {
	start := req_begin(conn, OP_FREE_GC)
	put_u32(&conn.out_buf, gc)
	return req_end(conn, start, false)
}

// Header bytes of PutImage before the pixel data.
PUT_IMAGE_HEADER :: 24

// `data` is the image in the server's format (ZPixmap at 24/32 depth: 4 bytes
// per pixel, rows padded to scanline_pad). The whole request must fit in
// max_request_bytes; split tall images into bands.
put_image :: proc(
	conn: ^Connection,
	drawable: Drawable,
	gc: Gcontext,
	width, height: u16,
	dst_x, dst_y: i16,
	depth: u8,
	data: []u8,
	format := IMAGE_FORMAT_Z_PIXMAP,
	left_pad: u8 = 0,
) -> u64 {
	if PUT_IMAGE_HEADER + len(data) + pad4(len(data)) > 0xffff * 4 {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, OP_PUT_IMAGE, format)
	put_u32(b, drawable)
	put_u32(b, gc)
	put_u16(b, width)
	put_u16(b, height)
	put_u16(b, u16(dst_x))
	put_u16(b, u16(dst_y))
	put_u8(b, left_pad)
	put_u8(b, depth)
	put_u16(b, 0)
	put_padded(b, data)
	return req_end(conn, start, false)
}
