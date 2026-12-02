// zxdg_output_manager_v1 (v3): the logical position and size of the output, which
// clients cannot derive from wl_output when the scale is not 1 (the mode is physical).
// Xwayland reads it to size its X screen and RandR outputs: it gets the logical size,
// the same as its scale-1 wl_output (10.2), so X apps stay at logical coordinates; in X
// native mode both are the physical size (xwm_scale.odin).
// From v3 the xdg_output.done event is deprecated: the events are followed by
// wl_output.done instead. See docs/PLAN.md, milestone 10, package 10.3.
package server

import wl "autode:wl"

// The xdg_output objects of all clients, so a scale change (10.5) can send them again.
xdg_outputs: [dynamic]^wl.Object

bind_xdg_output_manager :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &xdg_output_manager_requests
}

xdg_output_manager_requests := wl.Zxdg_Output_Manager_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_xdg_output = proc(obj: ^wl.Object, id: ^wl.Object, output: ^wl.Object) {
		id.handlers = &xdg_output_requests
		id.data = output
		id.on_destroy = proc(obj: ^wl.Object) {
			for o, i in xdg_outputs {
				if o == obj {
					unordered_remove(&xdg_outputs, i)
					break
				}
			}
		}
		append(&xdg_outputs, id)
		xdg_output_send(id)
	},
}

xdg_output_requests := wl.Zxdg_Output_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
}

// Logical size of the output as a client sees it. The same for every client,
// Xwayland included (its X screen is logical, X apps are magnified), except in X
// native mode: Xwayland sizes its X screen from this, so it gets the physical size.
xdg_output_logical_size :: proc(client: ^Client) -> (int, int) {
	if client != nil && client.is_xwayland {
		return x_screen_size()
	}
	return srv.width, srv.height
}

// Send the state of the output to one xdg_output, then the done event of its
// version: xdg_output.done up to v2, wl_output.done from v3 (wl_output v1 has no
// done event, so such a client gets none).
xdg_output_send :: proc(xo: ^wl.Object) {
	w, h := xdg_output_logical_size(client_of(xo))
	wl.zxdg_output_v1_send_logical_position(xo, 0, 0)
	wl.zxdg_output_v1_send_logical_size(xo, i32(w), i32(h))
	// The same name and description as wl_output (bind_output).
	wl.zxdg_output_v1_send_name(xo, "AUTODE-1")
	wl.zxdg_output_v1_send_description(xo, "Auto DE virtual output")
	output := (^wl.Object)(xo.data)
	if xo.version < 3 {
		wl.zxdg_output_v1_send_done(xo)
	} else if output != nil && output.version >= 2 {
		wl.wl_output_send_done(output)
	}
}

// A wl_output was destroyed: its xdg_outputs stay valid, but must not use it.
xdg_output_forget_output :: proc(output: ^wl.Object) {
	for xo in xdg_outputs {
		if xo.data == output {
			xo.data = nil
		}
	}
}
