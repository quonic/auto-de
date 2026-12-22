package server

// Drag-and-drop between Wayland clients (wl_data_device.start_drag), and drops
// from automation (the drop method).
//
// A client starts a drag while one of its surfaces holds the implicit grab (a
// button is down). The pointer then belongs to the drag: the origin gets a
// pointer leave, and the surface under the pointer gets wl_data_device
// enter/motion/leave, with a new wl_data_offer for each of its data devices.
// Releasing the last button drops on that surface when its client accepted a
// mime type and an action was negotiated; otherwise the source is cancelled.
// After a drop the offer can still receive until the target calls finish (or
// destroys the offer), and the source then gets dnd_finished.
//
// Keys during a drag: Shift asks for move and Ctrl for copy, if both sides
// support it (dnd_negotiate). Escape cancels the drag and reaches no client.
//
// A drag without a source stays inside its client: only the origin client's
// surfaces get enter/motion/leave/drop.
//
// The drop method runs the same drag with an .Automation source and no button
// (Auto_Drop): enter at the point, wait until the target accepts, drop, wait
// for finish, reply.
//
// The drag icon (Role .Dnd_Icon) is drawn above everything at the pointer, so
// it is in screenshots like any other surface. Its position only depends on the
// pointer, so the output stays deterministic.
//
// Drags to and from X11 windows are bridged in xwm_dnd.odin.

import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "autode:render"
import wl "autode:wl"

DND_COPY :: u32(wl.Wl_Data_Device_Manager_Dnd_Action.copy)
DND_MOVE :: u32(wl.Wl_Data_Device_Manager_Dnd_Action.move)
DND_ASK :: u32(wl.Wl_Data_Device_Manager_Dnd_Action.ask)
DND_ALL :: DND_COPY | DND_MOVE | DND_ASK

Drag_Kind :: enum {
	None,
	Pointer,    // a client's drag, ends when the last button is released
	Automation, // the drop method (Auto_Drop)
	X11,        // an X client's drag, while it is not over an X window (xwm_dnd.odin)
}

Drag :: struct {
	kind:           Drag_Kind,
	source:         ^Data_Source, // nil: a drag inside one client, without data
	origin_conn:    ^wl.Connection, // nil for automation
	origin:         ^Surface,
	icon:           ^Surface,
	icon_x, icon_y: int, // icon position relative to the pointer
	focus:          ^Surface, // surface under the pointer
	offers:         [dynamic]^Dnd_Offer, // offers sent to the focus client
}

Dnd_Offer :: struct {
	obj:       ^wl.Object,
	source:    ^Data_Source, // nil once inert (the pointer left, or the source is gone)
	actions:   u32, // from set_actions
	preferred: u32,
	action:    u32, // negotiated action
	dropped:   bool,
	finished:  bool,
}

// The last drop, for get_state.
Last_Drop :: struct {
	source:           string, // "wayland" | "x11" | "automation"
	source_window_id: u32,
	target_window_id: u32,
	mime:             string,
	action:           string,
	result:           string, // "dropped" (target busy) | "finished" | "cancelled"
}

drag: Drag
dnd_offers: [dynamic]^Dnd_Offer // every live dnd offer
last_drop: Last_Drop
last_drop_set: bool
last_drop_source: ^Data_Source // the source whose finish updates last_drop

dnd_action_name :: proc(a: u32) -> string {
	switch a {
	case DND_COPY: return "copy"
	case DND_MOVE: return "move"
	case DND_ASK: return "ask"
	}
	return "none"
}

// A drag without a source only reaches its own client.
drag_reaches :: proc(conn: ^wl.Connection) -> bool {
	return drag.source != nil || conn == drag.origin_conn
}

// ---------------------------------------------------------------------------
// Start and end
// ---------------------------------------------------------------------------

drag_start_client :: proc(conn: ^wl.Connection, src: ^Data_Source, origin: ^Surface, icon: ^Surface) {
	// Only during an implicit grab of the same client: otherwise the press that
	// started the drag is over, or belongs to another client.
	grab := seat.grab_surface
	if drag.kind != .None || len(seat.buttons_down) == 0 || grab == nil || grab.obj.conn != conn || shell.grab != .None {
		if src != nil {
			src.used = true
			if src.obj != nil {
				wl.wl_data_source_send_cancelled(src.obj)
			}
		}
		return
	}
	drag_begin(.Pointer, src)
	drag.origin_conn = conn
	drag.origin = origin
	if icon != nil {
		icon.role = .Dnd_Icon
		drag.icon = icon
		outputs_sweep()
	}
	seat.grab_surface = nil
	pointer_set_focus(nil)
	drag_update()
	damage_all()
}

drag_begin :: proc(kind: Drag_Kind, src: ^Data_Source) {
	drag.kind = kind
	drag.source = src
	drag.origin_conn = nil
	drag.origin = nil
	drag.icon = nil
	drag.icon_x, drag.icon_y = 0, 0
	drag.focus = nil
	clear(&drag.offers)
	if src != nil {
		src.used = true
		if !src.dnd_actions_set {
			src.dnd_actions = DND_COPY
		}
	}
}

// Leave the drag state. The caller has sent drop or leave to the focus.
drag_end :: proc() {
	kind := drag.kind
	if drag.icon != nil {
		damage_all()
	}
	drag.kind = .None
	drag.source = nil
	drag.origin_conn = nil
	drag.origin = nil
	drag.icon = nil
	drag.focus = nil
	clear(&drag.offers)
	if kind == .Pointer || kind == .X11 {
		if len(seat.buttons_down) == 0 {
			pointer_set_focus(surface_at(seat.px, seat.py))
		} else if kind == .Pointer {
			// Ended early (Escape, or the source is gone): no client gets the
			// release of a button whose press it did not see.
			seat.drag_leftover = true
		}
	}
}

// End the drag without a drop.
drag_cancel :: proc() {
	src := drag.source
	drag_send_leave()
	drag_record(src, "cancelled")
	drag_end()
	if src != nil {
		source_dnd_cancelled(src)
	}
}

// Shift or Ctrl changed: the action may change with it.
drag_modifiers_changed :: proc() {
	for o in drag.offers {
		dnd_negotiate(o)
	}
	xdnd_out_update()
}

// The actions of the source changed (an X client asks for another one).
drag_source_actions_changed :: proc() {
	for o in drag.offers {
		if o.obj.version >= 3 {
			wl.wl_data_offer_send_source_actions(o.obj, drag.source.dnd_actions)
		}
		dnd_negotiate(o)
	}
}

// The surface the drag is over. An X client's drag reaches X windows by itself.
drag_target_at :: proc(x, y: f64) -> ^Surface {
	s := surface_at(x, y)
	if root := surface_root(s); drag.kind == .X11 && root != nil && root.xwl_window != nil {
		return nil
	}
	return s
}

// The pointer moved, or what is under it changed.
drag_update :: proc() {
	if xdnd_out.drop_wanted {
		return // released: the drag stays where it is until the target answers
	}
	target := drag_target_at(seat.px, seat.py)
	if target != drag.focus {
		drag_set_focus(target)
	} else if xdnd_out.target != 0 && !xdnd_out.dropped {
		xdnd_out_update()
	} else if f := drag.focus; f != nil && drag_reaches(f.obj.conn) {
		sx, sy := surface_local(f, seat.px, seat.py)
		t := now_ms()
		for d in selections[.Clipboard].devices {
			if d.conn == f.obj.conn {
				wl.wl_data_device_send_motion(d, t, wl.fixed_from_f64(sx), wl.fixed_from_f64(sy))
			}
		}
	}
	if drag.icon != nil {
		damage_all()
	}
}

// Re-check the surface under the pointer without motion (windows moved).
drag_refresh :: proc() {
	if target := drag_target_at(seat.px, seat.py); target != drag.focus && !xdnd_out.drop_wanted {
		drag_set_focus(target)
	}
}

drag_send_leave :: proc() {
	xdnd_out_leave()
	if f := drag.focus; f != nil && drag_reaches(f.obj.conn) {
		for d in selections[.Clipboard].devices {
			if d.conn == f.obj.conn {
				wl.wl_data_device_send_leave(d)
			}
		}
	}
	for o in drag.offers {
		if !o.dropped {
			o.source = nil
		}
	}
	clear(&drag.offers)
}

drag_set_focus :: proc(s: ^Surface) {
	drag_send_leave()
	drag.focus = s
	if src := drag.source; src != nil {
		source_set_accepted(src, "")
		source_set_action(src, 0)
	}
	if s == nil || !drag_reaches(s.obj.conn) {
		return
	}
	if xw := xdnd_target(s); xw != nil {
		if drag.source != nil {
			xdnd_out_enter(xw, drag.source)
		}
		return
	}
	serial := next_serial()
	sx, sy := surface_local(s, seat.px, seat.py)
	for d in selections[.Clipboard].devices {
		if d.conn != s.obj.conn {
			continue
		}
		offer: ^wl.Object
		if drag.source != nil {
			offer = dnd_offer_create(d, drag.source)
		}
		wl.wl_data_device_send_enter(d, serial, s.obj, wl.fixed_from_f64(sx), wl.fixed_from_f64(sy), offer)
	}
}

// The last button was released (or the automation drop decided).
drag_drop :: proc() {
	if xdnd_out_undecided() {
		xdnd_out_want_drop()
		return
	}
	src := drag.source
	f := drag.focus
	ok := f != nil && drag_reaches(f.obj.conn) && (src == nil || (src.accepted && src.action != 0))
	if !ok {
		drag_cancel()
		return
	}
	for d in selections[.Clipboard].devices {
		if d.conn == f.obj.conn {
			wl.wl_data_device_send_drop(d)
		}
	}
	if xdnd_out.target != 0 && !xdnd_out.dropped {
		xdnd_out_drop()
	}
	for o in drag.offers {
		o.dropped = true
	}
	drag_record(src, "dropped")
	drag_end()
	if src != nil {
		last_drop_source = src
		if src.kind == .Wayland && src.obj != nil {
			wl.wl_data_source_send_dnd_drop_performed(src.obj)
		}
	}
}

drag_source_name :: proc() -> string {
	#partial switch drag.kind {
	case .Automation: return "automation"
	case .X11: return "x11"
	}
	return "wayland"
}

drag_record :: proc(src: ^Data_Source, result: string) {
	last_drop_source = nil
	last_drop_set = true
	delete(last_drop.mime)
	last_drop = Last_Drop {
		source = drag_source_name(),
		result = result,
		action = "none",
	}
	if w := window_of_surface(drag.origin); w != nil {
		last_drop.source_window_id = w.id
	}
	if w := window_of_surface(drag.focus); w != nil {
		last_drop.target_window_id = w.id
	}
	if src != nil {
		last_drop.mime = strings.clone(src.accepted_mime)
		last_drop.action = dnd_action_name(src.action)
	} else {
		last_drop.mime = strings.clone("")
	}
}

drop_result :: proc(src: ^Data_Source, result: string) {
	if src != nil && src == last_drop_source {
		last_drop.result = result
		last_drop_source = nil
	}
}

// ---------------------------------------------------------------------------
// Events to the source
// ---------------------------------------------------------------------------

source_set_accepted :: proc(src: ^Data_Source, mime: string) {
	if src.accepted == (mime != "") && src.accepted_mime == mime {
		return
	}
	delete(src.accepted_mime)
	src.accepted_mime = strings.clone(mime)
	src.accepted = mime != ""
	if src.kind == .Wayland && src.obj != nil {
		wl.wl_data_source_send_target(src.obj, mime)
	}
	if src.kind == .X11 {
		xdnd_in_send_status()
	}
}

source_set_action :: proc(src: ^Data_Source, action: u32) {
	if src.action == action {
		return
	}
	src.action = action
	if src.kind == .Wayland && src.obj != nil {
		wl.wl_data_source_send_action(src.obj, action)
	}
	if src.kind == .X11 {
		xdnd_in_send_status()
	}
}

// The drop was not accepted, or the target gave up on it.
source_dnd_cancelled :: proc(src: ^Data_Source) {
	drop_result(src, "cancelled")
	switch src.kind {
	case .Wayland:
		if src.obj != nil {
			wl.wl_data_source_send_cancelled(src.obj)
		}
	case .Automation:
		auto_drop_source_done(src, false)
	case .X11:
		xdnd_in_source_done(src, false)
	}
}

// The target is done with the data.
source_dnd_finished :: proc(src: ^Data_Source) {
	drop_result(src, "finished")
	switch src.kind {
	case .Wayland:
		if src.obj != nil {
			if src.obj.version >= 3 {
				wl.wl_data_source_send_dnd_finished(src.obj)
			} else {
				// Before version 3, cancelled told the source to clean up.
				wl.wl_data_source_send_cancelled(src.obj)
			}
		}
	case .Automation:
		auto_drop_source_done(src, true)
	case .X11:
		xdnd_in_source_done(src, true)
	}
}

// The client destroyed a source (data_device.odin).
dnd_source_destroyed :: proc(src: ^Data_Source) {
	if drag.source == src {
		// The drag ends with its data.
		drag_send_leave()
		drag_record(nil, "cancelled")
		drag.source = nil
		drag_end()
	}
}

// Called by data_source_free: nothing may point at src after this.
dnd_source_freed :: proc(src: ^Data_Source) {
	for o in dnd_offers {
		if o.source == src {
			o.source = nil
		}
	}
	if drag.source == src {
		drag.source = nil
	}
	if last_drop_source == src {
		last_drop_source = nil
	}
	if auto_drop.source == src {
		auto_drop.source = nil
	}
	if xdnd_out.source == src {
		xdnd_out.source = nil
	}
}

// ---------------------------------------------------------------------------
// Offers
// ---------------------------------------------------------------------------

dnd_offer_create :: proc(device: ^wl.Object, src: ^Data_Source) -> ^wl.Object {
	obj := wl.object_create(device.conn, &wl.wl_data_offer_interface, device.version)
	o := new(Dnd_Offer)
	o.obj = obj
	o.source = src
	obj.data = o
	obj.handlers = &dnd_offer_requests
	obj.on_destroy = dnd_offer_destroyed
	wl.wl_data_device_send_data_offer(device, obj)
	for m in src.mimes {
		wl.wl_data_offer_send_offer(obj, m)
	}
	wl.wl_data_offer_send_source_actions(obj, src.dnd_actions)
	append(&dnd_offers, o)
	append(&drag.offers, o)
	if obj.version < 3 {
		dnd_negotiate(o) // no set_actions before version 3: always copy
	}
	return obj
}

// The action the held modifiers ask for, 0 = none. Both keys together mean
// "link" elsewhere, which Wayland does not have.
drag_modifier_action :: proc(mods: u32) -> u32 {
	switch mods & (MOD_SHIFT | MOD_CTRL) {
	case MOD_SHIFT: return DND_MOVE
	case MOD_CTRL: return DND_COPY
	}
	return 0
}

// Pick the action from what the source offers, the target wants and the user
// asks for with a modifier.
dnd_negotiate :: proc(o: ^Dnd_Offer) {
	src := o.source
	if src == nil {
		return
	}
	action: u32
	if o.obj.version < 3 {
		action = DND_COPY
	} else {
		avail := o.actions & src.dnd_actions
		// After the drop only the target decides (it resolves "ask").
		wanted: u32
		if !o.dropped {
			// An X client reads the modifiers itself.
			wanted = src.kind == .X11 ? src.dnd_wanted : drag_modifier_action(seat.mods_depressed)
		}
		switch {
		case avail == 0: action = 0
		case wanted & avail != 0: action = wanted
		case o.preferred & avail != 0: action = o.preferred
		case avail & DND_COPY != 0: action = DND_COPY
		case avail & DND_MOVE != 0: action = DND_MOVE
		case: action = DND_ASK
		}
	}
	if action != o.action {
		o.action = action
		wl.wl_data_offer_send_action(o.obj, action)
	}
	source_set_action(src, action)
}

dnd_offer_destroyed :: proc(obj: ^wl.Object) {
	o := (^Dnd_Offer)(obj.data)
	for x, i in dnd_offers {
		if x == o {
			unordered_remove(&dnd_offers, i)
			break
		}
	}
	for x, i in drag.offers {
		if x == o {
			unordered_remove(&drag.offers, i)
			break
		}
	}
	if src := o.source; src != nil && o.dropped && !o.finished {
		// Before version 3 a target has no finish: destroying the offer is the end.
		if obj.version < 3 {
			source_dnd_finished(src)
		} else {
			source_dnd_cancelled(src)
		}
	}
	free(o)
}

dnd_offer_requests := wl.Wl_Data_Offer_Requests {
	accept = proc(obj: ^wl.Object, serial: u32, mime_type: string) {
		o := (^Dnd_Offer)(obj.data)
		if o.source == nil || o.dropped {
			return
		}
		source_set_accepted(o.source, mime_type)
	},
	receive = proc(obj: ^wl.Object, mime_type: string, fd: linux.Fd) {
		o := (^Dnd_Offer)(obj.data)
		if o.source == nil || o.finished {
			linux.close(fd)
			return
		}
		data_source_send(o.source, mime_type, fd)
	},
	destroy = proc(obj: ^wl.Object) {},
	finish = proc(obj: ^wl.Object) {
		o := (^Dnd_Offer)(obj.data)
		if !o.dropped || o.finished {
			wl.post_error(obj, u32(wl.Wl_Data_Offer_Error.invalid_finish), "finish before a drop")
			return
		}
		if o.action == 0 {
			wl.post_error(obj, u32(wl.Wl_Data_Offer_Error.invalid_finish), "finish without an action")
			return
		}
		o.finished = true
		if o.source != nil {
			source_dnd_finished(o.source)
		}
	},
	set_actions = proc(obj: ^wl.Object, dnd_actions: u32, preferred_action: u32) {
		o := (^Dnd_Offer)(obj.data)
		if dnd_actions & ~DND_ALL != 0 {
			wl.post_error(obj, u32(wl.Wl_Data_Offer_Error.invalid_action_mask), "invalid action mask %d", dnd_actions)
			return
		}
		p := preferred_action
		if p & ~DND_ALL != 0 || p & (p - 1) != 0 || (p != 0 && p & dnd_actions == 0) {
			wl.post_error(obj, u32(wl.Wl_Data_Offer_Error.invalid_action), "invalid preferred action %d", p)
			return
		}
		if o.finished {
			wl.post_error(obj, u32(wl.Wl_Data_Offer_Error.invalid_offer), "set_actions after finish")
			return
		}
		o.actions = dnd_actions
		o.preferred = p
		dnd_negotiate(o)
	},
}

// ---------------------------------------------------------------------------
// Surfaces
// ---------------------------------------------------------------------------

// A surface is going away (seat_surface_destroyed).
drag_surface_destroyed :: proc(s: ^Surface) {
	if drag.focus == s {
		// No leave: the surface is gone. Its offers become inert.
		for o in drag.offers {
			if !o.dropped {
				o.source = nil
			}
		}
		clear(&drag.offers)
		drag.focus = nil
		xdnd_out_target_lost()
		if src := drag.source; src != nil {
			source_set_accepted(src, "")
			source_set_action(src, 0)
		}
	}
	if drag.origin == s {
		drag.origin = nil
	}
	if drag.icon == s {
		drag.icon = nil
		damage_all()
	}
}

// Commit of a drag icon: wl_surface.offset (or attach x, y) moves it.
dnd_icon_commit :: proc(s: ^Surface) {
	if drag.icon == s {
		drag.icon_x += int(s.p_dx)
		drag.icon_y += int(s.p_dy)
	}
	s.p_dx, s.p_dy = 0, 0
}

// Draw the drag icon at the pointer (last step of the render pass).
drag_draw_icon :: proc(cv: render.Canvas) {
	if s := drag.icon; s != nil && s.has_content {
		draw_surface_tree(cv, s, int(seat.px) + drag.icon_x, int(seat.py) + drag.icon_y)
	}
}

// ---------------------------------------------------------------------------
// get_state
// ---------------------------------------------------------------------------

Drag_Info :: struct {
	source:           string, // "wayland" | "x11" | "automation"
	source_window_id: u32,
	mimes:            []string,
	actions:          []string,
	target_window_id: u32, // window under the pointer, 0 = none
	accepted_mime:    string, // "" = not accepted (yet)
	action:           string,
}

drag_info :: proc() -> Maybe(Drag_Info) {
	if drag.kind == .None {
		return nil
	}
	info: Drag_Info
	info.source = drag_source_name()
	info.action = "none"
	if w := window_of_surface(drag.origin); w != nil {
		info.source_window_id = w.id
	}
	if w := window_of_surface(drag.focus); w != nil {
		info.target_window_id = w.id
	}
	actions := make([dynamic]string, context.temp_allocator)
	if src := drag.source; src != nil {
		info.mimes = src.mimes[:]
		for a in ([]u32{DND_COPY, DND_MOVE, DND_ASK}) {
			if src.dnd_actions & a != 0 {
				append(&actions, dnd_action_name(a))
			}
		}
		info.accepted_mime = src.accepted_mime
		info.action = dnd_action_name(src.action)
	}
	info.actions = actions[:]
	return info
}

last_drop_info :: proc() -> Maybe(Last_Drop) {
	if !last_drop_set {
		return nil
	}
	return last_drop
}

// ---------------------------------------------------------------------------
// drop: a drag from automation
//   params: x, y (logical) or target (element id); one of text: string,
//           files: [absolute paths] (text/uri-list), or mime + data;
//           action?: "copy" | "move" | "ask" or a comma list (default "copy"),
//           timeout_ms?: int (default 3000, for each of accept and finish)
//   reply: {dropped, finished, window_id, mime, action}; dropped false when
//          the target did not accept in time
// ---------------------------------------------------------------------------

AUTO_DROP_TICK_MS :: 20

Auto_Drop_Phase :: enum {
	Idle,
	Accepting, // entered the target, waiting for accept + action
	Finishing, // dropped, waiting for finish
}

Auto_Drop :: struct {
	phase:      Auto_Drop_Phase,
	client:     ^Ctl_Client, // nil if the requester disconnected
	id_json:    string,
	source:     ^Data_Source,
	timer:      Watch,
	timeout_ms: int,
	start_ns:   i64,
	ticks:      int,
	window_id:  u32,
	mime:       string,
	action:     u32,
}

auto_drop: Auto_Drop

register_dnd_methods :: proc() {
	register_method("drop", method_drop)
}

method_drop :: proc(req: ^Request) {
	if drag.kind != .None || auto_drop.phase != .Idle {
		reply_error(req, "a drag is already in progress")
		return
	}
	x, y: f64
	if target, has_target := param_string(req, "target"); has_target {
		tx, ty, ok := resolve_target(target)
		if !ok {
			reply_error(req, fmt.tprintf("unknown target %q (see get_state elements)", target))
			return
		}
		x, y = tx, ty
	} else {
		px, has_x := param_f64(req, "x")
		py, has_y := param_f64(req, "y")
		if !has_x || !has_y {
			reply_error(req, "drop needs x and y, or target")
			return
		}
		x, y = px, py
	}

	mimes: [dynamic]string
	mimes.allocator = context.temp_allocator
	data: string
	text, has_text := param_string(req, "text")
	files, has_files := param_strings(req, "files")
	mime, has_mime := param_string(req, "mime")
	switch {
	case int(has_text) + int(has_files) + int(has_mime) != 1:
		reply_error(req, "drop needs one of text, files, or mime + data")
		return
	case has_text:
		append(&mimes, ..TEXT_MIMES)
		data = text
	case has_files:
		b := strings.builder_make(context.temp_allocator)
		for f in files {
			if !strings.has_prefix(f, "/") {
				reply_error(req, fmt.tprintf("files must be absolute paths: %q", f))
				return
			}
			write_file_uri(&b, f)
			strings.write_string(&b, "\r\n")
		}
		append(&mimes, "text/uri-list")
		data = strings.to_string(b)
	case has_mime:
		d, has_data := param_string(req, "data")
		if !has_data || mime == "" {
			reply_error(req, "drop with mime needs data")
			return
		}
		append(&mimes, mime)
		data = d
	}

	actions: u32
	action_list, has_action := param_string(req, "action")
	if !has_action {
		action_list = "copy"
	}
	for name in strings.split(action_list, ",", context.temp_allocator) {
		switch strings.trim_space(name) {
		case "copy": actions |= DND_COPY
		case "move": actions |= DND_MOVE
		case "ask": actions |= DND_ASK
		case:
			reply_error(req, fmt.tprintf("unknown action %q (copy, move, ask)", name))
			return
		}
	}
	timeout, has_timeout := param_int(req, "timeout_ms")
	if !has_timeout {
		timeout = 3000
	}

	s := surface_at(x, y)
	if s == nil {
		reply_error(req, fmt.tprintf("no window at %d,%d", int(x), int(y)))
		return
	}
	has_device := xdnd_target(s) != nil
	for d in selections[.Clipboard].devices {
		if d.conn == s.obj.conn {
			has_device = true
		}
	}
	w := window_of_surface(s)
	if !has_device {
		if w != nil && window_backend_name(w) == "x11" {
			reply_error(req, fmt.tprintf("window %d is an X11 window that takes no drops (no XdndAware)", w.id))
		} else {
			reply_error(req, "the window at that point takes no drops (no wl_data_device)")
		}
		return
	}
	if !auto_drop_timer_ready() {
		reply_error(req, "timerfd failed")
		return
	}

	src := new(Data_Source)
	src.kind = .Automation
	src.text = strings.clone(data)
	for m in mimes {
		append(&src.mimes, strings.clone(m))
	}
	src.dnd_actions = actions
	src.dnd_actions_set = true

	j := job_begin(req) // for the id
	auto_drop.client = req.client
	auto_drop.id_json = j.id_json
	free(j)
	auto_drop.source = src
	auto_drop.timeout_ms = max(timeout, 0)
	auto_drop.start_ns = now_ns()
	auto_drop.ticks = 0
	auto_drop.window_id = w != nil ? w.id : 0
	auto_drop.phase = .Accepting

	drag_begin(.Automation, src)
	pointer_move_to(x, y) // enters the target (drag_update)
	auto_drop_arm(true)
}

// file:// URI of an absolute path, with everything but unreserved bytes and '/'
// percent-encoded.
write_file_uri :: proc(b: ^strings.Builder, path: string) {
	strings.write_string(b, "file://")
	for i in 0 ..< len(path) {
		c := path[i]
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~', '/':
			strings.write_byte(b, c)
		case:
			fmt.sbprintf(b, "%%%02X", c)
		}
	}
}

auto_drop_timer_ready :: proc() -> bool {
	if auto_drop.timer.callback != nil {
		return true
	}
	fd, err := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
	if err != .NONE {
		return false
	}
	auto_drop.timer = Watch{fd = fd, callback = on_auto_drop_tick}
	if !loop_add(&srv.loop, &auto_drop.timer, {.IN}) {
		linux.close(fd)
		auto_drop.timer = {}
		return false
	}
	return true
}

auto_drop_arm :: proc(on: bool) {
	spec: linux.ITimer_Spec
	if on {
		tick := linux.Time_Spec{time_nsec = AUTO_DROP_TICK_MS * 1_000_000}
		spec = linux.ITimer_Spec{value = tick, interval = tick}
	}
	linux.timerfd_settime(auto_drop.timer.fd, {}, &spec, nil)
}

on_auto_drop_tick :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	buf: [8]u8
	linux.read(w.fd, buf[:])
	auto_drop.ticks += 1
	elapsed_ms := int((now_ns() - auto_drop.start_ns) / 1_000_000)
	switch auto_drop.phase {
	case .Idle:
		auto_drop_arm(false)
	case .Accepting:
		src := auto_drop.source
		if src == nil || drag.kind != .Automation {
			auto_drop_reply(false)
			return
		}
		if src.accepted && src.action != 0 && !xdnd_out_undecided() {
			auto_drop.mime = strings.clone(src.accepted_mime)
			auto_drop.action = src.action
			auto_drop.phase = .Finishing
			auto_drop.start_ns = now_ns()
			drag_drop() // the target now receives and finishes
			return
		}
		if elapsed_ms >= auto_drop.timeout_ms {
			drag_cancel() // auto_drop_source_done replies
			return
		}
		if auto_drop.ticks == 1 {
			// Some toolkits decide on motion, not on enter.
			drag_update()
		}
	case .Finishing:
		if elapsed_ms >= auto_drop.timeout_ms {
			auto_drop_reply(false)
		}
	}
}

// The automation source got finished or cancelled.
auto_drop_source_done :: proc(src: ^Data_Source, finished: bool) {
	if src != auto_drop.source {
		return
	}
	auto_drop_reply(finished)
}

auto_drop_reply :: proc(finished: bool) {
	if auto_drop.phase == .Idle {
		return
	}
	if drag.kind == .Automation {
		// Still entered (the requester vanished or the source is gone): cancel quietly.
		drag_send_leave()
		drag_end()
	}
	if auto_drop.client != nil {
		Result :: struct {
			dropped:   bool,
			finished:  bool,
			window_id: u32,
			mime:      string,
			action:    string,
		}
		r := Result {
			dropped   = auto_drop.phase == .Finishing,
			finished  = finished,
			window_id = auto_drop.window_id,
			mime      = auto_drop.mime,
			action    = dnd_action_name(auto_drop.action),
		}
		data, _ := json_marshal_temp(r)
		send_reply_raw(auto_drop.client, auto_drop.id_json, data)
	}
	auto_drop_arm(false)
	src := auto_drop.source
	delete(auto_drop.id_json)
	delete(auto_drop.mime)
	timer := auto_drop.timer
	auto_drop = {}
	auto_drop.timer = timer
	if src != nil {
		data_source_free(src) // offers keep no pointer to it
	}
}

drop_client_gone :: proc(cc: ^Ctl_Client) {
	if auto_drop.client == cc {
		auto_drop.client = nil
	}
}
