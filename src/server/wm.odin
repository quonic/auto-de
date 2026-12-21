package server

import "core:sys/linux"
import "autode:render"
import wl "autode:wl"

TASKBAR_HEIGHT :: 28
CASCADE_START :: 16
CASCADE_STEP :: 24
BORDER :: 4    // window frame thickness
TITLE_H :: 18  // title bar height

cascade_index: int

// Protocol side of a managed window: xdg_toplevel (xdg.odin) or an X11
// window through Xwayland (xwm_window.odin). Code outside the backend files
// uses the window_* procedures below instead of switching on this.
Window_Backend :: union {
	^Xdg_Toplevel,
	^X11_Window,
}

Window :: struct {
	id:          u32,
	backend:     Window_Backend,
	title:       string,
	app_id:      string,
	x, y:        int, // screen position of the window geometry origin
	mapped:      bool,
	placed:      bool,
	activated:   bool,
	maximized:   bool,
	fullscreen:  bool,
	minimized:   bool,
	req_w:       int, // size we asked the client for (0 = client decides)
	req_h:       int,
	min_w, min_h, max_w, max_h: int,
	ssd:         bool, // we draw the frame (server-side decorations)
	resizing:    bool,
	restore:     render.Rect, // content rect before maximize
}

// Surfaces drawn above windows and the taskbar, topmost last. Only xdg popups
// and X11 override-redirect windows (menus, tooltips, dropdowns).
Overlay :: union {
	^Popup,
	^X11_Window, // override-redirect, while mapped
}

window_xdg :: proc(w: ^Window) -> ^Xdg_Toplevel {
	t, _ := w.backend.(^Xdg_Toplevel)
	return t
}

// The window's main surface, or nil if it has none (yet or any more).
window_surface :: proc(w: ^Window) -> ^Surface {
	switch b in w.backend {
	case ^Xdg_Toplevel:
		if b.xdg != nil {
			return b.xdg.surface
		}
	case ^X11_Window:
		return b.surface
	}
	return nil
}

// Window geometry within the main surface (CSD shadows are outside it).
window_geometry :: proc(w: ^Window) -> render.Rect {
	switch b in w.backend {
	case ^Xdg_Toplevel:
		if b.xdg != nil {
			return xdg_geometry(b.xdg)
		}
	case ^X11_Window:
		return xwm_window_geometry(b)
	}
	return {}
}

// Send the current state (size request, activated, maximized, ...) to the client.
window_configure :: proc(w: ^Window) {
	switch b in w.backend {
	case ^Xdg_Toplevel:
		toplevel_send_configure(w)
	case ^X11_Window:
		xwm_window_configure(b)
	}
}

// Ask the client to close the window.
window_close :: proc(w: ^Window) {
	switch b in w.backend {
	case ^Xdg_Toplevel:
		wl.xdg_toplevel_send_close(b.toplevel)
	case ^X11_Window:
		xwm_window_close(b)
	}
}

window_pid :: proc(w: ^Window) -> i32 {
	switch b in w.backend {
	case ^Xdg_Toplevel:
		return b.client.pid
	case ^X11_Window:
		return b.pid
	}
	return 0
}

// "wayland" or "x11" (get_state).
window_backend_name :: proc(w: ^Window) -> string {
	switch _ in w.backend {
	case ^Xdg_Toplevel:
		return "wayland"
	case ^X11_Window:
		return "x11"
	}
	return ""
}

// The window was minimized or restored (X11: WM_STATE Iconic / Normal).
window_minimized_changed :: proc(w: ^Window) {
	switch b in w.backend {
	case ^Xdg_Toplevel:
	case ^X11_Window:
		xwm_window_minimized(b)
	}
}

// Move the window geometry origin to a screen position. Every move goes
// through here, so backends with a real position (X11) can follow.
window_set_position :: proc(w: ^Window, x, y: int) {
	w.x = x
	w.y = y
	if b, is_x11 := w.backend.(^X11_Window); is_x11 {
		xwm_send_geometry(b)
	}
}

// The visible surface of an overlay, or nil if it is not shown.
overlay_surface :: proc(o: Overlay) -> ^Surface {
	switch v in o {
	case ^Popup:
		if v.mapped && v.xdg != nil {
			return v.xdg.surface
		}
	case ^X11_Window:
		if v.surface != nil && v.surface.has_content {
			return v.surface
		}
	}
	return nil
}

// Screen position where a surface's buffer is drawn.
surface_screen_pos :: proc(s: ^Surface) -> (int, int, bool) {
	if s.sub != nil {
		if s.sub.parent == nil {
			return 0, 0, false
		}
		px, py, ok := surface_screen_pos(s.sub.parent)
		return px + s.sub.x, py + s.sub.y, ok
	}
	if s.xdg != nil {
		return xdg_surface_screen_pos(s.xdg)
	}
	if xw := s.xwl_window; xw != nil {
		if xw.window != nil {
			return xw.window.x, xw.window.y, xw.window.mapped
		}
		if xw.in_overlays {
			return logical_from_x(xw.x), logical_from_x(xw.y), true // override-redirect: its own X position
		}
	}
	return 0, 0, false
}

// The primary output above the taskbar.
work_area :: proc() -> render.Rect {
	r := primary_output().rect
	return {r.x, r.y, r.w, r.h - TASKBAR_HEIGHT}
}

Insets :: struct {
	l, t, r, b: int,
}

// Space taken by server-side decorations around the content.
decor_insets :: proc(w: ^Window) -> Insets {
	if !w.ssd || w.fullscreen {
		return {}
	}
	return {BORDER, BORDER + TITLE_H + 1, BORDER, BORDER}
}

window_content_rect :: proc(w: ^Window) -> render.Rect {
	g := window_geometry(w)
	return {w.x, w.y, g.w, g.h}
}

window_frame_rect :: proc(w: ^Window) -> render.Rect {
	c := window_content_rect(w)
	ins := decor_insets(w)
	return {c.x - ins.l, c.y - ins.t, c.w + ins.l + ins.r, c.h + ins.t + ins.b}
}

window_visible :: proc(w: ^Window) -> bool {
	return w.mapped && !w.minimized && window_surface(w) != nil
}

window_map :: proc(w: ^Window) {
	w.mapped = true
	if !w.placed {
		// Deterministic cascade of the outer frame.
		w.placed = true
		g := window_geometry(w)
		ins := decor_insets(w)
		fw := g.w + ins.l + ins.r
		fh := g.h + ins.t + ins.b
		wa := work_area()
		x := CASCADE_START + cascade_index * CASCADE_STEP
		y := CASCADE_START + cascade_index * CASCADE_STEP
		if x + fw > wa.w || y + fh > wa.h {
			cascade_index = 0
			x = CASCADE_START
			y = CASCADE_START
		}
		cascade_index += 1
		if w.maximized {
			x = wa.x
			y = wa.y
		}
		window_set_position(w, x + ins.l, y + ins.t)
	}
	// Tell the client which output it is on.
	surface_enter_output(window_surface(w))
	window_focus(w)
	damage_all()
}

window_unmap :: proc(w: ^Window) {
	w.mapped = false
	if w.activated {
		focus_topmost()
	}
	damage_all()
}

window_raise :: proc(w: ^Window) {
	for x, i in srv.windows {
		if x == w {
			ordered_remove(&srv.windows, i)
			break
		}
	}
	append(&srv.windows, w)
}

focused_window :: proc() -> ^Window {
	for w in srv.windows {
		if w.activated {
			return w
		}
	}
	return nil
}

window_focus :: proc(w: ^Window) {
	prev := focused_window()
	if prev != nil && prev != w {
		prev.activated = false
		window_configure(prev)
	}
	if w != nil {
		if w.minimized {
			w.minimized = false
			window_minimized_changed(w)
		}
		window_raise(w)
		if !w.activated {
			w.activated = true
			window_configure(w)
		}
	}
	update_keyboard_focus()
	xwm_focus_changed()
	damage_all()
}

// Focus the topmost visible window, or nothing.
focus_topmost :: proc() {
	for i := len(srv.windows) - 1; i >= 0; i -= 1 {
		w := srv.windows[i]
		if w.mapped && !w.minimized && !w.activated {
			window_focus(w)
			return
		}
		if w.mapped && !w.minimized && w.activated {
			return
		}
	}
	srv_focus_lost()
}

srv_focus_lost :: proc() {
	for w in srv.windows {
		if w.activated {
			w.activated = false
			window_configure(w)
		}
	}
	keyboard_set_focus(nil)
	xwm_focus_changed()
}

window_set_maximized :: proc(w: ^Window, maximized: bool) {
	if w.maximized == maximized {
		window_configure(w) // must always reply
		return
	}
	w.maximized = maximized
	ins := decor_insets(w)
	if maximized {
		w.restore = window_content_rect(w)
		wa := work_area()
		w.req_w = wa.w - ins.l - ins.r
		w.req_h = wa.h - ins.t - ins.b
		if w.placed {
			window_set_position(w, wa.x + ins.l, wa.y + ins.t)
		}
	} else {
		if w.restore.w > 0 {
			window_set_position(w, w.restore.x, w.restore.y)
			w.req_w = w.restore.w
			w.req_h = w.restore.h
		} else {
			w.req_w = 0
			w.req_h = 0
		}
	}
	window_configure(w)
	damage_all()
}

find_window :: proc(id: u32) -> ^Window {
	for w in srv.windows {
		if w.id == id {
			return w
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// Frame scheduling and rendering
// ---------------------------------------------------------------------------

FRAME_INTERVAL_NS :: 16_666_667

damage_all :: proc() {
	for o in srv.outputs {
		o.damaged = true
	}
	schedule_frame()
}

setup_frame_timer :: proc() -> bool {
	fd, err := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
	if err != .NONE {
		log("timerfd_create: %v", err)
		return false
	}
	srv.frame_watch = Watch{fd = fd, callback = on_frame_timer}
	return loop_add(&srv.loop, &srv.frame_watch, {.IN})
}

schedule_frame :: proc() {
	if srv.frame_armed {
		return
	}
	srv.frame_armed = true
	spec := linux.ITimer_Spec{value = {time_nsec = FRAME_INTERVAL_NS}}
	linux.timerfd_settime(srv.frame_watch.fd, {}, &spec, nil)
}

on_frame_timer :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	buf: [8]u8
	linux.read(w.fd, buf[:])
	srv.frame_armed = false
	pointer_refresh()
	if render_damaged() {
		control_on_frame()
	}
	send_frame_callbacks()
}

// Render the outputs that have damage, as one frame. Returns false when none had.
render_damaged :: proc() -> bool {
	if !outputs_damaged() {
		return false
	}
	shell_layout()
	for o in srv.outputs {
		if o.damaged {
			o.damaged = false
			render_output(o)
		}
	}
	srv.frame_count += 1
	return true
}

// Compose one output: desktop, windows (with frames), taskbar, popups, start menu.
// This and the shell drawing it calls are the render pass: the only code that draws
// into the physical framebuffers. It works in global logical coordinates through the
// output's canvas, which clips to the output.
render_output :: proc(o: ^Output) {
	cv := output_canvas(o)
	render.fill_rect(cv.img, render.image_rect(cv.img), render.C_DESKTOP)

	for w in srv.windows {
		if !window_visible(w) {
			continue
		}
		if w.ssd {
			shell_draw_frame(cv, w)
		}
		s := window_surface(w)
		if draw_x_native(cv, s) {
			continue
		}
		x, y, _ := surface_screen_pos(s)
		draw_surface_tree(cv, s, x, y)
	}
	shell_draw_taskbar(cv)
	for o in srv.overlays {
		s := overlay_surface(o)
		if s == nil || draw_x_native(cv, s) {
			continue
		}
		x, y, ok := surface_screen_pos(s)
		if ok {
			draw_surface_tree(cv, s, x, y)
		}
	}
	shell_draw_start_menu(cv)
	drag_draw_icon(cv)
}
