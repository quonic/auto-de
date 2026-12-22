package server

import "core:fmt"
import "core:strings"

register_input_methods :: proc() {
	register_method("mouse_move", method_mouse_move)
	register_method("mouse_down", method_mouse_down)
	register_method("mouse_up", method_mouse_up)
	register_method("mouse_click", method_mouse_click)
	register_method("mouse_drag", method_mouse_drag)
	register_method("scroll", method_scroll)
	register_method("key", method_key)
	register_method("key_down", method_key_down)
	register_method("key_up", method_key_up)
	register_method("type_text", method_type_text)
	register_method("release_all", method_release_all)
}

parse_button :: proc(req: ^Request) -> (u32, bool) {
	if n, ok := param_int(req, "button"); ok {
		switch n {
		case 1: return BTN_LEFT, true
		case 2: return BTN_MIDDLE, true
		case 3: return BTN_RIGHT, true
		}
		return 0, false
	}
	name, has := param_string(req, "button")
	if !has {
		return BTN_LEFT, true
	}
	switch strings.to_lower(name, context.temp_allocator) {
	case "left": return BTN_LEFT, true
	case "right": return BTN_RIGHT, true
	case "middle": return BTN_MIDDLE, true
	case "back", "side": return 0x113, true
	case "forward", "extra": return 0x114, true
	}
	return 0, false
}

// Optional x/y or target params: move there first. Returns false (after replying) on bad input.
move_if_given :: proc(req: ^Request) -> bool {
	if target, has_target := param_string(req, "target"); has_target {
		tx, ty, ok := resolve_target(target)
		if !ok {
			reply_error(req, fmt.tprintf("unknown target %q (see get_state elements)", target))
			return false
		}
		pointer_move_to(tx, ty)
		return true
	}
	x, has_x := param_f64(req, "x")
	y, has_y := param_f64(req, "y")
	if has_x != has_y {
		reply_error(req, "give both x and y, or neither")
		return false
	}
	if has_x {
		pointer_move_to(x, y)
	}
	return true
}

method_mouse_move :: proc(req: ^Request) {
	_, has_x := param_f64(req, "x")
	_, has_target := param_string(req, "target")
	if !has_x && !has_target {
		reply_error(req, "mouse_move needs x and y, or target")
		return
	}
	if !move_if_given(req) { return }
	reply_pointer(req)
}

method_mouse_down :: proc(req: ^Request) {
	button, ok := parse_button(req)
	if !ok {
		reply_error(req, "unknown button")
		return
	}
	if !move_if_given(req) { return }
	pointer_button(button, true)
	reply_pointer(req)
}

method_mouse_up :: proc(req: ^Request) {
	button, ok := parse_button(req)
	if !ok {
		reply_error(req, "unknown button")
		return
	}
	if !move_if_given(req) { return }
	pointer_button(button, false)
	reply_pointer(req)
}

method_mouse_click :: proc(req: ^Request) {
	button, ok := parse_button(req)
	if !ok {
		reply_error(req, "unknown button")
		return
	}
	if !move_if_given(req) { return }
	count, has_count := param_int(req, "count")
	if !has_count { count = 1 }
	for _ in 0 ..< clamp(count, 1, 3) {
		pointer_button(button, true)
		pointer_button(button, false)
	}
	reply_pointer(req)
}

method_mouse_drag :: proc(req: ^Request) {
	x1, ok1 := param_f64(req, "x1")
	y1, ok2 := param_f64(req, "y1")
	x2, ok3 := param_f64(req, "x2")
	y2, ok4 := param_f64(req, "y2")
	if !(ok1 && ok2 && ok3 && ok4) {
		reply_error(req, "mouse_drag needs x1, y1, x2, y2")
		return
	}
	button, ok := parse_button(req)
	if !ok {
		reply_error(req, "unknown button")
		return
	}
	steps, has_steps := param_int(req, "steps")
	if !has_steps { steps = 10 }
	steps = clamp(steps, 1, 1000)
	// Paced like a real drag so clients can react (e.g. start a CSD move).
	duration, has_duration := param_int(req, "duration_ms")
	if !has_duration { duration = 300 }
	step_ms := max(duration / (steps + 2), 0)
	// Pressed at the end of the path, not before the press: Shift or Ctrl with a
	// press changes the selection in most apps instead of starting a drag.
	mods: []u32
	if combo, has_mods := param_string(req, "drop_modifiers"); has_mods {
		parsed: bool
		mods, parsed = parse_combo(combo)
		for k in mods {
			if modifier_bit(k) == 0 { parsed = false }
		}
		if !parsed {
			reply_error(req, fmt.tprintf("drop_modifiers must be modifier keys, not %q", combo))
			return
		}
	}
	j := job_begin(req)
	job_move(j, x1, y1)
	job_button(j, button, true)
	job_wait(j, step_ms)
	for i in 1 ..= steps {
		t := f64(i) / f64(steps)
		job_move(j, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t)
		job_wait(j, step_ms)
	}
	for k in mods {
		job_key(j, k, true)
	}
	if len(mods) > 0 {
		job_wait(j, max(step_ms, 50)) // the app reacts to the new action
	}
	job_button(j, button, false)
	#reverse for k in mods {
		job_key(j, k, false)
	}
	job_submit(j)
}

method_scroll :: proc(req: ^Request) {
	if !move_if_given(req) { return }
	dx, _ := param_int(req, "dx")
	dy, _ := param_int(req, "dy")
	pointer_scroll(dx, dy)
	reply_pointer(req)
}

reply_pointer :: proc(req: ^Request) {
	Result :: struct {
		x:         int,
		y:         int,
		window_id: u32,
	}
	w := window_of_surface(seat.pointer_focus)
	reply(req, Result{int(seat.px), int(seat.py), w != nil ? w.id : 0})
}

method_key :: proc(req: ^Request) {
	combo, ok := param_string(req, "combo")
	if !ok {
		combo, ok = param_string(req, "key")
	}
	if !ok {
		reply_error(req, "key needs \"combo\", e.g. \"ctrl+shift+t\"")
		return
	}
	keys, parsed := parse_combo(combo)
	if !parsed {
		reply_error(req, fmt.tprintf("cannot parse key combo %q", combo))
		return
	}
	for k in keys {
		keyboard_key(k, true)
	}
	#reverse for k in keys {
		keyboard_key(k, false)
	}
	reply_ok(req)
}

method_key_down :: proc(req: ^Request) {
	name, _ := param_string(req, "key")
	code, ok := parse_key(name)
	if !ok {
		reply_error(req, fmt.tprintf("unknown key %q", name))
		return
	}
	keyboard_key(code, true)
	reply_ok(req)
}

method_key_up :: proc(req: ^Request) {
	name, _ := param_string(req, "key")
	code, ok := parse_key(name)
	if !ok {
		reply_error(req, fmt.tprintf("unknown key %q", name))
		return
	}
	keyboard_key(code, false)
	reply_ok(req)
}

method_type_text :: proc(req: ^Request) {
	text, ok := param_string(req, "text")
	if !ok {
		reply_error(req, "type_text needs \"text\"")
		return
	}
	// Plan everything first so we never type half a string.
	plan, maps, bad, typeable := plan_typing(text)
	if !typeable {
		reply_error(req, fmt.tprintf("cannot type %q (control character)", bad))
		return
	}
	// delay_ms > 0 types one character at a time (for apps that drop bursts).
	delay, _ := param_int(req, "delay_ms")
	user_shift := seat.mods_depressed & MOD_SHIFT != 0
	j := job_begin(req)
	for p in plan {
		if p.set_map >= 0 {
			job_keymap(j, maps[p.set_map])
		}
		k := p.key
		if k.shift && !user_shift {
			job_key(j, KEY_LEFTSHIFT, true)
		}
		job_key(j, k.code, true)
		job_key(j, k.code, false)
		if k.shift && !user_shift {
			job_key(j, KEY_LEFTSHIFT, false)
		}
		job_wait(j, delay)
	}
	j.result_json = fmt.aprintf(`{{"typed":%d}}`, strings.rune_count(text))
	job_submit(j)
}

method_release_all :: proc(req: ^Request) {
	release_all_input()
	reply_ok(req)
}
