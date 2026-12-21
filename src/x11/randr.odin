// RandR: QueryVersion and GetMonitors (RandR 1.5), enough for a client to list the
// monitors of the X screen (tests check how Xwayland maps autode's outputs). The
// caller gets the major opcode with query_extension(RANDR_NAME); a client must
// negotiate 1.5 with randr_query_version before GetMonitors.
package x11

RANDR_NAME :: "RANDR"

randr_query_version :: proc(conn: ^Connection, opcode: u8, major, minor: u32, cb: Version_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, opcode, 0)
	put_u32(b, major)
	put_u32(b, minor)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_version_u32, rawptr(cb), data)
	return seq
}

Randr_Monitor :: struct {
	name:          Atom,
	primary:       bool,
	x, y:          int,
	width, height: int,
}

// monitors is only valid during the callback.
Get_Monitors_Callback :: #type proc(conn: ^Connection, monitors: []Randr_Monitor, err: ^Error, data: rawptr)

// GetMonitors (minor 42) of the screen of `window`, active monitors only.
randr_get_monitors :: proc(conn: ^Connection, opcode: u8, window: Window, cb: Get_Monitors_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, opcode, 42)
	put_u32(b, window)
	put_u8(b, 1) // get_active
	put_pad(b, 3)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_get_monitors, rawptr(cb), data)
	return seq
}

// Reply: nmonitors at 12, the MONITORINFO list from 32. Each is 24 bytes (name,
// primary, automatic, noutput, x, y, width, height, width_mm, height_mm) followed by
// noutput output ids.
@(private)
decode_get_monitors :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	monitors: [dynamic]Randr_Monitor
	monitors.allocator = context.temp_allocator
	if r != nil && len(r) >= 32 {
		n := int(get_u32(r, 12))
		off := 32
		for _ in 0 ..< n {
			if off + 24 > len(r) {
				break
			}
			append(&monitors, Randr_Monitor{
				name    = get_u32(r, off),
				primary = r[off + 4] != 0,
				x       = int(get_i16(r, off + 8)),
				y       = int(get_i16(r, off + 10)),
				width   = int(get_u16(r, off + 12)),
				height  = int(get_u16(r, off + 14)),
			})
			off += 24 + 4 * int(get_u16(r, off + 6))
		}
	}
	(Get_Monitors_Callback)(cb)(conn, monitors[:], err, data)
}
