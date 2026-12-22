package server

// wl_data_device_manager and zwp_primary_selection_device_manager_v1: the
// clipboard and the primary selection (select, then middle-click) between clients
// and the automation API. Both are a Selection and share all the code below the
// protocol objects. Drag-and-drop is in dnd.odin; it shares Data_Source.
// Every transfer out of a source goes through data_source_send. Automation-owned
// data is written by a non-blocking pipe writer on the loop, so a client that does
// not read the pipe cannot stall the compositor. CLIPBOARD and PRIMARY of X
// apps are bridged in xwm_selection.odin (.X11 sources, xwm_selection_changed).

import "core:strings"
import "core:sys/linux"
import wl "autode:wl"

Selection_Kind :: enum {
	Clipboard,
	Primary,
	Dnd, // only X's XdndSelection, the data of a drag (xwm_dnd.odin)
}

Data_Source_Kind :: enum {
	Wayland,    // a source object of a client
	Automation, // set by clipboard_set
	X11,        // selection of an X client (xwm_selection.odin)
}

Data_Source :: struct {
	kind:    Data_Source_Kind,
	sel:     Selection_Kind, // which selection it is for; also the protocol of obj
	obj:     ^wl.Object, // .Wayland only; nil once the client destroys it
	mimes:   [dynamic]string,
	text:    string, // .Automation: the clipboard content (or the dropped data)
	targets: [dynamic]u32, // .X11: the X target atom of each entry of mimes

	// Drag-and-drop (dnd.odin)
	dnd_actions:     u32, // actions the source offers (set_actions)
	dnd_actions_set: bool,
	used:            bool, // given to start_drag: cannot become the selection
	accepted:        bool, // the drag target accepted a mime type
	accepted_mime:   string,
	action:          u32, // action negotiated with the drag target
	dnd_wanted:      u32, // .X11: the action the X client asks for
}

Selection :: struct {
	source:  ^Data_Source,
	devices: [dynamic]^wl.Object, // all device objects of its protocol
	sent_to: ^wl.Connection, // client that last got a selection offer (keyboard focus)
}

selections: [Selection_Kind]Selection

TEXT_MIMES := []string{"text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT"}

bind_data_device_manager :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &data_device_manager_requests
}

data_device_manager_requests := wl.Wl_Data_Device_Manager_Requests {
	create_data_source = proc(obj: ^wl.Object, id: ^wl.Object) {
		data_source_init(.Clipboard, id)
		id.handlers = &data_source_requests
	},
	get_data_device = proc(obj: ^wl.Object, id: ^wl.Object, seat_obj: ^wl.Object) {
		id.handlers = &data_device_requests
		id.on_destroy = proc(obj: ^wl.Object) { remove_obj(&selections[.Clipboard].devices, obj) }
		selection_add_device(.Clipboard, id)
	},
}

bind_primary_selection_manager :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &primary_selection_manager_requests
}

primary_selection_manager_requests := wl.Zwp_Primary_Selection_Device_Manager_V1_Requests {
	create_source = proc(obj: ^wl.Object, id: ^wl.Object) {
		data_source_init(.Primary, id)
		id.handlers = &primary_source_requests
	},
	get_device = proc(obj: ^wl.Object, id: ^wl.Object, seat_obj: ^wl.Object) {
		id.handlers = &primary_device_requests
		id.on_destroy = proc(obj: ^wl.Object) { remove_obj(&selections[.Primary].devices, obj) }
		selection_add_device(.Primary, id)
	},
	destroy = proc(obj: ^wl.Object) {},
}

primary_source_requests := wl.Zwp_Primary_Selection_Source_V1_Requests {
	offer = proc(obj: ^wl.Object, mime_type: string) {
		src := (^Data_Source)(obj.data)
		append(&src.mimes, strings.clone(mime_type))
	},
	destroy = proc(obj: ^wl.Object) {},
}

primary_device_requests := wl.Zwp_Primary_Selection_Device_V1_Requests {
	set_selection = proc(obj: ^wl.Object, source: ^wl.Object, serial: u32) {
		set_selection(.Primary, source == nil ? nil : (^Data_Source)(source.data))
	},
	destroy = proc(obj: ^wl.Object) {},
}

primary_offer_requests := wl.Zwp_Primary_Selection_Offer_V1_Requests {
	receive = selection_offer_receive,
	destroy = proc(obj: ^wl.Object) {},
}

// Give a new source object its Data_Source.
data_source_init :: proc(sel: Selection_Kind, id: ^wl.Object) {
	src := new(Data_Source)
	src.kind = .Wayland
	src.sel = sel
	src.obj = id
	id.data = src
	id.on_destroy = proc(obj: ^wl.Object) {
		src := (^Data_Source)(obj.data)
		src.obj = nil
		dnd_source_destroyed(src)
		if selections[src.sel].source == src {
			selections[src.sel].source = nil
			selection_broadcast(src.sel)
			xwm_selection_changed(src.sel)
		}
		data_source_free(src)
	}
}

selection_add_device :: proc(sel: Selection_Kind, id: ^wl.Object) {
	append(&selections[sel].devices, id)
	// A client with keyboard focus gets the current selection right away.
	if kf := seat.kb_focus; kf != nil && kf.obj.conn == id.conn {
		send_selection_to_device(sel, id)
	}
}

data_source_free :: proc(src: ^Data_Source) {
	for o in live_offers {
		if o.data == src {
			o.data = nil
		}
	}
	dnd_source_freed(src)
	for m in src.mimes { delete(m) }
	delete(src.mimes)
	delete(src.targets)
	delete(src.text)
	delete(src.accepted_mime)
	free(src)
}

data_source_requests := wl.Wl_Data_Source_Requests {
	offer = proc(obj: ^wl.Object, mime_type: string) {
		src := (^Data_Source)(obj.data)
		if src.used {
			return // the offer of a running drag is fixed
		}
		append(&src.mimes, strings.clone(mime_type))
	},
	destroy = proc(obj: ^wl.Object) {},
	set_actions = proc(obj: ^wl.Object, dnd_actions: u32) {
		src := (^Data_Source)(obj.data)
		if dnd_actions & ~DND_ALL != 0 {
			wl.post_error(obj, u32(wl.Wl_Data_Source_Error.invalid_action_mask), "invalid action mask %d", dnd_actions)
			return
		}
		if src.used {
			wl.post_error(obj, u32(wl.Wl_Data_Source_Error.invalid_source), "set_actions after start_drag")
			return
		}
		src.dnd_actions = dnd_actions
		src.dnd_actions_set = true
	},
}

data_device_requests := wl.Wl_Data_Device_Requests {
	start_drag = proc(obj: ^wl.Object, source: ^wl.Object, origin: ^wl.Object, icon: ^wl.Object, serial: u32) {
		src := source == nil ? nil : (^Data_Source)(source.data)
		if src != nil && (src.used || selections[.Clipboard].source == src) {
			wl.post_error(obj, u32(wl.Wl_Data_Device_Error.used_source), "source has already been used")
			return
		}
		icon_s := icon == nil ? nil : surface_from(icon)
		if icon_s != nil && icon_s.role != .None && icon_s.role != .Dnd_Icon {
			wl.post_error(obj, u32(wl.Wl_Data_Device_Error.role), "drag icon surface already has a role")
			return
		}
		drag_start_client(obj.conn, src, origin == nil ? nil : surface_from(origin), icon_s)
	},
	set_selection = proc(obj: ^wl.Object, source: ^wl.Object, serial: u32) {
		src := source == nil ? nil : (^Data_Source)(source.data)
		if src != nil && src.used {
			wl.post_error(obj, u32(wl.Wl_Data_Device_Error.used_source), "source was used for a drag")
			return
		}
		set_selection(.Clipboard, src)
	},
	release = proc(obj: ^wl.Object) {},
}

set_selection :: proc(sel: Selection_Kind, src: ^Data_Source) {
	old := selections[sel].source
	if old == src {
		return
	}
	selections[sel].source = src
	if old != nil {
		switch old.kind {
		case .Wayland:
			if old.obj != nil {
				switch old.sel {
				case .Clipboard: wl.wl_data_source_send_cancelled(old.obj)
				case .Primary:   wl.zwp_primary_selection_source_v1_send_cancelled(old.obj)
				case .Dnd:
				}
			}
		case .Automation, .X11:
			data_source_free(old) // owned by the compositor
		}
	}
	selection_broadcast(sel)
	xwm_selection_changed(sel)
}

// Offer the selection to the client with keyboard focus.
selection_broadcast :: proc(sel: Selection_Kind) {
	kf := seat.kb_focus
	if kf == nil || kf.obj.conn.closing {
		selections[sel].sent_to = nil
		return
	}
	for d in selections[sel].devices {
		if d.conn == kf.obj.conn {
			send_selection_to_device(sel, d)
		}
	}
	selections[sel].sent_to = kf.obj.conn
}

// Called when keyboard focus moves to another client.
selection_focus_changed :: proc() {
	kf := seat.kb_focus
	for sel in Selection_Kind {
		// Without focus this forgets sent_to: the client may be gone, and a new one
		// can get a connection at the same address.
		if kf == nil || kf.obj.conn != selections[sel].sent_to {
			selection_broadcast(sel)
		}
	}
}

send_selection_to_device :: proc(sel: Selection_Kind, device: ^wl.Object) {
	src := selections[sel].source
	offer: ^wl.Object
	switch sel {
	case .Clipboard:
		if src == nil {
			wl.wl_data_device_send_selection(device, nil)
			return
		}
		offer = wl.object_create(device.conn, &wl.wl_data_offer_interface, device.version)
		offer.handlers = &data_offer_requests
		wl.wl_data_device_send_data_offer(device, offer)
		for m in src.mimes {
			wl.wl_data_offer_send_offer(offer, m)
		}
		wl.wl_data_device_send_selection(device, offer)
	case .Primary:
		if src == nil {
			wl.zwp_primary_selection_device_v1_send_selection(device, nil)
			return
		}
		offer = wl.object_create(device.conn, &wl.zwp_primary_selection_offer_v1_interface, device.version)
		offer.handlers = &primary_offer_requests
		wl.zwp_primary_selection_device_v1_send_data_offer(device, offer)
		for m in src.mimes {
			wl.zwp_primary_selection_offer_v1_send_offer(offer, m)
		}
		wl.zwp_primary_selection_device_v1_send_selection(device, offer)
	case .Dnd:
		return
	}
	offer.data = src
	// Offers keep a pointer to their source; drop it when the source changes.
	append(&live_offers, offer)
	offer.on_destroy = proc(obj: ^wl.Object) { remove_obj(&live_offers, obj) }
}

live_offers: [dynamic]^wl.Object

data_offer_requests := wl.Wl_Data_Offer_Requests {
	accept = proc(obj: ^wl.Object, serial: u32, mime_type: string) {},
	receive = selection_offer_receive,
	destroy = proc(obj: ^wl.Object) {},
	finish = proc(obj: ^wl.Object) {},
	set_actions = proc(obj: ^wl.Object, dnd_actions: u32, preferred_action: u32) {},
}

// receive on an offer of either selection.
selection_offer_receive :: proc(obj: ^wl.Object, mime_type: string, fd: linux.Fd) {
	src := (^Data_Source)(obj.data)
	if src == nil || src != selections[src.sel].source {
		linux.close(fd)
		return
	}
	data_source_send(src, mime_type, fd)
}

// Ask a source to write its data for mime into fd. Takes ownership of fd.
data_source_send :: proc(src: ^Data_Source, mime: string, fd: linux.Fd) {
	switch src.kind {
	case .Wayland:
		if src.obj != nil {
			switch src.sel {
			case .Clipboard: wl.wl_data_source_send_send(src.obj, mime, fd)
			case .Primary:   wl.zwp_primary_selection_source_v1_send_send(src.obj, mime, fd)
			case .Dnd:
			}
		}
		linux.close(fd) // the client got its own copy
	case .Automation:
		pipe_write_async(fd, transmute([]u8)src.text)
	case .X11:
		xsel_receive(src, mime, fd)
	}
}

// ---------------------------------------------------------------------------
// Non-blocking pipe writer: one job per transfer, all on the epoll loop.
// ---------------------------------------------------------------------------

PIPE_WRITE_TIMEOUT_SEC :: 5

Pipe_Writer :: struct {
	pipe:  Watch,
	timer: Watch,
	data:  []u8, // owned copy
	off:   int,
	// Finished: fds closed and off the loop, freed in pipe_writers_sweep. The
	// free waits because the same epoll batch may still hold an event for it.
	done:  bool,
}

pipe_writers: [dynamic]^Pipe_Writer

// Write data into fd without blocking the loop. Takes ownership of fd and copies
// data. The fd is closed when everything is written, on error (the reader closed
// it) or after PIPE_WRITE_TIMEOUT_SEC.
pipe_write_async :: proc(fd: linux.Fd, data: []u8) {
	flags, _ := linux.fcntl(fd, linux.F_GETFL)
	linux.fcntl(fd, linux.F_SETFL, flags + {.NONBLOCK})
	pw := new(Pipe_Writer)
	pw.data = make([]u8, len(data))
	copy(pw.data, data)
	pw.pipe = Watch{fd = fd, data = pw, callback = on_pipe_writable}
	pw.timer.fd = -1
	if pipe_writer_step(pw) {
		pipe_writer_free(pw, false)
		return
	}
	if !loop_add(&srv.loop, &pw.pipe, {.OUT}) {
		// epoll refuses regular files; they never block, so finish in place.
		for !pipe_writer_step(pw) {}
		pipe_writer_free(pw, false)
		return
	}
	tfd, terr := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
	if terr == .NONE {
		spec := linux.ITimer_Spec{value = {time_sec = PIPE_WRITE_TIMEOUT_SEC}}
		linux.timerfd_settime(tfd, {}, &spec, nil)
		pw.timer = Watch {
			fd = tfd,
			data = pw,
			callback = proc(w: ^Watch, events: linux.EPoll_Event_Set) {
				pipe_writer_finish((^Pipe_Writer)(w.data))
			},
		}
		if !loop_add(&srv.loop, &pw.timer, {.IN}) {
			linux.close(tfd)
			pw.timer.fd = -1
		}
	}
	append(&pipe_writers, pw)
}

// Write as much as the pipe takes. Returns true when the job is over (all
// written, or an error such as EPIPE).
pipe_writer_step :: proc(pw: ^Pipe_Writer) -> bool {
	for pw.off < len(pw.data) {
		n, err := linux.write(pw.pipe.fd, pw.data[pw.off:])
		if err == .EINTR { continue }
		if err == .EAGAIN { return false }
		if err != .NONE || n <= 0 { return true }
		pw.off += n
	}
	return true
}

on_pipe_writable :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	pw := (^Pipe_Writer)(w.data)
	if pw.done {
		return
	}
	if .ERR in events || .HUP in events || pipe_writer_step(pw) {
		pipe_writer_finish(pw)
	}
}

// Stop a registered writer: off the loop, fds closed. Memory is freed later.
pipe_writer_finish :: proc(pw: ^Pipe_Writer) {
	if pw.done {
		return
	}
	pw.done = true
	loop_remove(&srv.loop, &pw.pipe)
	linux.close(pw.pipe.fd)
	if pw.timer.fd >= 0 {
		loop_remove(&srv.loop, &pw.timer)
		linux.close(pw.timer.fd)
	}
}

// Free a writer. registered = false: it was never added to the loop or the list.
pipe_writer_free :: proc(pw: ^Pipe_Writer, registered: bool) {
	if registered {
		pipe_writer_finish(pw)
	} else {
		linux.close(pw.pipe.fd)
	}
	delete(pw.data)
	free(pw)
}

// Free finished writers. Runs after every dispatch, outside epoll callbacks.
pipe_writers_sweep :: proc() {
	for i := len(pipe_writers) - 1; i >= 0; i -= 1 {
		if pw := pipe_writers[i]; pw.done {
			unordered_remove(&pipe_writers, i)
			pipe_writer_free(pw, true)
		}
	}
}

pipe_writers_shutdown :: proc() {
	for pw in pipe_writers {
		pipe_writer_free(pw, true)
	}
	delete(pipe_writers)
	pipe_writers = nil
}

// ---------------------------------------------------------------------------
// Automation: clipboard_set / clipboard_get
// ---------------------------------------------------------------------------

clipboard_set_text :: proc(sel: Selection_Kind, text: string) {
	src := new(Data_Source)
	src.kind = .Automation
	src.sel = sel
	src.text = strings.clone(text)
	for m in TEXT_MIMES {
		append(&src.mimes, strings.clone(m))
	}
	set_selection(sel, src)
}

Clipboard_Read :: struct {
	client:  ^Ctl_Client,
	id_json: string,
	pipe:    Watch,
	timer:   Watch,
	data:    [dynamic]u8,
}

clipboard_reads: [dynamic]^Clipboard_Read

// The selection a clipboard method is for: primary = true is the primary selection.
clipboard_param :: proc(req: ^Request) -> Selection_Kind {
	primary, _ := param_bool(req, "primary")
	return primary ? .Primary : .Clipboard
}

// params: primary?
// Ask the selection owner for text; replies asynchronously.
clipboard_get_async :: proc(req: ^Request) {
	sel := clipboard_param(req)
	src := selections[sel].source
	if src == nil || len(src.mimes) == 0 { // GTK 4 offers no types when nothing is selected
		reply_raw(req, `{"text":null,"mime":null}`)
		return
	}
	if src.kind == .Automation {
		// Our own data: no pipe round trip needed.
		reply(req, struct { text: string, mime: string }{src.text, TEXT_MIMES[0]})
		return
	}
	mime := ""
	pick: for want in TEXT_MIMES {
		for m in src.mimes {
			if m == want {
				mime = m
				break pick
			}
		}
	}
	if mime == "" {
		reply_error(req, sel == .Primary ? "the primary selection has no text (offered types are not text)" : "the clipboard has no text (offered types are not text)")
		return
	}
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {.CLOEXEC, .NONBLOCK}) != .NONE {
		reply_error(req, "pipe failed")
		return
	}
	data_source_send(src, mime, fds[1])

	j := job_begin(req) // reuse id cloning
	cr := new(Clipboard_Read)
	cr.client = req.client
	cr.id_json = strings.clone(j.id_json)
	delete(j.id_json)
	free(j)
	cr.pipe = Watch{fd = fds[0], data = cr, callback = on_clipboard_pipe}
	loop_add(&srv.loop, &cr.pipe, {.IN})
	tfd, _ := linux.timerfd_create(.MONOTONIC, {.CLOEXEC, .NONBLOCK})
	spec := linux.ITimer_Spec{value = {time_sec = 3}}
	linux.timerfd_settime(tfd, {}, &spec, nil)
	cr.timer = Watch {
		fd = tfd,
		data = cr,
		callback = proc(w: ^Watch, events: linux.EPoll_Event_Set) {
			clipboard_read_finish((^Clipboard_Read)(w.data), true)
		},
	}
	loop_add(&srv.loop, &cr.timer, {.IN})
	append(&clipboard_reads, cr)
}

on_clipboard_pipe :: proc(w: ^Watch, events: linux.EPoll_Event_Set) {
	cr := (^Clipboard_Read)(w.data)
	buf: [4096]u8
	for {
		n, err := linux.read(w.fd, buf[:])
		if err == .EAGAIN {
			return
		}
		if err != .NONE || n == 0 {
			clipboard_read_finish(cr, false)
			return
		}
		append(&cr.data, ..buf[:n])
	}
}

clipboard_read_finish :: proc(cr: ^Clipboard_Read, timed_out: bool) {
	loop_remove(&srv.loop, &cr.pipe)
	loop_remove(&srv.loop, &cr.timer)
	linux.close(cr.pipe.fd)
	linux.close(cr.timer.fd)
	if cr.client != nil {
		if timed_out {
			send_reply_raw(cr.client, cr.id_json, `{"text":null,"error":"timed out reading the clipboard"}`)
		} else {
			res := struct { text: string }{string(cr.data[:])}
			data, _ := json_marshal_temp(res)
			send_reply_raw(cr.client, cr.id_json, data)
		}
	}
	for x, i in clipboard_reads {
		if x == cr {
			ordered_remove(&clipboard_reads, i)
			break
		}
	}
	delete(cr.data)
	delete(cr.id_json)
	free(cr)
}

clipboard_client_gone :: proc(cc: ^Ctl_Client) {
	for cr in clipboard_reads {
		if cr.client == cc {
			cr.client = nil
		}
	}
}
