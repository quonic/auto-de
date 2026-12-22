package server

import "core:fmt"
import "core:strconv"
import "core:strings"
import "autode:render"

register_window_methods :: proc() {
	register_method("focus", method_window_op)
	register_method("close", method_window_op)
	register_method("minimize", method_window_op)
	register_method("maximize", method_window_op)
	register_method("restore", method_window_op)
	register_method("move", method_window_move)
	register_method("resize", method_window_resize)
	register_method("start_menu", method_start_menu)
	register_method("set_clock", method_set_clock)
	register_method("clipboard_get", clipboard_get_async)
	register_method("clipboard_set", method_clipboard_set)
}

// params: text, primary?
method_clipboard_set :: proc(req: ^Request) {
	text, ok := param_string(req, "text")
	if !ok {
		reply_error(req, "clipboard_set needs \"text\"")
		return
	}
	clipboard_set_text(clipboard_param(req), text)
	reply_ok(req)
}

window_param :: proc(req: ^Request) -> ^Window {
	id, ok := param_int(req, "window_id")
	if !ok {
		reply_error(req, "missing \"window_id\"")
		return nil
	}
	w := find_window(u32(id))
	if w == nil {
		reply_error(req, fmt.tprintf("no window %d", id))
		return nil
	}
	return w
}

method_window_op :: proc(req: ^Request) {
	w := window_param(req)
	if w == nil { return }
	switch req.method {
	case "focus":
		window_focus(w)
	case "close":
		window_close(w)
	case "minimize":
		window_minimize(w)
	case "maximize":
		window_set_maximized(w, true)
	case "restore":
		if w.fullscreen {
			window_set_fullscreen(w, false)
		}
		if w.maximized {
			window_set_maximized(w, false)
		}
		window_focus(w)
	}
	reply_ok(req)
}

// params: window_id, x, y — new top-left of the outer frame; output?: move to this
// output. With output, x and y are optional and relative to the output's top-left
// corner; without them the window keeps its position relative to its output, clamped
// to the new output's work area. A maximized or fullscreen window stays so on the new
// output.
method_window_move :: proc(req: ^Request) {
	w := window_param(req)
	if w == nil { return }
	o, ok := output_param(req)
	if !ok { return }
	x, has_x := param_int(req, "x")
	y, has_y := param_int(req, "y")
	if o == nil && (!has_x || !has_y) {
		reply_error(req, "move needs x and y, or output")
		return
	}
	if o != nil {
		window_move_to_output(w, o, has_x ? x : min(int), has_y ? y : min(int))
		reply(req, window_info(w, 0))
		return
	}
	if w.fullscreen {
		window_set_fullscreen(w, false)
	}
	if w.maximized {
		window_set_maximized(w, false)
	}
	ins := decor_insets(w)
	window_set_position(w, x + ins.l, y + ins.t)
	damage_all()
	reply(req, window_info(w, 0))
}

// Move a window to output o. rx, ry: the frame's position relative to the output
// (min(int) = keep the position relative to the current output, clamped).
window_move_to_output :: proc(w: ^Window, o: ^Output, rx, ry: int) {
	window_move_from(w, window_output(w).rect, o, rx, ry)
}

// Move a window from the logical rect old (the output it was on, which may have changed
// or gone: output_configure, output_remove) to output o. rx, ry as above, relative to
// old. A fullscreen window is fullscreen on o, a maximized one maximized on o; their
// restore rects move along. Others keep their place relative to the output's top-left
// corner, clamped to o's work area so the title bar stays visible.
window_move_from :: proc(w: ^Window, old: render.Rect, o: ^Output, rx, ry: int) {
	if w.fullscreen {
		if r := w.fs_restore; r != {} {
			w.fs_restore = {o.rect.x + r.x - old.x, o.rect.y + r.y - old.y, r.w, r.h}
		}
		window_set_fullscreen(w, true, o)
		return
	}
	if w.maximized {
		// Maximize again on o; the restore rect moves along with it.
		r := w.restore
		w.maximized = false
		window_set_maximized(w, true, o)
		if r.w > 0 {
			w.restore = {o.rect.x + r.x - old.x, o.rect.y + r.y - old.y, r.w, r.h}
		}
		return
	}
	f := window_frame_rect(w)
	x, y := rx, ry
	wa := work_area(o)
	if x == min(int) {
		x = clamp(f.x - old.x, 0, max(wa.x - o.rect.x + wa.w - f.w, 0))
	}
	if y == min(int) {
		y = clamp(f.y - old.y, 0, max(wa.y - o.rect.y + wa.h - f.h, 0))
	}
	window_set_position_frame(w, o.rect.x + x, o.rect.y + y)
	damage_all()
}

// Put the top-left of the outer frame at (x, y).
window_set_position_frame :: proc(w: ^Window, x, y: int) {
	ins := decor_insets(w)
	window_set_position(w, x + ins.l, y + ins.t)
}

// params: window_id, width, height — new content (client area) size.
// The client picks the final size; check get_state after it commits.
method_window_resize :: proc(req: ^Request) {
	w := window_param(req)
	if w == nil { return }
	width, has_w := param_int(req, "width")
	height, has_h := param_int(req, "height")
	if !has_w || !has_h || width <= 0 || height <= 0 {
		reply_error(req, "resize needs positive width and height")
		return
	}
	if w.maximized {
		w.maximized = false
	}
	w.req_w, w.req_h = window_limit_size(w, width, height)
	window_configure(w)
	reply_ok(req)
}

// params: open?: bool (default: toggle)
method_start_menu :: proc(req: ^Request) {
	open, has := param_bool(req, "open")
	shell.start_open = has ? open : !shell.start_open
	damage_all()
	reply(req, struct { open: bool }{shell.start_open})
}

// params: text: "HH:MM" to freeze the clock, "" for real time
method_set_clock :: proc(req: ^Request) {
	text, _ := param_string(req, "text")
	shell_set_clock(text)
	reply(req, struct { clock: string }{shell.clock_text})
}

// Resolve a "target" param to screen coordinates: any element id from
// get_state ("taskbar.start", "window.3.close", ...) or "window.<id>" for the
// center of a window's client area.
resolve_target :: proc(target: string) -> (x, y: f64, ok: bool) {
	shell_layout()
	if e := find_element(target); e != nil {
		return f64(e.rect.x + e.rect.w / 2), f64(e.rect.y + e.rect.h / 2), true
	}
	if strings.has_prefix(target, "window.") {
		id, parsed := strconv.parse_uint(target[len("window."):])
		if w := find_window(u32(id)); parsed && w != nil && window_visible(w) {
			// Prefer the center, else the first visible point (not covered by
			// other windows, popups or the taskbar) on a grid over the content.
			c := window_content_rect(w)
			visible :: proc(w: ^Window, x, y: f64) -> bool {
				s := surface_at(x, y)
				return s != nil && window_of_surface(s) == w
			}
			cx, cy := f64(c.x + c.w / 2), f64(c.y + c.h / 2)
			if visible(w, cx, cy) {
				return cx, cy, true
			}
			N :: 12
			for gy in 0 ..< N {
				for gx in 0 ..< N {
					gxp := f64(c.x) + (f64(gx) + 0.5) * f64(c.w) / N
					gyp := f64(c.y) + (f64(gy) + 0.5) * f64(c.h) / N
					if visible(w, gxp, gyp) {
						return gxp, gyp, true
					}
				}
			}
			return cx, cy, true
		}
	}
	return 0, 0, false
}

_ :: render
