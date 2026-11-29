// Event decoding (32-byte wire events to Event) and encoding (for SendEvent
// and for tests). Unknown events decode to Raw_Event.
package x11

// KeyPress, KeyRelease, ButtonPress, ButtonRelease and MotionNotify share this layout.
Device_Event :: struct {
	detail:      u8, // keycode, button, or motion hint
	time:        Timestamp,
	root:        Window,
	event:       Window,
	child:       Window,
	root_x:      i16,
	root_y:      i16,
	event_x:     i16,
	event_y:     i16,
	state:       u16,
	same_screen: bool,
}

Key_Press_Event      :: distinct Device_Event
Key_Release_Event    :: distinct Device_Event
Button_Press_Event   :: distinct Device_Event
Button_Release_Event :: distinct Device_Event
Motion_Notify_Event  :: distinct Device_Event

Crossing_Event :: struct {
	detail:            u8,
	time:              Timestamp,
	root:              Window,
	event:             Window,
	child:             Window,
	root_x:            i16,
	root_y:            i16,
	event_x:           i16,
	event_y:           i16,
	state:             u16,
	mode:              u8,
	same_screen_focus: u8, // bit 0 focus, bit 1 same-screen
}

Enter_Notify_Event :: distinct Crossing_Event
Leave_Notify_Event :: distinct Crossing_Event

Focus_Event :: struct {
	detail: u8,
	event:  Window,
	mode:   u8,
}

Focus_In_Event  :: distinct Focus_Event
Focus_Out_Event :: distinct Focus_Event

Expose_Event :: struct {
	window: Window,
	x, y:   u16,
	width:  u16,
	height: u16,
	count:  u16,
}

Create_Notify_Event :: struct {
	parent:            Window,
	window:            Window,
	x, y:              i16,
	width:             u16,
	height:            u16,
	border_width:      u16,
	override_redirect: bool,
}

Destroy_Notify_Event :: struct {
	event:  Window,
	window: Window,
}

Unmap_Notify_Event :: struct {
	event:          Window,
	window:         Window,
	from_configure: bool,
}

Map_Notify_Event :: struct {
	event:             Window,
	window:            Window,
	override_redirect: bool,
}

Map_Request_Event :: struct {
	parent: Window,
	window: Window,
}

Reparent_Notify_Event :: struct {
	event:             Window,
	window:            Window,
	parent:            Window,
	x, y:              i16,
	override_redirect: bool,
}

Configure_Notify_Event :: struct {
	event:             Window,
	window:            Window,
	above_sibling:     Window,
	x, y:              i16,
	width:             u16,
	height:            u16,
	border_width:      u16,
	override_redirect: bool,
}

Configure_Request_Event :: struct {
	stack_mode:   u8,
	parent:       Window,
	window:       Window,
	sibling:      Window,
	x, y:         i16,
	width:        u16,
	height:       u16,
	border_width: u16,
	value_mask:   u16, // CONFIG_* bits the client asked for
}

Property_Notify_Event :: struct {
	window: Window,
	atom:   Atom,
	time:   Timestamp,
	state:  u8, // PROPERTY_NEW_VALUE or PROPERTY_DELETE
}

Selection_Clear_Event :: struct {
	time:      Timestamp,
	owner:     Window,
	selection: Atom,
}

Selection_Request_Event :: struct {
	time:      Timestamp,
	owner:     Window,
	requestor: Window,
	selection: Atom,
	target:    Atom,
	property:  Atom,
}

Selection_Notify_Event :: struct {
	time:      Timestamp,
	requestor: Window,
	selection: Atom,
	target:    Atom,
	property:  Atom, // NONE if the conversion failed
}

Client_Message_Event :: struct {
	format: u8, // 8, 16 or 32
	window: Window,
	type:   Atom,
	data:   [20]u8, // see client_message_u32 / client_message_from_u32
}

XFixes_Selection_Notify_Event :: struct {
	subtype:             u8, // XFIXES_SET_SELECTION_OWNER, ...
	window:              Window,
	owner:               Window,
	selection:           Atom,
	time:                Timestamp,
	selection_timestamp: Timestamp,
}

// Any other event, including GenericEvent. `bytes` is only valid during the handler.
Raw_Event :: struct {
	bytes: []u8,
}

Event_Data :: union {
	Key_Press_Event,
	Key_Release_Event,
	Button_Press_Event,
	Button_Release_Event,
	Motion_Notify_Event,
	Enter_Notify_Event,
	Leave_Notify_Event,
	Focus_In_Event,
	Focus_Out_Event,
	Expose_Event,
	Create_Notify_Event,
	Destroy_Notify_Event,
	Unmap_Notify_Event,
	Map_Notify_Event,
	Map_Request_Event,
	Reparent_Notify_Event,
	Configure_Notify_Event,
	Configure_Request_Event,
	Property_Notify_Event,
	Selection_Clear_Event,
	Selection_Request_Event,
	Selection_Notify_Event,
	Client_Message_Event,
	XFixes_Selection_Notify_Event,
	Raw_Event,
}

Event :: struct {
	code:     u8,   // event code without SENT_EVENT_BIT
	sent:     bool, // came from SendEvent: do not trust it like a server event
	sequence: u64,  // set by connection_dispatch
	data:     Event_Data,
}

// Decode one event (at least 32 bytes). `xfixes_first_event` is the XFixes
// first event code, 0 if XFixes is not in use.
decode_event :: proc(b: []u8, xfixes_first_event: u8 = 0) -> Event {
	ev := Event{code = b[0] & 0x7f, sent = b[0] & SENT_EVENT_BIT != 0}
	switch ev.code {
	case KEY_PRESS:      ev.data = Key_Press_Event(decode_device(b))
	case KEY_RELEASE:    ev.data = Key_Release_Event(decode_device(b))
	case BUTTON_PRESS:   ev.data = Button_Press_Event(decode_device(b))
	case BUTTON_RELEASE: ev.data = Button_Release_Event(decode_device(b))
	case MOTION_NOTIFY:  ev.data = Motion_Notify_Event(decode_device(b))
	case ENTER_NOTIFY:   ev.data = Enter_Notify_Event(decode_crossing(b))
	case LEAVE_NOTIFY:   ev.data = Leave_Notify_Event(decode_crossing(b))
	case FOCUS_IN:       ev.data = Focus_In_Event{detail = b[1], event = get_u32(b, 4), mode = b[8]}
	case FOCUS_OUT:      ev.data = Focus_Out_Event{detail = b[1], event = get_u32(b, 4), mode = b[8]}
	case EXPOSE:
		ev.data = Expose_Event {
			window = get_u32(b, 4),
			x      = get_u16(b, 8),
			y      = get_u16(b, 10),
			width  = get_u16(b, 12),
			height = get_u16(b, 14),
			count  = get_u16(b, 16),
		}
	case CREATE_NOTIFY:
		ev.data = Create_Notify_Event {
			parent            = get_u32(b, 4),
			window            = get_u32(b, 8),
			x                 = get_i16(b, 12),
			y                 = get_i16(b, 14),
			width             = get_u16(b, 16),
			height            = get_u16(b, 18),
			border_width      = get_u16(b, 20),
			override_redirect = b[22] != 0,
		}
	case DESTROY_NOTIFY:
		ev.data = Destroy_Notify_Event{event = get_u32(b, 4), window = get_u32(b, 8)}
	case UNMAP_NOTIFY:
		ev.data = Unmap_Notify_Event{event = get_u32(b, 4), window = get_u32(b, 8), from_configure = b[12] != 0}
	case MAP_NOTIFY:
		ev.data = Map_Notify_Event{event = get_u32(b, 4), window = get_u32(b, 8), override_redirect = b[12] != 0}
	case MAP_REQUEST:
		ev.data = Map_Request_Event{parent = get_u32(b, 4), window = get_u32(b, 8)}
	case REPARENT_NOTIFY:
		ev.data = Reparent_Notify_Event {
			event             = get_u32(b, 4),
			window            = get_u32(b, 8),
			parent            = get_u32(b, 12),
			x                 = get_i16(b, 16),
			y                 = get_i16(b, 18),
			override_redirect = b[20] != 0,
		}
	case CONFIGURE_NOTIFY:
		ev.data = Configure_Notify_Event {
			event             = get_u32(b, 4),
			window            = get_u32(b, 8),
			above_sibling     = get_u32(b, 12),
			x                 = get_i16(b, 16),
			y                 = get_i16(b, 18),
			width             = get_u16(b, 20),
			height            = get_u16(b, 22),
			border_width      = get_u16(b, 24),
			override_redirect = b[26] != 0,
		}
	case CONFIGURE_REQUEST:
		ev.data = Configure_Request_Event {
			stack_mode   = b[1],
			parent       = get_u32(b, 4),
			window       = get_u32(b, 8),
			sibling      = get_u32(b, 12),
			x            = get_i16(b, 16),
			y            = get_i16(b, 18),
			width        = get_u16(b, 20),
			height       = get_u16(b, 22),
			border_width = get_u16(b, 24),
			value_mask   = get_u16(b, 26),
		}
	case PROPERTY_NOTIFY:
		ev.data = Property_Notify_Event{window = get_u32(b, 4), atom = get_u32(b, 8), time = get_u32(b, 12), state = b[16]}
	case SELECTION_CLEAR:
		ev.data = Selection_Clear_Event{time = get_u32(b, 4), owner = get_u32(b, 8), selection = get_u32(b, 12)}
	case SELECTION_REQUEST:
		ev.data = Selection_Request_Event {
			time      = get_u32(b, 4),
			owner     = get_u32(b, 8),
			requestor = get_u32(b, 12),
			selection = get_u32(b, 16),
			target    = get_u32(b, 20),
			property  = get_u32(b, 24),
		}
	case SELECTION_NOTIFY:
		ev.data = Selection_Notify_Event {
			time      = get_u32(b, 4),
			requestor = get_u32(b, 8),
			selection = get_u32(b, 12),
			target    = get_u32(b, 16),
			property  = get_u32(b, 20),
		}
	case CLIENT_MESSAGE:
		cm := Client_Message_Event{format = b[1], window = get_u32(b, 4), type = get_u32(b, 8)}
		copy(cm.data[:], b[12:32])
		ev.data = cm
	case:
		if xfixes_first_event != 0 && ev.code == xfixes_first_event {
			ev.data = XFixes_Selection_Notify_Event {
				subtype             = b[1],
				window              = get_u32(b, 4),
				owner               = get_u32(b, 8),
				selection           = get_u32(b, 12),
				time                = get_u32(b, 16),
				selection_timestamp = get_u32(b, 20),
			}
		} else {
			ev.data = Raw_Event{bytes = b}
		}
	}
	return ev
}

@(private)
decode_device :: proc(b: []u8) -> Device_Event {
	return Device_Event {
		detail      = b[1],
		time        = get_u32(b, 4),
		root        = get_u32(b, 8),
		event       = get_u32(b, 12),
		child       = get_u32(b, 16),
		root_x      = get_i16(b, 20),
		root_y      = get_i16(b, 22),
		event_x     = get_i16(b, 24),
		event_y     = get_i16(b, 26),
		state       = get_u16(b, 28),
		same_screen = b[30] != 0,
	}
}

@(private)
decode_crossing :: proc(b: []u8) -> Crossing_Event {
	return Crossing_Event {
		detail            = b[1],
		time              = get_u32(b, 4),
		root              = get_u32(b, 8),
		event             = get_u32(b, 12),
		child             = get_u32(b, 16),
		root_x            = get_i16(b, 20),
		root_y            = get_i16(b, 22),
		event_x           = get_i16(b, 24),
		event_y           = get_i16(b, 26),
		state             = get_u16(b, 28),
		mode              = b[30],
		same_screen_focus = b[31],
	}
}

// Encode an event as 32 wire bytes (sequence 0, sent bit clear: the server
// sets both for SendEvent). ok=false for Raw_Event, and for XFixes events
// when `xfixes_first_event` is 0.
encode_event :: proc(data: Event_Data, xfixes_first_event: u8 = 0) -> (b: [32]u8, ok: bool) {
	s := b[:]
	switch e in data {
	case Key_Press_Event:      encode_device(s, KEY_PRESS, Device_Event(e))
	case Key_Release_Event:    encode_device(s, KEY_RELEASE, Device_Event(e))
	case Button_Press_Event:   encode_device(s, BUTTON_PRESS, Device_Event(e))
	case Button_Release_Event: encode_device(s, BUTTON_RELEASE, Device_Event(e))
	case Motion_Notify_Event:  encode_device(s, MOTION_NOTIFY, Device_Event(e))
	case Enter_Notify_Event:   encode_crossing(s, ENTER_NOTIFY, Crossing_Event(e))
	case Leave_Notify_Event:   encode_crossing(s, LEAVE_NOTIFY, Crossing_Event(e))
	case Focus_In_Event:
		s[0], s[1], s[8] = FOCUS_IN, e.detail, e.mode
		set_u32(s, 4, e.event)
	case Focus_Out_Event:
		s[0], s[1], s[8] = FOCUS_OUT, e.detail, e.mode
		set_u32(s, 4, e.event)
	case Expose_Event:
		s[0] = EXPOSE
		set_u32(s, 4, e.window)
		set_u16(s, 8, e.x)
		set_u16(s, 10, e.y)
		set_u16(s, 12, e.width)
		set_u16(s, 14, e.height)
		set_u16(s, 16, e.count)
	case Create_Notify_Event:
		s[0] = CREATE_NOTIFY
		set_u32(s, 4, e.parent)
		set_u32(s, 8, e.window)
		set_u16(s, 12, u16(e.x))
		set_u16(s, 14, u16(e.y))
		set_u16(s, 16, e.width)
		set_u16(s, 18, e.height)
		set_u16(s, 20, e.border_width)
		s[22] = u8(e.override_redirect)
	case Destroy_Notify_Event:
		s[0] = DESTROY_NOTIFY
		set_u32(s, 4, e.event)
		set_u32(s, 8, e.window)
	case Unmap_Notify_Event:
		s[0] = UNMAP_NOTIFY
		set_u32(s, 4, e.event)
		set_u32(s, 8, e.window)
		s[12] = u8(e.from_configure)
	case Map_Notify_Event:
		s[0] = MAP_NOTIFY
		set_u32(s, 4, e.event)
		set_u32(s, 8, e.window)
		s[12] = u8(e.override_redirect)
	case Map_Request_Event:
		s[0] = MAP_REQUEST
		set_u32(s, 4, e.parent)
		set_u32(s, 8, e.window)
	case Reparent_Notify_Event:
		s[0] = REPARENT_NOTIFY
		set_u32(s, 4, e.event)
		set_u32(s, 8, e.window)
		set_u32(s, 12, e.parent)
		set_u16(s, 16, u16(e.x))
		set_u16(s, 18, u16(e.y))
		s[20] = u8(e.override_redirect)
	case Configure_Notify_Event:
		s[0] = CONFIGURE_NOTIFY
		set_u32(s, 4, e.event)
		set_u32(s, 8, e.window)
		set_u32(s, 12, e.above_sibling)
		set_u16(s, 16, u16(e.x))
		set_u16(s, 18, u16(e.y))
		set_u16(s, 20, e.width)
		set_u16(s, 22, e.height)
		set_u16(s, 24, e.border_width)
		s[26] = u8(e.override_redirect)
	case Configure_Request_Event:
		s[0], s[1] = CONFIGURE_REQUEST, e.stack_mode
		set_u32(s, 4, e.parent)
		set_u32(s, 8, e.window)
		set_u32(s, 12, e.sibling)
		set_u16(s, 16, u16(e.x))
		set_u16(s, 18, u16(e.y))
		set_u16(s, 20, e.width)
		set_u16(s, 22, e.height)
		set_u16(s, 24, e.border_width)
		set_u16(s, 26, e.value_mask)
	case Property_Notify_Event:
		s[0] = PROPERTY_NOTIFY
		set_u32(s, 4, e.window)
		set_u32(s, 8, e.atom)
		set_u32(s, 12, e.time)
		s[16] = e.state
	case Selection_Clear_Event:
		s[0] = SELECTION_CLEAR
		set_u32(s, 4, e.time)
		set_u32(s, 8, e.owner)
		set_u32(s, 12, e.selection)
	case Selection_Request_Event:
		s[0] = SELECTION_REQUEST
		set_u32(s, 4, e.time)
		set_u32(s, 8, e.owner)
		set_u32(s, 12, e.requestor)
		set_u32(s, 16, e.selection)
		set_u32(s, 20, e.target)
		set_u32(s, 24, e.property)
	case Selection_Notify_Event:
		s[0] = SELECTION_NOTIFY
		set_u32(s, 4, e.time)
		set_u32(s, 8, e.requestor)
		set_u32(s, 12, e.selection)
		set_u32(s, 16, e.target)
		set_u32(s, 20, e.property)
	case Client_Message_Event:
		s[0], s[1] = CLIENT_MESSAGE, e.format
		set_u32(s, 4, e.window)
		set_u32(s, 8, e.type)
		d := e.data
		copy(s[12:32], d[:])
	case XFixes_Selection_Notify_Event:
		if xfixes_first_event == 0 {
			return {}, false
		}
		s[0], s[1] = xfixes_first_event, e.subtype
		set_u32(s, 4, e.window)
		set_u32(s, 8, e.owner)
		set_u32(s, 12, e.selection)
		set_u32(s, 16, e.time)
		set_u32(s, 20, e.selection_timestamp)
	case Raw_Event:
		return {}, false
	case:
		return {}, false
	}
	return b, true
}

@(private)
encode_device :: proc(s: []u8, code: u8, e: Device_Event) {
	s[0], s[1] = code, e.detail
	set_u32(s, 4, e.time)
	set_u32(s, 8, e.root)
	set_u32(s, 12, e.event)
	set_u32(s, 16, e.child)
	set_u16(s, 20, u16(e.root_x))
	set_u16(s, 22, u16(e.root_y))
	set_u16(s, 24, u16(e.event_x))
	set_u16(s, 26, u16(e.event_y))
	set_u16(s, 28, e.state)
	s[30] = u8(e.same_screen)
}

@(private)
encode_crossing :: proc(s: []u8, code: u8, e: Crossing_Event) {
	s[0], s[1] = code, e.detail
	set_u32(s, 4, e.time)
	set_u32(s, 8, e.root)
	set_u32(s, 12, e.event)
	set_u32(s, 16, e.child)
	set_u16(s, 20, u16(e.root_x))
	set_u16(s, 22, u16(e.root_y))
	set_u16(s, 24, u16(e.event_x))
	set_u16(s, 26, u16(e.event_y))
	set_u16(s, 28, e.state)
	s[30] = e.mode
	s[31] = e.same_screen_focus
}

// The five 32-bit words of a format-32 ClientMessage.
client_message_u32 :: proc(e: Client_Message_Event) -> [5]u32 {
	d := e.data
	out: [5]u32
	for i in 0 ..< 5 {
		out[i] = get_u32(d[:], i * 4)
	}
	return out
}

// A format-32 ClientMessage, e.g. WM_PROTOCOLS / WM_DELETE_WINDOW.
client_message_from_u32 :: proc(window: Window, type: Atom, words: [5]u32) -> Client_Message_Event {
	e := Client_Message_Event{format = 32, window = window, type = type}
	for w, i in words {
		set_u32(e.data[:], i * 4, w)
	}
	return e
}
