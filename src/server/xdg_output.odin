// zxdg_output_manager_v1 (v3): the logical position and size of the output, which
// clients cannot derive from wl_output when the scale is not 1 (the mode is physical).
// Xwayland reads it to size its X screen and RandR outputs: it gets the logical size,
// the same as its scale-1 wl_output (10.2), so X apps stay at logical coordinates; in X
// native mode both are the physical size (xwm_scale.odin).
// From v3 the xdg_output.done event is deprecated: the events are followed by
// wl_output.done instead. See docs/PLAN.md, milestone 10, package 10.3.
package server

import "autode:render"
import wl "autode:wl"

bind_xdg_output_manager :: proc(client: ^Client, obj: ^wl.Object) {
	obj.handlers = &xdg_output_manager_requests
}

xdg_output_manager_requests := wl.Zxdg_Output_Manager_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
	get_xdg_output = proc(obj: ^wl.Object, id: ^wl.Object, output: ^wl.Object) {
		o := output_of(output)
		id.handlers = &xdg_output_requests
		if o == nil {
			return // a wl_output of a removed output: inert, no events
		}
		id.data = output
		id.on_destroy = proc(obj: ^wl.Object) {
			for o in srv.outputs {
				for xo, i in o.xdg_outputs {
					if xo == obj {
						unordered_remove(&o.xdg_outputs, i)
						return
					}
				}
			}
		}
		append(&o.xdg_outputs, id)
		xdg_output_send(o, id)
	},
}

xdg_output_requests := wl.Zxdg_Output_V1_Requests {
	destroy = proc(obj: ^wl.Object) {},
}

// Logical position and size of an output as a client sees it. The same for every
// client, Xwayland included (its X screen is logical, X apps are magnified), except in
// X native mode: Xwayland sizes its X screen from this, so it gets physical values.
xdg_output_logical_rect :: proc(o: ^Output, client: ^Client) -> render.Rect {
	r := o.rect
	if client != nil && client.is_xwayland {
		// Through the edges, like output_phys_rect, so the X outputs tile.
		x0, y0 := x_from_logical(r.x), x_from_logical(r.y)
		return {x0, y0, x_from_logical(r.x + r.w) - x0, x_from_logical(r.y + r.h) - y0}
	}
	return r
}

// Send the state of an output to one xdg_output, then the done event of its
// version: xdg_output.done up to v2, wl_output.done from v3 (wl_output v1 has no
// done event, so such a client gets none).
xdg_output_send :: proc(o: ^Output, xo: ^wl.Object) {
	r := xdg_output_logical_rect(o, client_of(xo))
	wl.zxdg_output_v1_send_logical_position(xo, i32(r.x), i32(r.y))
	wl.zxdg_output_v1_send_logical_size(xo, i32(r.w), i32(r.h))
	// The same name and description as wl_output (bind_output).
	wl.zxdg_output_v1_send_name(xo, o.name)
	wl.zxdg_output_v1_send_description(xo, "Auto DE virtual output")
	output := (^wl.Object)(xo.data)
	if xo.version < 3 {
		wl.zxdg_output_v1_send_done(xo)
	} else if output != nil && output.version >= 2 {
		wl.wl_output_send_done(output)
	}
}

// A wl_output was destroyed: its xdg_outputs stay valid, but must not use it.
xdg_output_forget_output :: proc(o: ^Output, output: ^wl.Object) {
	for xo in o.xdg_outputs {
		if xo.data == output {
			xo.data = nil
		}
	}
}
