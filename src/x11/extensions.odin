// Extensions: QueryExtension, Composite, XFixes and X-Resource requests.
// Extension requests use the major opcode from QueryExtension; init_extensions
// queries all three and negotiates their versions. A request to an extension
// that is not present is not sent and returns 0.
package x11

COMPOSITE_NAME :: "Composite"
XFIXES_NAME    :: "XFIXES"
XRES_NAME      :: "X-Resource"

Extension_Info :: struct {
	present:       bool,
	major_opcode:  u8,
	first_event:   u8,
	first_error:   u8,
	major_version: u32, // from QueryVersion (init_extensions)
	minor_version: u32,
}

Query_Extension_Callback :: #type proc(conn: ^Connection, info: Extension_Info, err: ^Error, data: rawptr)

query_extension :: proc(conn: ^Connection, name: string, cb: Query_Extension_Callback, data: rawptr = nil) -> u64 {
	b := &conn.out_buf
	start := req_begin(conn, OP_QUERY_EXTENSION)
	put_u16(b, u16(len(name)))
	put_u16(b, 0)
	put_padded(b, transmute([]u8)name)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_query_extension, rawptr(cb), data)
	return seq
}

@(private)
decode_query_extension :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	info: Extension_Info
	if r != nil {
		info = Extension_Info{present = r[8] != 0, major_opcode = r[9], first_event = r[10], first_error = r[11]}
	}
	(Query_Extension_Callback)(cb)(conn, info, err, data)
}

Version_Callback :: #type proc(conn: ^Connection, major, minor: u32, err: ^Error, data: rawptr)

@(private)
decode_version_u32 :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	major, minor: u32
	if r != nil {
		major, minor = get_u32(r, 8), get_u32(r, 12)
	}
	(Version_Callback)(cb)(conn, major, minor, err, data)
}

@(private)
decode_version_u16 :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	major, minor: u32
	if r != nil {
		major, minor = u32(get_u16(r, 8)), u32(get_u16(r, 10))
	}
	(Version_Callback)(cb)(conn, major, minor, err, data)
}

// ---------------------------------------------------------------------------
// Composite
// ---------------------------------------------------------------------------

COMPOSITE_REDIRECT_AUTOMATIC :: u8(0)
COMPOSITE_REDIRECT_MANUAL    :: u8(1)

composite_query_version :: proc(conn: ^Connection, major, minor: u32, cb: Version_Callback, data: rawptr = nil) -> u64 {
	if !conn.composite.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.composite.major_opcode, 0)
	put_u32(b, major)
	put_u32(b, minor)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_version_u32, rawptr(cb), data)
	return seq
}

composite_redirect_subwindows :: proc(conn: ^Connection, window: Window, update := COMPOSITE_REDIRECT_MANUAL) -> u64 {
	if !conn.composite.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.composite.major_opcode, 2)
	put_u32(b, window)
	put_u8(b, update)
	put_pad(b, 3)
	return req_end(conn, start, false)
}

// ---------------------------------------------------------------------------
// XFixes
// ---------------------------------------------------------------------------

XFIXES_SET_SELECTION_OWNER_MASK      :: u32(1 << 0)
XFIXES_SELECTION_WINDOW_DESTROY_MASK :: u32(1 << 1)
XFIXES_SELECTION_CLIENT_CLOSE_MASK   :: u32(1 << 2)

// XFixes SelectionNotify subtypes.
XFIXES_SET_SELECTION_OWNER      :: u8(0)
XFIXES_SELECTION_WINDOW_DESTROY :: u8(1)
XFIXES_SELECTION_CLIENT_CLOSE   :: u8(2)

// The server ignores other XFixes requests until this is sent.
xfixes_query_version :: proc(conn: ^Connection, major, minor: u32, cb: Version_Callback, data: rawptr = nil) -> u64 {
	if !conn.xfixes.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.xfixes.major_opcode, 0)
	put_u32(b, major)
	put_u32(b, minor)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_version_u32, rawptr(cb), data)
	return seq
}

xfixes_select_selection_input :: proc(conn: ^Connection, window: Window, selection: Atom, event_mask: u32) -> u64 {
	if !conn.xfixes.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.xfixes.major_opcode, 2)
	put_u32(b, window)
	put_u32(b, selection)
	put_u32(b, event_mask)
	return req_end(conn, start, false)
}

// ---------------------------------------------------------------------------
// X-Resource
// ---------------------------------------------------------------------------

XRES_CLIENT_XID_MASK       :: u32(1 << 0)
XRES_LOCAL_CLIENT_PID_MASK :: u32(1 << 1)

xres_query_version :: proc(conn: ^Connection, major, minor: u8, cb: Version_Callback, data: rawptr = nil) -> u64 {
	if !conn.xres.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.xres.major_opcode, 0)
	put_u8(b, major)
	put_u8(b, minor)
	put_u16(b, 0)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_version_u16, rawptr(cb), data)
	return seq
}

// pid is -1 if the server does not know it (remote client).
Client_Pid_Callback :: #type proc(conn: ^Connection, pid: i32, err: ^Error, data: rawptr)

// The pid of the client that owns `resource` (a window id), XRes >= 1.2.
xres_query_client_pid :: proc(conn: ^Connection, resource: u32, cb: Client_Pid_Callback, data: rawptr = nil) -> u64 {
	if !conn.xres.present {
		return 0
	}
	b := &conn.out_buf
	start := req_begin(conn, conn.xres.major_opcode, 4) // QueryClientIds
	put_u32(b, 1)
	put_u32(b, resource)
	put_u32(b, XRES_LOCAL_CLIENT_PID_MASK)
	seq := req_end(conn, start, true)
	expect_reply(conn, seq, decode_client_pid, rawptr(cb), data)
	return seq
}

@(private)
decode_client_pid :: proc(conn: ^Connection, r: []u8, err: ^Error, cb: rawptr, data: rawptr) {
	pid := i32(-1)
	if r != nil {
		n := int(get_u32(r, 8))
		pos := 32
		for _ in 0 ..< n {
			if pos + 12 > len(r) {
				break
			}
			mask := get_u32(r, pos + 4)
			size := int(get_u32(r, pos + 8))
			if pos + 12 + size > len(r) {
				break
			}
			if mask == XRES_LOCAL_CLIENT_PID_MASK && size == 4 {
				pid = i32(get_u32(r, pos + 12))
			}
			pos += 12 + size
		}
	}
	(Client_Pid_Callback)(cb)(conn, pid, err, data)
}

// ---------------------------------------------------------------------------
// init_extensions
// ---------------------------------------------------------------------------

// Versions we ask for. The server answers with what it supports.
COMPOSITE_VERSION :: [2]u32{0, 4}
XFIXES_VERSION    :: [2]u32{5, 0}
XRES_VERSION      :: [2]u8{1, 2}

Extensions_Callback :: #type proc(conn: ^Connection, data: rawptr)

@(private)
Ext_Init :: struct {
	remaining: int,
	cb:        Extensions_Callback,
	data:      rawptr,
}

// Query Composite, XFixes and X-Resource, fill conn.composite / conn.xfixes /
// conn.xres (with versions), then call `cb`. Missing extensions stay
// `present = false`; check them in the callback.
init_extensions :: proc(conn: ^Connection, cb: Extensions_Callback, data: rawptr = nil) {
	st := new(Ext_Init)
	st^ = Ext_Init{remaining = 3, cb = cb, data = data}
	query_extension(conn, COMPOSITE_NAME, proc(conn: ^Connection, info: Extension_Info, err: ^Error, data: rawptr) {
		st := (^Ext_Init)(data)
		conn.composite = info
		if info.present {
			st.remaining += 1
			v := COMPOSITE_VERSION
			composite_query_version(conn, v[0], v[1], proc(conn: ^Connection, major, minor: u32, err: ^Error, data: rawptr) {
				conn.composite.major_version, conn.composite.minor_version = major, minor
				ext_init_step(conn, (^Ext_Init)(data))
			}, st)
		}
		ext_init_step(conn, st)
	}, st)
	query_extension(conn, XFIXES_NAME, proc(conn: ^Connection, info: Extension_Info, err: ^Error, data: rawptr) {
		st := (^Ext_Init)(data)
		conn.xfixes = info
		if info.present {
			st.remaining += 1
			v := XFIXES_VERSION
			xfixes_query_version(conn, v[0], v[1], proc(conn: ^Connection, major, minor: u32, err: ^Error, data: rawptr) {
				conn.xfixes.major_version, conn.xfixes.minor_version = major, minor
				ext_init_step(conn, (^Ext_Init)(data))
			}, st)
		}
		ext_init_step(conn, st)
	}, st)
	query_extension(conn, XRES_NAME, proc(conn: ^Connection, info: Extension_Info, err: ^Error, data: rawptr) {
		st := (^Ext_Init)(data)
		conn.xres = info
		if info.present {
			st.remaining += 1
			v := XRES_VERSION
			xres_query_version(conn, v[0], v[1], proc(conn: ^Connection, major, minor: u32, err: ^Error, data: rawptr) {
				conn.xres.major_version, conn.xres.minor_version = major, minor
				ext_init_step(conn, (^Ext_Init)(data))
			}, st)
		}
		ext_init_step(conn, st)
	}, st)
}

@(private)
ext_init_step :: proc(conn: ^Connection, st: ^Ext_Init) {
	st.remaining -= 1
	if st.remaining == 0 {
		cb, data := st.cb, st.data
		free(st)
		if cb != nil {
			cb(conn, data)
		}
	}
}
