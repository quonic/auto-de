// Connection setup: the setup request and parsing of the setup reply
// (resource id range, screens, depths, visuals, maximum request length).
package x11

import "core:strings"

PROTOCOL_MAJOR :: u16(11)
PROTOCOL_MINOR :: u16(0)

// Visual classes.
VISUAL_CLASS_STATIC_GRAY  :: u8(0)
VISUAL_CLASS_GRAY_SCALE   :: u8(1)
VISUAL_CLASS_STATIC_COLOR :: u8(2)
VISUAL_CLASS_PSEUDO_COLOR :: u8(3)
VISUAL_CLASS_TRUE_COLOR   :: u8(4)
VISUAL_CLASS_DIRECT_COLOR :: u8(5)

Visual_Type :: struct {
	id:               Visual_Id,
	class:            u8,
	bits_per_rgb:     u8,
	colormap_entries: u16,
	red_mask:         u32,
	green_mask:       u32,
	blue_mask:        u32,
}

Depth :: struct {
	depth:   u8,
	visuals: []Visual_Type,
}

Format :: struct {
	depth:          u8,
	bits_per_pixel: u8,
	scanline_pad:   u8,
}

Screen :: struct {
	root:                Window,
	default_colormap:    Colormap,
	white_pixel:         u32,
	black_pixel:         u32,
	current_input_masks: u32,
	width:               u16,
	height:              u16,
	width_mm:            u16,
	height_mm:           u16,
	min_installed_maps:  u16,
	max_installed_maps:  u16,
	root_visual:         Visual_Id,
	backing_stores:      u8,
	save_unders:         bool,
	root_depth:          u8,
	depths:              []Depth,
}

Setup :: struct {
	protocol_major:     u16,
	protocol_minor:     u16,
	release:            u32,
	resource_id_base:   u32,
	resource_id_mask:   u32,
	motion_buffer_size: u32,
	max_request_length: u16, // in 4-byte units
	image_byte_order:   u8,
	bitmap_bit_order:   u8,
	scanline_unit:      u8,
	scanline_pad:       u8,
	min_keycode:        u8,
	max_keycode:        u8,
	vendor:             string,
	formats:            []Format,
	screens:            []Screen,
}

@(private)
write_setup_request :: proc(buf: ^[dynamic]u8, auth_name: string, auth_data: []u8) {
	put_u8(buf, 'l') // little-endian
	put_u8(buf, 0)
	put_u16(buf, PROTOCOL_MAJOR)
	put_u16(buf, PROTOCOL_MINOR)
	put_u16(buf, u16(len(auth_name)))
	put_u16(buf, u16(len(auth_data)))
	put_u16(buf, 0)
	put_padded(buf, transmute([]u8)auth_name)
	put_padded(buf, auth_data)
}

// Parse a complete setup reply (8-byte header + additional data). On failure
// `reason` is the server's message (or a parse error) and is not allocated
// when empty; otherwise it is a view into `msg`.
parse_setup :: proc(msg: []u8, allocator := context.allocator) -> (setup: Setup, reason: string, ok: bool) {
	if len(msg) < 8 {
		return {}, "setup reply too short", false
	}
	switch msg[0] {
	case 0:
		n := int(msg[1])
		if 8 + n <= len(msg) {
			return {}, string(msg[8:8 + n]), false
		}
		return {}, "setup failed", false
	case 2:
		n := len(msg) - 8
		for n > 0 && msg[8 + n - 1] == 0 {
			n -= 1
		}
		return {}, n > 0 ? string(msg[8:8 + n]) : "authentication required", false
	case 1:
	case:
		return {}, "bad setup reply", false
	}
	if len(msg) < 40 {
		return {}, "setup reply too short", false
	}
	setup.protocol_major = get_u16(msg, 2)
	setup.protocol_minor = get_u16(msg, 4)
	setup.release = get_u32(msg, 8)
	setup.resource_id_base = get_u32(msg, 12)
	setup.resource_id_mask = get_u32(msg, 16)
	setup.motion_buffer_size = get_u32(msg, 20)
	vendor_len := int(get_u16(msg, 24))
	setup.max_request_length = get_u16(msg, 26)
	num_screens := int(msg[28])
	num_formats := int(msg[29])
	setup.image_byte_order = msg[30]
	setup.bitmap_bit_order = msg[31]
	setup.scanline_unit = msg[32]
	setup.scanline_pad = msg[33]
	setup.min_keycode = msg[34]
	setup.max_keycode = msg[35]

	pos := 40
	if pos + vendor_len > len(msg) {
		return {}, "bad setup reply", false
	}
	vendor := string(msg[pos:pos + vendor_len])
	pos += vendor_len + pad4(vendor_len)

	if pos + 8 * num_formats > len(msg) {
		return {}, "bad setup reply", false
	}
	formats := make([]Format, num_formats, allocator)
	for &f in formats {
		f = Format{depth = msg[pos], bits_per_pixel = msg[pos + 1], scanline_pad = msg[pos + 2]}
		pos += 8
	}
	setup.formats = formats
	setup.vendor = strings.clone(vendor, allocator)
	setup.screens = make([]Screen, num_screens, allocator)

	for &s in setup.screens {
		if pos + 40 > len(msg) {
			setup_destroy(&setup, allocator)
			return {}, "bad setup reply", false
		}
		s.root = get_u32(msg, pos)
		s.default_colormap = get_u32(msg, pos + 4)
		s.white_pixel = get_u32(msg, pos + 8)
		s.black_pixel = get_u32(msg, pos + 12)
		s.current_input_masks = get_u32(msg, pos + 16)
		s.width = get_u16(msg, pos + 20)
		s.height = get_u16(msg, pos + 22)
		s.width_mm = get_u16(msg, pos + 24)
		s.height_mm = get_u16(msg, pos + 26)
		s.min_installed_maps = get_u16(msg, pos + 28)
		s.max_installed_maps = get_u16(msg, pos + 30)
		s.root_visual = get_u32(msg, pos + 32)
		s.backing_stores = msg[pos + 36]
		s.save_unders = msg[pos + 37] != 0
		s.root_depth = msg[pos + 38]
		num_depths := int(msg[pos + 39])
		pos += 40
		s.depths = make([]Depth, num_depths, allocator)
		for &d in s.depths {
			if pos + 8 > len(msg) {
				setup_destroy(&setup, allocator)
				return {}, "bad setup reply", false
			}
			d.depth = msg[pos]
			num_visuals := int(get_u16(msg, pos + 2))
			pos += 8
			if pos + 24 * num_visuals > len(msg) {
				setup_destroy(&setup, allocator)
				return {}, "bad setup reply", false
			}
			d.visuals = make([]Visual_Type, num_visuals, allocator)
			for &v in d.visuals {
				v = Visual_Type {
					id               = get_u32(msg, pos),
					class            = msg[pos + 4],
					bits_per_rgb     = msg[pos + 5],
					colormap_entries = get_u16(msg, pos + 6),
					red_mask         = get_u32(msg, pos + 8),
					green_mask       = get_u32(msg, pos + 12),
					blue_mask        = get_u32(msg, pos + 16),
				}
				pos += 24
			}
		}
	}
	return setup, "", true
}

setup_destroy :: proc(setup: ^Setup, allocator := context.allocator) {
	for s in setup.screens {
		for d in s.depths {
			delete(d.visuals, allocator)
		}
		delete(s.depths, allocator)
	}
	delete(setup.screens, allocator)
	delete(setup.formats, allocator)
	delete(setup.vendor, allocator)
	setup^ = {}
}

// Find a visual of `depth` and `class` on the screen (for example the 32-bit
// TrueColor visual for ARGB windows). 0 if there is none.
screen_find_visual :: proc(s: ^Screen, depth: u8, class := VISUAL_CLASS_TRUE_COLOR) -> Visual_Id {
	for d in s.depths {
		if d.depth != depth {
			continue
		}
		for v in d.visuals {
			if v.class == class {
				return v.id
			}
		}
	}
	return 0
}

// The depth a visual belongs to, 0 if it is not on the screen.
screen_visual_depth :: proc(s: ^Screen, visual: Visual_Id) -> u8 {
	for d in s.depths {
		for v in d.visuals {
			if v.id == visual {
				return d.depth
			}
		}
	}
	return 0
}
