package server

// Nested backend: show the session on the user's own Wayland desktop, one host window
// per output (milestone 11.4), to watch tests live or, with input on, to use the session.
//
// Each host window ("view") has a control strip at the top (zoom 100% / 50%, the input
// toggle, the output's name, size and scale) and below it the session image, scaled to
// fit the window with its aspect ratio kept (letterboxed). The image is a subsurface
// with a wp_viewport, so the host compositor scales it: the host buffer stays the
// output's physical framebuffer and a resize costs no CPU. The strip is drawn on the
// toplevel surface at the host's preferred buffer scale. Neither is part of the
// session framebuffer, so screenshots and recordings never show them.
//
// The host seat is always bound. With input on, host pointer events on the image and
// host keys go into the session (--interactive starts with it on, --nested with it
// off); with input off, the automation pointer is drawn into the image instead.
//
// Single mode (--nested=single, 11.5) has one host window that shows one output at a
// time: the strip gets ◀ / ▶ to switch, and names the output the pointer is on when it
// is not the shown one. The view never switches by itself; the user or view {output}
// decides. The window size follows the shown output (its zoom size).
//
// A host without wp_viewporter or wl_subcompositor gets fixed-size windows of the
// output's logical size, without strip or zoom (the image is the toplevel surface).

import "core:fmt"
import "core:math"
import "core:os"
import "core:sys/linux"
import "autode:render"
import wl "autode:wl"

STRIP_H :: 24 // control strip height, logical host pixels
VIEW_MIN_W :: 160
VIEW_MIN_H :: STRIP_H + 90
LETTERBOX :: u32(0xff404040) // the window area beside the image

// An shm buffer on the host. Strip buffers are one-shot: freed when the host releases
// them (strip_of != nil). Image buffers are reused.
Host_Buffer :: struct {
	obj:      ^wl.Object,
	pixels:   []u32,
	w, h:     int,
	mem:      rawptr,
	size:     uint,
	busy:     bool,
	strip_of: ^Nested_View,
}

Nested_View :: struct {
	output:        ^Output,
	surface:       ^wl.Object, // the host toplevel's surface: strip and letterbox (with fit)
	xdg:           ^wl.Object,
	toplevel:      ^wl.Object,
	image:         ^wl.Object, // the session image: a subsurface of surface (== surface without fit)
	subsurface:    ^wl.Object,
	viewport:      ^wl.Object, // on image: the fit (or the logical size at a fractional scale without fit)
	frame_cb:      ^wl.Object,
	configured:    bool,
	cfg_w, cfg_h:  int,  // the pending xdg_toplevel.configure size
	cfg_forced:    bool, // ... with a state that fixes the size (maximized, fullscreen, tiled)
	last_cfg_w:    int,  // the size of the configure before (a repeat does not undo a zoom)
	last_cfg_h:    int,
	win_w, win_h:  int,  // the host window, logical
	fit:           render.Rect, // the image in the window, logical
	buffer_scale:  int,  // host preferred buffer scale, for the strip
	buffers:       [2]^Host_Buffer, // image buffers, the output's physical size
	strip_bufs:    [dynamic]^Host_Buffer,
	frame_pending: bool,
	last_frame:    u64,
	last_px:       f64,
	last_py:       f64,
	pressed:       Maybe(Strip_Button), // a strip button held down by the host pointer
}

Strip_Button :: enum {
	Zoom_100,
	Zoom_50,
	Input,
	Prev, // single mode: the output before
	Next, // single mode: the output after
}

Nested_Part :: enum {
	None,
	Image,
	Strip,
	Letterbox,
}

Nested :: struct {
	active:        bool,
	input:         bool, // host input goes to the session
	fit:           bool, // the host has wp_viewporter and wl_subcompositor: strip, zoom, resize
	strip:         bool, // show the control strip
	single:        bool, // one view that shows one output at a time
	pointer_output: ^Output, // single mode: the pointer's output as the strip shows it
	zoom:          f64,  // the zoom the windows were last sized for
	conn:          ^wl.Connection,
	watch:         Watch,
	compositor:    ^wl.Object,
	shm:           ^wl.Object,
	wm_base:       ^wl.Object,
	seat:          ^wl.Object,
	deco_mgr:      ^wl.Object,
	viewporter:    ^wl.Object,
	subcompositor: ^wl.Object,
	cursor_shape:  ^wl.Object, // wp_cursor_shape_manager_v1, or nil
	cursor_device: ^wl.Object,
	views:         [dynamic]^Nested_View,
	focus:         ^Nested_View, // the view under the host pointer
	focus_part:    Nested_Part,
	ptr_x, ptr_y:  f64, // host pointer, local to the focused surface
	host_keys:     [dynamic]u32, // keys pressed into the session through the host
	host_buttons:  [dynamic]u32, // buttons pressed into the session through the host
	scroll_acc_x:  f64,
	scroll_acc_y:  f64,
}

nested: Nested

nested_init :: proc(interactive, single: bool) -> bool {
	host := os.get_env("WAYLAND_DISPLAY", context.temp_allocator)
	if host == "" {
		log("--nested needs a host Wayland session (WAYLAND_DISPLAY is not set)")
		return false
	}
	if host == srv.display_name {
		log("--nested: refusing to nest inside ourselves")
		return false
	}
	conn, ok := wl.connect_display(host)
	if !ok {
		log("--nested: cannot connect to host display %s", host)
		return false
	}
	nested.conn = conn
	nested.input = interactive
	nested.single = single
	nested.strip = true
	nested.zoom = 1
	registry := wl.wl_display_get_registry(conn.display)
	registry.handlers = &nested_registry_events
	if !wl.connection_roundtrip(conn) {
		log("--nested: host roundtrip failed: %s", conn.error_message)
		return false
	}
	if nested.compositor == nil || nested.shm == nil || nested.wm_base == nil {
		log("--nested: host lacks wl_compositor, wl_shm or xdg_wm_base")
		return false
	}
	nested.fit = nested.viewporter != nil && nested.subcompositor != nil
	if err := nested_check_scale(primary_output().scale120); err != "" {
		log("%s", err)
		return false
	}
	for o in srv.outputs {
		if !nested_view_open(o) {
			return false
		}
		if single {
			break // the primary output first
		}
	}
	if !wl.connection_roundtrip(conn) {
		return false
	}
	nested.watch = Watch{fd = conn.fd, callback = on_nested_event}
	flags, _ := linux.fcntl(conn.fd, linux.F_GETFL)
	linux.fcntl(conn.fd, linux.F_SETFL, flags + {.NONBLOCK})
	loop_add(&srv.loop, &nested.watch, {.IN})
	nested.active = true
	return true
}

// Whether the host can show the session at a scale. With fit the viewport scales any
// buffer. Without it, a fractional scale needs a wp_viewport and an integer scale above
// 1 needs wl_surface.set_buffer_scale (v3).
nested_check_scale :: proc(scale120: int) -> string {
	if nested.fit {
		return ""
	}
	if scale120 % render.SCALE_1 != 0 {
		if nested.viewporter == nil {
			return "nested fractional scale needs wp_viewporter on the host"
		}
	} else if scale120 != render.SCALE_1 && nested.compositor.version < 3 {
		return "nested scale needs wl_compositor v3 on the host"
	}
	return ""
}

nested_view_of :: proc(o: ^Output) -> ^Nested_View {
	for v in nested.views {
		if v.output == o {
			return v
		}
	}
	return nil
}

// Open the host window of an output (at startup, and for output_add).
nested_view_open :: proc(o: ^Output) -> bool {
	v := new(Nested_View)
	v.output = o
	v.buffer_scale = 1
	v.last_frame = max(u64)
	v.surface = wl.wl_compositor_create_surface(nested.compositor)
	v.surface.data = v
	v.surface.handlers = &nested_surface_events
	v.xdg = wl.xdg_wm_base_get_xdg_surface(nested.wm_base, v.surface)
	v.xdg.data = v
	v.xdg.handlers = &nested_xdg_surface_events
	v.toplevel = wl.xdg_surface_get_toplevel(v.xdg)
	v.toplevel.data = v
	v.toplevel.handlers = &nested_toplevel_events
	wl.xdg_toplevel_set_title(v.toplevel, nested_title(o))
	wl.xdg_toplevel_set_app_id(v.toplevel, "autode")
	if nested.deco_mgr != nil {
		deco := wl.zxdg_decoration_manager_v1_get_toplevel_decoration(nested.deco_mgr, v.toplevel)
		wl.zxdg_toplevel_decoration_v1_set_mode(deco, u32(wl.Zxdg_Toplevel_Decoration_V1_Mode.server_side))
	}
	if nested.fit {
		v.image = wl.wl_compositor_create_surface(nested.compositor)
		v.subsurface = wl.wl_subcompositor_get_subsurface(nested.subcompositor, v.image, v.surface)
		wl.wl_subsurface_set_desync(v.subsurface) // image frames do not wait for the strip
		v.viewport = wl.wp_viewporter_get_viewport(nested.viewporter, v.image)
		wl.xdg_toplevel_set_min_size(v.toplevel, VIEW_MIN_W, VIEW_MIN_H)
	} else {
		v.image = v.surface
		nested_fixed_size(v)
	}
	wl.wl_surface_commit(v.surface)
	append(&nested.views, v)
	if !nested_view_buffers(v) {
		log("nested: cannot make host buffers")
		return false
	}
	return true
}

nested_title :: proc(o: ^Output) -> string {
	return fmt.tprintf("Auto DE (%s, %s)", srv.display_name, o.name)
}

// An output was added (output_add): its own host window, except in single mode.
nested_output_added :: proc(o: ^Output) {
	if !nested.single && !nested_view_open(o) {
		log("nested: cannot open a host window for %s", o.name)
	}
}

// An output is about to be removed (output_remove): its window closes; in single mode a
// view that shows it shows the primary output instead.
nested_output_removed :: proc(o: ^Output) {
	if nested.single {
		if v := nested_view_of(o); v != nil {
			nested_view_show(v, primary_output())
		}
		if nested.pointer_output == o {
			nested.pointer_output = nil
		}
		return
	}
	nested_view_close(o)
}

// Single mode: show another output in the view. The window takes the new output's zoom
// size (unless the host fixes it), and the image buffers its physical size.
nested_view_show :: proc(v: ^Nested_View, o: ^Output) {
	if v.output == o {
		return
	}
	v.output = o
	wl.xdg_toplevel_set_title(v.toplevel, nested_title(o))
	if nested.fit && !v.cfg_forced {
		v.win_w, v.win_h = nested_zoom_size(v, nested.zoom)
	}
	nested_output_changed(o)
}

// Single mode: the output before or after the shown one (wrapping around).
@(private = "file")
nested_view_step :: proc(v: ^Nested_View, step: int) {
	n := len(srv.outputs)
	for o, i in srv.outputs {
		if o == v.output {
			nested_view_show(v, srv.outputs[(i + step + n) % n])
			return
		}
	}
}

// Close the host window of an output (output_remove). Closing it from the host instead
// ends the session.
nested_view_close :: proc(o: ^Output) {
	v := nested_view_of(o)
	if v == nil {
		return
	}
	for x, i in nested.views {
		if x == v {
			ordered_remove(&nested.views, i)
			break
		}
	}
	if nested.focus == v {
		nested.focus, nested.focus_part = nil, .None
	}
	if v.frame_cb != nil {
		v.frame_cb.data = nil
	}
	nested_free_buffers(v)
	for b in v.strip_bufs {
		host_buffer_destroy(b)
	}
	delete(v.strip_bufs)
	if v.viewport != nil {
		wl.wp_viewport_destroy(v.viewport)
	}
	if v.subsurface != nil {
		wl.wl_subsurface_destroy(v.subsurface)
		wl.wl_surface_destroy(v.image)
	}
	wl.xdg_toplevel_destroy(v.toplevel)
	wl.xdg_surface_destroy(v.xdg)
	wl.wl_surface_destroy(v.surface)
	free(v)
}

// An output changed its size, position or scale (output_configure, set_scale): new
// image buffers of its physical size, and the fit or the fixed size again.
nested_output_changed :: proc(o: ^Output) {
	v := nested_view_of(o)
	if v == nil {
		return
	}
	nested_free_buffers(v)
	if !nested_view_buffers(v) {
		log("nested: cannot make host buffers")
		srv.quit = true
		return
	}
	if nested.fit {
		if v.configured {
			nested_view_layout(v)
		}
	} else {
		nested_fixed_size(v)
		wl.wl_surface_commit(v.surface) // the new size applies with the next buffer
	}
	v.last_frame = max(u64) // force a present
}

// The scale changed (set_scale): every view.
nested_rebuild :: proc() {
	for v in nested.views {
		nested_output_changed(v.output)
	}
}

// Without fit: the window has the output's logical size; a physical buffer with buffer
// scale N, or at a fractional scale a viewport destination, keeps it so. Pending state:
// applies with the next commit, together with a buffer of the new size.
@(private = "file")
nested_fixed_size :: proc(v: ^Nested_View) {
	o := v.output
	wl.xdg_toplevel_set_min_size(v.toplevel, i32(o.rect.w), i32(o.rect.h))
	wl.xdg_toplevel_set_max_size(v.toplevel, i32(o.rect.w), i32(o.rect.h))
	v.win_w, v.win_h = o.rect.w, o.rect.h
	v.fit = {0, 0, o.rect.w, o.rect.h}
	if o.scale120 % render.SCALE_1 != 0 {
		if nested.compositor.version >= 3 {
			wl.wl_surface_set_buffer_scale(v.surface, 1)
		}
		if v.viewport == nil {
			v.viewport = wl.wp_viewporter_get_viewport(nested.viewporter, v.surface)
		}
		wl.wp_viewport_set_destination(v.viewport, i32(o.rect.w), i32(o.rect.h))
		return
	}
	if v.viewport != nil {
		wl.wp_viewport_destroy(v.viewport)
		v.viewport = nil
	}
	if nested.compositor.version >= 3 {
		wl.wl_surface_set_buffer_scale(v.surface, i32(o.scale120 / render.SCALE_1))
	}
}

// ---------------------------------------------------------------------------
// Host buffers
// ---------------------------------------------------------------------------

@(private = "file")
host_buffer_make :: proc(w, h: int) -> ^Host_Buffer {
	stride := w * 4
	size := stride * h
	fd, err := linux.memfd_create("autode-nested", {.CLOEXEC})
	if err != .NONE {
		return nil
	}
	defer linux.close(fd)
	linux.ftruncate(fd, i64(size))
	ptr, merr := linux.mmap(0, uint(size), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if merr != .NONE {
		return nil
	}
	b := new(Host_Buffer)
	b.w, b.h = w, h
	b.mem, b.size = ptr, uint(size)
	b.pixels = ([^]u32)(ptr)[:w * h]
	pool := wl.wl_shm_create_pool(nested.shm, fd, i32(size))
	b.obj = wl.wl_shm_pool_create_buffer(pool, 0, i32(w), i32(h), i32(stride), u32(wl.Wl_Shm_Format.xrgb8888))
	b.obj.data = b
	b.obj.handlers = &nested_buffer_events
	wl.wl_shm_pool_destroy(pool)
	return b
}

@(private = "file")
host_buffer_destroy :: proc(b: ^Host_Buffer) {
	b.obj.data = nil // a release that is under way must not touch it
	wl.wl_buffer_destroy(b.obj)
	linux.munmap(b.mem, b.size)
	free(b)
}

@(private = "file")
nested_view_buffers :: proc(v: ^Nested_View) -> bool {
	for &b in v.buffers {
		b = host_buffer_make(v.output.phys_w, v.output.phys_h)
		if b == nil {
			return false
		}
	}
	return true
}

@(private = "file")
nested_free_buffers :: proc(v: ^Nested_View) {
	for &b in v.buffers {
		if b != nil {
			host_buffer_destroy(b)
			b = nil
		}
	}
}

nested_buffer_events := wl.Wl_Buffer_Events {
	release = proc(obj: ^wl.Object) {
		b := (^Host_Buffer)(obj.data)
		if b == nil {
			return
		}
		b.busy = false
		if v := b.strip_of; v != nil {
			for x, i in v.strip_bufs {
				if x == b {
					ordered_remove(&v.strip_bufs, i)
					break
				}
			}
			host_buffer_destroy(b)
		}
	},
}

// ---------------------------------------------------------------------------
// Layout: the window, the strip and the fit
// ---------------------------------------------------------------------------

strip_h :: proc() -> int {
	return nested.strip ? STRIP_H : 0
}

// The window size of a view at a zoom: the output scaled, plus the strip.
@(private = "file")
nested_zoom_size :: proc(v: ^Nested_View, zoom: f64) -> (int, int) {
	o := v.output.rect
	w := max(int(math.round(f64(o.w) * zoom)), VIEW_MIN_W)
	h := max(int(math.round(f64(o.h) * zoom)) + strip_h(), VIEW_MIN_H)
	return w, h
}

// The image fit into the window below the strip: aspect ratio kept, centered.
nested_fit_rect :: proc(out_w, out_h, win_w, win_h, top: int) -> render.Rect {
	aw, ah := max(win_w, 1), max(win_h - top, 1)
	w, h := aw, ah
	if aw * out_h <= ah * out_w {
		h = max(aw * out_h / out_w, 1)
	} else {
		w = max(ah * out_w / out_h, 1)
	}
	return {(aw - w) / 2, top + (ah - h) / 2, w, h}
}

// Apply the window size: draw the strip and letterbox, place and scale the image.
@(private = "file")
nested_view_layout :: proc(v: ^Nested_View) {
	o := v.output.rect
	v.fit = nested_fit_rect(o.w, o.h, v.win_w, v.win_h, strip_h())
	wl.wl_subsurface_set_position(v.subsurface, i32(v.fit.x), i32(v.fit.y)) // with the parent's commit
	wl.wp_viewport_set_destination(v.viewport, i32(v.fit.w), i32(v.fit.h))
	wl.wl_surface_commit(v.image)
	nested_draw_strip(v)
}

@(private = "file")
strip_button_rect :: proc(b: Strip_Button) -> render.Rect {
	switch b {
	case .Zoom_100: return {4, 3, 38, 18}
	case .Zoom_50:  return {44, 3, 32, 18}
	case .Input:    return {78, 3, 46, 18}
	case .Prev:     return {128, 3, 18, 18}
	case .Next:     return {148, 3, 18, 18}
	}
	return {}
}

// The buttons the strip shows: the output switcher only in single mode.
@(private = "file")
strip_has :: proc(b: Strip_Button) -> bool {
	return nested.single || (b != .Prev && b != .Next)
}

@(private = "file")
strip_button_at :: proc(x, y: f64) -> Maybe(Strip_Button) {
	for b in Strip_Button {
		if strip_has(b) && render.rect_contains(strip_button_rect(b), int(x), int(y)) {
			return b
		}
	}
	return nil
}

// Draw the toplevel surface (the strip on top, the letterbox color elsewhere) at the
// host's buffer scale, attach it and commit.
@(private = "file")
nested_draw_strip :: proc(v: ^Nested_View) {
	s := max(v.buffer_scale, 1)
	b := host_buffer_make(v.win_w * s, v.win_h * s)
	if b == nil {
		return
	}
	b.strip_of = v
	append(&v.strip_bufs, b)
	img := render.Image{width = b.w, height = b.h, pixels = b.pixels}
	cv := render.canvas_make(&img, s * render.SCALE_1)
	render.fill_rect(cv, render.Rect{0, 0, v.win_w, v.win_h}, LETTERBOX)
	if nested.strip {
		render.fill_rect(cv, render.Rect{0, 0, v.win_w, STRIP_H}, render.C_FACE)
		render.fill_rect(cv, render.Rect{0, STRIP_H - 1, v.win_w, 1}, render.C_SHADOW)
		labels := [Strip_Button]string{.Zoom_100 = "100%", .Zoom_50 = "50%", .Input = "Input", .Prev = "", .Next = ""}
		for btn in Strip_Button {
			if !strip_has(btn) {
				continue
			}
			r := strip_button_rect(btn)
			held := v.pressed == btn
			down := held || (btn == .Input && nested.input)
			render.fill_rect(cv, r, render.C_FACE)
			render.draw_bevel(cv, r, down ? .Sunken : .Raised)
			tw := render.text_width(FONT, labels[btn])
			d := down ? 1 : 0
			render.draw_text(cv, btn == .Input && nested.input ? FONT_BOLD : FONT, r.x + (r.w - tw) / 2 + d,
				r.y + (r.h - FONT.height) / 2 + d, labels[btn], render.C_BLACK, r)
			if btn == .Prev || btn == .Next {
				// A black triangle, 4 rows, pointing left or right.
				cx, cy := r.x + r.w / 2 + d, r.y + r.h / 2 + d
				for i in 0 ..< 4 {
					x := btn == .Prev ? cx - 2 + i : cx + 1 - i
					render.fill_rect(cv, render.Rect{x, cy - i, 1, 2 * i + 1}, render.C_BLACK)
				}
			}
		}
		o := v.output
		info := fmt.tprintf("%s %dx%d @%s", o.name, o.rect.w, o.rect.h, scale_text(o.scale120))
		if po := nested.pointer_output; nested.single && po != nil && po != o {
			// Instead of the size, so a narrow window still shows it.
			info = fmt.tprintf("%s (pointer on %s)", o.name, po.name)
		}
		tx := nested.single ? 172 : 130
		clip := render.Rect{tx, 0, max(v.win_w - tx - 4, 0), STRIP_H}
		render.draw_text(cv, FONT, tx, (STRIP_H - FONT.height) / 2, render.fit_text(FONT, info, clip.w), render.C_BLACK, clip)
	}
	b.busy = true
	if nested.compositor.version >= 3 {
		wl.wl_surface_set_buffer_scale(v.surface, i32(s))
	}
	wl.wl_surface_attach(v.surface, b.obj, 0, 0)
	wl.wl_surface_damage_buffer(v.surface, 0, 0, i32(b.w), i32(b.h))
	wl.wl_surface_commit(v.surface)
}

// Size every view for a zoom (view {zoom}, the strip buttons). A tiling host may keep
// its own size.
nested_set_zoom :: proc(zoom: f64) {
	nested.zoom = zoom
	for v in nested.views {
		v.win_w, v.win_h = nested_zoom_size(v, zoom)
		if v.configured {
			nested_view_layout(v)
		}
	}
}

// Show or hide the strip; the windows grow or shrink by its height, so the image keeps
// its size.
nested_set_strip :: proc(on: bool) {
	if on == nested.strip {
		return
	}
	nested.strip = on
	for v in nested.views {
		v.win_h = max(v.win_h + (on ? STRIP_H : -STRIP_H), VIEW_MIN_H)
		if v.configured {
			nested_view_layout(v)
		}
	}
}

// Turn input forwarding on or off. Off releases the keys and buttons the host pressed
// into the session, so nothing stays stuck.
nested_set_input :: proc(on: bool) {
	if on == nested.input {
		return
	}
	if !on {
		nested_release_host_input()
	}
	nested.input = on
	for v in nested.views {
		v.last_frame = max(u64) // the automation pointer appears or goes
		if v.configured && nested.fit {
			nested_draw_strip(v)
		}
	}
}

@(private = "file")
nested_release_host_input :: proc() {
	for len(nested.host_keys) > 0 {
		keyboard_key(pop(&nested.host_keys), false)
	}
	for len(nested.host_buttons) > 0 {
		pointer_button(pop(&nested.host_buttons), false)
	}
}

// ---------------------------------------------------------------------------
// Frames
// ---------------------------------------------------------------------------

// Called after every loop iteration: push a new frame to each view whose output
// changed (or, with input off, when the automation pointer moved).
nested_tick :: proc() {
	if !nested.active {
		return
	}
	if nested.single {
		// The strip names the pointer's output when it is not the shown one.
		po, _, _ := output_nearest(seat.px, seat.py)
		if po != nested.pointer_output {
			nested.pointer_output = po
			for v in nested.views {
				if v.configured && nested.fit {
					nested_draw_strip(v)
				}
			}
		}
	}
	rendered := false
	for v in nested.views {
		changed := srv.frame_count != v.last_frame ||
			(!nested.input && (seat.px != v.last_px || seat.py != v.last_py))
		if changed && v.configured && !v.frame_pending {
			if !rendered {
				ensure_rendered()
				rendered = true
			}
			nested_present(v)
		}
	}
	if ok, _ := wl.connection_flush(nested.conn); !ok || nested.conn.dead {
		log("nested: lost connection to host display")
		srv.quit = true
	}
}

@(private = "file")
nested_present :: proc(v: ^Nested_View) {
	b: ^Host_Buffer
	for x in v.buffers {
		if x != nil && !x.busy {
			b = x
			break
		}
	}
	if b == nil {
		return
	}
	o := v.output
	copy(b.pixels, o.fb.pixels)
	if !nested.input {
		// The host cursor is elsewhere; show where automation's pointer is.
		img := render.Image{width = b.w, height = b.h, pixels = b.pixels}
		pr := output_phys_rect(o)
		draw_cursor(render.canvas_make(&img, o.scale120, pr.x, pr.y), int(seat.px), int(seat.py))
	}
	b.busy = true
	wl.wl_surface_attach(v.image, b.obj, 0, 0)
	wl.wl_surface_damage_buffer(v.image, 0, 0, i32(b.w), i32(b.h))
	v.frame_cb = wl.wl_surface_frame(v.image)
	v.frame_cb.data = v
	v.frame_cb.handlers = &nested_frame_events
	wl.wl_surface_commit(v.image)
	v.frame_pending = true
	v.last_frame = srv.frame_count
	v.last_px = seat.px
	v.last_py = seat.py
}

nested_frame_events := wl.Wl_Callback_Events {
	done = proc(obj: ^wl.Object, time: u32) {
		if v := (^Nested_View)(obj.data); v != nil {
			v.frame_pending = false
			v.frame_cb = nil
		}
	},
}

on_nested_event :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	if !wl.connection_read(nested.conn) || .HUP in events {
		log("nested: host display closed")
		srv.quit = true
		return
	}
	wl.connection_dispatch(nested.conn)
}

// ---------------------------------------------------------------------------
// Host globals and windows
// ---------------------------------------------------------------------------

nested_registry_events := wl.Wl_Registry_Events {
	global = proc(obj: ^wl.Object, name: u32, interface: string, version: u32) {
		switch interface {
		case "wl_compositor":
			nested.compositor = wl.wl_registry_bind(obj, name, &wl.wl_compositor_interface, min(version, 6))
		case "wl_shm":
			nested.shm = wl.wl_registry_bind(obj, name, &wl.wl_shm_interface, 1)
		case "xdg_wm_base":
			nested.wm_base = wl.wl_registry_bind(obj, name, &wl.xdg_wm_base_interface, 1)
			nested.wm_base.handlers = &nested_wm_base_events
		case "zxdg_decoration_manager_v1":
			nested.deco_mgr = wl.wl_registry_bind(obj, name, &wl.zxdg_decoration_manager_v1_interface, 1)
		case "wp_viewporter":
			nested.viewporter = wl.wl_registry_bind(obj, name, &wl.wp_viewporter_interface, 1)
		case "wl_subcompositor":
			nested.subcompositor = wl.wl_registry_bind(obj, name, &wl.wl_subcompositor_interface, 1)
		case "wp_cursor_shape_manager_v1":
			nested.cursor_shape = wl.wl_registry_bind(obj, name, &wl.wp_cursor_shape_manager_v1_interface, 1)
		case "wl_seat":
			if nested.seat == nil {
				nested.seat = wl.wl_registry_bind(obj, name, &wl.wl_seat_interface, min(version, 5))
				nested.seat.handlers = &nested_seat_events
			}
		}
	},
}

nested_wm_base_events := wl.Xdg_Wm_Base_Events {
	ping = proc(obj: ^wl.Object, serial: u32) { wl.xdg_wm_base_pong(obj, serial) },
}

nested_surface_events := wl.Wl_Surface_Events {
	preferred_buffer_scale = proc(obj: ^wl.Object, factor: i32) {
		v := (^Nested_View)(obj.data)
		if int(factor) != v.buffer_scale && factor >= 1 {
			v.buffer_scale = int(factor)
			if v.configured && nested.fit {
				nested_draw_strip(v)
			}
		}
	},
}

nested_xdg_surface_events := wl.Xdg_Surface_Events {
	configure = proc(obj: ^wl.Object, serial: u32) {
		v := (^Nested_View)(obj.data)
		wl.xdg_surface_ack_configure(obj, serial)
		if nested.fit {
			// A new size from the host (a resize, or a tiled or maximized state) wins over
			// the zoom; a repeat of the size it sent before (with a focus change) does not.
			if v.cfg_w > 0 && v.cfg_h > 0 && (v.cfg_forced || v.cfg_w != v.last_cfg_w || v.cfg_h != v.last_cfg_h) {
				v.win_w, v.win_h = v.cfg_w, v.cfg_h
			}
			v.last_cfg_w, v.last_cfg_h = v.cfg_w, v.cfg_h
			if v.win_w == 0 {
				v.win_w, v.win_h = nested_zoom_size(v, nested.zoom)
			}
			nested_view_layout(v)
		}
		if !v.configured {
			v.configured = true
			v.last_frame = max(u64) // force the first present
		}
	},
}

nested_toplevel_events := wl.Xdg_Toplevel_Events {
	configure = proc(obj: ^wl.Object, width: i32, height: i32, states: []u8) {
		v := (^Nested_View)(obj.data)
		v.cfg_w, v.cfg_h = int(width), int(height)
		v.cfg_forced = false
		for i := 0; i + 4 <= len(states); i += 4 {
			st := (^u32le)(&states[i])^
			switch wl.Xdg_Toplevel_State(st) {
			case .maximized, .fullscreen, .tiled_left, .tiled_right, .tiled_top, .tiled_bottom:
				v.cfg_forced = true
			case .activated, .resizing, .suspended, .constrained_left, .constrained_right, .constrained_top, .constrained_bottom:
			}
		}
	},
	close = proc(obj: ^wl.Object) {
		log("nested window closed: ending session")
		srv.quit = true
	},
}

// ---------------------------------------------------------------------------
// Host input
// ---------------------------------------------------------------------------

nested_seat_events := wl.Wl_Seat_Events {
	capabilities = proc(obj: ^wl.Object, caps: u32) {
		if caps & u32(wl.Wl_Seat_Capability.pointer) != 0 {
			p := wl.wl_seat_get_pointer(obj)
			p.handlers = &nested_pointer_events
			if nested.cursor_shape != nil {
				nested.cursor_device = wl.wp_cursor_shape_manager_v1_get_pointer(nested.cursor_shape, p)
			}
		}
		if caps & u32(wl.Wl_Seat_Capability.keyboard) != 0 {
			k := wl.wl_seat_get_keyboard(obj)
			k.handlers = &nested_keyboard_events
		}
	},
}

// Which view and part a host surface is.
@(private = "file")
nested_part_of :: proc(surface: ^wl.Object, y: f64) -> (^Nested_View, Nested_Part) {
	for v in nested.views {
		if surface == v.image {
			return v, .Image
		}
		if surface == v.surface {
			return v, y < f64(strip_h()) ? .Strip : .Letterbox
		}
	}
	return nil, .None
}

// The host pointer moved on a view: on the image with input on, the session pointer
// follows it, through the fit, into the global logical space.
@(private = "file")
nested_pointer_motion :: proc(x, y: f64) {
	nested.ptr_x, nested.ptr_y = x, y
	v := nested.focus
	if v == nil {
		return
	}
	if v.surface != v.image && nested.focus_part != .Image {
		nested.focus_part = y < f64(strip_h()) ? .Strip : .Letterbox
	}
	if nested.focus_part != .Image || !nested.input || v.fit.w <= 0 || v.fit.h <= 0 {
		return
	}
	o := v.output.rect
	pointer_move_to(f64(o.x) + x * f64(o.w) / f64(v.fit.w), f64(o.y) + y * f64(o.h) / f64(v.fit.h))
}

@(private = "file")
nested_strip_release :: proc(v: ^Nested_View, act: bool) {
	b, held := v.pressed.?
	if !held {
		return
	}
	v.pressed = nil
	if act && strip_button_at(nested.ptr_x, nested.ptr_y) == b {
		switch b {
		case .Zoom_100: nested_set_zoom(1)
		case .Zoom_50:  nested_set_zoom(0.5)
		case .Input:    nested_set_input(!nested.input)
		case .Prev:     nested_view_step(v, -1)
		case .Next:     nested_view_step(v, 1)
		}
	}
	if v.configured {
		nested_draw_strip(v)
	}
}

nested_pointer_events := wl.Wl_Pointer_Events {
	enter = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object, x, y: wl.Fixed) {
		nested.focus, nested.focus_part = nested_part_of(surface, wl.fixed_to_f64(y))
		if nested.cursor_device != nil {
			wl.wp_cursor_shape_device_v1_set_shape(nested.cursor_device, serial, u32(wl.Wp_Cursor_Shape_Device_V1_Shape.default))
		}
		nested_pointer_motion(wl.fixed_to_f64(x), wl.fixed_to_f64(y))
	},
	leave = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object) {
		if v := nested.focus; v != nil {
			nested_strip_release(v, false)
		}
		nested.focus, nested.focus_part = nil, .None
	},
	motion = proc(obj: ^wl.Object, time: u32, x, y: wl.Fixed) {
		nested_pointer_motion(wl.fixed_to_f64(x), wl.fixed_to_f64(y))
	},
	button = proc(obj: ^wl.Object, serial: u32, time: u32, button: u32, state: u32) {
		pressed := state == u32(wl.Wl_Pointer_Button_State.pressed)
		v := nested.focus
		// A release goes where its press went, so a button never stays down.
		if !pressed {
			for b, i in nested.host_buttons {
				if b == button {
					unordered_remove(&nested.host_buttons, i)
					pointer_button(button, false)
					return
				}
			}
			if v != nil {
				nested_strip_release(v, true)
			}
			return
		}
		if v == nil {
			return
		}
		#partial switch nested.focus_part {
		case .Image:
			if nested.input {
				append(&nested.host_buttons, button)
				pointer_button(button, true)
			}
		case .Strip:
			if button == BTN_LEFT {
				if b, ok := strip_button_at(nested.ptr_x, nested.ptr_y).?; ok {
					v.pressed = b
					nested_draw_strip(v)
				}
			}
		}
	},
	axis = proc(obj: ^wl.Object, time: u32, axis: u32, value: wl.Fixed) {
		if nested.focus_part != .Image || !nested.input {
			return
		}
		// ~10-15 units per wheel notch on most hosts
		v := wl.fixed_to_f64(value)
		if axis == u32(wl.Wl_Pointer_Axis.vertical_scroll) {
			nested.scroll_acc_y += v
		} else {
			nested.scroll_acc_x += v
		}
		steps_x := int(nested.scroll_acc_x / 10)
		steps_y := int(nested.scroll_acc_y / 10)
		if steps_x != 0 || steps_y != 0 {
			nested.scroll_acc_x -= f64(steps_x) * 10
			nested.scroll_acc_y -= f64(steps_y) * 10
			pointer_scroll(steps_x, steps_y)
		}
	},
}

nested_keyboard_events := wl.Wl_Keyboard_Events {
	keymap = proc(obj: ^wl.Object, format: u32, fd: linux.Fd, size: u32) {
		linux.close(fd)
	},
	leave = proc(obj: ^wl.Object, serial: u32, surface: ^wl.Object) {
		// Don't leave keys stuck when the host window loses focus.
		for len(nested.host_keys) > 0 {
			keyboard_key(pop(&nested.host_keys), false)
		}
	},
	key = proc(obj: ^wl.Object, serial: u32, time: u32, key: u32, state: u32) {
		if state == u32(wl.Wl_Keyboard_Key_State.pressed) {
			if nested.input {
				append(&nested.host_keys, key)
				keyboard_key(key, true)
			}
			return
		}
		for k, i in nested.host_keys {
			if k == key {
				unordered_remove(&nested.host_keys, i)
				keyboard_key(key, false)
				return
			}
		}
	},
}

// ---------------------------------------------------------------------------
// view {zoom?, input?, strip?}
// ---------------------------------------------------------------------------

View_Output_Info :: struct {
	output: string,
	width:  int, // the host window, logical host pixels
	height: int,
	zoom:   f64, // image pixels per logical session pixel
}

View_Info :: struct {
	mode:    string, // "windows": one host window per output; "single": one for all
	output:  string, // single mode: the shown output ("" in windows mode)
	input:   bool,
	strip:   bool,
	zoom:    f64, // that of the primary output's window
	outputs: []View_Output_Info,
}

@(private = "file")
view_zoom :: proc(v: ^Nested_View) -> f64 {
	if v.output.rect.w <= 0 {
		return 1
	}
	return math.round(f64(v.fit.w) / f64(v.output.rect.w) * 1000) / 1000
}

view_info :: proc() -> View_Info {
	info := View_Info{mode = nested.single ? "single" : "windows", input = nested.input, strip = nested.fit && nested.strip, zoom = 1}
	if nested.single && len(nested.views) > 0 {
		info.output = nested.views[0].output.name
	}
	outs := make([]View_Output_Info, len(nested.views), context.temp_allocator)
	for v, i in nested.views {
		outs[i] = {v.output.name, v.win_w, v.win_h, view_zoom(v)}
		if v.output == primary_output() || nested.single {
			info.zoom = outs[i].zoom
		}
	}
	info.outputs = outs
	return info
}

// view {zoom?, input?, strip?, output?}: zoom (0.1 to 4) sizes every host window to the
// output scaled plus the strip; input turns host input forwarding on or off; strip shows
// or hides the control strip; output (single mode) shows that output. Replies the view
// state.
method_view :: proc(req: ^Request) {
	if !nested.active {
		reply_error(req, "no nested view")
		return
	}
	zoom, has_zoom := param_f64(req, "zoom")
	strip, has_strip := param_bool(req, "strip")
	input, has_input := param_bool(req, "input")
	show, has_show := param_string(req, "output")
	shown: ^Output
	if has_show {
		if !nested.single {
			reply_error(req, "every output has its own window")
			return
		}
		if shown = find_output(show); shown == nil {
			reply_error(req, fmt.tprintf("no output %s", show))
			return
		}
	}
	if (has_zoom || has_strip) && !nested.fit {
		reply_error(req, "host cannot scale the view")
		return
	}
	if has_zoom && !(zoom >= 0.1 && zoom <= 4) {
		reply_error(req, "zoom must be from 0.1 to 4")
		return
	}
	if has_input {
		nested_set_input(input)
	}
	if has_strip {
		nested_set_strip(strip)
	}
	if shown != nil {
		nested_view_show(nested.views[0], shown)
	}
	if has_zoom {
		nested_set_zoom(zoom)
	}
	reply(req, view_info())
}
