// Outputs (milestone 11). Every output is a logical rect in one global logical space
// (the desktop), with its own scale and its own physical framebuffer. The render pass
// draws the scene once per damaged output, through a canvas whose origin is the
// output's position; the capture paths (screenshot, recorder, wait_for_change) compose
// the parts of the framebuffers that an area covers. Each output is one wl_output
// global and has one zxdg_output_v1 per client that asks. See docs/PLAN.md, milestone 11.
//
// There is one output today (the primary, at (0, 0)); 11.2 adds more.
package server

import "core:fmt"
import "autode:render"
import wl "autode:wl"

Output :: struct {
	name:           string,      // AUTODE-1 ...
	rect:           render.Rect, // logical, in the global space
	scale120:       int,         // in 120ths (120 = 1); see scale.odin
	phys_w, phys_h: int,         // physical size: the framebuffer
	fb:             render.Image,
	damaged:        bool,
	binds:          [dynamic]^wl.Object, // the wl_output objects of all clients
	xdg_outputs:    [dynamic]^wl.Object, // their zxdg_output_v1 objects (data: the wl_output, nil once destroyed)
}

// Make an output and add it to srv.outputs. The first one is the primary output.
output_create :: proc(rect: render.Rect, scale120: int) -> ^Output {
	o := new(Output)
	o.name = fmt.aprintf("AUTODE-%d", len(srv.outputs) + 1)
	o.rect = rect
	o.scale120 = scale120
	o.phys_w, o.phys_h = render.to_phys(rect.w, scale120), render.to_phys(rect.h, scale120)
	o.fb = render.image_make(o.phys_w, o.phys_h)
	o.damaged = true
	append(&srv.outputs, o)
	return o
}

// Free an output that is no longer in srv.outputs (its wl_output objects are gone).
output_destroy :: proc(o: ^Output) {
	delete(o.name)
	render.image_destroy(&o.fb)
	delete(o.binds)
	delete(o.xdg_outputs)
	free(o)
}

primary_output :: proc() -> ^Output {
	return srv.outputs[0]
}

// Change the scale of an output: a new physical size and framebuffer (the logical
// rect stays). The caller tells the clients (scale.odin, change_scale).
output_set_scale :: proc(o: ^Output, scale120: int) {
	o.scale120 = scale120
	o.phys_w, o.phys_h = render.to_phys(o.rect.w, scale120), render.to_phys(o.rect.h, scale120)
	render.image_resize(&o.fb, o.phys_w, o.phys_h)
	o.damaged = true
}

// The output's rect in physical pixels at its scale. Its framebuffer pixel (0, 0) is
// at the top-left of this rect.
output_phys_rect :: proc(o: ^Output) -> render.Rect {
	return render.to_phys_rect(o.rect, o.scale120)
}

// Canvas of an output's framebuffer: the shell draws into it with global logical
// coordinates.
output_canvas :: proc(o: ^Output) -> render.Canvas {
	pr := output_phys_rect(o)
	return render.canvas_make(&o.fb, o.scale120, pr.x, pr.y)
}

// The bounding box of all outputs (logical).
desktop_rect :: proc() -> render.Rect {
	r := primary_output().rect
	for o in srv.outputs[1:] {
		x0, y0 := min(r.x, o.rect.x), min(r.y, o.rect.y)
		x1, y1 := max(r.x + r.w, o.rect.x + o.rect.w), max(r.y + r.h, o.rect.y + o.rect.h)
		r = {x0, y0, x1 - x0, y1 - y0}
	}
	return r
}

// Some output needs a new frame.
outputs_damaged :: proc() -> bool {
	for o in srv.outputs {
		if o.damaged {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Captures: screenshot, recorder, wait_for_change
// ---------------------------------------------------------------------------

// The scale of a capture of a logical area: the highest scale of the outputs it
// covers, or the primary output's scale when it covers none.
capture_scale120 :: proc(area: render.Rect) -> int {
	s := 0
	for o in srv.outputs {
		if !render.rect_empty(render.rect_intersect(area, o.rect)) {
			s = max(s, o.scale120)
		}
	}
	return s > 0 ? s : primary_output().scale120
}

// Fill dst (the physical area pa at scale scale120) from the output framebuffers.
// Pixels that no output covers are black. Outputs of another scale are not copied:
// every output has the same scale until 11.6, which magnifies them.
capture_copy :: proc(dst: ^render.Image, pa: render.Rect, scale120: int) {
	for &p in dst.pixels {
		p = 0xff000000
	}
	for o in srv.outputs {
		if o.scale120 != scale120 {
			continue
		}
		op := output_phys_rect(o)
		r := render.rect_intersect(pa, op)
		if render.rect_empty(r) {
			continue
		}
		for y in r.y ..< r.y + r.h {
			src := o.fb.pixels[(y - op.y) * o.fb.width + (r.x - op.x):][:r.w]
			copy(dst.pixels[(y - pa.y) * dst.width + (r.x - pa.x):][:r.w], src)
		}
	}
}

// The image of a logical area at scale scale120: phys_area is its physical rect
// (for capture_canvas).
capture_image :: proc(area: render.Rect, scale120: int, allocator := context.allocator) -> (img: render.Image, phys_area: render.Rect) {
	context.allocator = allocator
	phys_area = render.to_phys_rect(area, scale120)
	img = render.image_make(phys_area.w, phys_area.h)
	capture_copy(&img, phys_area, scale120)
	return
}

// Canvas for drawing in screen (logical) coordinates into a capture of the physical
// area `phys_area` at scale scale120 (the cursor in a screenshot or a recording frame).
capture_canvas :: proc(img: ^render.Image, phys_area: render.Rect, scale120: int) -> render.Canvas {
	return render.canvas_make(img, scale120, phys_area.x, phys_area.y)
}

// ---------------------------------------------------------------------------
// wl_output
// ---------------------------------------------------------------------------

// The output a wl_output object is bound to.
output_of :: proc(obj: ^wl.Object) -> ^Output {
	return (^Output)(obj.data)
}

bind_output :: proc(client: ^Client, obj: ^wl.Object) {
	o := primary_output() // 11.2: one global per output
	obj.data = o
	obj.handlers = &output_requests
	obj.on_destroy = proc(obj: ^wl.Object) {
		if o := output_of(obj); o != nil {
			for b, i in o.binds {
				if b == obj {
					unordered_remove(&o.binds, i)
					break
				}
			}
			xdg_output_forget_output(o, obj)
		}
	}
	append(&o.binds, obj)
	// The size in mm is that of a 96 dpi logical screen (mm = px * 25.4 / 96): a HiDPI
	// screen has the same size, with more pixels. The mode is physical.
	wl.wl_output_send_geometry(obj, i32(o.rect.x), i32(o.rect.y), i32(o.rect.w * 254 / 960), i32(o.rect.h * 254 / 960),
		i32(wl.Wl_Output_Subpixel.unknown), "AutoDE", "Virtual Display", i32(wl.Wl_Output_Transform.normal))
	output_send_mode(obj, client)
	if obj.version >= 4 {
		wl.wl_output_send_name(obj, o.name)
		wl.wl_output_send_description(obj, "Auto DE virtual output")
	}
	if obj.version >= 2 {
		wl.wl_output_send_done(obj)
	}
	// Surfaces of this client that are on the output already enter the new output too.
	for s in srv.surfaces {
		if s.client == client && s.entered {
			wl.wl_surface_send_enter(s.obj, obj)
		}
	}
}

// The wl_output events that depend on the scale: mode and (v2+) scale. Sent when the
// output is bound and again by set_scale; the caller sends done.
output_send_mode :: proc(obj: ^wl.Object, client: ^Client) {
	o := output_of(obj)
	// Xwayland sees a scale-1 output of the logical size (X apps are magnified), or
	// in X native mode of the physical size, like every other client.
	mode_w, mode_h := o.phys_w, o.phys_h
	if client.is_xwayland && !xwayland_native() {
		mode_w, mode_h = o.rect.w, o.rect.h
	}
	wl.wl_output_send_mode(obj, u32(wl.Wl_Output_Mode.current) | u32(wl.Wl_Output_Mode.preferred),
		i32(mode_w), i32(mode_h), 60000)
	if obj.version >= 2 {
		wl.wl_output_send_scale(obj, i32(client_buffer_scale(client, o.scale120)))
	}
}

output_requests := wl.Wl_Output_Requests {
	release = proc(obj: ^wl.Object) {},
}

// Send the new state of an output to its bound wl_outputs and zxdg_output_v1s: mode
// and scale, the xdg_output events, then one done per wl_output (from v2). A v3
// xdg_output sends the wl_output.done itself (xdg_output_send), so that output gets
// no second done.
output_send_change :: proc(o: ^Output) {
	for b in o.binds {
		output_send_mode(b, client_of(b))
		done := false
		for xo in o.xdg_outputs {
			if xo.data == b {
				xdg_output_send(o, xo)
				done ||= xo.version >= 3
			}
		}
		if b.version >= 2 && !done {
			wl.wl_output_send_done(b)
		}
	}
	// xdg_outputs whose wl_output was destroyed (xdg_output_send sends no wl_output.done).
	for xo in o.xdg_outputs {
		if xo.data == nil {
			xdg_output_send(o, xo)
		}
	}
}
