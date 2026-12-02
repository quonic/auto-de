// Output scale. Everything outside the render pass, the capture paths (screenshot,
// recorder, wait_for_change) and nested.odin works in logical coordinates; these
// helpers convert to the physical pixels of the framebuffer. The scale is stored in
// 120ths (srv.scale120), like wp_fractional_scale_v1. See docs/PLAN.md, milestone 10.
package server

import "core:fmt"
import "autode:render"
import wl "autode:wl"

// Set the scale and the physical size derived from it (the framebuffer is not resized).
set_scale120 :: proc(scale120: int) {
	srv.scale120 = scale120
	srv.phys_w, srv.phys_h = phys_size(srv.width, srv.height)
}

// Physical coordinate of a logical coordinate (round half up).
phys :: proc(v: int) -> int {
	return render.to_phys(v, srv.scale120)
}

// Physical rect of a logical rect, through its edges: adjacent rects stay adjacent.
phys_rect :: proc(r: render.Rect) -> render.Rect {
	return render.to_phys_rect(r, srv.scale120)
}

// Physical size of a logical size (a surface or the output): phys(w) x phys(h).
phys_size :: proc(w, h: int) -> (int, int) {
	return phys(w), phys(h)
}

// The whole output in logical coordinates.
screen_rect :: proc() -> render.Rect {
	return {0, 0, srv.width, srv.height}
}

// Canvas of the framebuffer: the shell draws into it with logical coordinates.
screen_canvas :: proc() -> render.Canvas {
	return render.canvas_make(&srv.fb, srv.scale120)
}

// Physical framebuffer area of a logical capture area (the whole screen, a window
// frame or a `region`). Screenshot, recorder and wait_for_change all go through here.
// With clip, the result is clipped to the framebuffer (a recording of a window is not:
// the parts outside the screen are black).
capture_rect :: proc(area: render.Rect, clip := true) -> render.Rect {
	p := phys_rect(area)
	return clip ? render.rect_intersect(p, render.image_rect(&srv.fb)) : p
}

// Canvas for drawing in screen (logical) coordinates into a capture of the physical
// area `phys_area` (the cursor in a screenshot or a recording frame).
capture_canvas :: proc(img: ^render.Image, phys_area: render.Rect) -> render.Canvas {
	return render.canvas_make(img, srv.scale120, phys_area.x, phys_area.y)
}

// The output scale as a number (get_state, screenshot replies): 2, or 1.5 later.
scale_f64 :: proc() -> f64 {
	return f64(srv.scale120) / f64(render.SCALE_1)
}

// The output scale as text, without a trailing ".0" ("2").
scale_text :: proc() -> string {
	if srv.scale120 % render.SCALE_1 == 0 {
		return fmt.tprintf("%d", srv.scale120 / render.SCALE_1)
	}
	return fmt.tprintf("%v", scale_f64())
}

// Integer buffer scale a client should render at: wl_output.scale and
// wl_surface.preferred_buffer_scale. ceil(scale), so integer-only clients render
// at least at the physical size. Xwayland gets 1: X apps are magnified.
client_buffer_scale :: proc(c: ^Client) -> int {
	if c != nil && c.is_xwayland {
		return 1
	}
	return (srv.scale120 + render.SCALE_1 - 1) / render.SCALE_1
}

// The surface (and its subsurfaces) became visible on the output: wl_surface.enter
// for each wl_output of its client, and with the first enter the preferred buffer
// scale and transform (wl_surface v6). Toolkits such as GTK3 choose their scale
// from the outputs a surface entered. Sent once per surface: there is one output,
// and a surface never leaves it.
surface_enter_output :: proc(s: ^Surface) {
	if s == nil {
		return
	}
	if !s.entered {
		s.entered = true
		for o in srv.outputs {
			if o.conn == s.obj.conn {
				wl.wl_surface_send_enter(s.obj, o)
			}
		}
		if s.obj.version >= 6 {
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(client_buffer_scale(s.client)))
			wl.wl_surface_send_preferred_buffer_transform(s.obj, u32(wl.Wl_Output_Transform.normal))
		}
	}
	for c in s.stack {
		if c != s {
			surface_enter_output(c)
		}
	}
}

// set_scale {scale}: change the output scale of the running session (1 to 4, rounded
// to 1/120, like --scale). Window positions and sizes stay the same (they are logical);
// the framebuffer, the nested host buffers and the scale the clients render at change.
// Refused while a recording runs (the video frame size is fixed) and in X native
// mode. Replies
// {scale, physical_width, physical_height}.
method_set_scale :: proc(req: ^Request) {
	f, ok := param_f64(req, "scale")
	if !ok {
		reply_error(req, "set_scale needs \"scale\" (a number from 1 to 4)")
		return
	}
	scale120, err := scale120_from_f64(f)
	if err != "" {
		reply_error(req, err)
		return
	}
	if scale120 != srv.scale120 {
		if rec.kind != .None {
			reply_error(req, "cannot change scale while recording")
			return
		}
		// X native mode sizes the X screen in physical pixels; Xwayland cannot resize it
		// and every managed X window would need a new geometry.
		if xwayland_native() {
			reply_error(req, "cannot change scale in X native mode")
			return
		}
		if nested.active {
			if nerr := nested_check_scale(scale120); nerr != "" {
				reply_error(req, nerr)
				return
			}
		}
		change_scale(scale120)
	}
	reply(req, struct {
		scale:           f64,
		physical_width:  int,
		physical_height: int,
	}{scale_f64(), srv.phys_w, srv.phys_h})
}

// Change the scale of the running session and tell every client.
change_scale :: proc(scale120: int) {
	old_buffer_scale := make([]int, len(srv.surfaces), context.temp_allocator)
	for s, i in srv.surfaces {
		old_buffer_scale[i] = client_buffer_scale(s.client)
	}
	set_scale120(scale120)
	render.image_resize(&srv.fb, srv.phys_w, srv.phys_h)
	outputs_send_scale_change()
	// wl_surface.preferred_buffer_scale only to surfaces that entered the output (the
	// others get it with their first enter), and only when the value changes (1.5 -> 2
	// keeps 2).
	for s, i in srv.surfaces {
		if s.entered && s.obj.version >= 6 && client_buffer_scale(s.client) != old_buffer_scale[i] {
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(client_buffer_scale(s.client)))
		}
	}
	fractional_scale_send_all()
	if nested.active {
		nested_rebuild()
	}
	damage_all()
}

// Send the new state of the output to every bound wl_output and zxdg_output_v1: mode
// and scale, the xdg_output events, then one done per wl_output (from v2). A v3
// xdg_output sends the wl_output.done itself (xdg_output_send), so that output gets
// no second done.
outputs_send_scale_change :: proc() {
	for o in srv.outputs {
		output_send_mode(o, client_of(o))
		done := false
		for xo in xdg_outputs {
			if xo.data == o {
				xdg_output_send(xo)
				done ||= xo.version >= 3
			}
		}
		if o.version >= 2 && !done {
			wl.wl_output_send_done(o)
		}
	}
	// xdg_outputs whose wl_output was destroyed (xdg_output_send sends no wl_output.done).
	for xo in xdg_outputs {
		if xo.data == nil {
			xdg_output_send(xo)
		}
	}
}
