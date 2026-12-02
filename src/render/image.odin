// Software rendering primitives. Pixels are 0xAARRGGBB u32 (= wl_shm ARGB8888
// little-endian), premultiplied alpha.
package render

Image :: struct {
	width:  int,
	height: int,
	pixels: []u32, // width*height, tightly packed
	alpha:  bool,  // false: treat alpha channel as 0xff
}

Rect :: struct {
	x, y, w, h: int,
}

image_make :: proc(w, h: int, alpha := false) -> Image {
	return Image{width = w, height = h, pixels = make([]u32, max(w * h, 0)), alpha = alpha}
}

image_destroy :: proc(img: ^Image) {
	delete(img.pixels)
	img^ = {}
}

// Resize, discarding contents if the size changed.
image_resize :: proc(img: ^Image, w, h: int) {
	if img.width == w && img.height == h && img.pixels != nil {
		return
	}
	delete(img.pixels)
	img.width = w
	img.height = h
	img.pixels = make([]u32, max(w * h, 0))
}

rect_intersect :: proc(a, b: Rect) -> Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	if x1 <= x0 || y1 <= y0 {
		return {}
	}
	return {x0, y0, x1 - x0, y1 - y0}
}

rect_contains :: proc(r: Rect, x, y: int) -> bool {
	return x >= r.x && y >= r.y && x < r.x + r.w && y < r.y + r.h
}

rect_empty :: proc(r: Rect) -> bool {
	return r.w <= 0 || r.h <= 0
}

image_rect :: proc(img: ^Image) -> Rect {
	return {0, 0, img.width, img.height}
}

image_fill_rect :: proc(dst: ^Image, r: Rect, color: u32) {
	c := rect_intersect(r, image_rect(dst))
	for y in c.y ..< c.y + c.h {
		row := dst.pixels[y * dst.width + c.x:][:c.w]
		for &p in row {
			p = color
		}
	}
}

// Draw a 1px rectangle outline.
image_stroke_rect :: proc(dst: ^Image, r: Rect, color: u32) {
	image_fill_rect(dst, {r.x, r.y, r.w, 1}, color)
	image_fill_rect(dst, {r.x, r.y + r.h - 1, r.w, 1}, color)
	image_fill_rect(dst, {r.x, r.y, 1, r.h}, color)
	image_fill_rect(dst, {r.x + r.w - 1, r.y, 1, r.h}, color)
}

// Premultiplied "over": dst = src + dst * (1 - src.a)
blend_over :: #force_inline proc "contextless" (dst, src: u32) -> u32 {
	a := src >> 24
	if a == 0xff {
		return src
	}
	if src == 0 {
		return dst
	}
	inv := 255 - a
	ch :: #force_inline proc "contextless" (d, s, inv: u32, shift: u32) -> u32 {
		v := ((d >> shift) & 0xff) * inv
		v = (v + 128 + ((v + 128) >> 8)) >> 8 // exact /255 with rounding
		return min(v + ((s >> shift) & 0xff), 0xff) << shift
	}
	return ch(dst, src, inv, 24) | ch(dst, src, inv, 16) | ch(dst, src, inv, 8) | ch(dst, src, inv, 0)
}

// Copy `src` to `dst` at (x, y), clipped to `clip` (in dst coordinates).
blit :: proc(dst: ^Image, src: ^Image, x, y: int, clip: Rect) {
	area := rect_intersect(rect_intersect({x, y, src.width, src.height}, image_rect(dst)), clip)
	if rect_empty(area) {
		return
	}
	sx := area.x - x
	sy := area.y - y
	for row in 0 ..< area.h {
		d := dst.pixels[(area.y + row) * dst.width + area.x:][:area.w]
		s := src.pixels[(sy + row) * src.width + sx:][:area.w]
		if src.alpha {
			for i in 0 ..< area.w {
				d[i] = blend_over(d[i], s[i])
			}
		} else {
			for i in 0 ..< area.w {
				d[i] = s[i] | 0xff000000
			}
		}
	}
}

// Copy a region of `src` into a new image (for screenshots).
crop :: proc(src: ^Image, r: Rect, allocator := context.allocator) -> Image {
	c := rect_intersect(r, image_rect(src))
	out := Image{width = c.w, height = c.h, pixels = make([]u32, max(c.w * c.h, 0), allocator)}
	for row in 0 ..< c.h {
		copy(out.pixels[row * c.w:][:c.w], src.pixels[(c.y + row) * src.width + c.x:][:c.w])
	}
	return out
}

// Nearest-neighbour downscale by an arbitrary factor (0 < scale <= 1).
scale_nearest :: proc(src: ^Image, scale: f64, allocator := context.allocator) -> Image {
	w := max(int(f64(src.width) * scale + 0.5), 1)
	h := max(int(f64(src.height) * scale + 0.5), 1)
	out := Image{width = w, height = h, pixels = make([]u32, w * h, allocator)}
	for y in 0 ..< h {
		sy := min(int(f64(y) / scale), src.height - 1)
		for x in 0 ..< w {
			sx := min(int(f64(x) / scale), src.width - 1)
			out.pixels[y * w + x] = src.pixels[sy * src.width + sx]
		}
	}
	return out
}

// Nearest-neighbour scaled copy: the source rectangle (sx, sy, sw, sh) of `src`
// (in source pixels, may be fractional) is drawn into (dx, dy, dw, dh).
blit_scaled :: proc(dst: ^Image, src: ^Image, sx, sy, sw, sh: f64, dx, dy, dw, dh: int, clip: Rect) {
	if dw <= 0 || dh <= 0 || sw <= 0 || sh <= 0 || src.width == 0 || src.height == 0 {
		return
	}
	area := rect_intersect(rect_intersect({dx, dy, dw, dh}, image_rect(dst)), clip)
	if rect_empty(area) {
		return
	}
	fx := sw / f64(dw)
	fy := sh / f64(dh)
	for y in area.y ..< area.y + area.h {
		srow := clamp(int(sy + (f64(y - dy) + 0.5) * fy), 0, src.height - 1)
		drow := dst.pixels[y * dst.width:][:dst.width]
		for x in area.x ..< area.x + area.w {
			scol := clamp(int(sx + (f64(x - dx) + 0.5) * fx), 0, src.width - 1)
			p := src.pixels[srow * src.width + scol]
			drow[x] = src.alpha ? blend_over(drow[x], p) : p | 0xff000000
		}
	}
}

// One source pixel's share of a destination pixel (scale_area).
@(private = "file")
Area_Tap :: struct {
	src:    int,
	weight: int,
}

// Taps for one axis: destination pixel d covers source pixels
// taps[first[d]:first[d + 1]]. In units where a source pixel is dst_n wide and a
// destination pixel is src_n wide, both cover the same length, so every weight is
// an exact integer and the weights of one destination pixel add up to src_n.
@(private = "file")
area_taps :: proc(src_n, dst_n: int, allocator := context.temp_allocator) -> (taps: []Area_Tap, first: []int) {
	out := make([dynamic]Area_Tap, 0, src_n + dst_n, allocator)
	first = make([]int, dst_n + 1, allocator)
	for d in 0 ..< dst_n {
		first[d] = len(out)
		lo, hi := d * src_n, (d + 1) * src_n
		for i := lo / dst_n; i * dst_n < hi; i += 1 {
			w := min((i + 1) * dst_n, hi) - max(i * dst_n, lo)
			if w > 0 {
				append(&out, Area_Tap{i, w})
			}
		}
	}
	first[dst_n] = len(out)
	return out[:], first
}

// One destination row of an area average: out[i] is the average of the source area
// that destination column x0 + i covers. ytaps are the row's taps; xt/xf the column
// taps (area_taps). The source area starts at (sx, sy); total is the sum of the
// weights of one destination pixel. acc is scratch space of len(out).
@(private = "file")
area_row :: proc(src: ^Image, sx, sy: int, ytaps, xt: []Area_Tap, xf: []int, x0: int, total: u64, acc: [][4]u64, out: []u32) {
	for &a in acc {
		a = {}
	}
	for ty in ytaps {
		row := src.pixels[(sy + ty.src) * src.width + sx:]
		wy := u64(ty.weight)
		for i in 0 ..< len(out) {
			hs: [4]u64
			x := x0 + i
			for tx in xt[xf[x]:xf[x + 1]] {
				p := row[tx.src]
				wt := u64(tx.weight)
				hs[0] += u64(p >> 24) * wt
				hs[1] += u64((p >> 16) & 0xff) * wt
				hs[2] += u64((p >> 8) & 0xff) * wt
				hs[3] += u64(p & 0xff) * wt
			}
			acc[i] += hs * wy
		}
	}
	for a, i in acc {
		c := (a + total / 2) / total
		out[i] = u32(c[0]) << 24 | u32(c[1]) << 16 | u32(c[2]) << 8 | u32(c[3])
	}
}

// Area-average downscale by a factor (0 < scale <= 1), integer math only: every
// output pixel is the exact average of the source area it covers, rounded half up,
// so the result is the same on every run. The output size is the same as
// scale_nearest's. Used to reduce HiDPI screenshots to the logical size.
scale_area :: proc(src: ^Image, scale: f64, allocator := context.allocator) -> Image {
	w := max(int(f64(src.width) * scale + 0.5), 1)
	h := max(int(f64(src.height) * scale + 0.5), 1)
	out := Image{width = w, height = h, pixels = make([]u32, w * h, allocator), alpha = src.alpha}
	if src.width == 0 || src.height == 0 {
		return out
	}
	xt, xf := area_taps(src.width, w)
	yt, yf := area_taps(src.height, h)
	acc := make([][4]u64, w, context.temp_allocator)
	defer {
		delete(acc, context.temp_allocator)
		delete(yf, context.temp_allocator)
		delete(yt, context.temp_allocator)
		delete(xf, context.temp_allocator)
		delete(xt, context.temp_allocator)
	}
	total := u64(src.width) * u64(src.height)
	for y in 0 ..< h {
		area_row(src, 0, 0, yt[yf[y]:yf[y + 1]], xt, xf, 0, total, acc, out.pixels[y * w:][:w])
	}
	return out
}

// Area-average scaled copy, integer math only: the source rectangle (sx, sy, sw, sh)
// of `src` (whole pixels, inside src) is drawn into (dx, dy, dw, dh), clipped to
// `clip`. Every destination pixel is the exact average of the source area it covers,
// rounded half up, so the result is the same on every run. Used for client buffers
// that are reduced (a scale-2 buffer on a 1.5 output); a source with alpha is
// blended (premultiplied, so averaging the channels is correct).
blit_scaled_area :: proc(dst: ^Image, src: ^Image, sx, sy, sw, sh: int, dx, dy, dw, dh: int, clip: Rect) {
	if dw <= 0 || dh <= 0 || sw <= 0 || sh <= 0 || sx < 0 || sy < 0 || sx + sw > src.width || sy + sh > src.height {
		return
	}
	area := rect_intersect(rect_intersect({dx, dy, dw, dh}, image_rect(dst)), clip)
	if rect_empty(area) {
		return
	}
	xt, xf := area_taps(sw, dw)
	yt, yf := area_taps(sh, dh)
	acc := make([][4]u64, area.w, context.temp_allocator)
	line := make([]u32, area.w, context.temp_allocator)
	defer {
		delete(line, context.temp_allocator)
		delete(acc, context.temp_allocator)
		delete(yf, context.temp_allocator)
		delete(yt, context.temp_allocator)
		delete(xf, context.temp_allocator)
		delete(xt, context.temp_allocator)
	}
	total := u64(sw) * u64(sh)
	for y in area.y ..< area.y + area.h {
		ry := y - dy
		area_row(src, sx, sy, yt[yf[ry]:yf[ry + 1]], xt, xf, area.x - dx, total, acc, line)
		d := dst.pixels[y * dst.width + area.x:][:area.w]
		if src.alpha {
			for p, i in line {
				d[i] = blend_over(d[i], p)
			}
		} else {
			for p, i in line {
				d[i] = p | 0xff000000
			}
		}
	}
}
