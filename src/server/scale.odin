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

// The scale a surface should render at: that of the output it is on. Every output has
// the same scale until 11.6, which uses the surface's main output.
surface_scale120 :: proc(s: ^Surface) -> int {
	return primary_output().scale120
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
			for b in o.binds {
				if b.conn == s.obj.conn {
					wl.wl_surface_send_enter(s.obj, b)
				}
			}
		}
		if s.obj.version >= 6 {
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(client_buffer_scale(s.client, surface_scale120(s))))
			wl.wl_surface_send_preferred_buffer_transform(s.obj, u32(wl.Wl_Output_Transform.normal))
		}
	}
	for c in s.stack {
		if c != s {
			surface_enter_output(c)
		}
	}
}

// set_scale {scale}: change the scale of every output of the running session (1 to 4,
// rounded to 1/120, like --scale). Window positions and sizes stay the same (they are
// logical); the framebuffers, the nested host buffers and the scale the clients render
// at change. Refused while a recording runs (the video frame size is fixed) and in X
// native mode. Replies {scale, physical_width, physical_height} (of the primary output).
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
	changed := false
	for o in srv.outputs {
		changed ||= o.scale120 != scale120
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
		change_scale(scale120)
	}
	reply(req, struct {
		scale:           f64,
		physical_width:  int,
		physical_height: int,
	}{scale_f64(scale120), primary_output().phys_w, primary_output().phys_h})
}

// Change the scale of every output and tell every client.
change_scale :: proc(scale120: int) {
	old_buffer_scale := make([]int, len(srv.surfaces), context.temp_allocator)
	for s, i in srv.surfaces {
		old_buffer_scale[i] = client_buffer_scale(s.client, surface_scale120(s))
	}
	for o in srv.outputs {
		output_set_scale(o, scale120)
		output_send_change(o)
	}
	// wl_surface.preferred_buffer_scale only to surfaces that entered the output (the
	// others get it with their first enter), and only when the value changes (1.5 -> 2
	// keeps 2).
	for s, i in srv.surfaces {
		bs := client_buffer_scale(s.client, surface_scale120(s))
		if s.entered && s.obj.version >= 6 && bs != old_buffer_scale[i] {
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(bs))
		}
	}
	fractional_scale_send_all()
	if nested.active {
		nested_rebuild()
	}
	damage_all()
}
