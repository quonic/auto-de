// Outputs (milestone 11). Every output is a logical rect in one global logical space
// (the desktop), with its own scale and its own physical framebuffer. The render pass
// draws the scene once per damaged output, through a canvas whose origin is the
// output's position; the capture paths (screenshot, recorder, wait_for_change) compose
// the parts of the framebuffers that an area covers. Each output is one wl_output
// global and has one zxdg_output_v1 per client that asks. See docs/PLAN.md, milestone 11.
//
// The layout comes from --output / [output.N]; output_add, output_remove and
// output_configure (methods_output.odin) change it while the session runs.
package server

import "core:fmt"
import "autode:render"
import wl "autode:wl"

// A set of outputs, by Output.slot.
Output_Set :: bit_set[0 ..< MAX_OUTPUTS]

Output :: struct {
	name:           string,      // AUTODE-1 ...
	slot:           int,         // index in an Output_Set (free slots are reused)
	rect:           render.Rect, // logical, in the global space
	scale120:       int,         // in 120ths (120 = 1); see scale.odin
	phys_w, phys_h: int,         // physical size: the framebuffer (output_phys_rect's size)
	fb:             render.Image,
	damaged:        bool,
	cascade:        int,         // the next cascade step of a new window on this output
	binds:          [dynamic]^wl.Object, // the wl_output objects of all clients
	xdg_outputs:    [dynamic]^wl.Object, // their zxdg_output_v1 objects (data: the wl_output, nil once destroyed)
	global:         u32,         // the wl_output global's name (0 before output_add_global)
}

// Output names are numbered from 1 in the order the outputs are made and are not
// reused while the session runs (AUTODE-3 stays gone after output_remove).
output_number: int

// Make an output and add it to srv.outputs. The first one is the primary output.
output_create :: proc(rect: render.Rect, scale120: int) -> ^Output {
	o := new(Output)
	output_number += 1
	o.name = fmt.aprintf("AUTODE-%d", output_number)
	used: Output_Set
	for x in srv.outputs {
		used += {x.slot}
	}
	for (o.slot in used) {
		o.slot += 1
	}
	o.rect = rect
	o.scale120 = scale120
	pr := output_phys_rect(o)
	o.phys_w, o.phys_h = pr.w, pr.h
	o.fb = render.image_make(o.phys_w, o.phys_h)
	o.damaged = true
	append(&srv.outputs, o)
	return o
}

MAX_OUTPUTS :: 16

// Place the outputs of a layout and check its rules. An output without a position
// goes to the right of the previous one, top-aligned; one without a scale gets
// default_scale120. Rules: no overlaps, no negative positions, and the layout starts at
// x 0 and y 0 (Xwayland's X screen starts at (0, 0)). Gaps are allowed. Each output can
// have its own scale.
output_layout :: proc(specs: []Output_Spec, default_scale120: int) -> (rects: []render.Rect, scales: []int, err: string) {
	if len(specs) == 0 || len(specs) > MAX_OUTPUTS {
		return nil, nil, fmt.tprintf("a layout has 1 to %d outputs", MAX_OUTPUTS)
	}
	rects = make([]render.Rect, len(specs), context.temp_allocator)
	scales = make([]int, len(specs), context.temp_allocator)
	names := make([]string, len(specs), context.temp_allocator)
	for sp, i in specs {
		r := render.Rect{0, 0, sp.w, sp.h}
		if sp.has_pos {
			r.x, r.y = sp.x, sp.y
		} else if i > 0 {
			p := rects[i - 1]
			r.x, r.y = p.x + p.w, p.y
		}
		rects[i] = r
		scales[i] = sp.scale120 > 0 ? sp.scale120 : default_scale120
		names[i] = fmt.tprintf("AUTODE-%d", i + 1)
	}
	if err = output_rules(rects, scales, names); err != "" {
		return nil, nil, err
	}
	return rects, scales, ""
}

// The rules of a layout (see output_layout), with the error for the first one it
// breaks, or "". Checked at startup and for every hotplug change.
output_rules :: proc(rects: []render.Rect, scales: []int, names: []string) -> string {
	if len(rects) > MAX_OUTPUTS {
		return fmt.tprintf("at most %d outputs", MAX_OUTPUTS)
	}
	min_x, min_y := max(int), max(int)
	for r, i in rects {
		if r.x < 0 || r.y < 0 {
			return fmt.tprintf("%s: position must not be negative", names[i])
		}
		for q, j in rects[:i] {
			if !render.rect_empty(render.rect_intersect(r, q)) {
				return fmt.tprintf("%s overlaps %s", names[i], names[j])
			}
		}
		min_x, min_y = min(min_x, r.x), min(min_y, r.y)
	}
	if min_x != 0 || min_y != 0 {
		return "the layout must start at x 0 and y 0"
	}
	return ""
}

// Free an output that is no longer in srv.outputs. Its wl_output and zxdg_output_v1
// objects must not point to it any more (output_detach).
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
	output_resize_fb(o)
}

// Change the logical rect of an output (output_configure): a new framebuffer when the
// physical size changes. The caller tells the clients (output_send_change).
output_set_rect :: proc(o: ^Output, r: render.Rect) {
	o.rect = r
	output_resize_fb(o)
}

@(private = "file")
output_resize_fb :: proc(o: ^Output) {
	pr := output_phys_rect(o)
	if pr.w != o.phys_w || pr.h != o.phys_h {
		o.phys_w, o.phys_h = pr.w, pr.h
		render.image_resize(&o.fb, o.phys_w, o.phys_h)
	}
	o.damaged = true
}

// The output's rect in physical pixels at its scale, through its edges, so outputs
// side by side tile in physical space. Its framebuffer is this size, and its pixel
// (0, 0) is at the top-left of this rect.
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
// Pixels that no output covers are black. An output of another scale (a lower one: the
// capture has the highest scale it covers) is magnified nearest-neighbour, so its
// pixels stay unchanged, only enlarged; the result is the same in every run.
capture_copy :: proc(dst: ^render.Image, pa: render.Rect, scale120: int) {
	for &p in dst.pixels {
		p = 0xff000000
	}
	for o in srv.outputs {
		r := render.rect_intersect(pa, render.to_phys_rect(o.rect, scale120)) // o's part, at the capture scale
		if render.rect_empty(r) {
			continue
		}
		op := output_phys_rect(o) // in o's own physical pixels
		if o.scale120 == scale120 {
			for y in r.y ..< r.y + r.h {
				src := o.fb.pixels[(y - op.y) * o.fb.width + (r.x - op.x):][:r.w]
				copy(dst.pixels[(y - pa.y) * dst.width + (r.x - pa.x):][:r.w], src)
			}
			continue
		}
		// Capture pixel d shows o's pixel floor(d * o.scale / scale).
		xs := make([]int, r.w, context.temp_allocator)
		for &sx, i in xs {
			sx = clamp((r.x + i) * o.scale120 / scale120 - op.x, 0, o.fb.width - 1)
		}
		for y in r.y ..< r.y + r.h {
			sy := clamp(y * o.scale120 / scale120 - op.y, 0, o.fb.height - 1)
			src := o.fb.pixels[sy * o.fb.width:][:o.fb.width]
			row := dst.pixels[(y - pa.y) * dst.width + (r.x - pa.x):][:r.w]
			for sx, i in xs {
				row[i] = src[sx]
			}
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

// The output with this name, or nil.
find_output :: proc(name: string) -> ^Output {
	for o in srv.outputs {
		if o.name == name {
			return o
		}
	}
	return nil
}

// The "output" parameter of a request: (nil, true) when absent; on an unknown name
// it replies with an error and returns ok = false.
output_param :: proc(req: ^Request) -> (o: ^Output, ok: bool) {
	name, has := param_string(req, "output")
	if !has {
		return nil, true
	}
	if o = find_output(name); o == nil {
		reply_error(req, fmt.tprintf("no output %s", name))
		return nil, false
	}
	return o, true
}

// The capture area of a request with an "output" parameter: the output's rect. ok =
// false after an error reply (unknown name, or output together with window_id or
// region). has = false when the parameter is absent.
output_area_param :: proc(req: ^Request) -> (area: render.Rect, has, ok: bool) {
	o, found := output_param(req)
	if !found {
		return {}, false, false
	}
	if o == nil {
		return {}, false, true
	}
	_, has_w := param_int(req, "window_id")
	_, has_r := param_object(req, "region")
	if has_w || has_r {
		reply_error(req, "output cannot be combined with window_id or region")
		return {}, false, false
	}
	return o.rect, true, true
}

// The output a wl_output object is bound to.
output_of :: proc(obj: ^wl.Object) -> ^Output {
	return (^Output)(obj.data)
}

// The wl_output global of an output: at startup, or announced to every client
// (output_add).
output_add_global :: proc(o: ^Output) {
	o.global = add_global(&wl.wl_output_interface, 4, bind_output, data = o)
}

// The output goes away (output_remove): withdraw its global, and leave its wl_output
// and zxdg_output_v1 objects without data, so their requests are ignored until the
// clients destroy them. Surfaces must have left it already.
output_detach :: proc(o: ^Output) {
	remove_global(o.global)
	for b in o.binds {
		b.data = nil
	}
	for xo in o.xdg_outputs {
		xo.data = nil
		xo.on_destroy = nil
	}
	clear(&o.binds)
	clear(&o.xdg_outputs)
}

bind_output :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &output_requests
	o := output_of(obj) // set from the global (registry bind)
	if o == nil {
		return // the global was removed before this bind: an inert wl_output
	}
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
	output_send_geometry(obj)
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
		if s.client == client && o.slot in s.entered {
			wl.wl_surface_send_enter(s.obj, obj)
		}
	}
}

// The size in mm is that of a 96 dpi logical screen (mm = px * 25.4 / 96): a HiDPI
// screen has the same size, with more pixels. The mode is physical.
output_send_geometry :: proc(obj: ^wl.Object) {
	o := output_of(obj)
	wl.wl_output_send_geometry(obj, i32(o.rect.x), i32(o.rect.y), i32(o.rect.w * 254 / 960), i32(o.rect.h * 254 / 960),
		i32(wl.Wl_Output_Subpixel.unknown), "AutoDE", "Virtual Display", i32(wl.Wl_Output_Transform.normal))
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

// Send the new state of an output to its bound wl_outputs and zxdg_output_v1s:
// geometry (position), mode and scale, the xdg_output events, then one done per wl_output (from v2). A v3
// xdg_output sends the wl_output.done itself (xdg_output_send), so that output gets
// no second done.
output_send_change :: proc(o: ^Output) {
	for b in o.binds {
		output_send_geometry(b)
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

// The output at a logical point, or nil (a gap or outside the layout).
output_at :: proc(x, y: int) -> ^Output {
	for o in srv.outputs {
		if render.rect_contains(o.rect, x, y) {
			return o
		}
	}
	return nil
}

// The output nearest to a logical point (the one that contains it, if any), and the
// nearest point of that output. On a tie the output listed first wins.
output_nearest :: proc(x, y: f64) -> (^Output, f64, f64) {
	best: ^Output
	bx, by, bd := x, y, max(f64)
	for o in srv.outputs {
		r := o.rect
		cx := clamp(x, f64(r.x), f64(r.x + r.w) - 1)
		cy := clamp(y, f64(r.y), f64(r.y + r.h) - 1)
		d := (cx - x) * (cx - x) + (cy - y) * (cy - y)
		if d < bd {
			best, bx, by, bd = o, cx, cy, d
		}
	}
	return best, bx, by
}

// The main output of a logical rect: the output with the largest overlap (on a tie,
// the one listed first), or with no overlap the output nearest to its center.
output_of_rect :: proc(r: render.Rect) -> ^Output {
	best: ^Output
	area := 0
	for o in srv.outputs {
		i := render.rect_intersect(r, o.rect)
		if !render.rect_empty(i) && i.w * i.h > area {
			best, area = o, i.w * i.h
		}
	}
	if best == nil {
		best, _, _ = output_nearest(f64(r.x + r.w / 2), f64(r.y + r.h / 2))
	}
	return best
}

// The main output of a window: that of its frame.
window_output :: proc(w: ^Window) -> ^Output {
	return output_of_rect(window_frame_rect(w))
}

// ---------------------------------------------------------------------------
// Surfaces on outputs: wl_surface.enter / leave
// ---------------------------------------------------------------------------

// Bring every surface's entered outputs up to date with where it is shown: toplevels
// and their subsurfaces, popups and X override-redirect windows, the cursor surface
// and the drag icon. Runs before every frame and right away where a surface becomes
// visible (so a new surface learns its scale before it draws). A minimized window keeps
// its outputs; a surface that is not shown leaves all of them.
outputs_sweep :: proc() {
	for s in srv.surfaces {
		s.want_outputs = {}
		s.want_main = nil
	}
	for w in srv.windows {
		s := window_surface(w)
		if s == nil || !w.mapped {
			continue
		}
		if w.minimized {
			sweep_keep(s)
		} else if x, y, ok := surface_screen_pos(s); ok {
			sweep_mark(s, x, y, window_output(w)) // the whole window renders at its main output's scale
		}
	}
	for o in srv.overlays {
		if s := overlay_surface(o); s != nil {
			if x, y, ok := surface_screen_pos(s); ok {
				w, h := surface_size(s)
				sweep_mark(s, x, y, output_of_rect({x, y, max(w, 1), max(h, 1)}))
			}
		}
	}
	pointer_output, _, _ := output_nearest(seat.px, seat.py)
	if s := seat.cursor_surface; s != nil && !seat.cursor_hidden {
		sweep_mark(s, int(seat.px) - seat.cursor_hot_x, int(seat.py) - seat.cursor_hot_y, pointer_output)
	}
	if s := drag.icon; s != nil {
		sweep_mark(s, int(seat.px) + drag.icon_x, int(seat.py) + drag.icon_y, pointer_output)
	}
	for s in srv.surfaces {
		// A surface that is not shown keeps its main output (and scale).
		rescale := s.want_main != nil && s.want_main != s.main_output
		if rescale {
			s.main_output = s.want_main
		}
		if s.want_outputs != s.entered {
			surface_set_outputs(s, s.want_outputs)
		}
		if rescale {
			surface_rescale(s)
		}
	}
}

// A surface tree with its top-left at logical (x, y): each surface wants the outputs
// its rect overlaps. A surface without content yet counts as the point (x, y).
@(private = "file")
sweep_mark :: proc(s: ^Surface, x, y: int, main: ^Output) {
	s.want_main = main
	w, h := surface_size(s)
	r := render.Rect{x, y, max(w, 1), max(h, 1)}
	for o in srv.outputs {
		if !render.rect_empty(render.rect_intersect(r, o.rect)) {
			s.want_outputs += {o.slot}
		}
	}
	for c in s.stack {
		if c != s && c.sub != nil {
			sweep_mark(c, x + c.sub.x, y + c.sub.y, main)
		}
	}
}

@(private = "file")
sweep_keep :: proc(s: ^Surface) {
	s.want_outputs = s.entered
	s.want_main = s.main_output
	for c in s.stack {
		if c != s {
			sweep_keep(c)
		}
	}
}

// Send wl_surface.leave and enter for the change from s.entered to want, for each
// wl_output of the surface's client, and with the first enter the preferred buffer
// scale and transform (wl_surface v6). Toolkits such as GTK3 choose their scale from
// the outputs a surface entered.
surface_set_outputs :: proc(s: ^Surface, want: Output_Set) {
	for o in srv.outputs {
		on, was := o.slot in want, o.slot in s.entered
		if on == was {
			continue
		}
		for b in o.binds {
			if b.conn == s.obj.conn {
				if on {
					wl.wl_surface_send_enter(s.obj, b)
				} else {
					wl.wl_surface_send_leave(s.obj, b)
				}
			}
		}
	}
	s.entered = want
	if want != {} && !s.preferred_sent {
		s.preferred_sent = true
		if s.obj.version >= 6 {
			s.told_buffer_scale = client_buffer_scale(s.client, surface_scale120(s))
			wl.wl_surface_send_preferred_buffer_scale(s.obj, i32(s.told_buffer_scale))
			wl.wl_surface_send_preferred_buffer_transform(s.obj, u32(wl.Wl_Output_Transform.normal))
		}
	}
}
