// wp_fractional_scale_manager_v1 (staging, v1): tells a client the exact output
// scale in 120ths, so it can render into a buffer of the physical size and set a
// wp_viewport destination of its logical size. Such a buffer is copied 1:1 (see
// draw_surface). The objects are found through Surface.fractional, so a scale
// change (set_scale, a move to an output of another scale) can resend the scale
// (surface_rescale).
package server

import wl "autode:wl"

bind_fractional_scale_manager :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &fractional_manager_requests
}

fractional_manager_requests := wl.Wp_Fractional_Scale_Manager_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_fractional_scale = proc(obj: ^wl.Object, id: ^wl.Object, surface: ^wl.Object) {
		s := surface_from(surface)
		if s.fractional != nil {
			wl.post_error(obj, u32(wl.Wp_Fractional_Scale_Manager_V1_Error.fractional_scale_exists),
				"surface already has a fractional scale object")
			return
		}
		s.fractional = id
		id.data = s
		id.handlers = &fractional_scale_requests
		id.on_destroy = proc(obj: ^wl.Object) {
			if s := (^Surface)(obj.data); s != nil {
				s.fractional = nil
			}
		}
		fractional_scale_send(s)
	},
}

fractional_scale_requests := wl.Wp_Fractional_Scale_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
}

// The scale (120ths) a surface should render at: that of its main output. Xwayland gets
// 120: X apps see a scale-1 output and are magnified (see client_buffer_scale).
preferred_scale120 :: proc(s: ^Surface) -> int {
	if s.client != nil && s.client.is_xwayland {
		return 120
	}
	return surface_scale120(s)
}

// Send the preferred scale to a surface's wp_fractional_scale_v1, if it has one.
fractional_scale_send :: proc(s: ^Surface) {
	if s != nil && s.fractional != nil {
		s.told_fractional = preferred_scale120(s)
		wl.wp_fractional_scale_v1_send_preferred_scale(s.fractional, u32(s.told_fractional))
	}
}
