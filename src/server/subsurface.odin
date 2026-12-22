package server

// wl_subcompositor / wl_subsurface, wp_viewporter, wp_single_pixel_buffer,
// wp_cursor_shape: the protocols real toolkits expect beyond the core.

import "autode:render"
import wl "autode:wl"

Subsurface :: struct {
	obj:     ^wl.Object,
	surface: ^Surface,
	parent:  ^Surface,
	x, y:    int,
	p_x:     int,
	p_y:     int,
	p_pos:   bool, // position change pending until the parent's state is applied
	sync:    bool, // set_sync (the default), see subsurface_synced
}

// ---------------------------------------------------------------------------
// wl_subcompositor
// ---------------------------------------------------------------------------

bind_subcompositor :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &subcompositor_requests
}

subcompositor_requests := wl.Wl_Subcompositor_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_subsurface = proc(obj: ^wl.Object, id: ^wl.Object, surface: ^wl.Object, parent: ^wl.Object) {
		s := surface_from(surface)
		p := surface_from(parent)
		if s.role != .None && s.role != .Subsurface || s.sub != nil {
			wl.post_error(obj, u32(wl.Wl_Subcompositor_Error.bad_surface), "surface already has a role")
			return
		}
		if s == p || surface_is_ancestor(s, p) {
			wl.post_error(obj, u32(wl.Wl_Subcompositor_Error.bad_parent), "invalid parent")
			return
		}
		sub := new(Subsurface)
		sub.obj = id
		sub.surface = s
		sub.parent = p
		sub.sync = true
		s.role = .Subsurface
		s.sub = sub
		id.data = sub
		id.handlers = &subsurface_requests
		id.on_destroy = subsurface_destroyed
		// New subsurfaces go on top of the parent's stack, with its next commit.
		surface_ensure_pending_stack(p)
		append(&p.p_stack, s)
	},
}

surface_is_ancestor :: proc(a, s: ^Surface) -> bool {
	for x := s; x != nil && x.sub != nil; x = x.sub.parent {
		if x.sub.parent == a {
			return true
		}
	}
	return false
}

// Whether commits of a surface wait for its parent: it is in synchronized mode,
// or an ancestor is.
subsurface_synced :: proc(s: ^Surface) -> bool {
	for x := s; x.sub != nil && x.sub.parent != nil; x = x.sub.parent {
		if x.sub.sync {
			return true
		}
	}
	return false
}

// A surface's stack holds itself and its subsurfaces, bottom to top.
surface_ensure_pending_stack :: proc(s: ^Surface) {
	if len(s.p_stack) > 0 {
		return
	}
	if len(s.stack) == 0 {
		append(&s.p_stack, s)
	} else {
		append(&s.p_stack, ..s.stack[:])
	}
}

// Remove a subsurface at once (current and pending).
stack_remove :: proc(p: ^Surface, s: ^Surface) {
	for stack in ([]^[dynamic]^Surface{&p.stack, &p.p_stack}) {
		for x, i in stack {
			if x == s {
				ordered_remove(stack, i)
				break
			}
		}
	}
}

subsurface_destroyed :: proc(obj: ^wl.Object) {
	sub := (^Subsurface)(obj.data)
	if sub.parent != nil {
		stack_remove(sub.parent, sub.surface)
	}
	if sub.surface != nil {
		sub.surface.sub = nil
		surface_apply_cache(sub.surface) // not shown any more, but its frame callbacks must not get lost
	}
	free(sub)
	damage_all()
}

// Called when a surface goes away: detach it from its parent and orphan its children.
surface_tree_destroyed :: proc(s: ^Surface) {
	if s.sub != nil && s.sub.parent != nil {
		stack_remove(s.sub.parent, s)
		s.sub.surface = nil
		s.sub.parent = nil
	}
	for stack in ([][]^Surface{s.stack[:], s.p_stack[:]}) {
		for c in stack {
			if c != s && c.sub != nil {
				c.sub.parent = nil
			}
		}
	}
	delete(s.stack)
	delete(s.p_stack)
}

subsurface_requests := wl.Wl_Subsurface_Requests {
	destroy = proc(obj: ^wl.Object) {},
	set_position = proc(obj: ^wl.Object, x: i32, y: i32) {
		sub := (^Subsurface)(obj.data)
		sub.p_x = int(x)
		sub.p_y = int(y)
		sub.p_pos = true
	},
	place_above = proc(obj: ^wl.Object, sibling: ^wl.Object) {
		subsurface_restack(obj, sibling, true)
	},
	place_below = proc(obj: ^wl.Object, sibling: ^wl.Object) {
		subsurface_restack(obj, sibling, false)
	},
	set_sync = proc(obj: ^wl.Object) {
		(^Subsurface)(obj.data).sync = true
	},
	set_desync = proc(obj: ^wl.Object) {
		sub := (^Subsurface)(obj.data)
		sub.sync = false
		if sub.surface != nil {
			subsurface_desynced(sub.surface)
		}
	},
}

subsurface_restack :: proc(obj: ^wl.Object, sibling_obj: ^wl.Object, above: bool) {
	sub := (^Subsurface)(obj.data)
	p := sub.parent
	if p == nil || sub.surface == nil {
		return
	}
	sibling := surface_from(sibling_obj)
	surface_ensure_pending_stack(p)
	for x, i in p.p_stack {
		if x == sub.surface {
			ordered_remove(&p.p_stack, i)
			break
		}
	}
	for x, i in p.p_stack {
		if x == sibling {
			inject_at(&p.p_stack, above ? i + 1 : i, sub.surface)
			return
		}
	}
	append(&p.p_stack, sub.surface)
	wl.post_error(obj, u32(wl.Wl_Subsurface_Error.bad_surface), "sibling is not a sibling or the parent")
}

// The parent's state was applied: apply what its subsurfaces have waiting for it
// (stacking, positions, cached commits).
subsurfaces_parent_applied :: proc(p: ^Surface) {
	restacked := len(p.p_stack) > 0
	if restacked {
		p.stack, p.p_stack = p.p_stack, p.stack
		clear(&p.p_stack)
	}
	for c in p.stack {
		if c == p || c.sub == nil {
			continue
		}
		if c.sub.p_pos {
			c.sub.x = c.sub.p_x
			c.sub.y = c.sub.p_y
			c.sub.p_pos = false
		}
		surface_apply_cache(c)
	}
	if restacked {
		outputs_sweep() // new subsurfaces: the parent may be on outputs already
	}
}

// set_desync: commits that waited for the parent apply now, unless an ancestor
// is still synchronized. The same goes for desynchronized children.
subsurface_desynced :: proc(s: ^Surface) {
	if subsurface_synced(s) {
		return
	}
	surface_apply_cache(s)
	for c in s.stack {
		if c != s {
			subsurface_desynced(c)
		}
	}
}

// ---------------------------------------------------------------------------
// Surface size and drawing (viewport + buffer scale aware)
// ---------------------------------------------------------------------------

// Size of a surface in logical pixels.
surface_size :: proc(s: ^Surface) -> (int, int) {
	w, h := surface_size_local(s)
	if x_native_surface(s) {
		// X native mode: surface-local units are physical (xwm_scale.odin).
		return logical_from_x(w), logical_from_x(h)
	}
	return w, h
}

// Size of a surface in its own surface-local units: logical pixels, except for
// Xwayland surfaces in X native mode (physical pixels).
surface_size_local :: proc(s: ^Surface) -> (int, int) {
	if !s.has_content {
		return 0, 0
	}
	if s.vp_dst_w > 0 {
		return s.vp_dst_w, s.vp_dst_h
	}
	if s.vp_src.w > 0 {
		return int(s.vp_src.w), int(s.vp_src.h)
	}
	scale := max(s.scale, 1)
	return s.texture.width / scale, s.texture.height / scale
}

// Draw a surface with its top-left at logical (x, y). It is placed at phys(x), and
// its destination size is phys(w) x phys(h) at the canvas scale: a buffer of exactly that
// size is copied 1:1. A larger buffer (reduced on both axes, for example a scale-2
// buffer on a 1.5 output) is area-averaged; any other is scaled nearest-neighbour.
draw_surface :: proc(cv: render.Canvas, s: ^Surface, x, y: int) {
	if !s.has_content {
		return
	}
	w, h := surface_size(s)
	dx, dy := render.canvas_point(cv, x, y)
	dw, dh := render.to_phys(w, cv.scale120), render.to_phys(h, cv.scale120)
	clip := render.image_rect(cv.img)
	if s.vp_src.w <= 0 && dw == s.texture.width && dh == s.texture.height {
		render.blit(cv.img, &s.texture, dx, dy, clip)
		return
	}
	scale := f64(max(s.scale, 1))
	sx, sy, sw, sh := 0.0, 0.0, f64(s.texture.width), f64(s.texture.height)
	if s.vp_src.w > 0 {
		sx, sy, sw, sh = s.vp_src.x * scale, s.vp_src.y * scale, s.vp_src.w * scale, s.vp_src.h * scale
	}
	if sw >= f64(dw) && sh >= f64(dh) && is_whole(sx) && is_whole(sy) && is_whole(sw) && is_whole(sh) &&
	   sx + sw <= f64(s.texture.width) && sy + sh <= f64(s.texture.height) {
		render.blit_scaled_area(cv.img, &s.texture, int(sx), int(sy), int(sw), int(sh), dx, dy, dw, dh, clip)
		return
	}
	render.blit_scaled(cv.img, &s.texture, sx, sy, sw, sh, dx, dy, dw, dh, clip)
}

// A non-negative whole number of pixels (an area average needs whole source pixels).
@(private = "file")
is_whole :: proc(v: f64) -> bool {
	return v >= 0 && v == f64(int(v))
}

// Draw a surface and its subsurfaces in stacking order (x, y logical).
draw_surface_tree :: proc(cv: render.Canvas, s: ^Surface, x, y: int) {
	if len(s.stack) == 0 {
		draw_surface(cv, s, x, y)
		return
	}
	for c in s.stack {
		if c == s {
			draw_surface(cv, s, x, y)
		} else if c.sub != nil {
			draw_surface_tree(cv, c, x + c.sub.x, y + c.sub.y)
		}
	}
}

// Topmost surface of the tree at a screen point (x, y = tree origin).
surface_tree_at :: proc(s: ^Surface, x, y: int, px, py: f64) -> ^Surface {
	for i := len(s.stack) - 1; i >= 0; i -= 1 {
		c := s.stack[i]
		if c != s && c.sub != nil {
			if hit := surface_tree_at(c, x + c.sub.x, y + c.sub.y, px, py); hit != nil {
				return hit
			}
		}
	}
	w, h := surface_size(s)
	if s.has_content && render.rect_contains({x, y, w, h}, int(px), int(py)) {
		lx, ly := int(px) - x, int(py) - y
		if surface_accepts_input(s, lx, ly) {
			return s
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// wp_viewporter
// ---------------------------------------------------------------------------

bind_viewporter :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &viewporter_requests
}

viewporter_requests := wl.Wp_Viewporter_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_viewport = proc(obj: ^wl.Object, id: ^wl.Object, surface: ^wl.Object) {
		s := surface_from(surface)
		if s.viewport != nil {
			wl.post_error(obj, u32(wl.Wp_Viewporter_Error.viewport_exists), "surface already has a viewport")
			return
		}
		s.viewport = id
		id.data = s
		id.handlers = &viewport_requests
		id.on_destroy = proc(obj: ^wl.Object) {
			if s := (^Surface)(obj.data); s != nil {
				s.viewport = nil
				s.pending.vp_src = {}
				s.pending.vp_dst_w = 0
				s.pending.vp_dst_h = 0
				s.pending.vp_changed = true
			}
		}
	},
}

Rect_F :: struct {
	x, y, w, h: f64,
}

viewport_requests := wl.Wp_Viewport_Requests {
	destroy = proc(obj: ^wl.Object) {},
	set_source = proc(obj: ^wl.Object, x, y, width, height: wl.Fixed) {
		s := (^Surface)(obj.data)
		if s == nil { return }
		if i32(width) == -256 { // -1.0: unset
			s.pending.vp_src = {}
		} else {
			s.pending.vp_src = {wl.fixed_to_f64(x), wl.fixed_to_f64(y), wl.fixed_to_f64(width), wl.fixed_to_f64(height)}
		}
		s.pending.vp_changed = true
	},
	set_destination = proc(obj: ^wl.Object, width, height: i32) {
		s := (^Surface)(obj.data)
		if s == nil { return }
		if width == -1 {
			s.pending.vp_dst_w = 0
			s.pending.vp_dst_h = 0
		} else if width <= 0 || height <= 0 {
			wl.post_error(obj, u32(wl.Wp_Viewport_Error.bad_value), "invalid destination size")
			return
		} else {
			s.pending.vp_dst_w = int(width)
			s.pending.vp_dst_h = int(height)
		}
		s.pending.vp_changed = true
	},
}

// ---------------------------------------------------------------------------
// wp_single_pixel_buffer_manager_v1
// ---------------------------------------------------------------------------

bind_single_pixel :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &single_pixel_requests
}

single_pixel_requests := wl.Wp_Single_Pixel_Buffer_Manager_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	create_u32_rgba_buffer = proc(obj: ^wl.Object, id: ^wl.Object, r, g, b, a: u32) {
		buf := new(Buffer)
		buf.obj = id
		buf.kind = .Single_Pixel
		buf.width = 1
		buf.height = 1
		// Values are premultiplied, full u32 range.
		buf.color = (a >> 24) << 24 | (r >> 24) << 16 | (g >> 24) << 8 | (b >> 24)
		id.data = buf
		id.handlers = &buffer_requests
		id.on_destroy = buffer_destroyed
	},
}

// ---------------------------------------------------------------------------
// wp_cursor_shape_manager_v1
// ---------------------------------------------------------------------------

bind_cursor_shape :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &cursor_shape_manager_requests
}

cursor_shape_manager_requests := wl.Wp_Cursor_Shape_Manager_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_pointer = proc(obj: ^wl.Object, cursor_shape_device: ^wl.Object, pointer: ^wl.Object) {
		cursor_shape_device.handlers = &cursor_shape_device_requests
	},
	get_tablet_tool_v2 = proc(obj: ^wl.Object, cursor_shape_device: ^wl.Object, tablet_tool: ^wl.Object) {
		cursor_shape_device.handlers = &cursor_shape_device_requests
	},
}

cursor_shape_device_requests := wl.Wp_Cursor_Shape_Device_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	set_shape = proc(obj: ^wl.Object, serial: u32, shape: u32) {
		if seat.pointer_focus == nil || seat.pointer_focus.obj.conn != obj.conn {
			return
		}
		seat.cursor_surface = nil
		seat.cursor_hidden = false
		seat.cursor_shape = shape
	},
}
