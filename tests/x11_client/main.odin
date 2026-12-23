// Minimal X11 client for Auto DE's Xwayland tests. The X counterpart of
// tests/test_client: one window with a deterministic test pattern, and every
// input and window event printed to stdout, one per line, flushed at once.
//
//   x11_client [--display :N] [--title TEXT] [--class INSTANCE,CLASS] [--size WxH]
//              [--pos X,Y] [--min-size WxH] [--max-size WxH] [--take-focus] [--no-decorations] [--motion]
//              [--drag-move] [--resize-before-map] [--override-redirect X,Y [--popup-menu]]
//              [--checker] [--set-clipboard TEXT | --set-clipboard-file PATH | --get-clipboard]
//              [--primary] [--drag TEXT [--short-types]] [--drop accept|reject|silent [--drop-proxy valid|stale]]
//              [--randr]
//   --pos:               requested position (WM_NORMAL_HINTS); the WM may ignore it
//   --take-focus:        add WM_TAKE_FOCUS to WM_PROTOCOLS (ICCCM "locally active")
//   --no-decorations:    _MOTIF_WM_HINTS without decorations
//   --gtk-extents L,R,T,B: _GTK_FRAME_EXTENTS (the shadow margin of GTK) with that margin
//                        inside --size, and no decorations. A right press sets it to 0; a
//                        middle press sets it again and asks for 20x10 more content at the
//                        same time
//   --fullscreen:        _NET_WM_STATE_FULLSCREEN in _NET_WM_STATE before mapping (EWMH)
//   --motion:            also print pointer motion
//   --drag-move:         a left button press asks the WM to move the window
//                        (_NET_WM_MOVERESIZE, like a client-side title bar), and a release
//                        cancels the move (_NET_WM_MOVERESIZE_CANCEL), like GTK
//   --override-redirect: after the main window maps, open a 120x80 override-redirect
//                        popup at root position X,Y (events printed with a "popup_" prefix)
//   --randr:             print the RandR monitors of the screen (GetMonitors, RandR 1.5),
//                        one "monitor NAME X Y W H" line each (in X units)
//   --checker:           a 16x16 checkerboard of 1-pixel squares in the red quadrant, so
//                        a screenshot shows whether the window was copied 1:1
//   --resize-before-map: create the window at 1x1 and resize it right before mapping
//                        (the order GTK dialogs use)
//   --popup-menu:        make that popup a menu: _NET_WM_WINDOW_TYPE_POPUP_MENU, a pointer
//                        grab while it is open, and a press outside it prints
//                        "popup_dismissed" and closes it
//   --set-clipboard:     own CLIPBOARD with TEXT (TARGETS, UTF8_STRING, STRING, TEXT; INCR
//                        when TEXT does not fit in one request)
//   --set-clipboard-file: the same with the contents of PATH (argv caps one argument at
//                        128 KiB; INCR needs more than 256 KiB)
//   --get-clipboard:     convert CLIPBOARD to UTF8_STRING once and print
//                        "clipboard: <text>" (newline as \n, backslash as \\), or
//                        "clipboard: <none>" without an owner
//   --primary:           the clipboard options use PRIMARY instead of CLIPBOARD
//   --drag TEXT:         a left press starts an XDND drag of TEXT (move while Shift is held,
//                        else copy) to the XdndAware window under the pointer, found with
//                        TranslateCoordinates. Prints "xdrag_start", "xdrag_enter",
//                        "xdrag_status ACCEPTED ACTION", "xdrag_leave", "xdrag_drop" and
//                        "xdrag_finished ACCEPTED ACTION". Escape cancels it. It offers four
//                        types (XdndTypeList); --short-types: three (in the message)
//   --drop MODE:         XdndAware. accept takes the offered action, reject refuses, silent
//                        never answers a position. Prints "xdrop_enter TYPE,...",
//                        "xdrop_position X Y ACTION", "xdrop_leave", then on a drop
//                        "xdrop_data TYPE TEXT" (text/uri-list if offered, else UTF8_STRING)
//   --drop-proxy KIND:   XdndProxy on the window. valid: only the proxy window is XdndAware,
//                        and it names itself as its proxy. stale: it does not, so sources
//                        must ignore it and use the window (XdndAware) itself
//
// The first line is "screen W H", the size of the X root window. The second is
// "xft_dpi N" (the Xft.dpi line of RESOURCE_MANAGER on the root) or "xft_dpi none".
// Key lines print the evdev code first (X keycode - 8), so tests can share
// patterns such as 'key 30 pressed' with test_client. Each press is followed by
// "keysym N 0xK": the first keysym of that key, read with GetKeyboardMapping.
package x11_client

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import x11 "autode:x11"

Atom_Id :: enum {
	WM_PROTOCOLS,
	WM_DELETE_WINDOW,
	WM_TAKE_FOCUS,
	_NET_WM_NAME,
	_NET_WM_PID,
	_MOTIF_WM_HINTS,
	_NET_WM_MOVERESIZE,
	_GTK_FRAME_EXTENTS,
	UTF8_STRING,
	CLIPBOARD,
	TARGETS,
	TIMESTAMP,
	TEXT,
	INCR,
	_NET_WM_WINDOW_TYPE,
	_NET_WM_WINDOW_TYPE_POPUP_MENU,
	_NET_WM_STATE,
	_NET_WM_STATE_FULLSCREEN,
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
	TEXT_URI_LIST,     // "text/uri-list"
	TEXT_PLAIN_UTF8,   // "text/plain;charset=utf-8"
	_AUTODE_CLIP,      // where --get-clipboard receives the selection
	_AUTODE_TIMESTAMP, // zero-length append to get a server timestamp
}

Clip_State :: enum {
	Idle,
	Converting, // ConvertSelection sent, waiting for SelectionNotify
	Reading,    // GetProperty of the first reply sent
	Incr,       // INCR transfer: one GetProperty per new chunk
	Done,
}

// One outgoing INCR transfer (--set-clipboard), keyed by requestor window and property.
Incr_Transfer :: struct {
	requestor: x11.Window,
	property:  x11.Atom,
	type:      x11.Atom,
	data:      []u8, // view into app.clip_utf8 or app.clip_latin1
	offset:    int,
}

App :: struct {
	randr:          bool, // --randr
	conn:           ^x11.Connection,
	screen:         ^x11.Screen,
	atoms:          [Atom_Id]x11.Atom,
	depth:          u8,
	shift:          [3]u32, // red, green, blue bit positions in a pixel
	win:            x11.Window,
	gc:             x11.Gcontext,
	width:          int,
	height:         int,
	pos_x:          int,
	pos_y:          int,
	has_pos:        bool,
	min_w:          int,
	min_h:          int,
	max_w:          int,
	max_h:          int,
	title:          string,
	instance:       string,
	class:          string,
	take_focus:     bool,
	no_decorations: bool,
	extents:        [4]u32, // --gtk-extents
	has_extents:    bool,
	fullscreen:     bool, // --fullscreen
	motion:         bool,
	drag_move:      bool,
	checker:        bool,
	mapped_once:    bool,
	// --override-redirect
	popup_wanted:   bool,
	popup_menu:     bool, // --popup-menu: the popup's _NET_WM_WINDOW_TYPE is POPUP_MENU
	resize_before_map: bool, // --resize-before-map: create at 1x1, resize just before mapping
	popup_x:        int,
	popup_y:        int,
	popup:          x11.Window,
	// Clipboard
	set_clipboard:  bool,
	get_clipboard:  bool,
	primary:        bool, // --primary
	clip_utf8:      []u8,
	clip_latin1:    []u8,
	owner_time:     x11.Timestamp,
	owning:         bool,
	transfers:      [dynamic]Incr_Transfer,
	clip_state:     Clip_State,
	clip_type:      x11.Atom,
	clip_buf:       [dynamic]u8,
	timestamp_done: bool,
	// Drag-and-drop
	has_drag:       bool,   // --drag (the text is clip_utf8)
	short_types:    bool,
	drop_mode:      string, // --drop
	drop_proxy:     string, // --drop-proxy
	xdrag:          Xdrag,
	drop_source:    x11.Window,
	drop_types:     [dynamic]x11.Atom,
	drop_action:    x11.Atom,
}

// --drag: we are the XDND source.
Xdrag :: struct {
	active:       bool,
	released:     bool,
	x, y:         i16, // root position
	action:       x11.Atom,
	time:         x11.Timestamp,
	moved:        bool, // x, y or action changed since the last search
	searching:    bool, // TranslateCoordinates or GetProperty on the way
	found:        x11.Window, // the window being looked at
	target:       x11.Window, // 0 = none
	waiting:      bool, // Position sent, no Status yet
	accepted:     bool,
}

app: App

POPUP_W :: 120
POPUP_H :: 80

emit :: proc(format: string, args: ..any) {
	fmt.printfln(format, ..args)
	os.flush(os.stdout)
}

die :: proc(format: string, args: ..any) -> ! {
	fmt.eprintf("x11_client: ")
	fmt.eprintfln(format, ..args)
	os.exit(1)
}

atom :: #force_inline proc(id: Atom_Id) -> x11.Atom {
	return app.atoms[id]
}

atom_label :: proc(a: x11.Atom) -> string {
	if name, ok := x11.atom_name(app.conn, a); ok {
		return name
	}
	return fmt.tprintf("%d", a)
}

// "popup_" for events of the override-redirect popup, "" for the main window.
prefix :: proc(w: x11.Window) -> string {
	return w == app.popup && w != 0 ? "popup_" : ""
}

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

on_setup :: proc(conn: ^x11.Connection, ok: bool) {
	if !ok {
		die("connection refused: %s", conn.error_message)
	}
	app.screen = x11.default_screen(conn)
	if app.screen == nil {
		die("no screen")
	}
	// The root size: logical at any output scale, unless X native mode (HiDPI 10.6).
	emit("screen %d %d", app.screen.width, app.screen.height)
	app.depth = app.screen.root_depth
	bpp: u8
	for f in conn.setup.formats {
		if f.depth == app.depth {
			bpp = f.bits_per_pixel
		}
	}
	if bpp != 32 || conn.setup.image_byte_order != 0 {
		die("unsupported pixel format (depth %d, %d bpp)", app.depth, bpp)
	}
	found := false
	for d in app.screen.depths {
		for v in d.visuals {
			if v.id == app.screen.root_visual {
				app.shift = {
					u32(intrinsics.count_trailing_zeros(v.red_mask)),
					u32(intrinsics.count_trailing_zeros(v.green_mask)),
					u32(intrinsics.count_trailing_zeros(v.blue_mask)),
				}
				found = true
			}
		}
	}
	if !found {
		die("root visual not found")
	}
	x11.get_property(conn, app.screen.root, x11.ATOM_RESOURCE_MANAGER, on_resources)
	if app.randr {
		print_monitors(conn)
	}
	names: [len(Atom_Id)]string
	for id in Atom_Id {
		names[int(id)] = fmt.tprintf("%v", id)
	}
	names[int(Atom_Id.TEXT_URI_LIST)] = "text/uri-list"
	names[int(Atom_Id.TEXT_PLAIN_UTF8)] = "text/plain;charset=utf-8"
	x11.intern_atoms(conn, names[:], on_atoms)
}

// --randr: one "monitor NAME X Y W H" line per RandR monitor, in order. The names
// come from GetAtomName, whose replies arrive in the order they were asked for.
print_monitors :: proc(conn: ^x11.Connection) {
	x11.query_extension(conn, x11.RANDR_NAME, proc(conn: ^x11.Connection, info: x11.Extension_Info, err: ^x11.Error, data: rawptr) {
		if !info.present {
			emit("monitor none")
			return
		}
		x11.randr_query_version(conn, info.major_opcode, 1, 5, proc(conn: ^x11.Connection, major, minor: u32, err: ^x11.Error, data: rawptr) {
			opcode := u8(uintptr(data))
			x11.randr_get_monitors(conn, opcode, app.screen.root, proc(conn: ^x11.Connection, monitors: []x11.Randr_Monitor, err: ^x11.Error, data: rawptr) {
				for m in monitors {
					box := new(x11.Randr_Monitor)
					box^ = m
					x11.get_atom_name(conn, m.name, proc(conn: ^x11.Connection, name: string, err: ^x11.Error, data: rawptr) {
						m := (^x11.Randr_Monitor)(data)
						emit("monitor %s %d %d %d %d", name, m.x, m.y, m.width, m.height)
						free(m)
					}, box)
				}
			})
		}, rawptr(uintptr(info.major_opcode)))
	})
}

// Print the Xft.dpi resource (set by autode in X native mode).
on_resources :: proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
	if err == nil && p.format == 8 {
		rest := string(p.value)
		for line in strings.split_lines_iterator(&rest) {
			key, _, value := strings.partition(line, ":")
			if strings.trim_space(key) == "Xft.dpi" {
				emit("xft_dpi %s", strings.trim_space(value))
				return
			}
		}
	}
	emit("xft_dpi none")
}

on_atoms :: proc(conn: ^x11.Connection, atoms: []x11.Atom, err: ^x11.Error, data: rawptr) {
	if err != nil {
		die("intern atoms failed (error %d)", err.code)
	}
	for id in Atom_Id {
		app.atoms[id] = atoms[int(id)]
	}
	create_main_window()
}

create_main_window :: proc() {
	conn := app.conn
	root := app.screen.root
	mask := x11.EVENT_MASK_KEY_PRESS | x11.EVENT_MASK_KEY_RELEASE |
		x11.EVENT_MASK_BUTTON_PRESS | x11.EVENT_MASK_BUTTON_RELEASE |
		x11.EVENT_MASK_ENTER_WINDOW | x11.EVENT_MASK_LEAVE_WINDOW |
		x11.EVENT_MASK_EXPOSURE | x11.EVENT_MASK_STRUCTURE_NOTIFY |
		x11.EVENT_MASK_FOCUS_CHANGE | x11.EVENT_MASK_PROPERTY_CHANGE
	if app.motion || app.has_drag {
		mask |= x11.EVENT_MASK_POINTER_MOTION
	}
	app.win = x11.generate_id(conn)
	initial_w, initial_h := app.width, app.height
	if app.resize_before_map {
		initial_w, initial_h = 1, 1
	}
	x11.create_window(conn, app.win, root, i16(app.pos_x), i16(app.pos_y), u16(initial_w), u16(initial_h),
		values = x11.value_list({x11.CW_BACK_PIXEL, app.screen.black_pixel}, {x11.CW_EVENT_MASK, mask}))

	utf8 := atom(.UTF8_STRING)
	x11.change_property_string(conn, x11.PROP_MODE_REPLACE, app.win, x11.ATOM_WM_NAME, x11.ATOM_STRING, latin1(app.title))
	x11.change_property_string(conn, x11.PROP_MODE_REPLACE, app.win, atom(._NET_WM_NAME), utf8, app.title)
	class := fmt.tprintf("%s\x00%s\x00", app.instance, app.class)
	x11.change_property_string(conn, x11.PROP_MODE_REPLACE, app.win, x11.ATOM_WM_CLASS, x11.ATOM_STRING, class)
	uts: linux.UTS_Name
	if linux.uname(&uts) == .NONE {
		host := string(cstring(&uts.nodename[0]))
		x11.change_property_string(conn, x11.PROP_MODE_REPLACE, app.win, x11.ATOM_WM_CLIENT_MACHINE, x11.ATOM_STRING, host)
	}
	pid := [1]u32{u32(linux.getpid())}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, atom(._NET_WM_PID), x11.ATOM_CARDINAL, pid[:])
	protocols := make([dynamic]u32, context.temp_allocator)
	append(&protocols, atom(.WM_DELETE_WINDOW))
	if app.take_focus {
		append(&protocols, atom(.WM_TAKE_FOCUS))
	}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, atom(.WM_PROTOCOLS), x11.ATOM_ATOM, protocols[:])

	// WM_HINTS: input = True, initial state Normal.
	hints := [9]u32{x11.WM_HINT_INPUT | x11.WM_HINT_STATE, 1, x11.WM_STATE_NORMAL, 0, 0, 0, 0, 0, 0}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, x11.ATOM_WM_HINTS, x11.ATOM_WM_HINTS, hints[:])

	// WM_NORMAL_HINTS (18 words): program size, plus position and min size if asked.
	size_hints: [18]u32
	size_hints[0] = x11.SIZE_HINT_P_SIZE
	size_hints[3], size_hints[4] = u32(app.width), u32(app.height)
	if app.has_pos {
		size_hints[0] |= x11.SIZE_HINT_US_POSITION | x11.SIZE_HINT_P_POSITION
		size_hints[1], size_hints[2] = u32(i32(app.pos_x)), u32(i32(app.pos_y))
	}
	if app.min_w > 0 || app.min_h > 0 {
		size_hints[0] |= x11.SIZE_HINT_P_MIN_SIZE
		size_hints[5], size_hints[6] = u32(app.min_w), u32(app.min_h)
	}
	if app.max_w > 0 || app.max_h > 0 {
		size_hints[0] |= x11.SIZE_HINT_P_MAX_SIZE
		size_hints[7], size_hints[8] = u32(app.max_w), u32(app.max_h)
	}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, x11.ATOM_WM_NORMAL_HINTS, x11.ATOM_WM_SIZE_HINTS, size_hints[:])

	if app.fullscreen {
		fs := [1]u32{u32(atom(._NET_WM_STATE_FULLSCREEN))}
		x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, atom(._NET_WM_STATE), x11.ATOM_ATOM, fs[:])
	}
	if app.has_extents {
		set_extents(app.extents)
	}
	if app.drop_mode != "" {
		version := [1]u32{5}
		aware := app.win
		if app.drop_proxy != "" {
			proxy := x11.generate_id(conn)
			x11.create_window(conn, proxy, app.win, 0, 0, 1, 1, class = x11.WINDOW_CLASS_INPUT_ONLY)
			id := [1]u32{u32(proxy)}
			if app.drop_proxy == "valid" {
				aware = proxy
				x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, proxy, atom(.XdndProxy), x11.ATOM_WINDOW, id[:])
			}
			x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, atom(.XdndProxy), x11.ATOM_WINDOW, id[:])
		}
		x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, aware, atom(.XdndAware), x11.ATOM_ATOM, version[:])
	}
	if app.no_decorations {
		motif := [5]u32{x11.MOTIF_HINT_DECORATIONS, 0, 0, 0, 0}
		x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, app.win, atom(._MOTIF_WM_HINTS), atom(._MOTIF_WM_HINTS), motif[:])
	}

	app.gc = x11.generate_id(conn)
	x11.create_gc(conn, app.gc, app.win, x11.value_list({x11.GC_GRAPHICS_EXPOSURES, 0}))

	if app.set_clipboard || app.get_clipboard {
		// The PropertyNotify of this empty append carries a server timestamp
		// for SetSelectionOwner / ConvertSelection (ICCCM 2.1: no CurrentTime).
		x11.change_property(conn, x11.PROP_MODE_APPEND, app.win, atom(._AUTODE_TIMESTAMP), x11.ATOM_STRING, 8, nil)
	}
	if app.resize_before_map {
		// Like GTK dialogs (zenity): created tiny, resized right before the map.
		x11.configure_window_geometry(conn, app.win, i32(app.pos_x), i32(app.pos_y), u32(app.width), u32(app.height))
	}
	x11.map_window(conn, app.win)
}

create_popup :: proc() {
	conn := app.conn
	mask := x11.EVENT_MASK_BUTTON_PRESS | x11.EVENT_MASK_BUTTON_RELEASE |
		x11.EVENT_MASK_ENTER_WINDOW | x11.EVENT_MASK_LEAVE_WINDOW |
		x11.EVENT_MASK_EXPOSURE | x11.EVENT_MASK_STRUCTURE_NOTIFY
	app.popup = x11.generate_id(conn)
	x11.create_window(conn, app.popup, app.screen.root, i16(app.popup_x), i16(app.popup_y), POPUP_W, POPUP_H,
		values = x11.value_list(
			{x11.CW_BACK_PIXEL, app.screen.black_pixel},
			{x11.CW_OVERRIDE_REDIRECT, 1},
			{x11.CW_EVENT_MASK, mask},
		))
	if app.popup_menu {
		menu := []u32{u32(atom(._NET_WM_WINDOW_TYPE_POPUP_MENU))}
		x11.change_property(conn, x11.PROP_MODE_REPLACE, app.popup, atom(._NET_WM_WINDOW_TYPE), x11.ATOM_ATOM, 32, mem.slice_to_bytes(menu))
	}
	x11.map_window(conn, app.popup)
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

pixel :: proc(rgb: u32) -> u32 {
	r, g, b := (rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff
	return r << app.shift[0] | g << app.shift[1] | b << app.shift[2]
}

// Main window: test_client's pattern (red, green, blue and white quadrants in a
// 4px black border) crossed by a black "X" from corner to corner, so X windows
// are easy to tell apart from Wayland ones in a screenshot.
main_color :: proc(x, y, w, h: int) -> u32 {
	if x < 4 || y < 4 || x >= w - 4 || y >= h - 4 {
		return 0x000000
	}
	if app.checker && x >= w / 4 && x < w / 4 + 16 && y >= 8 && y < 24 {
		return (x + y) % 2 == 0 ? 0x000000 : 0xffffff
	}
	t := x * h / w
	if abs(y - t) <= 1 || abs(y - (h - 1 - t)) <= 1 {
		return 0x000000
	}
	switch {
	case x < w / 2 && y < h / 2: return 0xff0000
	case x >= w / 2 && y < h / 2: return 0x00ff00
	case x < w / 2: return 0x0000ff
	}
	return 0xffffff
}

// Popup: a yellow "menu" with three items split by black lines, in a 2px black border.
popup_color :: proc(x, y, w, h: int) -> u32 {
	if x < 2 || y < 2 || x >= w - 2 || y >= h - 2 {
		return 0x000000
	}
	if y == h / 3 || y == 2 * h / 3 {
		return 0x000000
	}
	return 0xffff00
}

// PutImage in horizontal bands that each fit in one request.
set_extents :: proc(e: [4]u32) {
	e := e
	x11.change_property_u32s(app.conn, x11.PROP_MODE_REPLACE, app.win, atom(._GTK_FRAME_EXTENTS), x11.ATOM_CARDINAL, e[:])
}

draw :: proc(win: x11.Window, w, h: int) {
	if w <= 0 || h <= 0 {
		return
	}
	conn := app.conn
	stride := w * 4
	rows := max((x11.max_request_bytes(conn) - x11.PUT_IMAGE_HEADER) / stride, 1)
	buf := make([]u8, stride * min(rows, h), context.temp_allocator)
	is_popup := win == app.popup
	for y0 := 0; y0 < h; y0 += rows {
		n := min(rows, h - y0)
		for y in 0 ..< n {
			for x in 0 ..< w {
				rgb := is_popup ? popup_color(x, y0 + y, w, h) : main_color(x, y0 + y, w, h)
				p := pixel(rgb)
				i := y * stride + x * 4
				buf[i], buf[i + 1], buf[i + 2], buf[i + 3] = u8(p), u8(p >> 8), u8(p >> 16), u8(p >> 24)
			}
		}
		if x11.put_image(conn, win, app.gc, u16(w), u16(n), 0, i16(y0), app.depth, buf[:stride * n]) == 0 {
			emit("error put_image")
			return
		}
	}
	emit("%sdrawn %d %d", prefix(win), w, h)
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

on_error :: proc(conn: ^x11.Connection, err: ^x11.Error) {
	emit("error x11 code %d major %d minor %d value %d", err.code, err.major_opcode, err.minor_opcode, err.bad_value)
}

on_keyboard_mapping :: proc(conn: ^x11.Connection, per: int, syms: []u32, err: ^x11.Error, data: rawptr) {
	if err == nil && len(syms) > 0 {
		emit("keysym %d 0x%x", int(uintptr(data)) - 8, syms[0])
	}
}

on_event :: proc(conn: ^x11.Connection, ev: ^x11.Event) {
	#partial switch e in ev.data {
	case x11.Key_Press_Event:
		emit("key %d pressed keycode %d state %d", int(e.detail) - 8, e.detail, e.state)
		// The keymap may have changed for this key (non-ASCII type_text).
		if app.xdrag.active && int(e.detail) - 8 == 1 {
			xdrag_leave()
			app.xdrag = {}
		}
		x11.get_keyboard_mapping(conn, e.detail, 1, on_keyboard_mapping, rawptr(uintptr(e.detail)))
	case x11.Key_Release_Event:
		emit("key %d released keycode %d state %d", int(e.detail) - 8, e.detail, e.state)
	case x11.Button_Press_Event:
		if app.popup_menu && e.event == app.popup && app.popup != 0 &&
		   (e.event_x < 0 || e.event_y < 0 || int(e.event_x) >= POPUP_W || int(e.event_y) >= POPUP_H) {
			// Outside the menu while it holds the grab: close it, like a real menu.
			emit("popup_dismissed %d %d", e.root_x, e.root_y)
			x11.ungrab_pointer(app.conn)
			x11.unmap_window(app.conn, app.popup)
			break
		}
		emit("%sbutton %d pressed %d %d", prefix(e.event), e.detail, e.event_x, e.event_y)
		if app.has_extents && e.detail == 3 {
			set_extents({})
		}
		if app.has_extents && e.detail == 2 {
			// In this order GTK does it too: the size already includes the new margin.
			set_extents(app.extents)
			w := u32(app.width) + app.extents[0] + app.extents[1] + 20
			h := u32(app.height) + app.extents[2] + app.extents[3] + 10
			x11.configure_window(app.conn, app.win, x11.value_list({x11.CONFIG_WIDTH, w}, {x11.CONFIG_HEIGHT, h}))
		}
		if app.has_drag && e.detail == 1 && !app.xdrag.active {
			x11.set_selection_owner(app.conn, app.win, atom(.XdndSelection), e.time)
			app.xdrag = {active = true}
			emit("xdrag_start")
			xdrag_moved(e.root_x, e.root_y, u32(e.state), e.time)
		}
		if app.drag_move && e.detail == 1 && e.event == app.win {
			MOVERESIZE_MOVE :: 8
			msg := x11.client_message_from_u32(app.win, atom(._NET_WM_MOVERESIZE),
				{u32(i32(e.root_x)), u32(i32(e.root_y)), MOVERESIZE_MOVE, 1, 1})
			x11.send_event(app.conn, false, app.screen.root,
				x11.EVENT_MASK_SUBSTRUCTURE_REDIRECT | x11.EVENT_MASK_SUBSTRUCTURE_NOTIFY, msg)
			emit("moveresize %d %d", e.root_x, e.root_y)
		}
	case x11.Button_Release_Event:
		emit("%sbutton %d released %d %d", prefix(e.event), e.detail, e.event_x, e.event_y)
		if app.xdrag.active && e.detail == 1 {
			app.xdrag.released = true
			xdrag_moved(e.root_x, e.root_y, u32(e.state), e.time)
		}
		if app.drag_move && e.detail == 1 && e.event == app.win {
			// Like GTK: a release cancels the move. Xwayland reports one as soon as the
			// WM takes the pointer, while the button is still down.
			MOVERESIZE_CANCEL :: 11
			msg := x11.client_message_from_u32(app.win, atom(._NET_WM_MOVERESIZE),
				{u32(i32(e.root_x)), u32(i32(e.root_y)), MOVERESIZE_CANCEL, 1, 1})
			x11.send_event(app.conn, false, app.screen.root,
				x11.EVENT_MASK_SUBSTRUCTURE_REDIRECT | x11.EVENT_MASK_SUBSTRUCTURE_NOTIFY, msg)
			emit("moveresize_cancel")
		}
	case x11.Motion_Notify_Event:
		if app.motion {
			emit("%smotion %d %d", prefix(e.event), e.event_x, e.event_y)
		}
		if app.xdrag.active && !app.xdrag.released {
			xdrag_moved(e.root_x, e.root_y, u32(e.state), e.time)
		}
	case x11.Enter_Notify_Event:
		emit("%spointer_enter %d %d", prefix(e.event), e.event_x, e.event_y)
	case x11.Leave_Notify_Event:
		emit("%spointer_leave", prefix(e.event))
	case x11.Focus_In_Event:
		emit("keyboard_enter detail %d mode %d", e.detail, e.mode)
	case x11.Focus_Out_Event:
		emit("keyboard_leave detail %d mode %d", e.detail, e.mode)
	case x11.Expose_Event:
		if e.count == 0 {
			if e.window == app.win {
				draw(app.win, app.width, app.height)
			} else if e.window == app.popup && app.popup != 0 {
				draw(app.popup, POPUP_W, POPUP_H)
			}
		}
	case x11.Configure_Notify_Event:
		if e.window != app.win && e.window != app.popup {
			break
		}
		emit("%sconfigure %d %d %d %d%s", prefix(e.window), e.width, e.height, e.x, e.y, ev.sent ? " synthetic" : "")
		if e.window == app.win && (int(e.width) != app.width || int(e.height) != app.height) {
			app.width, app.height = int(e.width), int(e.height)
			draw(app.win, app.width, app.height)
		}
	case x11.Map_Notify_Event:
		emit("%smap", prefix(e.window))
		if app.popup_menu && e.window == app.popup && app.popup != 0 {
			// Menus grab the pointer while open (owner_events: clicks in our own
			// windows arrive normally, all others come to the menu).
			mask := u16(x11.EVENT_MASK_BUTTON_PRESS | x11.EVENT_MASK_BUTTON_RELEASE)
			x11.grab_pointer(app.conn, app.popup, true, mask, proc(conn: ^x11.Connection, status: u8, err: ^x11.Error, data: rawptr) {
				emit("popup_grab %d", err != nil ? -1 : int(status))
			})
		}
		if e.window == app.win && !app.mapped_once {
			app.mapped_once = true
			emit("ready")
			if app.popup_wanted {
				create_popup()
			}
		}
	case x11.Unmap_Notify_Event:
		emit("%sunmap", prefix(e.window))
	case x11.Reparent_Notify_Event:
		emit("reparent %d %d", e.x, e.y)
	case x11.Client_Message_Event:
		handle_client_message(e)
	case x11.Property_Notify_Event:
		handle_property_notify(e)
	case x11.Selection_Request_Event:
		handle_selection_request(e)
	case x11.Selection_Clear_Event:
		if e.selection == clip_atom() {
			app.owning = false
			emit("clipboard_lost")
		}
	case x11.Selection_Notify_Event:
		handle_selection_notify(e)
	}
}

handle_client_message :: proc(e: x11.Client_Message_Event) {
	words := x11.client_message_u32(e)
	if e.type == atom(.WM_PROTOCOLS) && e.format == 32 {
		switch words[0] {
		case atom(.WM_DELETE_WINDOW):
			emit("close")
			os.exit(0)
		case atom(.WM_TAKE_FOCUS):
			emit("take_focus %d", words[1])
			x11.set_input_focus(app.conn, app.win, x11.REVERT_TO_PARENT, words[1])
			return
		}
		emit("client_message WM_PROTOCOLS %s", atom_label(words[0]))
		return
	}
	if e.window == app.win && handle_xdnd(e.type, words) { // a proxy's messages name the window too
		return
	}
	emit("client_message %s %d %d %d %d %d %d", atom_label(e.type), e.format, words[0], words[1], words[2], words[3], words[4])
}

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------

// The selection the clipboard options work on.
clip_atom :: proc() -> x11.Atom {
	return app.primary ? x11.ATOM_PRIMARY : atom(.CLIPBOARD)
}

// The largest property chunk that fits in one ChangeProperty request.
chunk_size :: proc() -> int {
	return x11.max_request_bytes(app.conn) - 64
}

handle_property_notify :: proc(e: x11.Property_Notify_Event) {
	if e.window == app.win && e.atom == atom(._AUTODE_TIMESTAMP) && e.state == x11.PROPERTY_NEW_VALUE && !app.timestamp_done {
		app.timestamp_done = true
		start_clipboard(e.time)
		return
	}
	if e.window == app.win && e.atom == atom(._AUTODE_CLIP) && e.state == x11.PROPERTY_NEW_VALUE && app.clip_state == .Incr {
		x11.get_property(app.conn, app.win, atom(._AUTODE_CLIP), on_incr_chunk, delete = true)
		return
	}
	if e.state != x11.PROPERTY_DELETE {
		return
	}
	for &t, i in app.transfers {
		if t.requestor != e.window || t.property != e.atom {
			continue
		}
		// The requestor took the previous chunk: send the next one, or the
		// zero-length property that ends the transfer.
		n := min(chunk_size(), len(t.data) - t.offset)
		x11.change_property(app.conn, x11.PROP_MODE_REPLACE, t.requestor, t.property, t.type, 8, t.data[t.offset:t.offset + n])
		t.offset += n
		if n == 0 {
			emit("incr_done %d", len(t.data))
			requestor := t.requestor
			unordered_remove(&app.transfers, i)
			if requestor != app.win && !has_transfer_to(requestor) {
				x11.change_window_attributes(app.conn, requestor, x11.value_list({x11.CW_EVENT_MASK, 0}))
			}
		}
		return
	}
}

has_transfer_to :: proc(w: x11.Window) -> bool {
	for t in app.transfers {
		if t.requestor == w {
			return true
		}
	}
	return false
}

start_clipboard :: proc(time: x11.Timestamp) {
	if app.set_clipboard {
		app.owner_time = time
		x11.set_selection_owner(app.conn, app.win, clip_atom(), time)
		x11.get_selection_owner(app.conn, clip_atom(), on_owner_set)
	} else if app.get_clipboard {
		app.owner_time = time
		x11.get_selection_owner(app.conn, clip_atom(), on_owner_get)
	}
}

on_owner_set :: proc(conn: ^x11.Connection, owner: x11.Window, err: ^x11.Error, data: rawptr) {
	if err != nil || owner != app.win {
		emit("error clipboard owner")
		return
	}
	app.owning = true
	emit("clipboard_owner %d", len(app.clip_utf8))
}

on_owner_get :: proc(conn: ^x11.Connection, owner: x11.Window, err: ^x11.Error, data: rawptr) {
	if err != nil || owner == x11.NONE {
		emit("clipboard: <none>")
		app.clip_state = .Done
		return
	}
	app.clip_state = .Converting
	x11.convert_selection(conn, app.win, clip_atom(), atom(.UTF8_STRING), atom(._AUTODE_CLIP), app.owner_time)
}

handle_selection_notify :: proc(e: x11.Selection_Notify_Event) {
	if e.requestor == app.win && e.selection == atom(.XdndSelection) {
		drop_received(e)
		return
	}
	if e.requestor != app.win || e.selection != clip_atom() || app.clip_state != .Converting {
		return
	}
	if e.property == x11.NONE {
		emit("clipboard: <refused>")
		app.clip_state = .Done
		return
	}
	app.clip_state = .Reading
	x11.get_property(app.conn, app.win, e.property, on_clip_property, delete = true)
}

on_clip_property :: proc(conn: ^x11.Connection, prop: x11.Property, err: ^x11.Error, data: rawptr) {
	if err != nil {
		emit("clipboard: <error>")
		app.clip_state = .Done
		return
	}
	if prop.type == atom(.INCR) {
		// Deleting the INCR property (delete = true) asked the owner for the first chunk.
		app.clip_state = .Incr
		app.clip_type = x11.NONE
		clear(&app.clip_buf)
		return
	}
	app.clip_type = prop.type
	clear(&app.clip_buf)
	append(&app.clip_buf, ..prop.value)
	print_clipboard()
}

on_incr_chunk :: proc(conn: ^x11.Connection, prop: x11.Property, err: ^x11.Error, data: rawptr) {
	if err != nil {
		emit("clipboard: <error>")
		app.clip_state = .Done
		return
	}
	if app.clip_type == x11.NONE {
		app.clip_type = prop.type
	}
	if len(prop.value) == 0 {
		print_clipboard()
		return
	}
	append(&app.clip_buf, ..prop.value)
}

print_clipboard :: proc() {
	app.clip_state = .Done
	b := strings.builder_make(0, len(app.clip_buf) + 16, context.temp_allocator)
	strings.write_string(&b, "clipboard: ")
	text := string(app.clip_buf[:])
	if app.clip_type != atom(.UTF8_STRING) {
		// STRING is Latin-1.
		lb := strings.builder_make(0, len(app.clip_buf), context.temp_allocator)
		for c in app.clip_buf {
			strings.write_rune(&lb, rune(c))
		}
		text = strings.to_string(lb)
	}
	for c in transmute([]u8)text {
		switch c {
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case:      strings.write_byte(&b, c)
		}
	}
	emit("clipboard_bytes %d", len(text))
	emit("%s", strings.to_string(b))
}

handle_selection_request :: proc(e: x11.Selection_Request_Event) {
	conn := app.conn
	// Obsolete requestors pass property None: use the target as the property.
	property := e.property != x11.NONE ? e.property : e.target
	ok := false
	if (app.owning && e.selection == clip_atom() || app.has_drag && e.selection == atom(.XdndSelection)) && e.owner == app.win {
		switch e.target {
		case atom(.TARGETS):
			targets := [5]u32{atom(.TARGETS), atom(.TIMESTAMP), atom(.UTF8_STRING), x11.ATOM_STRING, atom(.TEXT)}
			x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, e.requestor, property, x11.ATOM_ATOM, targets[:])
			ok = true
		case atom(.TIMESTAMP):
			t := [1]u32{app.owner_time}
			x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, e.requestor, property, x11.ATOM_INTEGER, t[:])
			ok = true
		case atom(.UTF8_STRING), atom(.TEXT), atom(.TEXT_PLAIN_UTF8):
			send_text(e.requestor, property, atom(.UTF8_STRING), app.clip_utf8)
			ok = true
		case x11.ATOM_STRING:
			send_text(e.requestor, property, x11.ATOM_STRING, app.clip_latin1)
			ok = true
		}
	}
	emit("selection_request %s%s", atom_label(e.target), ok ? "" : " refused")
	x11.send_event(conn, false, e.requestor, 0, x11.Selection_Notify_Event {
		time      = e.time,
		requestor = e.requestor,
		selection = e.selection,
		target    = e.target,
		property  = ok ? property : x11.NONE,
	})
}

// ---------------------------------------------------------------------------
// Drag-and-drop (XDND 5)
// ---------------------------------------------------------------------------

xdnd_message :: proc(to: x11.Window, type: Atom_Id, words: [5]u32) {
	x11.send_event(app.conn, false, to, 0, x11.client_message_from_u32(to, atom(type), words))
}

action_label :: proc(a: x11.Atom) -> string {
	switch a {
	case atom(.XdndActionCopy): return "copy"
	case atom(.XdndActionMove): return "move"
	case x11.NONE: return "none"
	}
	return atom_label(a)
}

xdrag_moved :: proc(x, y: i16, state: u32, time: x11.Timestamp) {
	SHIFT :: 1
	d := &app.xdrag
	d.x, d.y, d.time = x, y, time
	d.action = atom(state & SHIFT != 0 ? .XdndActionMove : .XdndActionCopy)
	d.moved = true
	xdrag_step()
}

// The next message, once the last search and Position are answered.
xdrag_step :: proc() {
	d := &app.xdrag
	if !d.active || d.searching || d.waiting {
		return
	}
	if d.moved {
		d.moved = false
		d.searching = true
		root := app.screen.root
		x11.translate_coordinates(app.conn, root, root, d.x, d.y, proc(conn: ^x11.Connection, child: x11.Window, x, y: i16, err: ^x11.Error, data: rawptr) {
			app.xdrag.found = child
			if child == x11.NONE {
				xdrag_found(false)
				return
			}
			x11.get_property(conn, child, atom(.XdndAware), proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
				xdrag_found(err == nil && x11.property_u32(p, 0) >= 5)
			})
		})
		return
	}
	if d.released {
		if d.target != 0 && d.accepted {
			xdnd_message(d.target, .XdndDrop, {0 = app.win, 2 = d.time})
			emit("xdrag_drop")
		} else {
			xdrag_leave()
		}
		d.active = false
	}
}

xdrag_leave :: proc() {
	d := &app.xdrag
	if d.target != 0 {
		xdnd_message(d.target, .XdndLeave, {0 = app.win})
		emit("xdrag_leave")
	}
	d.target = 0
	d.accepted = false
}

xdrag_found :: proc(aware: bool) {
	d := &app.xdrag
	if !d.active {
		return
	}
	d.searching = false
	target := aware ? d.found : x11.NONE
	if target != d.target {
		xdrag_leave()
		d.target = target
		if target != 0 {
			types := [4]u32{atom(.UTF8_STRING), x11.ATOM_STRING, atom(.TEXT_PLAIN_UTF8), atom(.TEXT)}
			more: u32 = app.short_types ? 0 : 1
			if !app.short_types {
				x11.change_property_u32s(app.conn, x11.PROP_MODE_REPLACE, app.win, atom(.XdndTypeList), x11.ATOM_ATOM, types[:])
			}
			xdnd_message(target, .XdndEnter, {app.win, 5 << 24 | more, types[0], types[1], types[2]})
			emit("xdrag_enter")
		}
	}
	if target != 0 {
		d.waiting = true
		pos := u32(u16(d.x)) << 16 | u32(u16(d.y))
		xdnd_message(target, .XdndPosition, {app.win, 0, pos, d.time, d.action})
	}
	xdrag_step()
}

handle_xdnd :: proc(type: x11.Atom, words: [5]u32) -> bool {
	d := &app.xdrag
	switch type {
	case atom(.XdndStatus):
		if words[0] != d.target || d.target == 0 {
			break
		}
		accepted := words[1] & 1 != 0
		emit("xdrag_status %d %s", words[1] & 1, action_label(words[4]))
		d.accepted = accepted
		d.waiting = false
		xdrag_step()
	case atom(.XdndFinished):
		emit("xdrag_finished %d %s", words[1] & 1, action_label(words[2]))
		app.xdrag = {}
	case atom(.XdndEnter):
		app.drop_source = words[0]
		clear(&app.drop_types)
		if words[1] & 1 != 0 {
			x11.get_property(app.conn, app.drop_source, atom(.XdndTypeList), proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
				append(&app.drop_types, ..x11.property_u32s(p))
				drop_entered()
			})
			break
		}
		for t in ([]u32{words[2], words[3], words[4]}) {
			if t != x11.NONE {
				append(&app.drop_types, t)
			}
		}
		drop_entered()
	case atom(.XdndPosition):
		app.drop_action = words[4]
		emit("xdrop_position %d %d %s", words[2] >> 16, words[2] & 0xffff, action_label(words[4]))
		if app.drop_mode != "silent" {
			accept := app.drop_mode == "accept"
			xdnd_message(app.drop_source, .XdndStatus, {app.win, accept ? 3 : 2, 0, 0, accept ? app.drop_action : x11.NONE})
		}
	case atom(.XdndLeave):
		emit("xdrop_leave")
	case atom(.XdndDrop):
		want := atom(.UTF8_STRING)
		for t in app.drop_types {
			if t == atom(.TEXT_URI_LIST) {
				want = t
			}
		}
		x11.convert_selection(app.conn, app.win, atom(.XdndSelection), want, atom(._AUTODE_CLIP), words[2])
	case:
		return false
	}
	return true
}

// Print the offered types; unknown names are looked up first.
drop_entered :: proc() {
	for t in app.drop_types {
		if _, known := x11.atom_name(app.conn, t); !known {
			x11.get_atom_name(app.conn, t, proc(conn: ^x11.Connection, name: string, err: ^x11.Error, data: rawptr) {
				if err == nil {
					x11.atom_cache_add(&conn.atoms, name, x11.Atom(uintptr(data)))
				}
			}, rawptr(uintptr(t)))
		}
	}
	x11.get_input_focus(app.conn, proc(conn: ^x11.Connection, focus: x11.Window, revert_to: u8, err: ^x11.Error, data: rawptr) {
		names := make([dynamic]string, context.temp_allocator)
		for t in app.drop_types {
			append(&names, atom_label(t))
		}
		emit("xdrop_enter %s", strings.join(names[:], ",", context.temp_allocator))
	})
}

drop_received :: proc(e: x11.Selection_Notify_Event) {
	if e.property == x11.NONE {
		emit("xdrop_refused")
		xdnd_message(app.drop_source, .XdndFinished, {app.win, 0, x11.NONE, 0, 0})
		return
	}
	x11.get_property(app.conn, app.win, e.property, proc(conn: ^x11.Connection, p: x11.Property, err: ^x11.Error, data: rawptr) {
		text, _ := strings.replace_all(string(p.value), "\r\n", "\\r\\n", context.temp_allocator)
		emit("xdrop_data %s %s", atom_label(p.type), text)
		xdnd_message(app.drop_source, .XdndFinished, {app.win, 1, app.drop_action, 0, 0})
	}, delete = true)
}

send_text :: proc(requestor: x11.Window, property, type: x11.Atom, data: []u8) {
	conn := app.conn
	if len(data) <= chunk_size() {
		x11.change_property(conn, x11.PROP_MODE_REPLACE, requestor, property, type, 8, data)
		return
	}
	// INCR (ICCCM 2.7.2): announce the size, then send one chunk each time the
	// requestor deletes the property. We need its PropertyNotify events for that.
	if requestor != app.win {
		x11.change_window_attributes(conn, requestor, x11.value_list({x11.CW_EVENT_MASK, x11.EVENT_MASK_PROPERTY_CHANGE}))
	}
	size := [1]u32{u32(len(data))}
	x11.change_property_u32s(conn, x11.PROP_MODE_REPLACE, requestor, property, atom(.INCR), size[:])
	append(&app.transfers, Incr_Transfer{requestor = requestor, property = property, type = type, data = data})
	emit("incr_start %d", len(data))
}

// UTF-8 to Latin-1; characters above U+00FF become '?'.
latin1 :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s), allocator)
	for r in s {
		strings.write_byte(&b, r <= 0xff ? u8(r) : '?')
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

usage :: proc() -> ! {
	fmt.eprintln("usage: x11_client [--display :N] [--title TEXT] [--class INSTANCE,CLASS] [--size WxH]")
	fmt.eprintln("                  [--pos X,Y] [--min-size WxH] [--max-size WxH] [--take-focus] [--no-decorations] [--motion]")
	fmt.eprintln("                  [--drag-move] [--resize-before-map] [--override-redirect X,Y [--popup-menu]] [--checker]")
	fmt.eprintln("                  [--set-clipboard TEXT | --set-clipboard-file PATH | --get-clipboard] [--primary]")
	fmt.eprintln("                  [--drag TEXT [--short-types]] [--drop accept|reject|silent [--drop-proxy valid|stale]]")
	os.exit(2)
}

parse_pair :: proc(s: string, sep: string) -> (a, b: int, ok: bool) {
	parts := strings.split(s, sep, context.temp_allocator)
	if len(parts) != 2 {
		return
	}
	ok_a, ok_b: bool
	a, ok_a = strconv.parse_int(parts[0], 10)
	b, ok_b = strconv.parse_int(parts[1], 10)
	return a, b, ok_a && ok_b
}

main :: proc() {
	app.width = 320
	app.height = 240
	app.title = "Auto DE X11 Client"
	app.instance = "autode-x11"
	app.class = "autode.x11"
	display := ""
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		has_value := i + 1 < len(args)
		ok := true
		switch {
		case arg == "--display" && has_value:
			i += 1
			display = args[i]
		case arg == "--title" && has_value:
			i += 1
			app.title = args[i]
		case arg == "--class" && has_value:
			i += 1
			parts := strings.split(args[i], ",", context.temp_allocator)
			ok = len(parts) == 2
			if ok {
				app.instance, app.class = parts[0], parts[1]
			}
		case arg == "--size" && has_value:
			i += 1
			app.width, app.height, ok = parse_pair(args[i], "x")
			ok = ok && app.width > 0 && app.height > 0
		case arg == "--pos" && has_value:
			i += 1
			app.pos_x, app.pos_y, ok = parse_pair(args[i], ",")
			app.has_pos = ok
		case arg == "--min-size" && has_value:
			i += 1
			app.min_w, app.min_h, ok = parse_pair(args[i], "x")
		case arg == "--max-size" && has_value:
			i += 1
			app.max_w, app.max_h, ok = parse_pair(args[i], "x")
		case arg == "--gtk-extents" && has_value:
			i += 1
			parts := strings.split(args[i], ",", context.temp_allocator)
			ok = len(parts) == 4
			for p, n in parts {
				if n < 4 {
					v, _ := strconv.parse_int(p)
					app.extents[n] = u32(v)
				}
			}
			app.has_extents = ok
			app.no_decorations = true
		case arg == "--take-focus":
			app.take_focus = true
		case arg == "--randr":
			app.randr = true
		case arg == "--fullscreen":
			app.fullscreen = true
		case arg == "--no-decorations":
			app.no_decorations = true
		case arg == "--motion":
			app.motion = true
		case arg == "--drag-move":
			app.drag_move = true
		case arg == "--checker":
			app.checker = true
		case arg == "--resize-before-map":
			app.resize_before_map = true
		case arg == "--override-redirect" && has_value:
			i += 1
			app.popup_x, app.popup_y, ok = parse_pair(args[i], ",")
			app.popup_wanted = ok
		case arg == "--popup-menu":
			app.popup_menu = true
		case arg == "--set-clipboard" && has_value:
			i += 1
			app.set_clipboard = true
			app.clip_utf8 = transmute([]u8)args[i]
			app.clip_latin1 = transmute([]u8)latin1(args[i], context.allocator)
		case arg == "--set-clipboard-file" && has_value:
			i += 1
			data, err := os.read_entire_file(args[i], context.allocator)
			if err != nil {
				die("cannot read %s", args[i])
			}
			app.set_clipboard = true
			app.clip_utf8 = data
			app.clip_latin1 = transmute([]u8)latin1(string(data), context.allocator)
		case arg == "--get-clipboard":
			app.get_clipboard = true
		case arg == "--drag" && has_value:
			i += 1
			app.has_drag = true
			app.clip_utf8 = transmute([]u8)args[i]
			app.clip_latin1 = transmute([]u8)latin1(args[i], context.allocator)
		case arg == "--short-types":
			app.short_types = true
		case arg == "--drop" && has_value:
			i += 1
			app.drop_mode = args[i]
		case arg == "--drop-proxy" && has_value:
			i += 1
			app.drop_proxy = args[i]
			ok = app.drop_proxy == "valid" || app.drop_proxy == "stale"
		case arg == "--primary":
			app.primary = true
		case:
			ok = false
		}
		if !ok || app.width > 0x7fff || app.height > 0x7fff {
			usage()
		}
	}
	if app.set_clipboard && app.get_clipboard {
		usage()
	}

	conn, ok := x11.connect_display(display)
	if !ok {
		die("cannot connect to the X display %q", display != "" ? display : os.get_env("DISPLAY", context.temp_allocator))
	}
	app.conn = conn
	conn.on_setup = on_setup
	conn.on_event = on_event
	conn.on_error = on_error

	// One poll loop: wait for input, and for output space while the write
	// buffer is not empty (large PutImage and INCR chunks can fill the socket).
	for {
		flushed, pending := x11.connection_flush(conn)
		if !flushed {
			break
		}
		fds := [1]linux.Poll_Fd{{fd = conn.fd, events = {.IN}}}
		if pending {
			fds[0].events += {.OUT}
		}
		if _, err := linux.poll(fds[:], -1); err != .NONE && err != .EINTR {
			die("poll failed")
		}
		if .IN in fds[0].revents || .HUP in fds[0].revents || .ERR in fds[0].revents {
			if !x11.connection_read(conn) {
				break
			}
			if !x11.connection_dispatch(conn) {
				break
			}
		}
		free_all(context.temp_allocator)
	}
	die("%s", conn.error_message != "" ? conn.error_message : "connection lost")
}
