// Minimal Wayland client used by Auto DE's integration tests.
// Shows one window with a deterministic test pattern and prints every event it
// receives to stdout, one per line, so tests can assert on them.
//
//   test_client [--size WxH] [--title TEXT] [--blink MS] [--animate] [--subsurface] [--csd]
//               [--paste read|print|stall] [--copy TEXT] [--primary] [--scale N] [--fractional]
//               [--auto-scale] [--feedback] [--map-file PATH]
//   --scale N:     buffer scale N: the buffer is N times the window size, the pattern is
//                  the same in logical pixels plus a 1-physical-pixel checkerboard in the
//                  red quadrant (sharp only when the buffer is copied 1:1)
//   --fractional:  wp_fractional_scale_v1 + wp_viewport: prints "fractional_scale N"
//                  (120ths), renders into a buffer of size * N / 120 (rounded half up) with the
//                  same pattern and checkerboard, and sets the viewport destination to
//                  the logical size; draws again when the preferred scale changes
//   --auto-scale:  like --scale, with N taken from each preferred_buffer_scale: draws
//                  again at the new buffer scale when it changes (set_scale)
//   Always prints "output_mode W H", "output_scale N", "surface_enter NAME",
//   "surface_leave NAME" (the wl_output name, AUTODE-1 ...) and "preferred_buffer_scale N"
//   as they arrive. Binds every wl_output, also one announced later, prints
//   "output_done NAME X Y" (geometry position) at each wl_output.done, and on
//   wl_registry.global_remove of an output "output_removed NAME" (then releases it).
//   --paste read:  receive each text selection, read it to EOF, print "paste N" (bytes)
//   --paste print: the same, then "paste_text <text>" (newline as \n, backslash as \\)
//   --paste stall: receive each text selection but never read the pipe ("paste_stall")
//   --copy TEXT:   own the selection with TEXT (a wl_data_source with text mime types);
//                  prints "copy_set", "copy_send <mime>" per transfer, "copy_cancelled"
//   --primary:     --paste and --copy use the primary selection; --paste also prints
//                  "paste_none" when it is empty
//   --drag TEXT:   a left press starts a drag of TEXT (text mime types, actions copy and
//                  move) with a 16x16 magenta icon offset by (-8,-8); prints "drag_start",
//                  then the source events: "drag_target <mime|null>", "drag_action N",
//                  "drag_send <mime>", "drag_drop_performed", "drag_finished",
//                  "drag_cancelled". The source is destroyed after finished/cancelled.
//   --drop accept|move|reject: drag target. Prints "drop_enter X Y <mimes,> actions=N",
//                  "drop_motion X Y", "drop_leave", "drop_offer_action N". accept takes
//                  the first text or text/uri-list mime with actions copy+move (prefers
//                  copy), move prefers move, reject accepts nothing. On drop it reads the
//                  data, prints "drop_data <mime> <text>" (escaped as paste_text), then
//                  finishes and destroys the offer.
//   Key presses print "key N pressed keysym 0xK" with the first keysym of the key in the
//   last keymap received (read from the "key <NAME> { [ 0x... ] }" lines autode sends).
//   --popup:       a right press opens a 120x90 xdg_popup anchored at the pointer
//                  (anchor and gravity bottom_right, flip_x and flip_y). Prints
//                  "popup_configure X Y W H" (relative to the window) and "popup_done"
//   --fullscreen NAME: ask to be fullscreen on the wl_output NAME (AUTODE-2), or on
//                  any output with "any", before the first commit
//   --feedback:    ask for the default linux-dmabuf feedback; prints "main_device N" (dev_t)
//   --map-file PATH: map PATH into memory first, so that it is in /proc/PID/maps
//   --subsurface:  two subsurfaces (see add_subsurfaces) with input regions: none on
//                  "sub1", the right half of "sub2"; pointer_enter on one of them adds its name.
//                  Keys run one step each (sub_step): 1 commits sub1 with its next color and
//                  a frame callback (prints "sub_frame"), 2 commits the window, 3 set_desync
//                  and 4 set_sync on sub1, 5 places sub2 above sub1, 6 adds a desynchronized
//                  child to sub1 and commits the child, 7 removes the content of sub1,
//                  8 commits the child with its next color. Prints "sub_step N"
package test_client

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"
import wl "autode:wl"

App :: struct {
	conn:       ^wl.Connection,
	compositor: ^wl.Object,
	shm:        ^wl.Object,
	wm_base:    ^wl.Object,
	seat:       ^wl.Object,
	deco_mgr:   ^wl.Object,
	csd:        bool,
	subcomp:    ^wl.Object,
	viewporter: ^wl.Object,
	spb:        ^wl.Object,
	with_sub:   bool,
	sub_done:   bool,
	blink_ms:   int,  // --blink: toggle a text caret every N ms (identical frames in between)
	animate:    bool, // --animate: move a full-height bar every frame
	caret_on:   bool,
	last_toggle: time.Tick,
	frame_no:   int,
	anim_x:     int,
	surface:    ^wl.Object,
	sub1_role:  ^wl.Object, // the wl_subsurface of sub1
	sub2_role:  ^wl.Object,
	sub_child:  ^wl.Object, // child of sub1 (step 6)
	sub_color:  int,
	sub1:       ^wl.Object, // --subsurface surfaces, named in pointer_enter
	sub2:       ^wl.Object,
	xdg:        ^wl.Object,
	toplevel:   ^wl.Object,
	width:      int,
	height:     int,
	title:      string,
	drawn_w:    int,
	drawn_h:    int,
	pending_w:  int,
	pending_h:  int,
	running:    bool,
	paste:      string, // "", "read", "print" or "stall"
	copy_text:  string, // --copy
	has_copy:   bool,
	primary:    bool, // --primary
	ddm:        ^wl.Object,
	psm:        ^wl.Object, // zwp_primary_selection_device_manager_v1
	stalled:    [dynamic]linux.Fd, // read ends kept open and never read
	scale:      int, // --scale: buffer scale (1 = none set)
	fractional: bool, // --fractional
	frac_mgr:   ^wl.Object,
	viewport:   ^wl.Object,
	scale120:   int, // preferred scale from wp_fractional_scale_v1 (0 = none yet)
	auto_scale: bool, // --auto-scale: app.scale follows preferred_buffer_scale
	keysyms:    map[u32]u32, // evdev code -> first keysym of the current keymap
	dd:         ^wl.Object, // wl_data_device
	drag_text:  string, // --drag
	has_drag:   bool,
	drop_mode:  string, // --drop
	offer_mimes: [dynamic]string, // mime types of the latest wl_data_offer
	dnd_offer:  ^wl.Object, // offer of the current drag over us
	dnd_mime:   string, // the mime type we accepted ("" = none)
	offer_src_actions: u32, // source_actions of the latest wl_data_offer
	outputs:    [dynamic]^wl.Object, // every wl_output (an ^Output_Info in .data)
	fullscreen: string, // --fullscreen
	popup_mode: bool,   // --popup
	ptr_x, ptr_y: int,  // last pointer position on the window surface
	popup:      ^wl.Object, // the open xdg_popup, or nil
	popup_xdg:  ^wl.Object,
	popup_surface: ^wl.Object,
	feedback:   bool, // --feedback
}

app: App

Output_Info :: struct {
	global: u32,
	name:   string,
	x, y:   i32,
}

emit :: proc(format: string, args: ..any) {
	fmt.printfln(format, ..args)
	os.flush(os.stdout)
}

registry_events := wl.Wl_Registry_Events {
	global = proc(obj: ^wl.Object, name: u32, interface: string, version: u32) {
		switch interface {
		case "wl_compositor":
			app.compositor = wl.wl_registry_bind(obj, name, &wl.wl_compositor_interface, min(version, 6))
		case "wl_output":
			out := wl.wl_registry_bind(obj, name, &wl.wl_output_interface, min(version, 4))
			out.handlers = &output_events
			info := new(Output_Info)
			info.global = name
			out.data = info
			append(&app.outputs, out)
		case "wl_shm":
			app.shm = wl.wl_registry_bind(obj, name, &wl.wl_shm_interface, 1)
		case "wl_subcompositor":
			app.subcomp = wl.wl_registry_bind(obj, name, &wl.wl_subcompositor_interface, 1)
		case "wp_viewporter":
			app.viewporter = wl.wl_registry_bind(obj, name, &wl.wp_viewporter_interface, 1)
		case "wp_fractional_scale_manager_v1":
			app.frac_mgr = wl.wl_registry_bind(obj, name, &wl.wp_fractional_scale_manager_v1_interface, 1)
		case "wp_single_pixel_buffer_manager_v1":
			app.spb = wl.wl_registry_bind(obj, name, &wl.wp_single_pixel_buffer_manager_v1_interface, 1)
		case "zxdg_decoration_manager_v1":
			app.deco_mgr = wl.wl_registry_bind(obj, name, &wl.zxdg_decoration_manager_v1_interface, 1)
		case "wl_data_device_manager":
			app.ddm = wl.wl_registry_bind(obj, name, &wl.wl_data_device_manager_interface, min(version, 3))
		case "zwp_linux_dmabuf_v1":
			if app.feedback && version >= 4 {
				dmabuf := wl.wl_registry_bind(obj, name, &wl.zwp_linux_dmabuf_v1_interface, 4)
				wl.zwp_linux_dmabuf_v1_get_default_feedback(dmabuf).handlers = &feedback_events
			}
		case "zwp_primary_selection_device_manager_v1":
			app.psm = wl.wl_registry_bind(obj, name, &wl.zwp_primary_selection_device_manager_v1_interface, 1)
		case "wl_seat":
			app.seat = wl.wl_registry_bind(obj, name, &wl.wl_seat_interface, min(version, 7))
			app.seat.handlers = &seat_events
		case "xdg_wm_base":
			app.wm_base = wl.wl_registry_bind(obj, name, &wl.xdg_wm_base_interface, min(version, 5))
			app.wm_base.handlers = &wm_base_events
		}
	},
	global_remove = proc(obj: ^wl.Object, name: u32) {
		for out, i in app.outputs {
			if (^Output_Info)(out.data).global == name {
				emit("output_removed %s", output_name(out))
				ordered_remove(&app.outputs, i)
				wl.wl_output_release(out)
				return
			}
		}
	},
}

output_events := wl.Wl_Output_Events {
	mode = proc(obj: ^wl.Object, flags: u32, width: i32, height: i32, refresh: i32) {
		emit("output_mode %d %d", width, height)
	},
	scale = proc(obj: ^wl.Object, factor: i32) {
		emit("output_scale %d", factor)
	},
	geometry = proc(obj: ^wl.Object, x: i32, y: i32, physical_width: i32, physical_height: i32, subpixel: i32,
		make: string, model: string, transform: i32) {
		info := (^Output_Info)(obj.data)
		info.x, info.y = x, y
	},
	name = proc(obj: ^wl.Object, name: string) {
		info := (^Output_Info)(obj.data)
		delete(info.name)
		info.name = strings.clone(name)
	},
	done = proc(obj: ^wl.Object) {
		info := (^Output_Info)(obj.data)
		emit("output_done %s %d %d", output_name(obj), info.x, info.y)
	},
}

// The name of a wl_output (v4 name event), or "?".
output_name :: proc(output: ^wl.Object) -> string {
	if output != nil && output.data != nil && (^Output_Info)(output.data).name != "" {
		return (^Output_Info)(output.data).name
	}
	return "?"
}

surface_events := wl.Wl_Surface_Events {
	enter = proc(obj: ^wl.Object, output: ^wl.Object) {
		emit("surface_enter %s", output_name(output))
	},
	leave = proc(obj: ^wl.Object, output: ^wl.Object) {
		emit("surface_leave %s", output_name(output))
	},
	preferred_buffer_scale = proc(obj: ^wl.Object, factor: i32) {
		emit("preferred_buffer_scale %d", factor)
		if app.auto_scale && int(factor) != app.scale {
			app.scale = max(int(factor), 1)
			if app.drawn_w > 0 {
				draw(app.drawn_w, app.drawn_h)
			}
		}
	},
}

fractional_scale_events := wl.Wp_Fractional_Scale_V1_Events {
	preferred_scale = proc(obj: ^wl.Object, scale: u32) {
		emit("fractional_scale %d", scale)
		changed := app.scale120 != int(scale)
		app.scale120 = int(scale)
		if changed && app.drawn_w > 0 {
			draw(app.drawn_w, app.drawn_h)
		}
	},
}

seat_events := wl.Wl_Seat_Events {
	capabilities = proc(obj: ^wl.Object, caps: u32) {
		if caps & u32(wl.Wl_Seat_Capability.pointer) != 0 {
			p := wl.wl_seat_get_pointer(obj)
			p.handlers = &pointer_events
		}
		if caps & u32(wl.Wl_Seat_Capability.keyboard) != 0 {
			k := wl.wl_seat_get_keyboard(obj)
			k.handlers = &keyboard_events
		}
	},
}

pointer_events := wl.Wl_Pointer_Events {
	enter = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object, x, y: wl.Fixed) {
		name := ""
		if surface != nil && surface == app.sub1 {
			name = " sub1"
		} else if surface != nil && surface == app.sub2 {
			name = " sub2"
		}
		emit("pointer_enter %d %d%s", wl.fixed_to_int(x), wl.fixed_to_int(y), name)
		if surface == app.surface {
			app.ptr_x, app.ptr_y = int(wl.fixed_to_int(x)), int(wl.fixed_to_int(y))
		}
	},
	leave = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object) {
		emit("pointer_leave")
	},
	motion = proc(obj: ^wl.Object, time: u32, x, y: wl.Fixed) {
		emit("motion %d %d", wl.fixed_to_int(x), wl.fixed_to_int(y))
		app.ptr_x, app.ptr_y = int(wl.fixed_to_int(x)), int(wl.fixed_to_int(y))
	},
	button = proc(obj: ^wl.Object, serial: u32, time: u32, button: u32, state: u32) {
		emit("button %d %s", button, state == 1 ? "pressed" : "released")
		if app.has_drag && button == 272 && state == 1 && app.dd != nil {
			start_drag(serial)
		}
		if app.popup_mode && button == 273 && state == 1 {
			open_popup()
		}
	},
	axis = proc(obj: ^wl.Object, time: u32, axis: u32, value: wl.Fixed) {
		emit("axis %d %d", axis, wl.fixed_to_int(value))
	},
}

keyboard_events := wl.Wl_Keyboard_Events {
	keymap = proc(obj: ^wl.Object, format: u32, fd: linux.Fd, size: u32) {
		emit("keymap %d %d", format, size)
		read_keymap(fd, int(size))
		linux.close(fd)
	},
	enter = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object, keys: []u8) {
		emit("keyboard_enter")
	},
	leave = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object) {
		emit("keyboard_leave")
	},
	key = proc(obj: ^wl.Object, serial: u32, time: u32, key: u32, state: u32) {
		if sym, ok := app.keysyms[key]; ok && state == 1 {
			emit("key %d pressed keysym 0x%x", key, sym)
		} else {
			emit("key %d %s", key, state == 1 ? "pressed" : "released")
		}
		if app.sub1 != nil && state == 1 {
			sub_step(key - 1) // KEY_1 is 2
		}
	},
	modifiers = proc(obj: ^wl.Object, serial: u32, depressed, latched, locked, group: u32) {
		emit("modifiers %d %d", depressed, locked)
	},
}

// Map evdev codes to the first keysym of their key. Only understands the
// numeric keysyms of autode's own keymap text, which is all it needs.
read_keymap :: proc(fd: linux.Fd, size: int) {
	clear(&app.keysyms)
	buf := make([]u8, size, context.temp_allocator)
	n, err := linux.pread(fd, buf, 0)
	if err != .NONE {
		emit("error keymap read")
		return
	}
	text := string(buf[:n])
	codes := make(map[string]u32, context.temp_allocator)
	in_symbols := false
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "xkb_symbols") {
			in_symbols = true
		}
		if !strings.has_prefix(l, "<") && !strings.has_prefix(l, "key <") {
			continue
		}
		name_start := strings.index_byte(l, '<') + 1
		name_end := strings.index_byte(l, '>')
		if name_end <= name_start {
			continue
		}
		name := l[name_start:name_end]
		if !in_symbols {
			eq := strings.index(l, "= ")
			if eq < 0 {
				continue
			}
			v, ok := strconv.parse_uint(strings.trim_right(l[eq + 2:], ";"))
			if ok && v >= 8 {
				codes[name] = u32(v) - 8
			}
			continue
		}
		hex := strings.index(l, "[ 0x")
		code, known := codes[name]
		if hex < 0 || !known {
			continue
		}
		rest := l[hex + 4:]
		end := 0
		for end < len(rest) && strings.index_byte("0123456789abcdefABCDEF", rest[end]) >= 0 {
			end += 1
		}
		if sym, ok := strconv.parse_uint(rest[:end], 16); ok {
			app.keysyms[code] = u32(sym)
		}
	}
}

wm_base_events := wl.Xdg_Wm_Base_Events {
	ping = proc(obj: ^wl.Object, serial: u32) {
		wl.xdg_wm_base_pong(obj, serial)
	},
}

xdg_surface_events := wl.Xdg_Surface_Events {
	configure = proc(obj: ^wl.Object, serial: u32) {
		wl.xdg_surface_ack_configure(obj, serial)
		w := app.pending_w > 0 ? app.pending_w : app.width
		h := app.pending_h > 0 ? app.pending_h : app.height
		if w != app.drawn_w || h != app.drawn_h {
			draw(w, h)
		} else {
			wl.wl_surface_commit(app.surface)
		}
	},
}

toplevel_events := wl.Xdg_Toplevel_Events {
	configure = proc(obj: ^wl.Object, width: i32, height: i32, states: []u8) {
		app.pending_w = int(width)
		app.pending_h = int(height)
		b := strings.builder_make(context.temp_allocator)
		for i := 0; i + 4 <= len(states); i += 4 {
			st := (^u32le)(&states[i])^
			if i > 0 { strings.write_byte(&b, ',') }
			fmt.sbprintf(&b, "%v", wl.Xdg_Toplevel_State(u32(st)))
		}
		emit("configure %d %d [%s]", width, height, strings.to_string(b))
	},
	wm_capabilities = proc(obj: ^wl.Object, capabilities: []u8) {
		b := strings.builder_make(context.temp_allocator)
		for i := 0; i + 4 <= len(capabilities); i += 4 {
			c := (^u32le)(&capabilities[i])^
			if i > 0 { strings.write_byte(&b, ',') }
			fmt.sbprintf(&b, "%v", wl.Xdg_Toplevel_Wm_Capabilities(u32(c)))
		}
		emit("wm_capabilities [%s]", strings.to_string(b))
	},
	close = proc(obj: ^wl.Object) {
		emit("close")
		app.running = false
	},
}

// Physical buffer coordinate of a logical one at scale s120 (round half up), as the
// compositor computes it: a buffer of phys(w) x phys(h) is copied 1:1.
phys :: proc(v, s120: int) -> int {
	return (v * s120 + 60) / 120
}

// Test pattern: four quadrants (red, green, blue, white) inside a 4px black border.
// w, h are logical; the buffer is app.scale times larger (or phys() of w, h with
// --fractional).
draw :: proc(w, h: int) {
	n := app.scale
	s120 := app.fractional ? max(app.scale120, 120) : n * 120
	bw, bh := phys(w, s120), phys(h, s120)
	stride := bw * 4
	size := stride * bh
	fd, err := linux.memfd_create("autode-test", {.CLOEXEC})
	if err != .NONE {
		emit("error memfd")
		return
	}
	defer linux.close(fd)
	linux.ftruncate(fd, i64(size))
	ptr, merr := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if merr != .NONE {
		emit("error mmap")
		return
	}
	px := ([^]u32)(ptr)[:bw * bh]
	for by in 0 ..< bh {
		for bx in 0 ..< bw {
			x, y := (bx * 120 + 59) / s120, (by * 120 + 59) / s120 // logical pixel: phys(x) <= bx < phys(x + 1)
			c: u32
			switch {
			case s120 > 120 && x >= 8 && x < 24 && y >= 8 && y < 24: c = (bx + by) % 2 == 0 ? 0xffffffff : 0xff000000
			case x < 4 || y < 4 || x >= w - 4 || y >= h - 4: c = 0xff000000
			case app.caret_on && x >= 40 && x < 42 && y >= 30 && y < 46: c = 0xff000000
			case app.animate && x >= app.anim_x && x < app.anim_x + 20: c = 0xffffff00
			case x < w / 2 && y < h / 2: c = 0xffff0000
			case x >= w / 2 && y < h / 2: c = 0xff00ff00
			case x < w / 2: c = 0xff0000ff
			case: c = 0xffffffff
			}
			px[by * bw + bx] = c
		}
	}
	linux.munmap(ptr, uint(size))

	pool := wl.wl_shm_create_pool(app.shm, fd, i32(size))
	buffer := wl.wl_shm_pool_create_buffer(pool, 0, i32(bw), i32(bh), i32(stride), u32(wl.Wl_Shm_Format.xrgb8888))
	wl.wl_shm_pool_destroy(pool)
	buffer.handlers = &buffer_events
	if app.viewport != nil {
		wl.wp_viewport_set_destination(app.viewport, i32(w), i32(h))
	} else if n > 1 || app.auto_scale {
		wl.wl_surface_set_buffer_scale(app.surface, i32(n))
	}
	wl.wl_surface_attach(app.surface, buffer, 0, 0)
	wl.wl_surface_damage_buffer(app.surface, 0, 0, i32(bw), i32(bh))
	request_frame()
	wl.wl_surface_commit(app.surface)
	app.drawn_w = w
	app.drawn_h = h
	if app.frame_no == 0 { emit("drawn %d %d", w, h) }
	if app.with_sub && !app.sub_done {
		app.sub_done = true
		add_subsurfaces()
	}
}

// Subsurface 1: a single-pixel yellow buffer stretched to 60x40 by a viewport at (20,20).
// Subsurface 2: the shm test pattern cropped (viewport source) to its green quadrant,
// scaled to 40x40, placed below subsurface 1 at (60,40) (overlapping it).
// Input: subsurface 1 has an empty input region (the pointer goes through it, as with
// Firefox's content subsurface); subsurface 2 takes input only on its right half.
// --popup: a 120x90 popup at the pointer, flipped by the compositor when it does not
// fit on the output.
open_popup :: proc() {
	if app.popup != nil || app.spb == nil || app.viewporter == nil {
		return
	}
	pos := wl.xdg_wm_base_create_positioner(app.wm_base)
	wl.xdg_positioner_set_size(pos, 120, 90)
	wl.xdg_positioner_set_anchor_rect(pos, i32(app.ptr_x), i32(app.ptr_y), 1, 1)
	wl.xdg_positioner_set_anchor(pos, u32(wl.Xdg_Positioner_Anchor.bottom_right))
	wl.xdg_positioner_set_gravity(pos, u32(wl.Xdg_Positioner_Gravity.bottom_right))
	wl.xdg_positioner_set_constraint_adjustment(pos,
		u32(wl.Xdg_Positioner_Constraint_Adjustment.flip_x) | u32(wl.Xdg_Positioner_Constraint_Adjustment.flip_y))
	app.popup_surface = wl.wl_compositor_create_surface(app.compositor)
	app.popup_xdg = wl.xdg_wm_base_get_xdg_surface(app.wm_base, app.popup_surface)
	app.popup_xdg.handlers = &popup_xdg_events
	app.popup = wl.xdg_surface_get_popup(app.popup_xdg, app.xdg, pos)
	app.popup.handlers = &popup_events
	wl.xdg_positioner_destroy(pos)
	wl.wl_surface_commit(app.popup_surface)
}

popup_xdg_events := wl.Xdg_Surface_Events {
	configure = proc(obj: ^wl.Object, serial: u32) {
		wl.xdg_surface_ack_configure(obj, serial)
		buf := wl.wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(app.spb, 0xffffffff, 0xffffffff, 0, 0xffffffff)
		vp := wl.wp_viewporter_get_viewport(app.viewporter, app.popup_surface)
		wl.wp_viewport_set_destination(vp, 120, 90)
		wl.wl_surface_attach(app.popup_surface, buf, 0, 0)
		wl.wl_surface_commit(app.popup_surface)
	},
}

popup_events := wl.Xdg_Popup_Events {
	configure = proc(obj: ^wl.Object, x, y, width, height: i32) {
		emit("popup_configure %d %d %d %d", x, y, width, height)
	},
	popup_done = proc(obj: ^wl.Object) {
		emit("popup_done")
		wl.xdg_popup_destroy(app.popup)
		wl.xdg_surface_destroy(app.popup_xdg)
		wl.wl_surface_destroy(app.popup_surface)
		app.popup, app.popup_xdg, app.popup_surface = nil, nil, nil
	},
}

add_subsurfaces :: proc() {
	if app.subcomp == nil || app.viewporter == nil || app.spb == nil {
		emit("error missing subsurface protocols")
		return
	}
	s1 := wl.wl_compositor_create_surface(app.compositor)
	sub1 := wl.wl_subcompositor_get_subsurface(app.subcomp, s1, app.surface)
	wl.wl_subsurface_set_position(sub1, 20, 20)
	buf := wl.wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(app.spb, 0xffffffff, 0xffffffff, 0, 0xffffffff)
	vp1 := wl.wp_viewporter_get_viewport(app.viewporter, s1)
	wl.wp_viewport_set_destination(vp1, 60, 40)
	empty := wl.wl_compositor_create_region(app.compositor)
	wl.wl_surface_set_input_region(s1, empty)
	wl.wl_region_destroy(empty)
	wl.wl_surface_attach(s1, buf, 0, 0)
	wl.wl_surface_commit(s1)
	app.sub1 = s1
	app.sub1_role = sub1

	s2 := wl.wl_compositor_create_surface(app.compositor)
	sub2 := wl.wl_subcompositor_get_subsurface(app.subcomp, s2, app.surface)
	wl.wl_subsurface_set_position(sub2, 60, 40)
	wl.wl_subsurface_place_below(sub2, s1)
	stride := app.drawn_w * 4
	size := stride * app.drawn_h
	fd, _ := linux.memfd_create("autode-test-sub", {.CLOEXEC})
	defer linux.close(fd)
	linux.ftruncate(fd, i64(size))
	ptr, _ := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, fd, 0)
	px := ([^]u32)(ptr)[:app.drawn_w * app.drawn_h]
	for y in 0 ..< app.drawn_h {
		for x in 0 ..< app.drawn_w {
			px[y * app.drawn_w + x] = x >= app.drawn_w / 2 && y < app.drawn_h / 2 ? 0xff00aa00 : 0xffff00ff
		}
	}
	linux.munmap(ptr, uint(size))
	pool := wl.wl_shm_create_pool(app.shm, fd, i32(size))
	b2 := wl.wl_shm_pool_create_buffer(pool, 0, i32(app.drawn_w), i32(app.drawn_h), i32(stride), u32(wl.Wl_Shm_Format.xrgb8888))
	wl.wl_shm_pool_destroy(pool)
	vp2 := wl.wp_viewporter_get_viewport(app.viewporter, s2)
	wl.wp_viewport_set_source(vp2, wl.fixed_from_int(i32(app.drawn_w / 2 + 10)), wl.fixed_from_int(10), wl.fixed_from_int(40), wl.fixed_from_int(40))
	right := wl.wl_compositor_create_region(app.compositor)
	wl.wl_region_add(right, 0, 0, 40, 40)
	wl.wl_region_subtract(right, 0, 0, 20, 40)
	wl.wl_surface_set_input_region(s2, right)
	wl.wl_region_destroy(right)
	wl.wl_surface_attach(s2, b2, 0, 0)
	wl.wl_surface_commit(s2)
	app.sub2 = s2
	app.sub2_role = sub2
	// Positions and stacking apply on the parent's commit.
	wl.wl_surface_commit(app.surface)
	emit("subsurfaces")
}

// Attach a single-pixel buffer with the next color: blue, red, cyan, blue, ...
attach_next_color :: proc(surface: ^wl.Object) {
	full :: u32(0xffffffff)
	colors := [3][3]u32{{0, 0, full}, {full, 0, 0}, {0, full, full}}
	c := colors[app.sub_color % 3]
	app.sub_color += 1
	buf := wl.wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(app.spb, c[0], c[1], c[2], full)
	buf.handlers = &buffer_events
	wl.wl_surface_attach(surface, buf, 0, 0)
	wl.wl_surface_damage_buffer(surface, 0, 0, 1, 1)
}

sub_frame_events := wl.Wl_Callback_Events {
	done = proc(obj: ^wl.Object, t: u32) {
		emit("sub_frame")
	},
}

// --subsurface: one step per number key.
sub_step :: proc(step: u32) {
	switch step {
	case 1:
		attach_next_color(app.sub1)
		cb := wl.wl_surface_frame(app.sub1)
		cb.handlers = &sub_frame_events
		wl.wl_surface_commit(app.sub1)
	case 2:
		wl.wl_surface_commit(app.surface)
	case 3:
		wl.wl_subsurface_set_desync(app.sub1_role)
	case 4:
		wl.wl_subsurface_set_sync(app.sub1_role)
	case 5:
		wl.wl_subsurface_place_above(app.sub2_role, app.sub1)
	case 6:
		app.sub_child = wl.wl_compositor_create_surface(app.compositor)
		role := wl.wl_subcompositor_get_subsurface(app.subcomp, app.sub_child, app.sub1)
		wl.wl_subsurface_set_position(role, 5, 5)
		wl.wl_subsurface_set_desync(role)
		vp := wl.wp_viewporter_get_viewport(app.viewporter, app.sub_child)
		wl.wp_viewport_set_destination(vp, 10, 10)
		attach_next_color(app.sub_child)
		wl.wl_surface_commit(app.sub_child)
	case 7:
		wl.wl_surface_attach(app.sub1, nil, 0, 0)
		wl.wl_surface_commit(app.sub1)
	case 8:
		attach_next_color(app.sub_child)
		wl.wl_surface_commit(app.sub_child)
	case:
		return
	}
	emit("sub_step %d", step)
}

// Frame loop for --blink / --animate.
request_frame :: proc() {
	if app.blink_ms > 0 || app.animate {
		cb := wl.wl_surface_frame(app.surface)
		cb.handlers = &frame_events
	}
}

frame_events := wl.Wl_Callback_Events {
	done = proc(obj: ^wl.Object, t: u32) {
		app.frame_no += 1
		if app.animate {
			app.anim_x = (app.anim_x + 4) % max(app.drawn_w - 20, 1)
			draw(app.drawn_w, app.drawn_h)
			return
		}
		if time.duration_milliseconds(time.tick_since(app.last_toggle)) >= f64(app.blink_ms) {
			app.caret_on = !app.caret_on
			app.last_toggle = time.tick_now()
			draw(app.drawn_w, app.drawn_h)
			return
		}
		if app.frame_no % 5 == 0 {
			draw(app.drawn_w, app.drawn_h) // identical content, like apps that repaint anyway
			return
		}
		request_frame()
		wl.wl_surface_commit(app.surface)
	},
}

primary_device_events := wl.Zwp_Primary_Selection_Device_V1_Events {
	data_offer = proc(obj: ^wl.Object, id: ^wl.Object) {},
	selection = proc(obj: ^wl.Object, offer: ^wl.Object) {
		receive_selection(offer)
	},
}

// --paste: read a new selection offer (nil: the selection is empty).
receive_selection :: proc(offer: ^wl.Object) {
	if app.paste == "" {
		return
	}
	if offer == nil {
		if app.primary {
			emit("paste_none")
		}
		return
	}
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC}) != .NONE {
		emit("error pipe")
		return
	}
	if app.primary {
		wl.zwp_primary_selection_offer_v1_receive(offer, "text/plain;charset=utf-8", fds[1])
	} else {
		wl.wl_data_offer_receive(offer, "text/plain;charset=utf-8", fds[1])
	}
	wl.connection_flush(app.conn)
	linux.close(fds[1])
	if app.paste == "stall" {
		append(&app.stalled, fds[0])
		emit("paste_stall")
		return
	}
	// Blocking read is fine here: the compositor writes asynchronously.
	data: [dynamic]u8
	defer delete(data)
	buf: [16384]u8
	for {
		n, err := linux.read(fds[0], buf[:])
		if err == .EINTR { continue }
		if err != .NONE || n <= 0 { break }
		append(&data, ..buf[:n])
	}
	linux.close(fds[0])
	emit("paste %d", len(data))
	if app.paste == "print" {
		emit("paste_text %s", escape_text(data[:]))
	}
}

data_device_events := wl.Wl_Data_Device_Events {
	data_offer = proc(obj: ^wl.Object, id: ^wl.Object) {
		id.handlers = &data_offer_events
		for m in app.offer_mimes { delete(m) }
		clear(&app.offer_mimes)
		app.offer_src_actions = 0
	},
	selection = proc(obj: ^wl.Object, offer: ^wl.Object) {
		if !app.primary {
			receive_selection(offer)
		}
	},
	enter = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object, x, y: wl.Fixed, id: ^wl.Object) {
		if app.drop_mode == "" {
			return
		}
		app.dnd_offer = id
		app.dnd_mime = ""
		emit("drop_enter %d %d %s actions=%d", wl.fixed_to_int(x), wl.fixed_to_int(y), strings.join(app.offer_mimes[:], ",", context.temp_allocator), app.offer_src_actions)
		if id == nil {
			return
		}
		if app.drop_mode != "reject" {
			for m in app.offer_mimes {
				if m == "text/plain;charset=utf-8" || m == "text/uri-list" || m == "application/x-autode-test" {
					app.dnd_mime = strings.clone(m)
					break
				}
			}
		}
		wl.wl_data_offer_accept(id, serial, app.dnd_mime)
		switch app.drop_mode {
		case "accept": wl.wl_data_offer_set_actions(id, 3, 1)
		case "move":   wl.wl_data_offer_set_actions(id, 3, 2)
		case:          wl.wl_data_offer_set_actions(id, 0, 0)
		}
	},
	leave = proc(obj: ^wl.Object) {
		if app.drop_mode == "" {
			return
		}
		emit("drop_leave")
		if app.dnd_offer != nil {
			wl.wl_data_offer_destroy(app.dnd_offer)
			app.dnd_offer = nil
		}
	},
	motion = proc(obj: ^wl.Object, time: u32, x, y: wl.Fixed) {
		if app.drop_mode != "" {
			emit("drop_motion %d %d", wl.fixed_to_int(x), wl.fixed_to_int(y))
		}
	},
	drop = proc(obj: ^wl.Object) {
		offer := app.dnd_offer
		if app.drop_mode == "" || offer == nil {
			return
		}
		app.dnd_offer = nil
		fds: [2]linux.Fd
		if linux.pipe2(&fds, {.CLOEXEC}) != .NONE {
			emit("error pipe")
			return
		}
		wl.wl_data_offer_receive(offer, app.dnd_mime, fds[1])
		wl.connection_flush(app.conn)
		linux.close(fds[1])
		data := read_all(fds[0])
		emit("drop_data %s %s", app.dnd_mime, escape_text(data))
		wl.wl_data_offer_finish(offer)
		wl.wl_data_offer_destroy(offer)
	},
}

// Read a pipe to EOF (blocking: the compositor or the source writes asynchronously).
read_all :: proc(fd: linux.Fd) -> []u8 {
	data := make([dynamic]u8, context.temp_allocator)
	buf: [16384]u8
	for {
		n, err := linux.read(fd, buf[:])
		if err == .EINTR { continue }
		if err != .NONE || n <= 0 { break }
		append(&data, ..buf[:n])
	}
	linux.close(fd)
	return data[:]
}

// Newline as \n, carriage return as \r, backslash as \\.
escape_text :: proc(data: []u8) -> string {
	b := strings.builder_make(0, len(data) + 16, context.temp_allocator)
	for c in data {
		switch c {
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case:      strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// --drag: start a drag from the press with this serial.
start_drag :: proc(serial: u32) {
	src := wl.wl_data_device_manager_create_data_source(app.ddm)
	src.handlers = &drag_source_events
	for m in ([]string{"text/plain;charset=utf-8", "text/plain", "UTF8_STRING"}) {
		wl.wl_data_source_offer(src, m)
	}
	wl.wl_data_source_set_actions(src, 3) // copy | move
	icon := wl.wl_compositor_create_surface(app.compositor)
	wl.wl_data_device_start_drag(app.dd, src, app.surface, icon, serial)
	// Like GTK: the icon gets its buffer after start_drag gave it the role.
	size :: 16
	fd, _ := linux.memfd_create("autode-test-icon", {.CLOEXEC})
	defer linux.close(fd)
	linux.ftruncate(fd, size * size * 4)
	ptr, _ := linux.mmap(0, size * size * 4, {.READ, .WRITE}, {.SHARED}, fd, 0)
	px := ([^]u32)(ptr)[:size * size]
	for i in 0 ..< size * size {
		px[i] = 0xffff00ff
	}
	linux.munmap(ptr, size * size * 4)
	pool := wl.wl_shm_create_pool(app.shm, fd, size * size * 4)
	buf := wl.wl_shm_pool_create_buffer(pool, 0, size, size, size * 4, u32(wl.Wl_Shm_Format.argb8888))
	wl.wl_shm_pool_destroy(pool)
	buf.handlers = &buffer_events
	wl.wl_surface_attach(icon, buf, 0, 0)
	wl.wl_surface_offset(icon, -8, -8)
	wl.wl_surface_damage_buffer(icon, 0, 0, size, size)
	wl.wl_surface_commit(icon)
	emit("drag_start")
}

drag_source_events := wl.Wl_Data_Source_Events {
	target = proc(obj: ^wl.Object, mime_type: string) {
		emit("drag_target %s", mime_type == "" ? "null" : mime_type)
	},
	send = proc(obj: ^wl.Object, mime_type: string, fd: linux.Fd) {
		rest := transmute([]u8)app.drag_text
		for len(rest) > 0 {
			n, err := linux.write(fd, rest)
			if err == .EINTR { continue }
			if err != .NONE || n <= 0 { break }
			rest = rest[n:]
		}
		linux.close(fd)
		emit("drag_send %s", mime_type)
	},
	cancelled = proc(obj: ^wl.Object) {
		emit("drag_cancelled")
		wl.wl_data_source_destroy(obj)
	},
	dnd_drop_performed = proc(obj: ^wl.Object) {
		emit("drag_drop_performed")
	},
	dnd_finished = proc(obj: ^wl.Object) {
		emit("drag_finished")
		wl.wl_data_source_destroy(obj)
	},
	action = proc(obj: ^wl.Object, dnd_action: u32) {
		emit("drag_action %d", dnd_action)
	},
}

COPY_MIMES := []string{"text/plain;charset=utf-8", "text/plain", "UTF8_STRING"}

data_source_events := wl.Wl_Data_Source_Events {
	send = send_copy_text,
	cancelled = proc(obj: ^wl.Object) {
		emit("copy_cancelled")
		wl.wl_data_source_destroy(obj)
	},
}

primary_source_events := wl.Zwp_Primary_Selection_Source_V1_Events {
	send = send_copy_text,
	cancelled = proc(obj: ^wl.Object) {
		emit("copy_cancelled")
		wl.zwp_primary_selection_source_v1_destroy(obj)
	},
}

// send of a --copy source: write the text.
send_copy_text :: proc(obj: ^wl.Object, mime_type: string, fd: linux.Fd) {
	// Blocking write is fine: the compositor reads asynchronously.
	rest := transmute([]u8)app.copy_text
	for len(rest) > 0 {
		n, err := linux.write(fd, rest)
		if err == .EINTR { continue }
		if err != .NONE || n <= 0 { break }
		rest = rest[n:]
	}
	linux.close(fd)
	emit("copy_send %s", mime_type)
}

data_offer_events := wl.Wl_Data_Offer_Events {
	offer = proc(obj: ^wl.Object, mime_type: string) {
		append(&app.offer_mimes, strings.clone(mime_type))
	},
	source_actions = proc(obj: ^wl.Object, source_actions: u32) {
		app.offer_src_actions = source_actions
	},
	action = proc(obj: ^wl.Object, dnd_action: u32) {
		if app.drop_mode != "" {
			emit("drop_offer_action %d", dnd_action)
		}
	},
}

buffer_events := wl.Wl_Buffer_Events {
	release = proc(obj: ^wl.Object) {
		wl.wl_buffer_destroy(obj)
	},
}

feedback_events := wl.Zwp_Linux_Dmabuf_Feedback_V1_Events {
	format_table = proc(obj: ^wl.Object, fd: linux.Fd, size: u32) {
		linux.close(fd)
	},
	main_device = proc(obj: ^wl.Object, device: []u8) {
		dev: u64
		copy(([^]u8)(&dev)[:size_of(dev)], device)
		emit("main_device %d", dev)
	},
}

// The mapping stays until the process exits.
map_file :: proc(path: string) {
	fd, err := linux.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
	if err == .NONE {
		_, err = linux.mmap(0, 4096, {.READ}, {.PRIVATE}, fd, 0)
		linux.close(fd)
	}
	if err != .NONE {
		fmt.eprintfln("test_client: cannot map %s: %v", path, err)
		os.exit(1)
	}
}

main :: proc() {
	app.width = 320
	app.height = 240
	app.title = "Auto DE Test Client"
	app.scale = 1
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch {
		case args[i] == "--size" && i + 1 < len(args):
			i += 1
			parts := strings.split(args[i], "x")
			if len(parts) == 2 {
				app.width, _ = strconv.parse_int(parts[0])
				app.height, _ = strconv.parse_int(parts[1])
			}
		case args[i] == "--blink" && i + 1 < len(args):
			i += 1
			app.blink_ms, _ = strconv.parse_int(args[i])
		case args[i] == "--animate":
			app.animate = true
		case args[i] == "--feedback":
			app.feedback = true
		case args[i] == "--map-file" && i + 1 < len(args):
			i += 1
			map_file(args[i])
		case args[i] == "--subsurface":
			app.with_sub = true
		case args[i] == "--csd":
			app.csd = true
		case args[i] == "--paste" && i + 1 < len(args):
			i += 1
			app.paste = args[i]
		case args[i] == "--copy" && i + 1 < len(args):
			i += 1
			app.copy_text = args[i]
			app.has_copy = true
		case args[i] == "--primary":
			app.primary = true
		case args[i] == "--drag" && i + 1 < len(args):
			i += 1
			app.drag_text = args[i]
			app.has_drag = true
		case args[i] == "--drop" && i + 1 < len(args):
			i += 1
			app.drop_mode = args[i]
		case args[i] == "--scale" && i + 1 < len(args):
			i += 1
			app.scale, _ = strconv.parse_int(args[i])
			app.scale = max(app.scale, 1)
		case args[i] == "--fractional":
			app.fractional = true
		case args[i] == "--auto-scale":
			app.auto_scale = true
		case args[i] == "--popup":
			app.popup_mode = true
		case args[i] == "--fullscreen" && i + 1 < len(args):
			i += 1
			app.fullscreen = args[i]
		case args[i] == "--title" && i + 1 < len(args):
			i += 1
			app.title = args[i]
		}
	}

	conn, ok := wl.connect_display()
	if !ok {
		fmt.eprintln("test_client: cannot connect to the Wayland display")
		os.exit(1)
	}
	app.conn = conn
	conn.debug = os.get_env("AUTODE_TEST_DEBUG", context.temp_allocator) != ""
	registry := wl.wl_display_get_registry(conn.display)
	registry.handlers = &registry_events
	if !wl.connection_roundtrip(conn) {
		fmt.eprintln("test_client: roundtrip failed:", conn.error_message)
		os.exit(1)
	}
	if app.compositor == nil || app.shm == nil || app.wm_base == nil {
		fmt.eprintln("test_client: missing wl_compositor, wl_shm or xdg_wm_base")
		os.exit(1)
	}

	if app.primary && (app.paste != "" || app.has_copy) {
		if app.psm == nil || app.seat == nil {
			fmt.eprintln("test_client: --primary needs zwp_primary_selection_device_manager_v1 and wl_seat")
			os.exit(1)
		}
		pd := wl.zwp_primary_selection_device_manager_v1_get_device(app.psm, app.seat)
		pd.handlers = &primary_device_events
		if app.has_copy {
			src := wl.zwp_primary_selection_device_manager_v1_create_source(app.psm)
			src.handlers = &primary_source_events
			for m in COPY_MIMES {
				wl.zwp_primary_selection_source_v1_offer(src, m)
			}
			wl.zwp_primary_selection_device_v1_set_selection(pd, src, 0)
			emit("copy_set")
		}
	}
	if (app.paste != "" || app.has_copy || app.has_drag || app.drop_mode != "") && app.ddm != nil && app.seat != nil {
		dd := wl.wl_data_device_manager_get_data_device(app.ddm, app.seat)
		dd.handlers = &data_device_events
		app.dd = dd
		if app.has_copy && !app.primary {
			src := wl.wl_data_device_manager_create_data_source(app.ddm)
			src.handlers = &data_source_events
			for m in COPY_MIMES {
				wl.wl_data_source_offer(src, m)
			}
			// No input serial: autode does not check it.
			wl.wl_data_device_set_selection(dd, src, 0)
			emit("copy_set")
		}
	}

	app.surface = wl.wl_compositor_create_surface(app.compositor)
	app.surface.handlers = &surface_events
	if app.fractional {
		if app.frac_mgr == nil || app.viewporter == nil {
			fmt.eprintln("test_client: --fractional needs wp_fractional_scale_manager_v1 and wp_viewporter")
			os.exit(1)
		}
		fs := wl.wp_fractional_scale_manager_v1_get_fractional_scale(app.frac_mgr, app.surface)
		fs.handlers = &fractional_scale_events
		app.viewport = wl.wp_viewporter_get_viewport(app.viewporter, app.surface)
	}
	app.xdg = wl.xdg_wm_base_get_xdg_surface(app.wm_base, app.surface)
	app.xdg.handlers = &xdg_surface_events
	app.toplevel = wl.xdg_surface_get_toplevel(app.xdg)
	app.toplevel.handlers = &toplevel_events
	wl.xdg_toplevel_set_title(app.toplevel, app.title)
	wl.xdg_toplevel_set_app_id(app.toplevel, "autode.test")
	if app.deco_mgr != nil && !app.csd {
		deco := wl.zxdg_decoration_manager_v1_get_toplevel_decoration(app.deco_mgr, app.toplevel)
		wl.zxdg_toplevel_decoration_v1_set_mode(deco, u32(wl.Zxdg_Toplevel_Decoration_V1_Mode.server_side))
	}
	if app.fullscreen != "" {
		wl.connection_roundtrip(conn) // the wl_output names
		target: ^wl.Object
		for o in app.outputs {
			if output_name(o) == app.fullscreen {
				target = o
			}
		}
		if target == nil && app.fullscreen != "any" {
			fmt.eprintln("test_client: no output", app.fullscreen)
			os.exit(1)
		}
		wl.xdg_toplevel_set_fullscreen(app.toplevel, target)
	}
	wl.wl_surface_commit(app.surface)
	emit("ready")

	app.running = true
	for app.running {
		if flushed, _ := wl.connection_flush(conn); !flushed { break }
		if !wl.connection_read(conn, blocking = true) { break }
		if !wl.connection_dispatch(conn) { break }
		free_all(context.temp_allocator)
	}
	if conn.error_message != "" {
		fmt.eprintln("test_client:", conn.error_message)
		os.exit(1)
	}
}
