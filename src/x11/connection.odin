// Asynchronous X11 client connection: buffered non-blocking I/O, sequence
// tracking, reply/error matching and event dispatch.
//
// Nothing here ever waits for the server. The compositor runs the X window
// manager on the same thread as its Wayland server, and Xwayland may itself be
// waiting on us, so a blocking round trip would deadlock. The caller drives it:
//   connection_read + connection_dispatch when the fd is readable,
//   connection_flush when there is output (and again on EPOLLOUT if pending).
// Every request returns its sequence number. Requests with a reply take a
// callback that gets the decoded reply or the X error; errors of requests
// without a reply go to `on_error`.
package x11

import "core:strings"
import "core:sys/linux"

// An X protocol error. `sequence` is the full 64-bit sequence number.
Error :: struct {
	code:         u8,
	sequence:     u64,
	bad_value:    u32,
	minor_opcode: u16,
	major_opcode: u8,
}

State :: enum {
	Connecting, // setup request sent, waiting for the setup reply
	Ready,
	Failed,     // setup refused; `error_message` has the server's reason
}

// Gets the raw reply (nil on error) and calls the typed callback stored in `callback`.
Reply_Decoder :: #type proc(conn: ^Connection, reply: []u8, err: ^Error, callback: rawptr, data: rawptr)

@(private)
Pending :: struct {
	seq:      u64,
	decode:   Reply_Decoder,
	callback: rawptr,
	data:     rawptr,
}

Setup_Callback :: #type proc(conn: ^Connection, ok: bool)
Event_Handler :: #type proc(conn: ^Connection, ev: ^Event)
Error_Handler :: #type proc(conn: ^Connection, err: ^Error)

Connection :: struct {
	fd:             linux.Fd,
	state:          State,
	setup:          Setup,
	in_buf:         [dynamic]u8,
	out_buf:        [dynamic]u8,
	seq:            u64, // sequence number of the last request written
	last_seen:      u64, // newest sequence number received from the server
	last_reply_seq: u64, // last request written that has a reply
	pending:        [dynamic]Pending,
	pending_head:   int,
	id_count:       u32, // resource ids handed out
	atoms:          Atom_Cache,
	composite:      Extension_Info,
	xfixes:         Extension_Info,
	xres:           Extension_Info,
	on_setup:       Setup_Callback,
	on_event:       Event_Handler,
	on_error:       Error_Handler, // errors of requests without a reply callback
	user_data:      rawptr,
	dead:           bool,          // I/O failure, protocol violation or failed setup
	error_message:  string,
}

// The server answers within this many requests at most; see `req_end`.
@(private)
SYNC_INTERVAL :: 65000

// Refuse replies bigger than this instead of buffering them forever.
@(private)
MAX_REPLY_BYTES :: 64 << 20

// Wrap a connected, non-blocking stream socket and queue the setup request.
// Set the handlers, then flush. `on_setup` runs when the setup reply arrives.
connection_create :: proc(fd: linux.Fd, auth_name := "", auth_data: []u8 = nil) -> ^Connection {
	conn := new(Connection)
	conn.fd = fd
	atom_cache_init(&conn.atoms)
	write_setup_request(&conn.out_buf, auth_name, auth_data)
	return conn
}

// Close the fd and free everything. Pending callbacks are dropped, not called.
connection_destroy :: proc(conn: ^Connection) {
	linux.close(conn.fd)
	setup_destroy(&conn.setup)
	atom_cache_destroy(&conn.atoms)
	delete(conn.in_buf)
	delete(conn.out_buf)
	delete(conn.pending)
	if conn.error_message != "" {
		delete(conn.error_message)
	}
	free(conn)
}

@(private)
fail :: proc(conn: ^Connection, message: string) {
	if !conn.dead {
		conn.dead = true
		if conn.error_message == "" {
			conn.error_message = strings.clone(message)
		}
	}
}

// A new resource id (window, GC, ...). 0 once the id range is exhausted.
generate_id :: proc(conn: ^Connection) -> u32 {
	mask := conn.setup.resource_id_mask
	if conn.state != .Ready || mask == 0 {
		return 0
	}
	inc := mask & (~mask + 1) // lowest set bit
	n := u64(conn.id_count) * u64(inc)
	if n > u64(mask) {
		return 0
	}
	conn.id_count += 1
	return conn.setup.resource_id_base | u32(n)
}

// Largest request the server accepts, in bytes. PutImage callers split by this.
max_request_bytes :: proc(conn: ^Connection) -> int {
	return int(conn.setup.max_request_length) * 4
}

// The first screen of the setup reply (the only one Xwayland has).
default_screen :: proc(conn: ^Connection) -> ^Screen {
	if len(conn.setup.screens) == 0 {
		return nil
	}
	return &conn.setup.screens[0]
}

// Extend a 16-bit wire sequence number to 64 bits. The server answers in
// order, so the result is the smallest value >= `last` with these low bits.
sequence_widen :: proc(last: u64, s: u16) -> u64 {
	v := (last & ~u64(0xffff)) | u64(s)
	if v < last {
		v += 0x10000
	}
	return v
}

// ---------------------------------------------------------------------------
// I/O
// ---------------------------------------------------------------------------

// Read everything available. Returns false on EOF or error.
// With `blocking`, waits for at least one read (for simple test clients).
connection_read :: proc(conn: ^Connection, blocking := false) -> bool {
	buf: [8192]u8
	first := true
	for {
		flags: linux.Socket_Msg = {.DONTWAIT}
		if blocking && first {
			flags = {}
		}
		n, err := linux.recv(conn.fd, buf[:], flags)
		if err == .EAGAIN {
			return true
		}
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			fail(conn, "read failed")
			return false
		}
		if n == 0 {
			fail(conn, "connection closed")
			return false
		}
		first = false
		append(&conn.in_buf, ..buf[:n])
	}
}

// Write buffered output. ok=false on a fatal error; pending=true if the socket
// is full and the caller should wait for EPOLLOUT and flush again.
connection_flush :: proc(conn: ^Connection) -> (ok: bool, pending: bool) {
	for len(conn.out_buf) > 0 {
		n, err := linux.send(conn.fd, conn.out_buf[:], {.DONTWAIT, .NOSIGNAL})
		if err == .EAGAIN {
			return true, true
		}
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			fail(conn, "write failed")
			return false, false
		}
		remove_range(&conn.out_buf, 0, n)
	}
	return true, false
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

// Handle every complete message in the input buffer. Returns false once the
// connection is dead. Callbacks may send requests but must not read or
// destroy the connection; set `conn.dead` instead.
connection_dispatch :: proc(conn: ^Connection) -> bool {
	pos := 0
	defer if pos > 0 {
		remove_range(&conn.in_buf, 0, pos)
	}
	for !conn.dead {
		avail := len(conn.in_buf) - pos
		if conn.state == .Connecting {
			if avail < 8 {
				break
			}
			size := 8 + 4 * int(get_u16(conn.in_buf[:], pos + 6))
			if avail < size {
				break
			}
			msg := conn.in_buf[pos:pos + size]
			pos += size
			handle_setup_reply(conn, msg)
			continue
		}
		if conn.state == .Failed || avail < 32 {
			break
		}
		kind := conn.in_buf[pos]
		size := 32
		if kind == 1 || kind & 0x7f == GENERIC_EVENT {
			extra := u64(get_u32(conn.in_buf[:], pos + 4)) * 4
			if extra > MAX_REPLY_BYTES {
				fail(conn, "reply too large")
				break
			}
			size += int(extra)
		}
		if avail < size {
			break
		}
		msg := conn.in_buf[pos:pos + size]
		pos += size

		seq := conn.last_seen
		if kind & 0x7f != KEYMAP_NOTIFY { // the only message without a sequence number
			seq = sequence_widen(conn.last_seen, get_u16(msg, 2))
			conn.last_seen = seq
		}
		switch kind {
		case 0:
			err := Error {
				code         = msg[1],
				sequence     = seq,
				bad_value    = get_u32(msg, 4),
				minor_opcode = get_u16(msg, 8),
				major_opcode = msg[10],
			}
			if p, ok := take_pending(conn, seq); ok {
				p.decode(conn, nil, &err, p.callback, p.data)
			} else if conn.on_error != nil {
				conn.on_error(conn, &err)
			}
		case 1:
			if p, ok := take_pending(conn, seq); ok {
				p.decode(conn, msg, nil, p.callback, p.data)
			}
		case:
			ev := decode_event(msg, conn.xfixes.present ? conn.xfixes.first_event : 0)
			ev.sequence = seq
			if conn.on_event != nil {
				conn.on_event(conn, &ev)
			}
		}
	}
	return !conn.dead
}

@(private)
handle_setup_reply :: proc(conn: ^Connection, msg: []u8) {
	setup, reason, ok := parse_setup(msg)
	if !ok {
		conn.state = .Failed
		fail(conn, reason != "" ? reason : "setup refused")
	} else {
		conn.setup = setup
		conn.state = .Ready
	}
	if conn.on_setup != nil {
		conn.on_setup(conn, ok)
	}
}

// Register the reply callback of request `seq`.
@(private)
expect_reply :: proc(conn: ^Connection, seq: u64, decode: Reply_Decoder, callback: rawptr, data: rawptr) {
	if seq == 0 || callback == nil {
		return // not sent, or nobody listens: the reply is dropped, the error goes to on_error
	}
	append(&conn.pending, Pending{seq = seq, decode = decode, callback = callback, data = data})
}

// Pop the pending entry for `seq`. Older entries got neither a reply nor an
// error (cannot happen with a correct server); tell them so they do not hang.
@(private)
take_pending :: proc(conn: ^Connection, seq: u64) -> (Pending, bool) {
	for conn.pending_head < len(conn.pending) {
		p := conn.pending[conn.pending_head]
		if p.seq > seq {
			break
		}
		conn.pending_head += 1
		if conn.pending_head == len(conn.pending) {
			clear(&conn.pending)
			conn.pending_head = 0
		} else if conn.pending_head >= 256 && conn.pending_head * 2 >= len(conn.pending) {
			remove_range(&conn.pending, 0, conn.pending_head)
			conn.pending_head = 0
		}
		if p.seq == seq {
			return p, true
		}
		lost := Error{code = ERROR_NO_REPLY, sequence = p.seq}
		p.decode(conn, nil, &lost, p.callback, p.data)
	}
	return {}, false
}

// Number of requests still waiting for a reply callback.
pending_replies :: proc(conn: ^Connection) -> int {
	return len(conn.pending) - conn.pending_head
}

// ---------------------------------------------------------------------------
// Little-endian field access. Offsets are trusted: callers check sizes first.
// ---------------------------------------------------------------------------

@(private)
get_u16 :: #force_inline proc "contextless" (b: []u8, off: int) -> u16 {
	return u16(b[off]) | u16(b[off + 1]) << 8
}

@(private)
get_i16 :: #force_inline proc "contextless" (b: []u8, off: int) -> i16 {
	return i16(get_u16(b, off))
}

@(private)
get_u32 :: #force_inline proc "contextless" (b: []u8, off: int) -> u32 {
	return u32(b[off]) | u32(b[off + 1]) << 8 | u32(b[off + 2]) << 16 | u32(b[off + 3]) << 24
}

@(private)
set_u16 :: #force_inline proc "contextless" (b: []u8, off: int, v: u16) {
	b[off] = u8(v)
	b[off + 1] = u8(v >> 8)
}

@(private)
set_u32 :: #force_inline proc "contextless" (b: []u8, off: int, v: u32) {
	b[off] = u8(v)
	b[off + 1] = u8(v >> 8)
	b[off + 2] = u8(v >> 16)
	b[off + 3] = u8(v >> 24)
}

@(private)
put_u8 :: proc(buf: ^[dynamic]u8, v: u8) {
	append(buf, v)
}

@(private)
put_u16 :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v), u8(v >> 8))
}

@(private)
put_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private)
put_pad :: proc(buf: ^[dynamic]u8, n: int) {
	for _ in 0 ..< n {
		append(buf, 0)
	}
}

// Bytes followed by zero padding to a multiple of 4.
@(private)
put_padded :: proc(buf: ^[dynamic]u8, data: []u8) {
	append(buf, ..data)
	put_pad(buf, pad4(len(data)))
}

@(private)
pad4 :: #force_inline proc "contextless" (n: int) -> int {
	return (4 - (n & 3)) & 3
}
