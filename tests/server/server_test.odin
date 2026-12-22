package server_test

import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "autode:render"
import "autode:server"

@(test)
positioner_anchor_gravity :: proc(t: ^testing.T) {
	p := server.Positioner {
		width       = 100,
		height      = 50,
		anchor_rect = {10, 20, 30, 10},
	}
	// Classic menu: anchor bottom-left of the button, grow down-right.
	r := server.positioner_place(p, server.POS_BOTTOM_LEFT, server.POS_BOTTOM_RIGHT)
	testing.expect_value(t, r, render.Rect{10, 30, 100, 50})
	// Centered on the anchor rect, no gravity.
	r = server.positioner_place(p, server.POS_NONE, server.POS_NONE)
	testing.expect_value(t, r, render.Rect{25 - 50, 25 - 25, 100, 50})
	// Offset is applied.
	p.offset_x = 5
	p.offset_y = -3
	r = server.positioner_place(p, server.POS_TOP_RIGHT, server.POS_TOP_LEFT)
	testing.expect_value(t, r, render.Rect{40 - 100 + 5, 20 - 50 - 3, 100, 50})
}

@(test)
key_parsing :: proc(t: ^testing.T) {
	keys, ok := server.parse_combo("ctrl+shift+t")
	testing.expect(t, ok)
	testing.expect_value(t, len(keys), 3)
	if len(keys) == 3 {
		testing.expect_value(t, keys[0], server.KEY_LEFTCTRL)
		testing.expect_value(t, keys[1], server.KEY_LEFTSHIFT)
		testing.expect_value(t, keys[2], u32(20)) // t
	}
	code, named := server.parse_key("F5")
	testing.expect(t, named && code == 63)
	code, named = server.parse_key("#30")
	testing.expect(t, named && code == 30)
	_, bad := server.parse_key("notakey")
	testing.expect(t, !bad)
	plus, _ := server.parse_combo("ctrl++")
	testing.expect_value(t, len(plus), 2)

	k, typeable := server.char_to_key('A')
	testing.expect(t, typeable && k.code == 30 && k.shift)
	k, typeable = server.char_to_key('/')
	testing.expect(t, typeable && k.code == 53 && !k.shift)
	_, typeable = server.char_to_key('é')
	testing.expect(t, !typeable)
}

@(test)
typing_plan :: proc(t: ^testing.T) {
	// ASCII keys keep their base codes; new characters fill the extra keys in order.
	keys, maps, _, ok := server.plan_typing("aéb€é")
	testing.expect(t, ok)
	testing.expect_value(t, len(maps), 1)
	testing.expect_value(t, len(keys), 5)
	if len(keys) == 5 && len(maps) == 1 {
		testing.expect_value(t, keys[0], server.Plan_Key{{30, false}, -1})
		testing.expect_value(t, keys[1], server.Plan_Key{{server.EXTRA_KEYS[0].code, false}, 0})
		testing.expect_value(t, keys[3], server.Plan_Key{{server.EXTRA_KEYS[1].code, false}, -1})
		testing.expect_value(t, keys[4], server.Plan_Key{{server.EXTRA_KEYS[0].code, false}, -1})
		testing.expect_value(t, maps[0].n, 2)
		testing.expect(t, maps[0].runes[0] == 'é' && maps[0].runes[1] == '€')
	}
	// One character more than there are extra keys starts a second map.
	text: [dynamic]rune
	defer delete(text)
	for i in 0 ..= len(server.EXTRA_KEYS) {
		append(&text, rune(0x400 + i))
	}
	s := utf8.runes_to_string(text[:], context.temp_allocator)
	keys, maps, _, ok = server.plan_typing(s)
	testing.expect(t, ok)
	testing.expect_value(t, len(maps), 2)
	if len(maps) == 2 {
		last := keys[len(keys) - 1]
		testing.expect_value(t, last, server.Plan_Key{{server.EXTRA_KEYS[0].code, false}, 1})
		testing.expect_value(t, maps[1].n, 1)
	}
	// Control characters are refused.
	_, _, bad, refused := server.plan_typing("ok\r")
	testing.expect(t, !refused && bad == '\r')
	_, _, bad, refused = server.plan_typing("\u0085")
	testing.expect(t, !refused && bad == 0x85)

	// Keysyms: Latin-1 legacy, the rest Unicode; both inserted into the symbols section.
	testing.expect_value(t, server.char_keysym('é'), u32(0xe9))
	testing.expect_value(t, server.char_keysym('Ж'), u32(0x1000416))
	km := server.keymap_text(maps[0])
	testing.expect(t, strings.contains(km, "key <AB11> {\t[ 0x1000400 ] };"))
	testing.expect(t, strings.index(km, "key <AB11> {") > strings.index(km, "xkb_symbols"))
	testing.expect_value(t, server.keymap_text({}), server.KEYMAP_TEXT)
	free_all(context.temp_allocator)
}

@(test)
command_splitting :: proc(t: ^testing.T) {
	parts := server.split_command(`app --title "Hello World" -x 'a b' plain`)
	defer {
		for p in parts { delete(p) }
		delete(parts)
	}
	testing.expect_value(t, len(parts), 6)
	if len(parts) == 6 {
		testing.expect_value(t, parts[2], "Hello World")
		testing.expect_value(t, parts[4], "a b")
	}
}

@(test)
blink_classification :: proc(t: ^testing.T) {
	s: server.Surface
	caret := render.Rect{40, 30, 2, 16}
	A, B :: u64(111), u64(222)
	server.srv.last_activity_ns = 0
	start := server.srv.blinks_ignored

	// A -> B: first half of a toggle still counts as activity.
	server.classify_change(&s, {changed = caret, before = A, after = B})
	testing.expect(t, server.srv.last_activity_ns != 0)
	testing.expect_value(t, server.srv.blinks_ignored, start)

	// B -> A, A -> B, ...: recognised as blinks, no activity.
	server.srv.last_activity_ns = 0
	server.classify_change(&s, {changed = caret, before = B, after = A})
	server.classify_change(&s, {changed = caret, before = A, after = B})
	testing.expect_value(t, server.srv.last_activity_ns, i64(0))
	testing.expect_value(t, server.srv.blinks_ignored, start + 2)

	// Identical frame: nothing.
	server.classify_change(&s, {})
	testing.expect_value(t, server.srv.last_activity_ns, i64(0))

	// A third state in the same place (spinner) is activity.
	server.classify_change(&s, {changed = caret, before = B, after = 333})
	testing.expect(t, server.srv.last_activity_ns != 0)

	// A large toggle is never a blink.
	server.srv.last_activity_ns = 0
	big := render.Rect{0, 0, 200, 100}
	server.classify_change(&s, {changed = big, before = A, after = B})
	server.classify_change(&s, {changed = big, before = B, after = A})
	testing.expect(t, server.srv.last_activity_ns != 0)
}

@(test)
output_helpers :: proc(t: ^testing.T) {
	srv := &server.srv
	saved := srv.outputs
	srv.outputs = nil
	server.output_number = 0 // names from AUTODE-1
	defer {
		for o in srv.outputs {
			server.output_destroy(o)
		}
		delete(srv.outputs)
		srv.outputs = saved
	}
	a := server.output_create({0, 0, 1366, 768}, 120)
	testing.expect_value(t, a.name, "AUTODE-1")
	testing.expect_value(t, a.phys_w, 1366)
	testing.expect_value(t, a.phys_h, 768)
	testing.expect_value(t, server.output_phys_rect(a), render.Rect{0, 0, 1366, 768})

	server.output_set_scale(a, 180) // 1.5
	testing.expect_value(t, a.phys_w, 2049)
	testing.expect_value(t, a.phys_h, 1152)
	testing.expect_value(t, a.fb.width, 2049)

	// A second output to the right: its physical rect starts at phys(1366), so the
	// two outputs tile in physical space at the same scale.
	b := server.output_create({1366, 0, 640, 480}, 180)
	testing.expect_value(t, b.name, "AUTODE-2")
	testing.expect_value(t, server.output_phys_rect(b), render.Rect{2049, 0, 960, 720})
	testing.expect_value(t, server.output_canvas(b).ox, 2049)
	testing.expect_value(t, server.desktop_rect(), render.Rect{0, 0, 2006, 768})
	testing.expect_value(t, server.primary_output(), a)
	testing.expect_value(t, server.capture_scale120({0, 0, 10, 10}), 180)

	// A capture across both outputs: each part from its framebuffer, black where no
	// output is (below the smaller one).
	for &p in a.fb.pixels { p = 0xffaa0000 }
	for &p in b.fb.pixels { p = 0xff00bb00 }
	img, pa := server.capture_image({1364, 478, 4, 4}, 180, context.temp_allocator)
	testing.expect_value(t, pa, render.Rect{2046, 717, 6, 6})
	px :: proc(img: render.Image, x, y: int) -> u32 { return img.pixels[y * img.width + x] }
	testing.expect_value(t, px(img, 0, 0), 0xffaa0000) // AUTODE-1
	testing.expect_value(t, px(img, 5, 0), 0xff00bb00) // AUTODE-2
	testing.expect_value(t, px(img, 5, 5), 0xff000000) // below AUTODE-2
	testing.expect_value(t, px(img, 0, 5), 0xffaa0000)

	// The framebuffer size comes from the edges: at 1.5 an output at x 321, 321 wide,
	// spans [phys(321), phys(642)) = [482, 963), 481 pixels, although phys(321) = 482.
	c := server.output_create({321, 480, 321, 240}, 180)
	testing.expect_value(t, server.output_phys_rect(c), render.Rect{482, 720, 481, 360})
	testing.expect_value(t, c.phys_w, 481)
	testing.expect_value(t, c.fb.width, 481)
	// Mixed scales: start over with a scale-1 and a scale-2 output.
	for o in srv.outputs {
		server.output_destroy(o)
	}
	clear(&srv.outputs)
	a = server.output_create({0, 0, 4, 4}, 120)
	b = server.output_create({4, 0, 4, 4}, 240)
	for &p, i in a.fb.pixels { p = 0xff000000 | u32(i) }
	for &p, i in b.fb.pixels { p = 0xff100000 | u32(i) }
	testing.expect_value(t, server.capture_scale120({0, 0, 8, 4}), 240)
	// At scale 2 every pixel of the scale-1 output is a 2x2 block; the scale-2 output is 1:1.
	img, pa = server.capture_image({0, 0, 8, 4}, 240, context.temp_allocator)
	testing.expect_value(t, pa, render.Rect{0, 0, 16, 8})
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			testing.expect_value(t, px(img, x, y), 0xff000000 | u32((y / 2) * 4 + x / 2))
			testing.expect_value(t, px(img, 8 + x, y), 0xff100000 | u32(y * 8 + x))
		}
	}
	// A capture of the scale-1 output alone keeps its scale.
	testing.expect_value(t, server.capture_scale120({0, 0, 4, 4}), 120)
}

@(test)
output_layout_rules :: proc(t: ^testing.T) {
	S :: server.Output_Spec
	rects, scales, err := server.output_layout({S{w = 640, h = 480}, S{w = 320, h = 240}}, 120)
	testing.expect_value(t, err, "")
	testing.expect_value(t, rects[1], render.Rect{640, 0, 320, 240}) // right of the previous one
	testing.expect_value(t, scales[1], 120)
	rects, _, err = server.output_layout({S{w = 640, h = 480}, S{w = 320, h = 240, x = 0, y = 480, has_pos = true}, S{w = 320, h = 240}}, 180)
	testing.expect_value(t, err, "")
	testing.expect_value(t, rects[2], render.Rect{320, 480, 320, 240}) // top-aligned with the one before
	_, _, err = server.output_layout({S{w = 640, h = 480}, S{w = 320, h = 240, x = 100, has_pos = true}}, 120)
	testing.expect_value(t, err, "AUTODE-2 overlaps AUTODE-1")
	_, _, err = server.output_layout({S{w = 640, h = 480, x = 10, has_pos = true}}, 120)
	testing.expect_value(t, err, "the layout must start at x 0 and y 0")
	_, _, err = server.output_layout({S{w = 640, h = 480}, S{w = 320, h = 240, x = -320, has_pos = true}}, 120)
	testing.expect_value(t, err, "AUTODE-2: position must not be negative")
	_, scales, err = server.output_layout({S{w = 640, h = 480, scale120 = 240}, S{w = 320, h = 240}}, 120)
	testing.expect_value(t, err, "") // a scale per output
	testing.expect_value(t, scales[0], 240)
	testing.expect_value(t, scales[1], 120)
	// The hotplug check uses the outputs' real names (AUTODE-3 after AUTODE-2 was removed).
	err = server.output_rules({{0, 0, 640, 480}, {200, 0, 320, 240}}, {120, 120}, {"AUTODE-1", "AUTODE-3"})
	testing.expect_value(t, err, "AUTODE-3 overlaps AUTODE-1")
	err = server.output_rules({{0, 240, 640, 480}}, {120}, {"AUTODE-1"}) // the output on top was removed
	testing.expect_value(t, err, "the layout must start at x 0 and y 0")
	many: [server.MAX_OUTPUTS + 1]render.Rect
	many_scales: [server.MAX_OUTPUTS + 1]int
	many_names: [server.MAX_OUTPUTS + 1]string
	for i in 0 ..< len(many) {
		many[i] = {i * 320, 0, 320, 240}
		many_scales[i] = 120
		many_names[i] = "X"
	}
	err = server.output_rules(many[:], many_scales[:], many_names[:])
	testing.expect_value(t, err, "at most 16 outputs")

	spec, serr := server.parse_output_spec("1280x1024@1.5+640+0")
	testing.expect_value(t, serr, "")
	testing.expect_value(t, spec, S{w = 1280, h = 1024, scale120 = 180, x = 640, y = 0, has_pos = true})
	_, serr = server.parse_output_spec("1280x1024+640")
	testing.expect(t, serr != "")
}

@(test)
scale_parsing :: proc(t: ^testing.T) {
	// 120ths, rounded to the nearest 1/120 (wp_fractional_scale_v1's unit).
	cases := [?]struct {
		text: string,
		want: int,
	}{{"1", 120}, {"2", 240}, {"4", 480}, {"1.25", 150}, {"1.5", 180}, {"1.75", 210}, {"1.5004", 180}, {"1.3333", 160}, {" 1.5 ", 180}}
	for c in cases {
		got, err := server.parse_scale(c.text)
		testing.expectf(t, err == "" && got == c.want, "parse_scale(%q) = %d %q, want %d", c.text, got, err, c.want)
	}
	for bad in ([]string{"0.5", "4.01", "5", "abc", ""}) {
		_, err := server.parse_scale(bad)
		testing.expectf(t, err != "", "parse_scale(%q) must fail", bad)
	}
}

// X native mode: Xft.dpi in RESOURCE_MANAGER replaces an existing value and keeps the rest.
@(test)
xft_dpi_merge :: proc(t: ^testing.T) {
	r := server.xft_dpi_resources("", 192, context.temp_allocator)
	testing.expect_value(t, r, "Xft.dpi:\t192\n")
	r = server.xft_dpi_resources("Xft.dpi: 96\nXcursor.size:\t24\n", 144, context.temp_allocator)
	testing.expect_value(t, r, "Xcursor.size:\t24\nXft.dpi:\t144\n")
	r = server.xft_dpi_resources("*foreground: black\n  Xft.dpi :120", 144, context.temp_allocator)
	testing.expect_value(t, r, "*foreground: black\nXft.dpi:\t144\n")
	free_all(context.temp_allocator)
}

@(test)
nested_fit :: proc(t: ^testing.T) {
	// Below a 24-pixel strip, aspect ratio kept, centered.
	testing.expect_value(t, server.nested_fit_rect(320, 240, 320, 264, 24), render.Rect{0, 24, 320, 240})
	testing.expect_value(t, server.nested_fit_rect(400, 300, 600, 174, 24), render.Rect{200, 24, 200, 150}) // wide: bars left and right
	testing.expect_value(t, server.nested_fit_rect(400, 300, 200, 424, 24), render.Rect{0, 149, 200, 150}) // tall: bars above and below
	testing.expect_value(t, server.nested_fit_rect(320, 240, 320, 240, 0), render.Rect{0, 0, 320, 240})    // no strip
	testing.expect_value(t, server.nested_fit_rect(320, 240, 1, 25, 24), render.Rect{0, 24, 1, 1})         // never empty
}


@(test)
vulkan_driver_in_maps :: proc(t: ^testing.T) {
	LINE :: "7f1a00000000-7f1a00100000 r-xp 00000000 fd:00 1234                       "
	testing.expect(t, server.maps_have_vulkan_driver(LINE + "/usr/lib64/libc.so.6\n" + LINE + "/usr/lib64/libvulkan_radeon.so\n"))
	testing.expect(t, server.maps_have_vulkan_driver(LINE + "/usr/lib/x86_64-linux-gnu/libvulkan_intel.so\n"))
	// The loader alone, and Mesa's OpenGL driver.
	testing.expect(t, !server.maps_have_vulkan_driver(LINE + "/usr/lib64/libvulkan.so.1.4.341\n"))
	testing.expect(t, !server.maps_have_vulkan_driver(LINE + "/usr/lib64/libgallium-26.3.2.so\n"))
	testing.expect(t, !server.maps_have_vulkan_driver(""))
}
