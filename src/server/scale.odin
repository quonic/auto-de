// Output scale. Everything outside the render pass, the capture paths (screenshot,
// recorder, wait_for_change) and nested.odin works in logical coordinates; each output
// maps them to the physical pixels of its framebuffer at its own scale (output.odin).
// The scale is stored in 120ths, like wp_fractional_scale_v1. See docs/PLAN.md,
// milestones 10 and 11.
package server

import "core:fmt"
import "autode:render"
import wl "autode:wl"

// A scale as a number (get_state, screenshot replies): 2, or 1.5.
scale_f64 :: proc(scale120: int) -> f64 {
	return f64(scale120) / f64(render.SCALE_1)
}

// A scale as text, without a trailing ".0" ("2").
scale_text :: proc(scale120: int) -> string {
	if scale120 % render.SCALE_1 == 0 {
		return fmt.tprintf("%d", scale120 / render.SCALE_1)
	}
	return fmt.tprintf("%v", scale_f64(scale120))
}

// Integer buffer scale a client should render at on an output of scale scale120:
// wl_output.scale and wl_surface.preferred_buffer_scale. ceil(scale), so integer-only
// clients render at least at the physical size. Xwayland gets 1: X apps are magnified.
client_buffer_scale :: proc(c: ^Client, scale120: int) -> int {
	if c != nil && c.is_xwayland {
		return 1
	}
	return (scale120 + render.SCALE_1 - 1) / render.SCALE_1
}

// The scale a surface should render at: that of its main output (outputs_sweep). A
// surface that was never shown gets the scale of the output with the pointer, where a
// new window opens.
surface_scale120 :: proc(s: ^Surface) -> int {
	if s.main_output != nil {
		return s.main_output.scale120
	}
	o, _, _ := output_nearest(seat.px, seat.py)
	return o != nil ? o.scale120 : render.SCALE_1
}

// Tell a surface its scale again when it changed (its main output moved to another
// scale, or set_scale): wl_surface.preferred_buffer_scale to a surface that got it with
// its first enter, when ceil(scale) changes (1.5 -> 2 keeps 2), and
// wp_fractional_scale_v1.preferred_scale when the exact scale changes.
surface_rescale :: proc(s: ^Surface) {
	if s.preferred_sent && s.obj.version >= 6 {
		bs := client_buffer_scale(s.client, surface_scale120(s))
		if bs != s.told_buffer_scale {
			s.told_buffer_scale = bs
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(bs))
		}
	}
	if s.fractional != nil && preferred_scale120(s) != s.told_fractional {
		fractional_scale_send(s)
	}
}

// set_scale {scale, output?}: change the scale of every output of the running session,
// or of one output (1 to 4, rounded to 1/120, like --scale). Window positions and sizes
// stay the same (they are logical); the framebuffers, the nested host buffers and the
// scale the clients render at change. Refused while a recording runs (the video frame
// size is fixed) and in X native mode. Replies {scale, physical_width, physical_height}
// (of that output, or of the primary output).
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
	only, found := output_param(req)
	if !found {
		return
	}
	changed := false
	for o in srv.outputs {
		changed ||= (only == nil || o == only) && o.scale120 != scale120
	}
	if changed {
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
		change_scale(scale120, only)
	}
	o := only != nil ? only : primary_output()
	reply(req, struct {
		scale:           f64,
		physical_width:  int,
		physical_height: int,
	}{scale_f64(scale120), o.phys_w, o.phys_h})
}

// Change the scale of every output (only = nil) or of one output, and tell every
// client: the wl_output mode and scale, and each surface's preferred scales.
change_scale :: proc(scale120: int, only: ^Output = nil) {
	for o in srv.outputs {
		if only != nil && o != only || o.scale120 == scale120 {
			continue
		}
		output_set_scale(o, scale120)
		output_send_change(o)
		if nested.active {
			nested_output_changed(o)
		}
	}
	for s in srv.surfaces {
		surface_rescale(s)
	}
	damage_all()
}
