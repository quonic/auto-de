package render_test

import "core:slice"
import "core:testing"
import "autode:render"

@(test)
blend_over_premultiplied :: proc(t: ^testing.T) {
	// opaque source replaces, transparent source keeps
	testing.expect_value(t, render.blend_over(0xff112233, 0xffaabbcc), 0xffaabbcc)
	testing.expect_value(t, render.blend_over(0xff112233, 0x00000000), 0xff112233)
	// 50% white over black -> mid gray
	testing.expect_value(t, render.blend_over(0xff000000, 0x80808080), 0xff808080)
	// 50% black (premultiplied: 0x80000000) over white -> ~0x7f
	got := render.blend_over(0xffffffff, 0x80000000)
	testing.expect(t, got == 0xff7f7f7f || got == 0xff808080, "half black over white")
}

@(test)
rect_math :: proc(t: ^testing.T) {
	testing.expect_value(t, render.rect_intersect({0, 0, 10, 10}, {5, 5, 10, 10}), render.Rect{5, 5, 5, 5})
	testing.expect(t, render.rect_empty(render.rect_intersect({0, 0, 10, 10}, {10, 0, 5, 5})))
	testing.expect(t, render.rect_contains({2, 2, 3, 3}, 4, 4))
	testing.expect(t, !render.rect_contains({2, 2, 3, 3}, 5, 4))
}

@(test)
blit_clips_and_scales :: proc(t: ^testing.T) {
	dst := render.image_make(8, 8)
	defer render.image_destroy(&dst)
	src := render.image_make(2, 2)
	defer render.image_destroy(&src)
	copy(src.pixels, []u32{0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff})
	render.blit(&dst, &src, 7, 7, render.image_rect(&dst)) // only the top-left pixel fits
	testing.expect_value(t, dst.pixels[7 * 8 + 7], 0xffff0000)

	render.blit_scaled(&dst, &src, 0, 0, 2, 2, 0, 0, 4, 4, render.image_rect(&dst))
	testing.expect_value(t, dst.pixels[0], 0xffff0000)     // top-left quadrant
	testing.expect_value(t, dst.pixels[3], 0xff00ff00)     // top-right
	testing.expect_value(t, dst.pixels[3 * 8], 0xff0000ff) // bottom-left
	testing.expect_value(t, dst.pixels[3 * 8 + 3], 0xffffffff)
}

@(test)
text_measure_and_fit :: proc(t: ^testing.T) {
	f := &render.FONT_REGULAR
	testing.expect_value(t, render.text_width(f, "Start"), 5 * f.cell_w)
	fitted := render.fit_text(f, "A very long window title", 10 * f.cell_w)
	testing.expect_value(t, fitted, "A very ...")
	testing.expect_value(t, render.fit_text(f, "short", 100), "short")
}

// ---------------------------------------------------------------------------
// Scale model and canvas (HiDPI)
// ---------------------------------------------------------------------------

SCALES := []int{150, 180, 210, 240} // 1.25, 1.5, 1.75, 2

@(test)
phys_rounds_half_up :: proc(t: ^testing.T) {
	Case :: struct { v, s, want: int }
	cases := []Case {
		{0, 120, 0}, {7, 120, 7}, {-7, 120, -7},
		{1, 180, 2},   // 1.5 -> 2
		{3, 180, 5},   // 4.5 -> 5
		{2, 180, 3},
		{2, 150, 3},   // 2.5 -> 3
		{1, 150, 1},   // 1.25 -> 1
		{3, 150, 4},   // 3.75 -> 4
		{1, 210, 2},   // 1.75 -> 2
		{2, 210, 4},   // 3.5 -> 4
		{5, 240, 10},
		{-1, 180, -1}, // -1.5 -> -1 (half up, not away from zero)
		{-3, 180, -4}, // -4.5 -> -4
		{-1, 210, -2}, // -1.75 -> -2
		{-2, 150, -2}, // -2.5 -> -2
	}
	for c in cases {
		testing.expectf(t, render.to_phys(c.v, c.s) == c.want, "to_phys(%d, %d) = %d, want %d",
			c.v, c.s, render.to_phys(c.v, c.s), c.want)
	}
}

// to_logical is the inverse of to_phys (X native mode maps X sizes and positions
// back with it): exact on the values to_phys gives, and the next one between them.
@(test)
logical_inverts_phys :: proc(t: ^testing.T) {
	for s in ([]int{120, 150, 156, 180, 210, 240, 360, 480}) {
		for v in -50 ..= 500 {
			p := render.to_phys(v, s)
			testing.expectf(t, render.to_logical(p, s) == v, "scale %d: to_logical(to_phys(%d)) = %d", s, v, render.to_logical(p, s))
			// A physical value between phys(v - 1) and phys(v) maps up to v.
			for q in render.to_phys(v - 1, s) + 1 ..< p {
				testing.expectf(t, render.to_logical(q, s) == v, "scale %d: to_logical(%d) = %d, want %d", s, q, render.to_logical(q, s), v)
			}
		}
	}
	testing.expect_value(t, render.to_logical(481, 180), 321) // X 481 at 1.5 -> logical 321 (X 482)
	testing.expect_value(t, render.to_logical(-2, 180), -1) // between phys(-2) = -3 and phys(-1) = -1
}

@(test)
phys_rects_tile :: proc(t: ^testing.T) {
	widths := []int{1, 2, 3, 1, 5, 7, 1, 1, 4, 24, 13}
	for s in SCALES {
		for start in -9 ..= 9 {
			x := start
			prev := render.to_phys_rect({x, x, 0, 0}, s)
			for w in widths {
				r := render.to_phys_rect({x, x, w, w}, s)
				// No gap, no overlap, in both directions; every logical pixel is visible.
				testing.expectf(t, r.x == prev.x + prev.w && r.y == prev.y + prev.h,
					"scale %d: rect at %d does not continue the previous one", s, x)
				testing.expect(t, r.w >= w && r.h >= w)
				prev = r
				x += w
			}
			// The tiles add up to the mapped union.
			total := render.to_phys_rect({start, start, x - start, x - start}, s)
			testing.expect_value(t, prev.x + prev.w, total.x + total.w)
		}
		// The cascade positions (32 + n * 24) map to whole physical pixels.
		for n in 0 ..< 20 {
			v := 32 + n * 24
			testing.expectf(t, render.to_phys(v, s) * 120 == v * s, "cascade %d at scale %d is not whole", v, s)
		}
	}
}

// Every shell primitive, in logical coordinates.
@(private = "file")
draw_scene :: proc(cv: render.Canvas) {
	render.fill_rect(cv, {0, 0, 64, 48}, render.C_DESKTOP)
	render.fill_rect(cv, {2, 2, 40, 30}, render.C_FACE)
	render.draw_bevel(cv, {2, 2, 40, 30}, .Raised)
	render.draw_bevel(cv, {44, 2, 18, 10}, .Sunken)
	render.draw_bevel(cv, {44, 14, 18, 6}, .Raised_Thin)
	render.draw_bevel(cv, {44, 22, 18, 6}, .Sunken_Thin)
	render.stroke_rect(cv, {44, 30, 18, 6}, 0xff112233)
	render.fill_gradient_h(cv, {5, 5, 30, 6}, render.C_NAVY, render.C_TITLE_END)
	render.fill_gradient_v(cv, {36, 5, 4, 20}, render.C_SHADOW, render.C_NAVY)
	render.draw_caption_button(cv, {5, 13, 16, 14}, .Close, false)
	render.draw_caption_button(cv, {21, 13, 16, 14}, .Restore, true)
	render.fill_rect(cv, {3, 36, 21, 9}, render.C_WHITE)
	render.draw_checker(cv, {3, 36, 21, 9}, render.C_FACE)
	// Clipped on the left, right and bottom.
	render.draw_text(cv, &render.FONT_BOLD, 22, 33, "Ab?", render.C_BLACK, {24, 34, 20, 10})
	render.draw_arrow_cursor(cv, 50, 36)
	render.draw_ibeam_cursor(cv, 58, 41)
	// Partly outside the image: clipped, not a crash.
	render.draw_bevel(cv, {-3, 44, 10, 10}, .Raised)
	render.draw_checker(cv, {60, -1, 8, 4}, render.C_BLACK)
}

// Reference magnification: every logical pixel of src fills [phys(x), phys(x + 1)).
@(private = "file")
magnify :: proc(src: ^render.Image, s: int) -> render.Image {
	out := render.image_make(render.to_phys(src.width, s), render.to_phys(src.height, s))
	for y in 0 ..< src.height {
		for x in 0 ..< src.width {
			render.fill_rect(&out, render.to_phys_rect({x, y, 1, 1}, s), src.pixels[y * src.width + x])
		}
	}
	return out
}

@(private = "file")
expect_same :: proc(t: ^testing.T, got, want: ^render.Image, what: string) {
	testing.expectf(t, got.width == want.width && got.height == want.height, "%s: size %dx%d, want %dx%d",
		what, got.width, got.height, want.width, want.height)
	if got.width != want.width || got.height != want.height {
		return
	}
	for p, i in got.pixels {
		if p != want.pixels[i] {
			testing.expectf(t, false, "%s: pixel (%d, %d) = %08x, want %08x", what, i % got.width, i / got.width,
				p, want.pixels[i])
			return
		}
	}
}

@(test)
canvas_at_scale_1_is_image_space :: proc(t: ^testing.T) {
	a := render.image_make(64, 48)
	defer render.image_destroy(&a)
	draw_scene(render.canvas_make(&a, 120))
	// Spot checks against the code before the canvas: the 1px bevel and the checker.
	testing.expect_value(t, a.pixels[2 * 64 + 2], render.C_LIGHT)        // raised: outer top-left
	testing.expect_value(t, a.pixels[3 * 64 + 3], render.C_WHITE)        // raised: inner top-left
	testing.expect_value(t, a.pixels[31 * 64 + 41], render.C_BLACK)      // raised: outer bottom-right
	testing.expect_value(t, a.pixels[36 * 64 + 3], render.C_FACE)        // checker starts at r.x on even rows
	testing.expect_value(t, a.pixels[36 * 64 + 4], render.C_WHITE)
	testing.expect_value(t, a.pixels[37 * 64 + 3], render.C_WHITE)       // and at r.x + 1 on odd rows
	testing.expect_value(t, a.pixels[37 * 64 + 4], render.C_FACE)
}

@(test)
canvas_magnifies_through_edges :: proc(t: ^testing.T) {
	base := render.image_make(64, 48)
	defer render.image_destroy(&base)
	draw_scene(render.canvas_make(&base, 120))
	for s in SCALES {
		want := magnify(&base, s)
		defer render.image_destroy(&want)
		got := render.image_make(render.to_phys(64, s), render.to_phys(48, s))
		defer render.image_destroy(&got)
		draw_scene(render.canvas_make(&got, s))
		expect_same(t, &got, &want, "scene")
	}
}

@(test)
canvas_expected_pixels :: proc(t: ^testing.T) {
	// Scale 2: every logical pixel is a 2x2 block.
	img := render.image_make(8, 8)
	defer render.image_destroy(&img)
	cv := render.canvas_make(&img, 240)
	render.fill_rect(cv, {1, 1, 2, 1}, 0xffff0000)
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			want := u32(0)
			if x >= 2 && x < 6 && y >= 2 && y < 4 {
				want = 0xffff0000
			}
			testing.expectf(t, img.pixels[y * 8 + x] == want, "240: (%d, %d) = %08x", x, y, img.pixels[y * 8 + x])
		}
	}
	// Scale 1.5: logical columns 0, 1, 2 are physical [0, 2), [2, 3), [3, 5).
	row := render.image_make(5, 1)
	defer render.image_destroy(&row)
	render.draw_pattern(render.canvas_make(&row, 180), 0, 0, {"#.#"}, 0xff0000ff)
	B :: u32(0xff0000ff)
	testing.expect_value(t, row.pixels[0], B)
	testing.expect_value(t, row.pixels[1], B)
	testing.expect_value(t, row.pixels[2], 0)
	testing.expect_value(t, row.pixels[3], B)
	testing.expect_value(t, row.pixels[4], B)
}

// A canvas with an origin (a crop of the screen) draws the same pixels as the full
// canvas does in that area: the cursor in a screenshot sits where it is on screen.
@(test)
canvas_origin_matches_crop :: proc(t: ^testing.T) {
	for s in ([]int{120, 180, 240}) {
		full := render.image_make(render.to_phys(64, s), render.to_phys(48, s))
		defer render.image_destroy(&full)
		draw_scene(render.canvas_make(&full, s))
		area := render.Rect{render.to_phys(5, s) - 1, render.to_phys(17, s) + 1, render.to_phys(50, s), render.to_phys(30, s)}
		want := render.crop(&full, area)
		defer render.image_destroy(&want)
		got := render.image_make(area.w, area.h)
		defer render.image_destroy(&got)
		draw_scene(render.canvas_make(&got, s, area.x, area.y))
		expect_same(t, &got, &want, "crop")
	}
}

@(test)
scale_area_averages_exactly :: proc(t: ^testing.T) {
	// 2:1 of a 4x2 image: each output pixel is the exact average of a 2x2 block.
	src := render.image_make(4, 2)
	defer render.image_destroy(&src)
	copy(src.pixels, []u32 {
		0xff000000, 0xff0000ff, 0xffffffff, 0xffffffff,
		0xff00ff00, 0xffff0000, 0xffffffff, 0xff000000,
	})
	out := render.scale_area(&src, 0.5)
	defer render.image_destroy(&out)
	testing.expect_value(t, out.width, 2)
	testing.expect_value(t, out.height, 1)
	// (0+0+0+255)/4 = 63.75 -> 64 for R, G and B; alpha stays opaque.
	testing.expect_value(t, out.pixels[0], 0xff404040)
	// 3 white + 1 black: 191.25 -> 191
	testing.expect_value(t, out.pixels[1], 0xffbfbfbf)

	// A 1px checkerboard reduced 2:1 is uniform grey (127.5 rounds half up).
	chk := render.image_make(6, 6)
	defer render.image_destroy(&chk)
	for &p, i in chk.pixels {
		p = (i % 6 + i / 6) % 2 == 0 ? 0xffffffff : 0xff000000
	}
	half := render.scale_area(&chk, 0.5)
	defer render.image_destroy(&half)
	for p in half.pixels {
		testing.expect_value(t, p, 0xff808080)
	}

	// A non-integer factor: weights are exact, and the same input gives the same bytes.
	a := render.scale_area(&chk, 0.4)
	defer render.image_destroy(&a)
	b := render.scale_area(&chk, 0.4)
	defer render.image_destroy(&b)
	testing.expect_value(t, a.width, 2)
	testing.expect(t, slice.equal(a.pixels, b.pixels))
	// Flat colors stay flat at any factor.
	flat := render.image_make(7, 5)
	defer render.image_destroy(&flat)
	for &p in flat.pixels {
		p = 0xff336699
	}
	f := render.scale_area(&flat, 0.3)
	defer render.image_destroy(&f)
	for p in f.pixels {
		testing.expect_value(t, p, 0xff336699)
	}
}

@(test)
blit_scaled_area_reduces_exactly :: proc(t: ^testing.T) {
	// 2:1 of a 4x2 source rect (inside a larger source) at (3, 1) of the destination:
	// each pixel is the exact average of a 2x2 block, rounded half up.
	src := render.image_make(6, 3)
	defer render.image_destroy(&src)
	for &p in src.pixels {
		p = 0xffff00ff // outside the source rect: must not be read
	}
	quad := []u32 {
		0xff000000, 0xff0000ff, 0xffffffff, 0xffffffff,
		0xff00ff00, 0xffff0000, 0xffffffff, 0xff000000,
	}
	for v, i in quad {
		src.pixels[(1 + i / 4) * 6 + 1 + i % 4] = v
	}
	dst := render.image_make(6, 3)
	defer render.image_destroy(&dst)
	render.blit_scaled_area(&dst, &src, 1, 1, 4, 2, 3, 1, 2, 1, render.image_rect(&dst))
	testing.expect_value(t, dst.pixels[1 * 6 + 3], 0xff404040)
	testing.expect_value(t, dst.pixels[1 * 6 + 4], 0xffbfbfbf)
	testing.expect_value(t, dst.pixels[1 * 6 + 2], 0)
	testing.expect_value(t, dst.pixels[1 * 6 + 5], 0)

	// A 1px checkerboard reduced 2:1 is uniform grey (127.5 rounds half up).
	chk := render.image_make(8, 8)
	defer render.image_destroy(&chk)
	for &p, i in chk.pixels {
		p = (i % 8 + i / 8) % 2 == 0 ? 0xffffffff : 0xff000000
	}
	half := render.image_make(4, 4)
	defer render.image_destroy(&half)
	render.blit_scaled_area(&half, &chk, 0, 0, 8, 8, 0, 0, 4, 4, render.image_rect(&half))
	for p in half.pixels {
		testing.expect_value(t, p, 0xff808080)
	}

	// 4:3 (a scale-2 buffer on a 1.5 output): the whole-image result equals scale_area,
	// the same input gives the same bytes, and a clipped blit is a crop of the full one.
	big := render.image_make(12, 12)
	defer render.image_destroy(&big)
	for &p, i in big.pixels {
		p = 0xff000000 | u32(i * 37 % 256) << 16 | u32(i * 91 % 256) << 8 | u32(i * 13 % 256)
	}
	ref := render.scale_area(&big, 0.75)
	defer render.image_destroy(&ref)
	a := render.image_make(9, 9)
	defer render.image_destroy(&a)
	b := render.image_make(9, 9)
	defer render.image_destroy(&b)
	render.blit_scaled_area(&a, &big, 0, 0, 12, 12, 0, 0, 9, 9, render.image_rect(&a))
	render.blit_scaled_area(&b, &big, 0, 0, 12, 12, 0, 0, 9, 9, render.image_rect(&b))
	testing.expect(t, slice.equal(a.pixels, ref.pixels))
	testing.expect(t, slice.equal(a.pixels, b.pixels))
	c := render.image_make(9, 9)
	defer render.image_destroy(&c)
	clip := render.Rect{2, 3, 5, 4}
	render.blit_scaled_area(&c, &big, 0, 0, 12, 12, 0, 0, 9, 9, clip)
	for y in 0 ..< 9 {
		for x in 0 ..< 9 {
			want := render.rect_contains(clip, x, y) ? a.pixels[y * 9 + x] : 0
			testing.expect_value(t, c.pixels[y * 9 + x], want)
		}
	}

	// Premultiplied alpha: half-transparent black over white, averaged then blended.
	al := render.image_make(2, 2)
	defer render.image_destroy(&al)
	al.alpha = true
	for &p in al.pixels {
		p = 0x80000000
	}
	wd := render.image_make(1, 1)
	defer render.image_destroy(&wd)
	wd.pixels[0] = 0xffffffff
	render.blit_scaled_area(&wd, &al, 0, 0, 2, 2, 0, 0, 1, 1, render.image_rect(&wd))
	testing.expect_value(t, wd.pixels[0], render.blend_over(0xffffffff, 0x80000000))
}
