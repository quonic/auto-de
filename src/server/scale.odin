// Output scale. Everything outside the render pass, the capture paths (screenshot,
// recorder, wait_for_change) and nested.odin works in logical coordinates; these
// helpers convert to the physical pixels of the framebuffer. The scale is stored in
// 120ths (srv.scale120), like wp_fractional_scale_v1. See docs/PLAN.md, milestone 10.
package server

import "autode:render"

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
