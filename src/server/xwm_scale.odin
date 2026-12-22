// X native mode (HiDPI 10.6, opt-in: --xwayland-native, [session] xwayland_scale =
// native). By default X apps see a logical scale-1 screen and are magnified. In
// native mode Xwayland sees a scale-1 output of the physical size, so X apps render
// at the physical size and are copied 1:1 (sharp), the way KWin does it.
//
// The rest of the compositor stays logical. The conversion is at two boundaries:
//   - the XWM (xwm_window.odin): X geometry, size hints and _NET_FRAME_EXTENTS are
//     X units (physical); Window fields are logical. x_from_logical / logical_from_x.
//   - the surfaces of the Xwayland client: their buffers and surface-local
//     coordinates are physical. They are drawn 1:1 at their physical X position, hit
//     tested and given pointer coordinates in physical pixels; their logical size is
//     the buffer size mapped back (render.to_logical, the inverse of phys).
// Logical sizes go to X as phys(L), and X sizes come back as to_logical, which
// round-trips: to_logical(phys(L)) == L at every scale, so a window's X size is
// always phys of its logical size (the size the frame is drawn around).
// At scale 1 every conversion is the identity: the mode changes nothing.
package server

import "core:fmt"
import "core:strings"
import "autode:render"

// X native mode is on (whatever the scale). set_scale (10.5) refuses in this mode.
// X native mode sizes one X screen in physical pixels of one scale.
X_NATIVE_ONE_SCALE :: "X native mode needs one scale on all outputs"

xwayland_native :: proc() -> bool {
	return srv.xwayland_native
}

// The scale of X native mode. It needs one scale on every output (11.6 refuses mixed
// scales in this mode), so it is the primary output's.
x_scale120 :: proc() -> int {
	return primary_output().scale120
}

// X coordinates are physical: native mode at a scale other than 1.
x_physical :: proc() -> bool {
	return srv.xwayland_native && x_scale120() != render.SCALE_1
}

// X coordinate (or length) of a logical one.
x_from_logical :: proc(v: int) -> int {
	return x_physical() ? render.to_phys(v, x_scale120()) : v
}

// Logical coordinate (or length) of an X one: the smallest logical value whose
// X value is at least v (exact for values that came from x_from_logical).
logical_from_x :: proc(v: int) -> int {
	return x_physical() ? render.to_logical(v, x_scale120()) : v
}

// The largest logical length whose X length is at most v (a maximum size hint).
logical_from_x_max :: proc(v: int) -> int {
	return x_physical() ? render.to_logical(v + 1, x_scale120()) - 1 : v
}

// ---------------------------------------------------------------------------
// Surfaces of the Xwayland client
// ---------------------------------------------------------------------------

// A surface whose buffer and surface-local coordinates are physical.
x_native_surface :: proc(s: ^Surface) -> bool {
	return s != nil && s.client != nil && s.client.is_xwayland && x_physical()
}

// Physical screen position of an X native surface: the X position of its window
// (for a managed window phys of its logical content position, minus its margin).
x_native_pos :: proc(s: ^Surface) -> (int, int, bool) {
	xw := s.xwl_window
	if xw == nil {
		return 0, 0, false
	}
	if w := xw.window; w != nil {
		x, y := xwm_window_x_pos(xw)
		return x, y, w.mapped
	}
	if xw.in_overlays {
		return xw.x, xw.y, true // override-redirect: its own X position
	}
	return 0, 0, false
}

// Physical coordinate of a logical screen coordinate (the pointer, which can be
// between logical pixels).
x_phys_point :: proc(v: f64) -> f64 {
	return v * f64(x_scale120()) / f64(render.SCALE_1)
}

// Surface-local (physical) coordinates of a logical screen point.
x_native_local :: proc(s: ^Surface, x, y: f64) -> (f64, f64) {
	px, py, _ := x_native_pos(s)
	return x_phys_point(x) - f64(px), x_phys_point(y) - f64(py)
}

// The X native surface at a logical screen point, or nil. Xwayland (rootless)
// has no subsurfaces, so only the surface itself is tested.
x_native_hit :: proc(s: ^Surface, x, y: f64) -> ^Surface {
	px, py, visible := x_native_pos(s)
	if !visible || !s.has_content {
		return nil
	}
	w, h := surface_size_local(s)
	if render.rect_contains({px, py, w, h}, int(x_phys_point(x)), int(x_phys_point(y))) {
		return s
	}
	return nil
}

// Draw an X native surface at its physical position. Returns false for any other
// surface (draw it the usual way).
draw_x_native :: proc(cv: render.Canvas, s: ^Surface) -> bool {
	if !x_native_surface(s) {
		return false
	}
	if px, py, ok := x_native_pos(s); ok {
		draw_surface_phys(cv, s, px - cv.ox, py - cv.oy)
	}
	return true
}

// Draw a surface whose surface-local units are physical pixels with its top-left at
// image pixel (dx, dy): 1:1, or scaled to its viewport destination (Xwayland uses a
// viewport only to emulate RandR modes).
draw_surface_phys :: proc(cv: render.Canvas, s: ^Surface, dx, dy: int) {
	if !s.has_content {
		return
	}
	w, h := surface_size_local(s)
	clip := render.image_rect(cv.img)
	if s.vp_src.w <= 0 && w == s.texture.width && h == s.texture.height {
		render.blit(cv.img, &s.texture, dx, dy, clip)
		return
	}
	sx, sy, sw, sh := 0.0, 0.0, f64(s.texture.width), f64(s.texture.height)
	if s.vp_src.w > 0 {
		sx, sy, sw, sh = s.vp_src.x, s.vp_src.y, s.vp_src.w, s.vp_src.h
	}
	render.blit_scaled(cv.img, &s.texture, sx, sy, sw, sh, dx, dy, w, h, clip)
}

// ---------------------------------------------------------------------------
// Xft.dpi
// ---------------------------------------------------------------------------

// The Xft.dpi of the output: 96 × scale, rounded.
xft_dpi :: proc() -> int {
	return (96 * x_scale120() + render.SCALE_1 / 2) / render.SCALE_1
}

// The RESOURCE_MANAGER text with Xft.dpi set to dpi: any Xft.dpi line of
// `existing` is replaced, the other lines are kept in order.
xft_dpi_resources :: proc(existing: string, dpi: int, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	rest := existing
	for line in strings.split_lines_iterator(&rest) {
		key, _, found := strings.partition(line, ":")
		if (found != "" && strings.trim_space(key) == "Xft.dpi") || strings.trim_space(line) == "" {
			continue
		}
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	fmt.sbprintf(&b, "Xft.dpi:\t%d\n", dpi)
	return strings.to_string(b)
}
