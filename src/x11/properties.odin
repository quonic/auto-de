// Property value helpers: text, u32 lists (CARDINAL, ATOM, WINDOW), WM_CLASS,
// WM_SIZE_HINTS, WM_HINTS and _MOTIF_WM_HINTS. All take a Property from a
// GetProperty callback and check its format and size.
package x11

import "core:strings"

// Format-8 bytes as a string, without trailing NULs. A view into the value.
property_string :: proc(p: Property) -> string {
	if p.format != 8 {
		return ""
	}
	n := len(p.value)
	for n > 0 && p.value[n - 1] == 0 {
		n -= 1
	}
	return string(p.value[:n])
}

// The text as UTF-8 (allocated). STRING (and anything that is not
// UTF8_STRING, such as COMPOUND_TEXT) is decoded as Latin-1.
property_text :: proc(p: Property, utf8_string: Atom, allocator := context.allocator) -> string {
	s := property_string(p)
	if p.type == utf8_string && utf8_string != NONE {
		return strings.clone(s, allocator)
	}
	b := strings.builder_make(0, len(s), allocator)
	for c in transmute([]u8)s {
		strings.write_rune(&b, rune(c))
	}
	return strings.to_string(b)
}

// Item `i` of a format-32 property; 0 if out of range.
property_u32 :: proc(p: Property, i: int) -> u32 {
	if p.format != 32 || i < 0 || (i + 1) * 4 > len(p.value) {
		return 0
	}
	return get_u32(p.value, i * 4)
}

// Number of items of a format-32 property.
property_u32_count :: proc(p: Property) -> int {
	return p.format == 32 ? len(p.value) / 4 : 0
}

// All items of a format-32 property (CARDINAL, ATOM, WINDOW lists).
property_u32s :: proc(p: Property, allocator := context.temp_allocator) -> []u32 {
	n := property_u32_count(p)
	out := make([]u32, n, allocator)
	for i in 0 ..< n {
		out[i] = get_u32(p.value, i * 4)
	}
	return out
}

// Whether a format-32 ATOM list (WM_PROTOCOLS, _NET_WM_STATE, ...) holds `atom`.
property_has_atom :: proc(p: Property, atom: Atom) -> bool {
	for i in 0 ..< property_u32_count(p) {
		if get_u32(p.value, i * 4) == atom {
			return true
		}
	}
	return false
}

// WM_CLASS is "instance\0class\0". Views into the value.
property_wm_class :: proc(p: Property) -> (instance: string, class: string, ok: bool) {
	if p.format != 8 || len(p.value) == 0 {
		return "", "", false
	}
	s := string(p.value)
	i := strings.index_byte(s, 0)
	if i < 0 {
		return s, "", true
	}
	instance = s[:i]
	rest := s[i + 1:]
	if j := strings.index_byte(rest, 0); j >= 0 {
		rest = rest[:j]
	}
	return instance, rest, true
}

// WM_NORMAL_HINTS (type WM_SIZE_HINTS). Fields outside `flags` are not meaningful.
Size_Hints :: struct {
	flags:            u32, // SIZE_HINT_*
	x, y:             i32,
	width, height:    i32,
	min_width:        i32,
	min_height:       i32,
	max_width:        i32,
	max_height:       i32,
	width_inc:        i32,
	height_inc:       i32,
	min_aspect_num:   i32,
	min_aspect_den:   i32,
	max_aspect_num:   i32,
	max_aspect_den:   i32,
	base_width:       i32,
	base_height:      i32,
	win_gravity:      u32,
}

// Pre-ICCCM clients send 15 words (no base size, no gravity); accept that.
property_size_hints :: proc(p: Property) -> (h: Size_Hints, ok: bool) {
	n := property_u32_count(p)
	if n < 15 {
		return {}, false
	}
	w :: proc(p: Property, i: int) -> i32 {
		return i32(property_u32(p, i))
	}
	h = Size_Hints {
		flags          = property_u32(p, 0),
		x              = w(p, 1),
		y              = w(p, 2),
		width          = w(p, 3),
		height         = w(p, 4),
		min_width      = w(p, 5),
		min_height     = w(p, 6),
		max_width      = w(p, 7),
		max_height     = w(p, 8),
		width_inc      = w(p, 9),
		height_inc     = w(p, 10),
		min_aspect_num = w(p, 11),
		min_aspect_den = w(p, 12),
		max_aspect_num = w(p, 13),
		max_aspect_den = w(p, 14),
	}
	if n >= 18 {
		h.base_width = w(p, 15)
		h.base_height = w(p, 16)
		h.win_gravity = property_u32(p, 17)
	} else {
		h.flags &= ~(SIZE_HINT_P_BASE_SIZE | SIZE_HINT_P_WIN_GRAVITY)
	}
	return h, true
}

Wm_Hints :: struct {
	flags:         u32, // WM_HINT_*
	input:         bool,
	initial_state: u32,
	icon_pixmap:   u32,
	icon_window:   Window,
	icon_x:        i32,
	icon_y:        i32,
	icon_mask:     u32,
	window_group:  Window,
}

// Old clients send 8 words (no window_group).
property_wm_hints :: proc(p: Property) -> (h: Wm_Hints, ok: bool) {
	n := property_u32_count(p)
	if n < 8 {
		return {}, false
	}
	h = Wm_Hints {
		flags         = property_u32(p, 0),
		input         = property_u32(p, 1) != 0,
		initial_state = property_u32(p, 2),
		icon_pixmap   = property_u32(p, 3),
		icon_window   = property_u32(p, 4),
		icon_x        = i32(property_u32(p, 5)),
		icon_y        = i32(property_u32(p, 6)),
		icon_mask     = property_u32(p, 7),
	}
	if n >= 9 {
		h.window_group = property_u32(p, 8)
	} else {
		h.flags &= ~WM_HINT_WINDOW_GROUP
	}
	return h, true
}

Motif_Hints :: struct {
	flags:       u32, // MOTIF_HINT_*
	functions:   u32,
	decorations: u32, // MOTIF_DECOR_*; 0 with MOTIF_HINT_DECORATIONS = no frame
	input_mode:  i32,
	status:      u32,
}

property_motif_hints :: proc(p: Property) -> (h: Motif_Hints, ok: bool) {
	n := property_u32_count(p)
	if n < 3 {
		return {}, false
	}
	h = Motif_Hints {
		flags       = property_u32(p, 0),
		functions   = property_u32(p, 1),
		decorations = property_u32(p, 2),
		input_mode  = i32(property_u32(p, 3)),
		status      = property_u32(p, 4),
	}
	return h, true
}
