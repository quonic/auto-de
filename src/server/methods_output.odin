// Output hotplug (milestone 11.3): add, remove and change outputs while the session
// runs. Every change keeps the layout rules (output_rules) and is refused while a
// recording runs (the video frame size is fixed). In nested mode each output has its own
// host window: output_add opens one, output_remove closes it (nested.odin).
//
//   output_add {width, height, scale?, x?, y?} -> output info
//   output_remove {output} -> {ok}
//   output_configure {output, width?, height?, x?, y?} -> output info
package server

import "core:fmt"
import "autode:render"

register_output_methods :: proc() {
	register_method("output_add", method_output_add)
	register_method("output_remove", method_output_remove)
	register_method("output_configure", method_output_configure)
}

output_info :: proc(o: ^Output) -> Output_Info {
	return {
		name = o.name, x = o.rect.x, y = o.rect.y, width = o.rect.w, height = o.rect.h,
		scale = scale_f64(o.scale120), physical_width = o.phys_w, physical_height = o.phys_h,
		primary = o == primary_output(),
	}
}

// The reasons an output change is refused, whatever it is; false after the reply.
@(private = "file")
output_change_allowed :: proc(req: ^Request) -> bool {
	if rec.kind != .None {
		reply_error(req, "cannot change outputs while recording")
		return false
	}
	return true
}

// A logical size, like --output: 320x240 to 8192x8192.
@(private = "file")
output_size_ok :: proc(w, h: int) -> bool {
	return w >= 320 && h >= 240 && w <= 8192 && h <= 8192
}

// Check the layout of the current outputs with output `changed` at rect r (nil: one
// more output, named `name`, at r) and without output `removed`. "" when it is valid.
@(private = "file")
output_check :: proc(changed: ^Output, r: render.Rect, name: string, scale120: int, removed: ^Output = nil) -> string {
	rects: [dynamic]render.Rect
	scales: [dynamic]int
	names: [dynamic]string
	rects.allocator = context.temp_allocator
	scales.allocator = context.temp_allocator
	names.allocator = context.temp_allocator
	for o in srv.outputs {
		if o == removed {
			continue
		}
		append(&rects, o == changed ? r : o.rect)
		append(&scales, o.scale120)
		append(&names, o.name)
	}
	if changed == nil && removed == nil {
		append(&rects, r)
		append(&scales, scale120)
		append(&names, name)
	}
	return output_rules(rects[:], scales[:], names[:])
}

// After a change: a pointer outside every output moves to the nearest one, and
// everything is drawn again.
@(private = "file")
output_change_done :: proc() {
	if output_at(int(seat.px), int(seat.py)) == nil {
		pointer_move_to(seat.px, seat.py)
	}
	outputs_sweep()
	damage_all()
}

// output_add {width, height, scale?, x?, y?}: a new output. Without x and y it goes to
// the right of the rightmost output, top-aligned with it. Its wl_output global is
// announced to every client; Xwayland adds a RandR monitor for it.
method_output_add :: proc(req: ^Request) {
	w, has_w := param_int(req, "width")
	h, has_h := param_int(req, "height")
	if !has_w || !has_h {
		reply_error(req, "output_add needs \"width\" and \"height\"")
		return
	}
	if !output_size_ok(w, h) {
		reply_error(req, "size must be 320x240 to 8192x8192")
		return
	}
	scale120 := primary_output().scale120
	if f, has := param_f64(req, "scale"); has {
		err: string
		if scale120, err = scale120_from_f64(f); err != "" {
			reply_error(req, err)
			return
		}
	}
	x, has_x := param_int(req, "x")
	y, has_y := param_int(req, "y")
	if has_x != has_y {
		reply_error(req, "give both x and y, or neither")
		return
	}
	if !has_x {
		right := primary_output()
		for o in srv.outputs {
			if o.rect.x + o.rect.w > right.rect.x + right.rect.w {
				right = o
			}
		}
		x, y = right.rect.x + right.rect.w, right.rect.y
	}
	if !output_change_allowed(req) {
		return
	}
	if xwayland_native() && scale120 != primary_output().scale120 {
		reply_error(req, X_NATIVE_ONE_SCALE)
		return
	}
	if nested.active {
		if err := nested_check_scale(scale120); err != "" {
			reply_error(req, err)
			return
		}
	}
	r := render.Rect{x, y, w, h}
	if err := output_check(nil, r, fmt.tprintf("AUTODE-%d", output_number + 1), scale120); err != "" {
		reply_error(req, err)
		return
	}
	o := output_create(r, scale120)
	output_add_global(o)
	announce_global(o.global)
	if nested.active {
		nested_output_added(o)
	}
	output_change_done()
	reply(req, output_info(o))
}

// output_remove {output}: windows on the output move to the primary output (at the same
// place relative to the output's top-left corner, clamped; fullscreen and maximized
// windows stay so there), surfaces leave it, and its global is withdrawn. The primary
// output stays.
method_output_remove :: proc(req: ^Request) {
	o, ok := output_param(req)
	if !ok {
		return
	}
	if o == nil {
		reply_error(req, "output_remove needs \"output\"")
		return
	}
	if o == primary_output() {
		reply_error(req, "cannot remove the primary output")
		return
	}
	if !output_change_allowed(req) {
		return
	}
	if err := output_check(nil, {}, "", 0, o); err != "" {
		reply_error(req, err)
		return
	}
	po := primary_output()
	for w in srv.windows {
		if w.mapped && window_output(w) == o {
			window_move_from(w, o.rect, po, min(int), min(int))
		}
		if w.fs_output == o {
			w.fs_output = po // not mapped yet: it maps fullscreen on the primary output
		}
	}
	// Leave it while it is still listed, then drop it.
	for s in srv.surfaces {
		if o.slot in s.entered {
			surface_set_outputs(s, s.entered - {o.slot})
		}
		if s.main_output == o {
			s.main_output = nil // outputs_sweep picks the new one
		}
	}
	if nested.active {
		nested_output_removed(o)
	}
	output_detach(o)
	for x, i in srv.outputs {
		if x == o {
			ordered_remove(&srv.outputs, i)
			break
		}
	}
	output_destroy(o)
	output_change_done()
	reply_ok(req)
}

// output_configure {output, width?, height?, x?, y?}: a new size and/or position. The
// clients get the new wl_output geometry and mode and the xdg_output position.
// Fullscreen and maximized windows on the output fill it again; other windows move
// with it and are clamped to it.
method_output_configure :: proc(req: ^Request) {
	o, ok := output_param(req)
	if !ok {
		return
	}
	if o == nil {
		reply_error(req, "output_configure needs \"output\"")
		return
	}
	r := o.rect
	if v, has := param_int(req, "width"); has { r.w = v }
	if v, has := param_int(req, "height"); has { r.h = v }
	if v, has := param_int(req, "x"); has { r.x = v }
	if v, has := param_int(req, "y"); has { r.y = v }
	if !output_size_ok(r.w, r.h) {
		reply_error(req, "size must be 320x240 to 8192x8192")
		return
	}
	if r == o.rect {
		reply(req, output_info(o))
		return
	}
	if !output_change_allowed(req) {
		return
	}
	if err := output_check(o, r, o.name, o.scale120); err != "" {
		reply_error(req, err)
		return
	}
	// The windows on it, before it changes.
	on: [dynamic]^Window
	on.allocator = context.temp_allocator
	for w in srv.windows {
		if w.mapped && window_output(w) == o {
			append(&on, w)
		}
	}
	old := o.rect
	output_set_rect(o, r)
	output_send_change(o)
	if nested.active {
		nested_output_changed(o)
	}
	for w in on {
		window_move_from(w, old, o, min(int), min(int))
	}
	output_change_done()
	reply(req, output_info(o))
}
