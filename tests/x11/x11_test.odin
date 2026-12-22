// Unit tests for autode:x11: setup parsing, request encoding, event round
// trips, reply/error matching and sequence wraparound against a tiny fake X
// server on a socketpair, partial reads and writes, property and atom helpers.
package x11_test

import "core:fmt"
import "core:sys/linux"
import "core:testing"
import x11 "autode:x11"

// ---------------------------------------------------------------------------
// Fake server
// ---------------------------------------------------------------------------

Fake_Request :: struct {
	opcode: u8,
	data:   u8,
	seq:    u64,
	bytes:  []u8, // the whole request, owned
}

Fake :: struct {
	fd:        linux.Fd,
	buf:       [dynamic]u8,
	got_setup: bool,
	setup_req: [dynamic]u8,
	seq:       u64,
	reqs:      [dynamic]Fake_Request,
	received:  int, // total request bytes
}

fake_destroy :: proc(f: ^Fake) {
	for r in f.reqs {
		delete(r.bytes)
	}
	delete(f.reqs)
	delete(f.buf)
	delete(f.setup_req)
	linux.close(f.fd)
}

fake_clear :: proc(f: ^Fake) {
	for r in f.reqs {
		delete(r.bytes)
	}
	clear(&f.reqs)
}

// Read what the client sent and split it into requests.
fake_recv :: proc(f: ^Fake) {
	tmp: [65536]u8
	for {
		n, err := linux.recv(f.fd, tmp[:], {.DONTWAIT})
		if err != .NONE || n <= 0 {
			break
		}
		append(&f.buf, ..tmp[:n])
	}
	pos := 0
	if !f.got_setup && len(f.buf) >= 12 {
		pad :: proc(n: int) -> int { return (n + 3) & ~int(3) }
		name_len := int(f.buf[6]) | int(f.buf[7]) << 8
		data_len := int(f.buf[8]) | int(f.buf[9]) << 8
		size := 12 + pad(name_len) + pad(data_len)
		if len(f.buf) >= size {
			append(&f.setup_req, ..f.buf[:size])
			f.got_setup = true
			pos = size
		}
	}
	for f.got_setup && len(f.buf) - pos >= 4 {
		size := (int(f.buf[pos + 2]) | int(f.buf[pos + 3]) << 8) * 4
		if size == 0 || len(f.buf) - pos < size {
			break
		}
		f.seq += 1
		req := Fake_Request{opcode = f.buf[pos], data = f.buf[pos + 1], seq = f.seq}
		req.bytes = make([]u8, size)
		copy(req.bytes, f.buf[pos:pos + size])
		append(&f.reqs, req)
		f.received += size
		pos += size
	}
	remove_range(&f.buf, 0, pos)
}

fake_send :: proc(t: ^testing.T, f: ^Fake, data: []u8) {
	n, err := linux.send(f.fd, data, {.NOSIGNAL})
	testing.expect_value(t, err, linux.Errno.NONE)
	testing.expect_value(t, n, len(data))
}

le16 :: proc(b: []u8, off: int, v: u16) {
	b[off] = u8(v)
	b[off + 1] = u8(v >> 8)
}

le32 :: proc(b: []u8, off: int, v: u32) {
	b[off] = u8(v)
	b[off + 1] = u8(v >> 8)
	b[off + 2] = u8(v >> 16)
	b[off + 3] = u8(v >> 24)
}

rd16 :: proc(b: []u8, off: int) -> u16 {
	return u16(b[off]) | u16(b[off + 1]) << 8
}

rd32 :: proc(b: []u8, off: int) -> u32 {
	return u32(b[off]) | u32(b[off + 1]) << 8 | u32(b[off + 2]) << 16 | u32(b[off + 3]) << 24
}

// A reply: 32 bytes plus `extra` (a multiple of 4). Fill fields at 8.. after.
make_reply :: proc(seq: u64, data1: u8, extra := 0) -> []u8 {
	b := make([]u8, 32 + extra, context.temp_allocator)
	b[0] = 1
	b[1] = data1
	le16(b, 2, u16(seq))
	le32(b, 4, u32(extra / 4))
	return b
}

make_error :: proc(seq: u64, code: u8, bad: u32, major: u8) -> []u8 {
	b := make([]u8, 32, context.temp_allocator)
	b[1] = code
	le16(b, 2, u16(seq))
	le32(b, 4, bad)
	b[10] = major
	return b
}

make_event :: proc(data: x11.Event_Data, seq: u64, xfixes_first_event: u8 = 0) -> []u8 {
	raw, _ := x11.encode_event(data, xfixes_first_event)
	b := make([]u8, 32, context.temp_allocator)
	copy(b, raw[:])
	le16(b, 2, u16(seq))
	return b
}

// ---------------------------------------------------------------------------
// Client side state
// ---------------------------------------------------------------------------

State :: struct {
	setup_calls: int,
	setup_ok:    bool,
	events:      [dynamic]x11.Event,
	errors:      [dynamic]x11.Error,
	atom:        x11.Atom,
	atom_err:    x11.Error,
	atom_calls:  int,
	prop_type:   x11.Atom,
	prop_text:   string,
	prop_err:    bool,
	geometry:    x11.Geometry,
	geom_calls:  int,
	atoms:       [8]x11.Atom,
	batch_calls: int,
	ext_done:    bool,
}

state_destroy :: proc(st: ^State) {
	delete(st.events)
	delete(st.errors)
	delete(st.prop_text)
}

on_setup :: proc(conn: ^x11.Connection, ok: bool) {
	st := (^State)(conn.user_data)
	st.setup_calls += 1
	st.setup_ok = ok
}

on_event :: proc(conn: ^x11.Connection, ev: ^x11.Event) {
	st := (^State)(conn.user_data)
	e := ev^
	if _, raw := e.data.(x11.Raw_Event); raw {
		e.data = x11.Raw_Event{} // bytes are only valid during the handler
	}
	append(&st.events, e)
}

on_error :: proc(conn: ^x11.Connection, err: ^x11.Error) {
	st := (^State)(conn.user_data)
	append(&st.errors, err^)
}

make_pair :: proc(t: ^testing.T, st: ^State) -> (^x11.Connection, Fake) {
	fds: [2]linux.Fd
	err := linux.socketpair(.UNIX, .STREAM, .UNSPECIFIED, &fds)
	testing.expect_value(t, err, linux.Errno.NONE)
	for fd in fds {
		flags, _ := linux.fcntl(fd, linux.F_GETFL)
		linux.fcntl(fd, linux.F_SETFL, flags + {.NONBLOCK})
	}
	conn := x11.connection_create(fds[0])
	conn.user_data = st
	conn.on_setup = on_setup
	conn.on_event = on_event
	conn.on_error = on_error
	return conn, Fake{fd = fds[1]}
}

flush :: proc(t: ^testing.T, conn: ^x11.Connection, f: ^Fake) {
	ok, pending := x11.connection_flush(conn)
	testing.expect(t, ok && !pending)
	fake_recv(f)
}

deliver :: proc(t: ^testing.T, conn: ^x11.Connection) {
	testing.expect(t, x11.connection_read(conn))
	testing.expect(t, x11.connection_dispatch(conn), conn.error_message)
}

// Canned setup reply: 1 format, 1 screen (root 0x101, 1024x768), 1 depth, 1 visual.
SETUP_BLOB := [?]u8 {
	1, 0, 11, 0, 0, 0, 29, 0, // success, protocol 11.0, 29 words follow
	0x40, 0x42, 0x0f, 0x00, // release 1000000
	0x00, 0x00, 0x20, 0x00, // resource id base 0x200000
	0xff, 0xff, 0x1f, 0x00, // resource id mask 0x1fffff
	0x00, 0x01, 0x00, 0x00, // motion buffer size 256
	4, 0, // vendor length
	0xff, 0xff, // maximum request length (words)
	1, 1, // screens, formats
	0, 0, 32, 32, // image byte order, bitmap bit order, scanline unit, scanline pad
	8, 255, // min, max keycode
	0, 0, 0, 0,
	'T', 'e', 's', 't', // vendor
	24, 32, 32, 0, 0, 0, 0, 0, // format: depth 24, 32 bpp, pad 32
	0x01, 0x01, 0x00, 0x00, // root 0x101
	0x20, 0x00, 0x00, 0x00, // default colormap 0x20
	0xff, 0xff, 0xff, 0x00, // white pixel
	0x00, 0x00, 0x00, 0x00, // black pixel
	0x00, 0x00, 0x00, 0x00, // current input masks
	0x00, 0x04, 0x00, 0x03, // 1024 x 768
	0x0e, 0x01, 0xd0, 0x00, // 270 x 208 mm
	1, 0, 1, 0, // min, max installed maps
	0x21, 0x00, 0x00, 0x00, // root visual 0x21
	0, 0, 24, 1, // backing stores, save unders, root depth 24, 1 depth
	24, 0, 1, 0, 0, 0, 0, 0, // depth 24 with 1 visual
	0x21, 0, 0, 0, 4, 8, 0, 1, // visual 0x21, TrueColor, 8 bits per rgb, 256 entries
	0x00, 0x00, 0xff, 0x00, // red mask
	0x00, 0xff, 0x00, 0x00, // green mask
	0xff, 0x00, 0x00, 0x00, // blue mask
	0, 0, 0, 0,
}

// A connection that finished setup against the canned reply.
make_ready :: proc(t: ^testing.T, st: ^State) -> (^x11.Connection, Fake) {
	conn, f := make_pair(t, st)
	flush(t, conn, &f)
	fake_send(t, &f, SETUP_BLOB[:])
	deliver(t, conn)
	testing.expect(t, conn.state == .Ready)
	return conn, f
}

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

@(test)
setup_reply_parsing :: proc(t: ^testing.T) {
	setup, reason, ok := x11.parse_setup(SETUP_BLOB[:])
	defer x11.setup_destroy(&setup)
	testing.expect(t, ok, reason)
	testing.expect_value(t, setup.protocol_major, 11)
	testing.expect_value(t, setup.release, 1000000)
	testing.expect_value(t, setup.resource_id_base, 0x200000)
	testing.expect_value(t, setup.resource_id_mask, 0x1fffff)
	testing.expect_value(t, setup.max_request_length, 0xffff)
	testing.expect_value(t, setup.min_keycode, 8)
	testing.expect_value(t, setup.max_keycode, 255)
	testing.expect_value(t, setup.vendor, "Test")
	testing.expect_value(t, len(setup.formats), 1)
	testing.expect_value(t, setup.formats[0], x11.Format{depth = 24, bits_per_pixel = 32, scanline_pad = 32})
	testing.expect_value(t, len(setup.screens), 1)
	s := &setup.screens[0]
	testing.expect_value(t, s.root, 0x101)
	testing.expect_value(t, s.default_colormap, 0x20)
	testing.expect_value(t, s.white_pixel, 0xffffff)
	testing.expect_value(t, s.width, 1024)
	testing.expect_value(t, s.height, 768)
	testing.expect_value(t, s.width_mm, 270)
	testing.expect_value(t, s.root_visual, 0x21)
	testing.expect_value(t, s.root_depth, 24)
	testing.expect_value(t, len(s.depths), 1)
	testing.expect_value(t, len(s.depths[0].visuals), 1)
	v := s.depths[0].visuals[0]
	testing.expect_value(t, v.class, x11.VISUAL_CLASS_TRUE_COLOR)
	testing.expect_value(t, v.red_mask, 0xff0000)
	testing.expect_value(t, v.green_mask, 0xff00)
	testing.expect_value(t, v.blue_mask, 0xff)
	testing.expect_value(t, x11.screen_find_visual(s, 24), 0x21)
	testing.expect_value(t, x11.screen_find_visual(s, 32), 0)
	testing.expect_value(t, x11.screen_visual_depth(s, 0x21), 24)

	// Truncated blobs must fail, not read out of bounds.
	for n in 0 ..< len(SETUP_BLOB) {
		s2, _, ok2 := x11.parse_setup(SETUP_BLOB[:n])
		testing.expect(t, !ok2)
		x11.setup_destroy(&s2)
	}

	refused := [?]u8{0, 5, 11, 0, 0, 0, 2, 0, 'n', 'o', 'p', 'e', '!', 0, 0, 0}
	_, reason2, ok3 := x11.parse_setup(refused[:])
	testing.expect(t, !ok3)
	testing.expect_value(t, reason2, "nope!")
}

@(test)
setup_handshake_partial_reads :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_pair(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	flush(t, conn, &f)
	testing.expect(t, f.got_setup)
	expected := [?]u8{'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	testing.expect_value(t, len(f.setup_req), len(expected))
	if len(f.setup_req) == len(expected) {
		for b, i in expected {
			testing.expect_value(t, f.setup_req[i], b)
		}
	}
	testing.expect_value(t, x11.generate_id(conn), 0) // no id range before setup

	// One byte at a time: the setup callback fires only on the last byte.
	for i in 0 ..< len(SETUP_BLOB) {
		fake_send(t, &f, SETUP_BLOB[i:i + 1])
		deliver(t, conn)
		testing.expect_value(t, st.setup_calls, i == len(SETUP_BLOB) - 1 ? 1 : 0)
	}
	testing.expect(t, st.setup_ok)
	testing.expect(t, conn.state == .Ready)
	testing.expect_value(t, x11.default_screen(conn).root, 0x101)
	testing.expect_value(t, x11.max_request_bytes(conn), 0xffff * 4)
	testing.expect_value(t, x11.generate_id(conn), 0x200000)
	testing.expect_value(t, x11.generate_id(conn), 0x200001)
}

@(test)
setup_with_auth_and_refusal :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	fds: [2]linux.Fd
	linux.socketpair(.UNIX, .STREAM, .UNSPECIFIED, &fds)
	cookie := [?]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	conn := x11.connection_create(fds[0], "MIT-MAGIC-COOKIE-1", cookie[:])
	defer x11.connection_destroy(conn)
	f := Fake{fd = fds[1]}
	defer fake_destroy(&f)
	conn.user_data = &st
	conn.on_setup = on_setup

	flush(t, conn, &f)
	testing.expect(t, f.got_setup)
	testing.expect_value(t, len(f.setup_req), 12 + 20 + 16)
	testing.expect_value(t, rd16(f.setup_req[:], 6), 18)
	testing.expect_value(t, rd16(f.setup_req[:], 8), 16)
	testing.expect_value(t, string(f.setup_req[12:30]), "MIT-MAGIC-COOKIE-1")
	testing.expect_value(t, f.setup_req[32], 1)

	refused := [?]u8{0, 9, 11, 0, 0, 0, 3, 0, 'b', 'a', 'd', ' ', 'a', 'u', 't', 'h', '!', 0, 0, 0}
	fake_send(t, &f, refused[:])
	testing.expect(t, x11.connection_read(conn))
	testing.expect(t, !x11.connection_dispatch(conn))
	testing.expect_value(t, st.setup_calls, 1)
	testing.expect(t, !st.setup_ok)
	testing.expect(t, conn.state == .Failed)
	testing.expect_value(t, conn.error_message, "bad auth!")
}

// ---------------------------------------------------------------------------
// Request encoding
// ---------------------------------------------------------------------------

expect_bytes :: proc(t: ^testing.T, got: []u8, want: []u8, loc := #caller_location) {
	testing.expect_value(t, len(got), len(want), loc = loc)
	if len(got) != len(want) {
		return
	}
	for b, i in want {
		if got[i] != b {
			testing.expectf(t, false, "byte %d: got %d, want %d", i, got[i], b, loc = loc)
			return
		}
	}
}

@(test)
request_encoding :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	noop_atom :: proc(conn: ^x11.Connection, atom: x11.Atom, err: ^x11.Error, data: rawptr) {}
	testing.expect_value(t, x11.intern_atom(conn, "WM_PROTOCOLS", true, noop_atom), 1)
	testing.expect_value(t, x11.map_window(conn, 0x400001), 2)
	x11.configure_window_geometry(conn, 0x400001, -5, 10, 640, 480)
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, 0x400001, 300, x11.ATOM_ATOM, {301, 302})
	x11.change_property_string(conn, x11.PROP_MODE_APPEND, 0x400001, x11.ATOM_WM_NAME, x11.ATOM_STRING, "hello")
	x11.create_window(conn, 0x200000, 0x101, 1, 2, 300, 200, class = x11.WINDOW_CLASS_INPUT_ONLY,
		values = x11.value_list({x11.CW_EVENT_MASK, x11.EVENT_MASK_PROPERTY_CHANGE}, {x11.CW_OVERRIDE_REDIRECT, 1}))
	x11.send_event(conn, false, 0x400001, 0, x11.client_message_from_u32(0x400001, 300, {301, 0, 0, 0, 0}))
	x11.set_input_focus(conn, 0x400001, x11.REVERT_TO_PARENT, 1234)
	x11.convert_selection(conn, 0x200000, 1, 2, 3, 0)
	x11.put_image(conn, 0x400001, 0x200001, 1, 1, 7, 8, 24, {0xaa, 0xbb, 0xcc, 0xdd})
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 10)
	if len(f.reqs) != 10 {
		return
	}

	expect_bytes(t, f.reqs[0].bytes, {
		16, 1, 5, 0, 12, 0, 0, 0,
		'W', 'M', '_', 'P', 'R', 'O', 'T', 'O', 'C', 'O', 'L', 'S',
	})
	expect_bytes(t, f.reqs[1].bytes, {8, 0, 2, 0, 0x01, 0, 0x40, 0})
	expect_bytes(t, f.reqs[2].bytes, {
		12, 0, 7, 0, 0x01, 0, 0x40, 0, 0x0f, 0, 0, 0,
		0xfb, 0xff, 0xff, 0xff, 10, 0, 0, 0, 0x80, 2, 0, 0, 0xe0, 1, 0, 0,
	})
	expect_bytes(t, f.reqs[3].bytes, {
		18, 0, 8, 0, 0x01, 0, 0x40, 0, 44, 1, 0, 0, 4, 0, 0, 0, 32, 0, 0, 0, 2, 0, 0, 0,
		45, 1, 0, 0, 46, 1, 0, 0,
	})
	expect_bytes(t, f.reqs[4].bytes, {
		18, 2, 8, 0, 0x01, 0, 0x40, 0, 39, 0, 0, 0, 31, 0, 0, 0, 8, 0, 0, 0, 5, 0, 0, 0,
		'h', 'e', 'l', 'l', 'o', 0, 0, 0,
	})
	// Values in bit order (override-redirect 1<<9 before event-mask 1<<11).
	expect_bytes(t, f.reqs[5].bytes, {
		1, 0, 10, 0, 0, 0, 0x20, 0, 0x01, 1, 0, 0, 1, 0, 2, 0, 0x2c, 1, 0xc8, 0, 0, 0, 2, 0,
		0, 0, 0, 0, 0x00, 0x0a, 0, 0, 1, 0, 0, 0, 0, 0, 0x40, 0,
	})
	r := f.reqs[6].bytes
	testing.expect_value(t, len(r), 44)
	testing.expect_value(t, r[0], 25)
	testing.expect_value(t, rd32(r, 4), 0x400001)
	testing.expect_value(t, r[12], x11.CLIENT_MESSAGE)
	testing.expect_value(t, r[13], 32)
	testing.expect_value(t, rd32(r, 20), 300)
	testing.expect_value(t, rd32(r, 24), 301)
	expect_bytes(t, f.reqs[7].bytes, {42, 2, 3, 0, 0x01, 0, 0x40, 0, 0xd2, 0x04, 0, 0})
	expect_bytes(t, f.reqs[8].bytes, {24, 0, 6, 0, 0, 0, 0x20, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0})
	expect_bytes(t, f.reqs[9].bytes, {
		72, 2, 7, 0, 0x01, 0, 0x40, 0, 0x01, 0, 0x20, 0, 1, 0, 1, 0, 7, 0, 8, 0, 0, 24, 0, 0,
		0xaa, 0xbb, 0xcc, 0xdd,
	})
	for req, i in f.reqs {
		testing.expect_value(t, req.seq, u64(i + 1))
	}
	testing.expect_value(t, conn.seq, 10)
	testing.expect_value(t, x11.pending_replies(conn), 1)

	// Too large for the 16-bit length field: not sent, no sequence number used.
	big := make([]u8, 0xffff * 4)
	defer delete(big)
	testing.expect_value(t, x11.change_property(conn, 0, 1, 2, 3, 8, big), 0)
	testing.expect_value(t, conn.seq, 10)
	testing.expect_value(t, len(conn.out_buf), 0)
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

@(test)
event_round_trips :: proc(t: ^testing.T) {
	dev := x11.Device_Event {
		detail = 38, time = 1000, root = 0x101, event = 0x400001, child = 0,
		root_x = -3, root_y = 40, event_x = 5, event_y = -6, state = 0x11, same_screen = true,
	}
	cross := x11.Crossing_Event {
		detail = 1, time = 7, root = 0x101, event = 2, child = 3,
		root_x = 1, root_y = 2, event_x = 3, event_y = 4, state = 5, mode = 1, same_screen_focus = 3,
	}
	cases := []x11.Event_Data {
		x11.Key_Press_Event(dev),
		x11.Key_Release_Event(dev),
		x11.Button_Press_Event(dev),
		x11.Button_Release_Event(dev),
		x11.Motion_Notify_Event(dev),
		x11.Enter_Notify_Event(cross),
		x11.Leave_Notify_Event(cross),
		x11.Focus_In_Event{detail = 3, event = 0x400001, mode = 2},
		x11.Focus_Out_Event{detail = 4, event = 0x400002, mode = 1},
		x11.Expose_Event{window = 9, x = 1, y = 2, width = 3, height = 4, count = 5},
		x11.Create_Notify_Event{parent = 1, window = 2, x = -10, y = 20, width = 30, height = 40, border_width = 1, override_redirect = true},
		x11.Destroy_Notify_Event{event = 1, window = 2},
		x11.Unmap_Notify_Event{event = 1, window = 2, from_configure = true},
		x11.Map_Notify_Event{event = 1, window = 2, override_redirect = true},
		x11.Map_Request_Event{parent = 0x101, window = 0x400001},
		x11.Reparent_Notify_Event{event = 1, window = 2, parent = 3, x = -4, y = 5, override_redirect = true},
		x11.Configure_Notify_Event{event = 1, window = 2, above_sibling = 3, x = -4, y = 5, width = 6, height = 7, border_width = 8, override_redirect = true},
		x11.Configure_Request_Event{stack_mode = 1, parent = 2, window = 3, sibling = 4, x = -5, y = 6, width = 7, height = 8, border_width = 9, value_mask = 0x4f},
		x11.Property_Notify_Event{window = 1, atom = 39, time = 3, state = x11.PROPERTY_DELETE},
		x11.Selection_Clear_Event{time = 1, owner = 2, selection = 3},
		x11.Selection_Request_Event{time = 1, owner = 2, requestor = 3, selection = 4, target = 5, property = 6},
		x11.Selection_Notify_Event{time = 1, requestor = 2, selection = 3, target = 4, property = 5},
		x11.client_message_from_u32(0x400001, 300, {1, 2, 3, 4, 0xffffffff}),
		x11.XFixes_Selection_Notify_Event{subtype = 1, window = 2, owner = 3, selection = 4, time = 5, selection_timestamp = 6},
	}
	XFIXES_FIRST :: u8(87)
	for c in cases {
		raw, ok := x11.encode_event(c, XFIXES_FIRST)
		testing.expect(t, ok)
		ev := x11.decode_event(raw[:], XFIXES_FIRST)
		testing.expect(t, !ev.sent)
		testing.expect_value(t, ev.code, raw[0])
		raw2, _ := x11.encode_event(ev.data, XFIXES_FIRST)
		testing.expect(t, raw == raw2, fmt.tprint(c))
		testing.expect_value(t, fmt.tprint(ev.data), fmt.tprint(c))

		raw[0] |= x11.SENT_EVENT_BIT
		sent := x11.decode_event(raw[:], XFIXES_FIRST)
		testing.expect(t, sent.sent)
		testing.expect_value(t, sent.code, raw2[0])
	}

	// Hand-checked layout: ConfigureRequest.
	b: [32]u8
	b[0], b[1] = x11.CONFIGURE_REQUEST, 2
	le32(b[:], 4, 0x101)
	le32(b[:], 8, 0x400001)
	le16(b[:], 16, 0xfff6) // x = -10
	le16(b[:], 20, 800)
	le16(b[:], 26, u16(x11.CONFIG_X | x11.CONFIG_WIDTH))
	ev := x11.decode_event(b[:])
	cr, is_cr := ev.data.(x11.Configure_Request_Event)
	testing.expect(t, is_cr)
	testing.expect_value(t, cr.stack_mode, 2)
	testing.expect_value(t, cr.parent, 0x101)
	testing.expect_value(t, cr.window, 0x400001)
	testing.expect_value(t, cr.x, -10)
	testing.expect_value(t, cr.width, 800)
	testing.expect_value(t, u32(cr.value_mask), x11.CONFIG_X | x11.CONFIG_WIDTH)

	// Unknown codes, and XFixes when it is not initialised, stay raw.
	b = {}
	b[0] = XFIXES_FIRST
	_, is_raw := x11.decode_event(b[:]).data.(x11.Raw_Event)
	testing.expect(t, is_raw)
	_, cannot := x11.encode_event(x11.XFixes_Selection_Notify_Event{})
	testing.expect(t, !cannot)

	words := x11.client_message_u32(x11.client_message_from_u32(1, 2, {10, 20, 30, 40, 50}))
	testing.expect_value(t, words, [5]u32{10, 20, 30, 40, 50})
}

// ---------------------------------------------------------------------------
// Reply / error matching
// ---------------------------------------------------------------------------

@(test)
reply_and_error_matching :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	s1 := x11.get_property(conn, 0x400001, x11.ATOM_WM_NAME, proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.prop_type = p.type
		st.prop_text = x11.property_text(p, 0)
		st.prop_err = err != nil
	}, &st)
	s2 := x11.intern_atom(conn, "_BOGUS", true, proc(conn: ^x11.Connection, atom: x11.Atom, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.atom_calls += 1
		st.atom = atom
		if err != nil {
			st.atom_err = err^
		}
	}, &st)
	s3 := x11.map_window(conn, 0xdead)
	s4 := x11.get_geometry(conn, 0x400001, proc(conn: ^x11.Connection, g: x11.Geometry, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.geom_calls += 1
		st.geometry = g
	}, &st)
	testing.expect_value(t, x11.pending_replies(conn), 3)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 4)

	// Property reply: STRING "xterm".
	r1 := make_reply(s1, 8, 8)
	le32(r1, 8, u32(x11.ATOM_STRING))
	le32(r1, 16, 5)
	copy(r1[32:], "xterm")
	fake_send(t, &f, r1)
	fake_send(t, &f, make_error(s2, x11.ERROR_ATOM, 0, x11.OP_INTERN_ATOM))
	fake_send(t, &f, make_error(s3, x11.ERROR_WINDOW, 0xdead, x11.OP_MAP_WINDOW))
	fake_send(t, &f, make_event(x11.Map_Request_Event{parent = 0x101, window = 0x400002}, s3))
	r4 := make_reply(s4, 24)
	le32(r4, 8, 0x101)
	le16(r4, 12, 0xffff) // x = -1
	le16(r4, 14, 20)
	le16(r4, 16, 640)
	le16(r4, 18, 480)
	// Split the last reply to also exercise partial reads.
	fake_send(t, &f, r4[:13])
	deliver(t, conn)
	testing.expect_value(t, st.geom_calls, 0)
	fake_send(t, &f, r4[13:])
	deliver(t, conn)

	testing.expect_value(t, st.prop_type, x11.ATOM_STRING)
	testing.expect_value(t, st.prop_text, "xterm")
	testing.expect(t, !st.prop_err)
	testing.expect_value(t, st.atom_calls, 1)
	testing.expect_value(t, st.atom, 0)
	testing.expect_value(t, st.atom_err.code, x11.ERROR_ATOM)
	testing.expect_value(t, st.atom_err.sequence, s2)
	testing.expect_value(t, len(st.errors), 1) // only the void request's error
	if len(st.errors) == 1 {
		testing.expect_value(t, st.errors[0].code, x11.ERROR_WINDOW)
		testing.expect_value(t, st.errors[0].bad_value, 0xdead)
		testing.expect_value(t, st.errors[0].major_opcode, x11.OP_MAP_WINDOW)
		testing.expect_value(t, st.errors[0].sequence, s3)
	}
	testing.expect_value(t, len(st.events), 1)
	if len(st.events) == 1 {
		mr, ok := st.events[0].data.(x11.Map_Request_Event)
		testing.expect(t, ok)
		testing.expect_value(t, mr.window, 0x400002)
		testing.expect_value(t, st.events[0].sequence, s3)
	}
	testing.expect_value(t, st.geom_calls, 1)
	testing.expect_value(t, st.geometry.root, 0x101)
	testing.expect_value(t, st.geometry.x, -1)
	testing.expect_value(t, st.geometry.depth, 24)
	testing.expect_value(t, st.geometry.width, 640)
	testing.expect_value(t, x11.pending_replies(conn), 0)

	// A reply for a later request means an earlier one was skipped: its
	// callback still runs, with ERROR_NO_REPLY.
	st.atom_calls = 0
	s5 := x11.intern_atom(conn, "A", false, proc(conn: ^x11.Connection, atom: x11.Atom, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.atom_calls += 1
		st.atom_err = err != nil ? err^ : {}
	}, &st)
	s6 := x11.get_geometry(conn, 1, proc(conn: ^x11.Connection, g: x11.Geometry, err: ^x11.Error, data: rawptr) {
		(^State)(data).geom_calls += 1
	}, &st)
	flush(t, conn, &f)
	fake_send(t, &f, make_reply(s6, 0))
	deliver(t, conn)
	testing.expect_value(t, st.atom_calls, 1)
	testing.expect_value(t, st.atom_err.code, x11.ERROR_NO_REPLY)
	testing.expect_value(t, st.atom_err.sequence, s5)
	testing.expect_value(t, st.geom_calls, 2)
}

@(test)
sequence_widening :: proc(t: ^testing.T) {
	testing.expect_value(t, x11.sequence_widen(0, 0), 0)
	testing.expect_value(t, x11.sequence_widen(0, 5), 5)
	testing.expect_value(t, x11.sequence_widen(5, 5), 5)
	testing.expect_value(t, x11.sequence_widen(0xfffe, 0xffff), 0xffff)
	testing.expect_value(t, x11.sequence_widen(0xfffe, 1), 0x10001)
	testing.expect_value(t, x11.sequence_widen(0x1fff0, 0x0002), 0x20002)
	testing.expect_value(t, x11.sequence_widen(0x123450000, 0x10), 0x123450010)
}

@(test)
sequence_wraparound :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	// 70000 requests without a reply. The connection must slip in a
	// GetInputFocus before the 16-bit sequence number can become ambiguous.
	N :: 70000
	syncs: [dynamic]u64
	defer delete(syncs)
	for i in 0 ..< N {
		x11.map_window(conn, u32(i))
		if i % 1000 == 999 {
			for {
				ok, pending := x11.connection_flush(conn)
				testing.expect(t, ok)
				fake_recv(&f)
				for r in f.reqs {
					if r.opcode == x11.OP_GET_INPUT_FOCUS {
						append(&syncs, r.seq)
					}
				}
				fake_clear(&f)
				if !pending {
					break
				}
			}
		}
	}
	testing.expect_value(t, len(syncs), 1)
	testing.expect_value(t, conn.seq, N + 1)

	seq := x11.intern_atom(conn, "LATE", false, proc(conn: ^x11.Connection, atom: x11.Atom, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.atom_calls += 1
		st.atom = atom
	}, &st)
	testing.expect_value(t, seq, N + 2)
	flush(t, conn, &f)

	// A real server answers the sync first, then everything else in order.
	if len(syncs) == 1 {
		testing.expect_value(t, syncs[0], 65001)
		fake_send(t, &f, make_reply(syncs[0], 0))
	}
	fake_send(t, &f, make_event(x11.Map_Request_Event{parent = 1, window = 2}, 68000))
	r := make_reply(seq, 0)
	le32(r, 8, 777)
	fake_send(t, &f, r)
	fake_send(t, &f, make_event(x11.Map_Request_Event{parent = 1, window = 3}, seq))
	deliver(t, conn)

	testing.expect_value(t, st.atom_calls, 1)
	testing.expect_value(t, st.atom, 777)
	testing.expect_value(t, len(st.events), 2)
	if len(st.events) == 2 {
		testing.expect_value(t, st.events[0].sequence, 68000)
		testing.expect_value(t, st.events[1].sequence, N + 2)
	}
	testing.expect_value(t, conn.last_seen, N + 2)
}

// ---------------------------------------------------------------------------
// Partial writes
// ---------------------------------------------------------------------------

@(test)
partial_writes :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	// 8 bands of ~256 KiB: far more than the socket buffer holds.
	W :: 256
	H :: 255
	pixels := make([]u8, W * H * 4)
	defer delete(pixels)
	for &p, i in pixels {
		p = u8(i * 7)
	}
	BANDS :: 8
	for i in 0 ..< BANDS {
		s := x11.put_image(conn, 1, 2, W, H, 0, i16(i * H), 24, pixels)
		testing.expect(t, s != 0)
	}
	total := len(conn.out_buf)
	testing.expect_value(t, total, BANDS * (x11.PUT_IMAGE_HEADER + len(pixels)))

	saw_pending := false
	for _ in 0 ..< 10000 {
		ok, pending := x11.connection_flush(conn)
		testing.expect(t, ok)
		if pending {
			saw_pending = true
		}
		fake_recv(&f)
		if !pending && len(f.reqs) == BANDS {
			break
		}
	}
	testing.expect(t, saw_pending)
	testing.expect_value(t, f.received, total)
	testing.expect_value(t, len(f.reqs), BANDS)
	for r, i in f.reqs {
		testing.expect_value(t, r.opcode, x11.OP_PUT_IMAGE)
		testing.expect_value(t, int(rd16(r.bytes, 18)), i * H)
		data := r.bytes[x11.PUT_IMAGE_HEADER:]
		same := len(data) == len(pixels)
		for b, j in pixels {
			if !same || data[j] != b {
				same = false
				break
			}
		}
		testing.expect(t, same)
	}
}

// ---------------------------------------------------------------------------
// Atom cache and extensions
// ---------------------------------------------------------------------------

@(test)
atom_batch_intern :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	batch_cb :: proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
		st := (^State)(data)
		st.batch_calls += 1
		copy(st.atoms[:], atoms)
		st.prop_err = err != nil
	}
	x11.intern_atoms(conn, {"WM_PROTOCOLS", "STRING", "_NET_WM_NAME"}, batch_cb, &st)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 2) // STRING is predefined
	testing.expect_value(t, st.batch_calls, 0)
	if len(f.reqs) != 2 {
		return
	}
	testing.expect_value(t, string(f.reqs[0].bytes[8:20]), "WM_PROTOCOLS")
	r1 := make_reply(f.reqs[0].seq, 0)
	le32(r1, 8, 300)
	fake_send(t, &f, r1)
	deliver(t, conn)
	testing.expect_value(t, st.batch_calls, 0)
	r2 := make_reply(f.reqs[1].seq, 0)
	le32(r2, 8, 301)
	fake_send(t, &f, r2)
	deliver(t, conn)
	testing.expect_value(t, st.batch_calls, 1)
	testing.expect_value(t, st.atoms[0], 300)
	testing.expect_value(t, st.atoms[1], x11.ATOM_STRING)
	testing.expect_value(t, st.atoms[2], 301)
	testing.expect(t, !st.prop_err)

	a, ok := x11.atom_lookup(conn, "_NET_WM_NAME")
	testing.expect(t, ok)
	testing.expect_value(t, a, 301)
	name, _ := x11.atom_name(conn, 300)
	testing.expect_value(t, name, "WM_PROTOCOLS")
	name2, _ := x11.atom_name(conn, x11.ATOM_WM_TRANSIENT_FOR)
	testing.expect_value(t, name2, "WM_TRANSIENT_FOR")

	// Everything cached: no request, the callback runs at once.
	x11.intern_atoms(conn, {"_NET_WM_NAME", "WM_PROTOCOLS"}, batch_cb, &st)
	testing.expect_value(t, st.batch_calls, 2)
	testing.expect_value(t, st.atoms[0], 301)
	testing.expect_value(t, len(conn.out_buf), 0)

	// An error fails the batch but still completes it.
	fake_clear(&f)
	x11.intern_atoms(conn, {"X1", "X2"}, batch_cb, &st)
	flush(t, conn, &f)
	if len(f.reqs) == 2 {
		fake_send(t, &f, make_error(f.reqs[0].seq, x11.ERROR_ALLOC, 0, x11.OP_INTERN_ATOM))
		r := make_reply(f.reqs[1].seq, 0)
		le32(r, 8, 400)
		fake_send(t, &f, r)
		deliver(t, conn)
	}
	testing.expect_value(t, st.batch_calls, 3)
	testing.expect(t, st.prop_err)
	testing.expect_value(t, st.atoms[0], 0)
	testing.expect_value(t, st.atoms[1], 400)
}

@(test)
extensions_init_and_requests :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	// Not present yet: nothing is sent.
	testing.expect_value(t, x11.composite_redirect_subwindows(conn, 0x101), 0)

	x11.init_extensions(conn, proc(conn: ^x11.Connection, data: rawptr) {
		(^State)(data).ext_done = true
	}, &st)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 3)
	if len(f.reqs) != 3 {
		return
	}
	names := [3]string{"Composite", "XFIXES", "X-Resource"}
	for r, i in f.reqs {
		testing.expect_value(t, r.opcode, x11.OP_QUERY_EXTENSION)
		n := int(rd16(r.bytes, 4))
		testing.expect_value(t, string(r.bytes[8:8 + n]), names[i])
	}
	q := f.reqs[:]
	rc := make_reply(q[0].seq, 0)
	rc[8], rc[9] = 1, 140
	rx := make_reply(q[1].seq, 0)
	rx[8], rx[9], rx[10], rx[11] = 1, 141, 87, 150
	rr := make_reply(q[2].seq, 0) // X-Resource absent
	fake_send(t, &f, rc)
	fake_send(t, &f, rx)
	fake_send(t, &f, rr)
	deliver(t, conn)
	testing.expect(t, !st.ext_done)
	fake_clear(&f)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 2)
	if len(f.reqs) != 2 {
		return
	}
	expect_bytes(t, f.reqs[0].bytes, {140, 0, 3, 0, 0, 0, 0, 0, 4, 0, 0, 0})
	expect_bytes(t, f.reqs[1].bytes, {141, 0, 3, 0, 5, 0, 0, 0, 0, 0, 0, 0})
	vc := make_reply(f.reqs[0].seq, 0)
	le32(vc, 12, 4)
	vx := make_reply(f.reqs[1].seq, 0)
	le32(vx, 8, 5)
	fake_send(t, &f, vc)
	fake_send(t, &f, vx)
	deliver(t, conn)
	testing.expect(t, st.ext_done)
	testing.expect(t, conn.composite.present)
	testing.expect_value(t, conn.composite.minor_version, 4)
	testing.expect(t, conn.xfixes.present)
	testing.expect_value(t, conn.xfixes.first_event, 87)
	testing.expect_value(t, conn.xfixes.major_version, 5)
	testing.expect(t, !conn.xres.present)

	fake_clear(&f)
	x11.composite_redirect_subwindows(conn, 0x101, x11.COMPOSITE_REDIRECT_MANUAL)
	x11.xfixes_select_selection_input(conn, 0x200000, 1, x11.XFIXES_SET_SELECTION_OWNER_MASK | x11.XFIXES_SELECTION_CLIENT_CLOSE_MASK)
	testing.expect_value(t, x11.xres_query_client_pid(conn, 0x400001, nil), 0)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 2)
	if len(f.reqs) == 2 {
		expect_bytes(t, f.reqs[0].bytes, {140, 2, 3, 0, 0x01, 1, 0, 0, 1, 0, 0, 0})
		expect_bytes(t, f.reqs[1].bytes, {141, 2, 4, 0, 0, 0, 0x20, 0, 1, 0, 0, 0, 5, 0, 0, 0})
	}

	// XFixes events decode by first_event once XFixes is known.
	xev := x11.XFixes_Selection_Notify_Event{subtype = 0, window = 0x200000, owner = 0x400001, selection = 1, time = 9}
	fake_send(t, &f, make_event(xev, conn.seq, 87))
	deliver(t, conn)
	testing.expect_value(t, len(st.events), 1)
	if len(st.events) == 1 {
		got, ok := st.events[0].data.(x11.XFixes_Selection_Notify_Event)
		testing.expect(t, ok)
		testing.expect_value(t, got, xev)
	}
}

@(test)
xres_client_pid :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)
	conn.xres = {present = true, major_opcode = 142}

	pid_cb :: proc(conn: ^x11.Connection, pid: i32, err: ^x11.Error, data: rawptr) {
		(^State)(data).atom = x11.Atom(pid)
	}
	seq := x11.xres_query_client_pid(conn, 0x400001, pid_cb, &st)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 1)
	if len(f.reqs) == 1 {
		expect_bytes(t, f.reqs[0].bytes, {142, 4, 4, 0, 1, 0, 0, 0, 0x01, 0, 0x40, 0, 2, 0, 0, 0})
	}
	r := make_reply(seq, 0, 16)
	le32(r, 8, 1)
	le32(r, 32, 0x400001)
	le32(r, 36, x11.XRES_LOCAL_CLIENT_PID_MASK)
	le32(r, 40, 4)
	le32(r, 44, 4242)
	fake_send(t, &f, r)
	deliver(t, conn)
	testing.expect_value(t, st.atom, 4242)
}

// ---------------------------------------------------------------------------
// Property helpers
// ---------------------------------------------------------------------------

words_property :: proc(type: x11.Atom, words: []u32) -> x11.Property {
	b := make([]u8, len(words) * 4, context.temp_allocator)
	for w, i in words {
		le32(b, i * 4, w)
	}
	return x11.Property{type = type, format = 32, length = u32(len(words)), value = b}
}

@(test)
property_helpers :: proc(t: ^testing.T) {
	class := "xterm\x00XTerm\x00"
	p := x11.Property{type = x11.ATOM_STRING, format = 8, length = u32(len(class)), value = transmute([]u8)class}
	inst, cls, ok := x11.property_wm_class(p)
	testing.expect(t, ok)
	testing.expect_value(t, inst, "xterm")
	testing.expect_value(t, cls, "XTerm")

	latin := [?]u8{'c', 'a', 'f', 0xe9}
	lp := x11.Property{type = x11.ATOM_STRING, format = 8, length = 4, value = latin[:]}
	text := x11.property_text(lp, 500)
	defer delete(text)
	testing.expect_value(t, text, "café")
	up := x11.Property{type = 500, format = 8, length = 5, value = transmute([]u8)string("café")}
	text2 := x11.property_text(up, 500)
	defer delete(text2)
	testing.expect_value(t, text2, "café")

	atoms := words_property(x11.ATOM_ATOM, {300, 301, 302})
	testing.expect_value(t, x11.property_u32_count(atoms), 3)
	testing.expect_value(t, x11.property_u32(atoms, 2), 302)
	testing.expect_value(t, x11.property_u32(atoms, 3), 0)
	testing.expect(t, x11.property_has_atom(atoms, 301))
	testing.expect(t, !x11.property_has_atom(atoms, 303))
	list := x11.property_u32s(atoms)
	testing.expect_value(t, len(list), 3)
	testing.expect_value(t, x11.property_string(atoms), "") // wrong format

	sh := words_property(x11.ATOM_WM_SIZE_HINTS, {
		x11.SIZE_HINT_P_MIN_SIZE | x11.SIZE_HINT_P_MAX_SIZE | x11.SIZE_HINT_P_BASE_SIZE,
		0, 0, 0, 0, 100, 50, 800, 600, 1, 1, 0, 0, 0, 0, 10, 20, 1,
	})
	h, hok := x11.property_size_hints(sh)
	testing.expect(t, hok)
	testing.expect_value(t, h.min_width, 100)
	testing.expect_value(t, h.min_height, 50)
	testing.expect_value(t, h.max_width, 800)
	testing.expect_value(t, h.max_height, 600)
	testing.expect_value(t, h.base_height, 20)
	testing.expect(t, h.flags & x11.SIZE_HINT_P_BASE_SIZE != 0)
	old := words_property(x11.ATOM_WM_SIZE_HINTS, {x11.SIZE_HINT_P_BASE_SIZE, 0, 0, 0, 0, 1, 1, 2, 2, 0, 0, 0, 0, 0, 0})
	h2, _ := x11.property_size_hints(old)
	testing.expect_value(t, h2.flags, 0)
	_, short := x11.property_size_hints(words_property(x11.ATOM_WM_SIZE_HINTS, {1, 2}))
	testing.expect(t, !short)

	wh, wok := x11.property_wm_hints(words_property(x11.ATOM_WM_HINTS, {x11.WM_HINT_INPUT | x11.WM_HINT_STATE, 1, x11.WM_STATE_ICONIC, 0, 0, 0, 0, 0, 0x400007}))
	testing.expect(t, wok)
	testing.expect(t, wh.input)
	testing.expect_value(t, wh.initial_state, x11.WM_STATE_ICONIC)
	testing.expect_value(t, wh.window_group, 0x400007)

	mh, mok := x11.property_motif_hints(words_property(400, {x11.MOTIF_HINT_DECORATIONS, 0, 0, 0, 0}))
	testing.expect(t, mok)
	testing.expect(t, mh.flags & x11.MOTIF_HINT_DECORATIONS != 0)
	testing.expect_value(t, mh.decorations, 0)
}

@(test)
display_names :: proc(t: ^testing.T) {
	testing.expect_value(t, x11.parse_display(":0"), 0)
	testing.expect_value(t, x11.parse_display(":12.0"), 12)
	testing.expect_value(t, x11.parse_display("unix:3"), 3)
	testing.expect_value(t, x11.parse_display("host:0"), -1)
	testing.expect_value(t, x11.parse_display(""), -1)
	testing.expect_value(t, x11.parse_display(":x"), -1)
}

@(test)
value_lists :: proc(t: ^testing.T) {
	v := x11.value_list({x11.CONFIG_STACK_MODE, x11.STACK_ABOVE}, {x11.CONFIG_X, transmute(u32)i32(-1)})
	testing.expect_value(t, v.mask, x11.CONFIG_X | x11.CONFIG_STACK_MODE)
	testing.expect_value(t, v.values[0], 0xffffffff)
	testing.expect_value(t, v.values[6], x11.STACK_ABOVE)
}

@(test)
grab_pointer_encoding :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	x11.grab_pointer(conn, 0x400002, true, u16(x11.EVENT_MASK_BUTTON_PRESS | x11.EVENT_MASK_BUTTON_RELEASE))
	x11.ungrab_pointer(conn, 99)
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 2)
	if len(f.reqs) != 2 {
		return
	}
	expect_bytes(t, f.reqs[0].bytes, {
		26, 1, 6, 0, 0x02, 0, 0x40, 0, 0x0c, 0, 1, 1,
		0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
	})
	expect_bytes(t, f.reqs[1].bytes, {27, 0, 2, 0, 99, 0, 0, 0})
}

@(test)
translate_coordinates_encoding :: proc(t: ^testing.T) {
	st: State
	defer state_destroy(&st)
	conn, f := make_ready(t, &st)
	defer x11.connection_destroy(conn)
	defer fake_destroy(&f)

	x11.translate_coordinates(conn, 0x111, 0x222, -2, 300, proc(conn: ^x11.Connection, child: x11.Window, x, y: i16, err: ^x11.Error, data: rawptr) {})
	flush(t, conn, &f)
	testing.expect_value(t, len(f.reqs), 1)
	if len(f.reqs) == 1 {
		expect_bytes(t, f.reqs[0].bytes, {40, 0, 4, 0, 0x11, 1, 0, 0, 0x22, 2, 0, 0, 0xfe, 0xff, 0x2c, 1})
	}
}
