// Scale model: logical coordinates (the WM, the shell, the control API) map to
// physical pixels (the framebuffer) through a scale stored in 120ths, the unit of
// wp_fractional_scale_v1 (1 = 120, 1.5 = 180, 2 = 240). The math is integer only,
// so the result never depends on floating-point rounding.
package render

SCALE_1 :: 120

// Physical coordinate of the logical coordinate v: v * scale120 / 120, rounded half
// up. Floor division, so negative coordinates (windows moved off screen) round the
// same way as positive ones and the mapping stays monotonic.
to_phys :: #force_inline proc "contextless" (v, scale120: int) -> int {
	n := v * scale120 + SCALE_1 / 2
	q := n / SCALE_1
	if n % SCALE_1 < 0 {
		q -= 1
	}
	return q
}

// The smallest logical coordinate whose to_phys is at least p: ceil((p*120 - 60) /
// scale120). It is the exact inverse of to_phys on the values to_phys gives
// (to_phys(to_logical(to_phys(v))) == to_phys(v)); a physical value between two of
// them maps up to the next one. Used where physical X11 coordinates (X native mode)
// come back into the logical space.
to_logical :: #force_inline proc "contextless" (p, scale120: int) -> int {
	n := p * SCALE_1 - SCALE_1 / 2
	q := n / scale120
	if n % scale120 > 0 {
		q += 1
	}
	return q
}

// A logical rect maps through its two edges: [phys(x), phys(x + w)). Rects that tile
// in logical space therefore tile in physical space, with no gaps and no overlaps.
to_phys_rect :: proc "contextless" (r: Rect, scale120: int) -> Rect {
	x0 := to_phys(r.x, scale120)
	y0 := to_phys(r.y, scale120)
	return {x0, y0, to_phys(r.x + r.w, scale120) - x0, to_phys(r.y + r.h, scale120) - y0}
}

// A physical image that the shell primitives draw into with logical coordinates.
// Logical point (x, y) is at physical pixel (phys(x) - ox, phys(y) - oy) of img.
// The origin is used when the image is a crop of the screen (a screenshot or a
// recording frame) and the drawing is placed in screen coordinates (the cursor).
Canvas :: struct {
	img:      ^Image,
	scale120: int,
	ox, oy:   int, // physical position of img in the screen
}

canvas_make :: proc(img: ^Image, scale120: int, ox := 0, oy := 0) -> Canvas {
	return {img = img, scale120 = scale120, ox = ox, oy = oy}
}

// Physical rect in img of a logical rect.
canvas_rect :: proc(cv: Canvas, r: Rect) -> Rect {
	if cv.scale120 == SCALE_1 {
		return {r.x - cv.ox, r.y - cv.oy, r.w, r.h}
	}
	p := to_phys_rect(r, cv.scale120)
	return {p.x - cv.ox, p.y - cv.oy, p.w, p.h}
}

// Physical point in img of a logical point.
canvas_point :: proc(cv: Canvas, x, y: int) -> (int, int) {
	return to_phys(x, cv.scale120) - cv.ox, to_phys(y, cv.scale120) - cv.oy
}

canvas_fill_rect :: proc(cv: Canvas, r: Rect, color: u32) {
	image_fill_rect(cv.img, canvas_rect(cv, r), color)
}

canvas_stroke_rect :: proc(cv: Canvas, r: Rect, color: u32) {
	canvas_fill_rect(cv, {r.x, r.y, r.w, 1}, color)
	canvas_fill_rect(cv, {r.x, r.y + r.h - 1, r.w, 1}, color)
	canvas_fill_rect(cv, {r.x, r.y, 1, r.h}, color)
	canvas_fill_rect(cv, {r.x + r.w - 1, r.y, 1, r.h}, color)
}

fill_rect :: proc {
	canvas_fill_rect,
	image_fill_rect,
}

stroke_rect :: proc {
	canvas_stroke_rect,
	image_stroke_rect,
}
