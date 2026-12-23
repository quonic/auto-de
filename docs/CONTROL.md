# Control API reference

Every control method, with its parameters and its reply. For how to send requests, see
[Send commands](USAGE.md#send-commands) in the usage guide.

```text
-> {"id": 1, "method": "<method>", "params": {...}}
<- {"id": 1, "result": {...}}
<- {"id": 1, "error": {"message": "...", ...}}
```

Notation: `name?` is optional. `{x,y,width,height}` is a rectangle in screen pixels, with the
origin at the top left of the screen. Replies of `{"ok": true}` are written as *ok*.

All coordinates and sizes are **logical** pixels: `--size`, `get_state`, element bounds, `mouse_*`,
`region`, `move` and `resize` have the same values at every output scale (`--scale`). Only the
images are **physical**: at scale 2 a full screenshot of a 640x480 session is 1280x960, and
recordings have the physical size too. See [HiDPI](USAGE.md#hidpi-output-scale).

A session can have several outputs (`--output`, see [Multiple outputs](USAGE.md#multiple-outputs)).
They share one coordinate space: each output is a rectangle in it, the layout starts at (0, 0),
and the primary output is the first one, with the taskbar. Coordinates never depend on the
output a window is on. A screenshot or recording without `output`, `window_id` or `region`
covers the whole layout, at the highest scale of its outputs: with two 1920x1080 outputs at 2 it
is 7680x2160, so pass `output` to look at one. Outputs can be added, removed and changed while
the session runs (see [Output hotplug](#output-hotplug)).

- [Screen and state](#screen-and-state)
- [Mouse](#mouse)
- [Keyboard](#keyboard)
- [Windows](#windows)
- [Apps](#apps)
- [Waits](#waits)
- [Drag and drop](#drag-and-drop)
- [Desktop and session](#desktop-and-session)
- [Recording](#recording)
- [Element ids](#element-ids)
- [Key names](#key-names)
- [MCP tools](#mcp-tools)

## Screen and state

| Method | Parameters | Reply |
|--------|------------|-------|
| `screenshot` | `window_id?` (the window with its frame), `region?` `{x,y,width,height}`, `output?` (one output by name; not with `window_id` or `region`), `scale?` (0 to 1, default 1: a downscale of the physical image), `logical?` (default false: downscale to the logical size, `scale` = 1 / output scale; ignored when `scale` is given), `include_cursor?` (default false), `path?` (write the PNG on the server side) | `{width, height, x, y, scale, png_base64, path}`. `x`, `y` are logical; `scale` is image pixels per logical pixel (output scale × downscale), so screen x = `x` + image x / `scale`. With `ctl --out FILE`, the PNG goes to `FILE` |
| `get_state` | none | See below |

Without `window_id`, `region` or `output`, a screenshot covers every output: the bounding box of
the layout, black where no output is. A capture that covers outputs of different scales has the
highest scale among them (the reply's `scale`); the parts from outputs with a lower scale are
magnified nearest-neighbour, so their pixels stay unchanged, only enlarged. A capture of one
output has that output's scale. The same holds for recordings.

`get_state` returns:

```jsonc
{
  "display": "autode-0",
  "output": {"width": 1920, "height": 1080,           // the primary output, logical (--size)
             "scale": 1, "physical_width": 1920, "physical_height": 1080},
  "outputs": [{                      // every output; the first is the primary output
    "name": "AUTODE-1", "x": 0, "y": 0, "width": 1920, "height": 1080,   // logical
    "scale": 1, "physical_width": 1920, "physical_height": 1080, "primary": true
  }],
  "frame": 34,                       // frames rendered so far
  "clock": "12:00",
  "start_menu_open": false,
  "windows": [{
    "id": 2, "title": "Terminal", "app_id": "kitty", "pid": 4242,
    "backend": "wayland",            // "wayland" (xdg_toplevel) or "x11" (through Xwayland)
    "x": 88, "y": 88, "width": 648, "height": 427,   // outer frame, as seen on screen
    "content": {"x": 92, "y": 111, "width": 640, "height": 400},  // client area
    "decorations": "server",         // "server" (our title bar) or "client" (the app's own)
    "mapped": true, "focused": true, "minimized": false, "maximized": false,
    "fullscreen": false,
    "output": "AUTODE-1",            // the output with the largest part of the frame
    "z": 1                           // stacking order, 0 = bottom
  }],
  "elements": [{
    "id": "window.2.close", "kind": "close_button", "label": "Close",
    "x": 714, "y": 94, "width": 16, "height": 14, "window_id": 2, "enabled": true
  }],
  "pointer": {"x": 640, "y": 400, "window_id": 2, "buttons": 0},
  "keyboard": {"window_id": 2, "modifiers": [], "keys_down": ""},
  "drag": null,                      // the running drag-and-drop, see "Drag and drop"
  "last_drop": null,                 // how the last one ended, null before the first
  "view": null,                      // the nested view (see view), null when headless
  "xwayland": {"display": ":2", "state": "ready", "mode": "magnified"}   // display "", state "off", mode "" without --xwayland
}
```

A downscaled screenshot is nearest-neighbour at output scale 1 and an area average (integer
math, the same bytes every run) at a larger output scale. The output scale can be fractional
(`--scale 1.5`: `get_state.output.scale` is 1.5, a 640x480 session is 960x720 physical).

`xwayland.state` is `off`, `listening` (Xwayland starts on the first X client), `starting`,
`ready`, or `failed`. `xwayland.mode` is `magnified` (X apps see a logical scale-1 screen) or
`native` (`--xwayland-native`: X apps see the physical screen and `Xft.dpi` = 96 × scale).
Either way, X windows have logical geometry in `get_state`. See
[USAGE.md](USAGE.md#x11-apps-xwayland).

X11 windows are listed like Wayland windows. Their `title` is `_NET_WM_NAME` (else `WM_NAME`),
`app_id` is the class part of `WM_CLASS` (for example `XTerm`), and `pid` is `_NET_WM_PID`
(else the X server's record of the client). `decorations` is `client` when the app turns the
frame off with `_MOTIF_WM_HINTS`.

## Mouse

`mouse_move`, `mouse_click`, `mouse_down`, `mouse_up` and `scroll` accept a position as `x` and
`y`, or as `target`: an [element id](#element-ids) or `window.<id>`. Without a position, they
act where the pointer is. `button` is `left` (default), `right`, `middle`, `back`, `forward`,
or `1`, `2`, `3`.

| Method | Parameters | Reply |
|--------|------------|-------|
| `mouse_move` | `x`,`y` or `target` | `{x, y, window_id}`: the pointer position and the window under it (0 = desktop) |
| `mouse_click` | `x`,`y` or `target`?, `button?`, `count?` (1 to 3; 2 double-clicks) | `{x, y, window_id}` |
| `mouse_down`, `mouse_up` | `x`,`y` or `target`?, `button?` | `{x, y, window_id}` |
| `mouse_drag` | `x1`, `y1`, `x2`, `y2`, `button?`, `steps?` (default 10), `duration_ms?` (default 300), `drop_modifiers?` (modifier keys, for example `shift`: pressed at the end of the path, released after the button) | `{x, y, window_id}` after the release. The drag is paced, so apps can start a move, a selection or a [drag-and-drop](#drag-and-drop) |
| `scroll` | `x`,`y` or `target`?, `dx?`, `dy?` (whole wheel steps; `dy > 0` scrolls down, `dx > 0` right) | `{x, y, window_id}` |

## Keyboard

The keymap is US English. Key repeat is off.

| Method | Parameters | Reply |
|--------|------------|-------|
| `key` | `combo`: a [key name](#key-names) or keys joined with `+`, for example `ctrl+shift+t`, `alt+f4`, `enter` | *ok* |
| `key_down`, `key_up` | `key`: one key name | *ok* |
| `type_text` | `text` (Unicode; `\n` presses Enter, `\t` Tab), `delay_ms?` (pause after each character) | `{typed}`: the number of characters. Text with another control character is rejected before anything is typed |
| `release_all` | none | *ok*. Releases all held keys and buttons |

`type_text` types ASCII with the US keys (with Shift where needed). For any other character
it switches the keymap first: the US keymap plus up to 13 extra keys, each with one character
from the text as its only symbol (`é` -> keysym `0xe9`, `Ж` -> `0x1000416`). Then it presses
those keys. The new keymap goes to every client (`wl_keyboard.keymap`, Xwayland included)
before the first key that needs it. A text with more than 13 different non-ASCII characters
switches again where the next one does not fit. The US keys never change, so `key` and
`key_down` work as before. The keymap stays in place until a text needs other characters, so
repeating the same text does not switch again. The extra keys use evdev codes 89, 95, 112,
124, 141, 146, 160, 170, 175, 176, 211, 214 and 222 (keys without symbols in the US keymap).
An app that ignores keymap changes or reads raw key codes gets the wrong characters. For such
apps, put the text on the clipboard with `clipboard_set` and paste it with `key combo=ctrl+v`.

## Windows

All of these take `window_id`.

| Method | Parameters | Reply |
|--------|------------|-------|
| `focus` | | *ok*. Raises and focuses the window |
| `close` | | *ok*. Asks the app to close the window. The app may show a "save changes?" dialog first |
| `minimize` | | *ok* |
| `maximize` | | *ok* |
| `restore` | | *ok*. Ends fullscreen, un-maximizes and focuses. Use it on a minimized window to show it again |
| `move` | `x`, `y`, or `output` with `x?`, `y?` | The window, as in `get_state`. `x`, `y`: new top-left of the outer frame. With `output`, the window moves to that output: `x`, `y` are relative to the output's top-left corner, and without them the window keeps its position relative to its output, clamped to the new output's work area. A maximized or fullscreen window stays maximized or fullscreen on the new output |
| `resize` | `width`, `height` | *ok*. Asks for a new content size, kept within the window's minimum and maximum size. The app picks the final size, so check `get_state` after it redraws. X11 windows get the size at once |

## Apps

| Method | Parameters | Reply |
|--------|------------|-------|
| `launch` | `command` (argv array), `env?` `{KEY: VALUE}`, `cwd?`, `isolate_home?` (default: the `--isolate-home` option), `x11?` (run as an X11 app: `GDK_BACKEND=x11`, `QT_QPA_PLATFORM=xcb`, `SDL_VIDEODRIVER=x11`, no `WAYLAND_DISPLAY`; an error unless the session runs with `--xwayland`) | `{pid, home}`. `home` is the fresh `HOME` when isolated, else empty |
| `processes` | none | `[{pid, command, running, exit_code}]` for every launched app |
| `app_output` | `pid`, `stream?` (`stdout` or `stderr`; default both), `tail?` (last N bytes only) | `{stdout, stderr, running, exit_code}` |
| `kill` | `pid` | *ok*. Sends SIGTERM to the app's process group |

## Waits

Waits are answered when the condition is met. All of them take `timeout_ms?` (default 10000).
On timeout the reply is an error with `"timeout": true`.

| Method | Parameters | Reply |
|--------|------------|-------|
| `wait_for_window` | `title?`, `app_id?` (at least one), `match?` (`contains` (default), `exact` or `regex`) | The matching window, in the same form as in `get_state` |
| `wait_for_idle` | `quiet_ms?` (default 500), `strict?` | `{idle_ms, blinks_ignored}`. No app has visibly changed for `quiet_ms`. Identical repaints and blinking carets do not count, unless `strict` is true |
| `wait_for_change` | `window_id?`, `region?` or `output?` | `{changed, after_ms}`. The pixels differ from when the request arrived |
| `wait_for_stable` | `window_id?`, `region?` or `output?`, `quiet_ms?` (default 500) | `{stable_ms}`. The pixels have not changed for `quiet_ms` |

## Drag and drop

Apps drag and drop between each other (and inside one app) as on any desktop. Between Wayland apps:
`wl_data_device` version 3 with mime type and action negotiation (copy, move, ask), drag
icons and `wl_data_offer.finish`. Drive it with the mouse: `mouse_drag`, or `mouse_down`,
some `mouse_move` steps and `mouse_up`. A toolkit starts its drag only after the pointer has
moved a few pixels with the button down, and it decides whether to accept while the pointer
moves over the target, so give it steps and time. While a drag runs, the pointer belongs to it:
the source app gets a pointer leave, and the window under the pointer gets drag events, not
pointer events. Releasing the button drops if that window accepted a mime type and an action;
otherwise the drag is cancelled. The drag icon is drawn at the pointer, above everything, so
it is in screenshots.

Keys during a drag:

- **Shift** asks for `move` and **Ctrl** for `copy`. The action changes at once, also while the
  pointer stands still, if the source offers it and the target supports it; otherwise the
  target's preference stays. Both keys together change nothing. Use `key_down` / `key_up`
  between `mouse_down` and `mouse_up`, or `mouse_drag` with `drop_modifiers`.
- **Escape** (`key combo=esc`) cancels the drag: the target gets a leave, the source gets
  `cancelled`, and no app sees the key. Until the button is released, no app gets the pointer.

`get_state.drag` describes the running drag, `null` when there is none:

```jsonc
{"source": "wayland",                // "wayland" or "x11" (an app's drag), or "automation" (drop)
 "source_window_id": 2,              // 0 for automation
 "mimes": ["text/plain;charset=utf-8", "text/plain"],
 "actions": ["copy", "move"],        // what the source offers
 "target_window_id": 3,              // window under the pointer, 0 = none
 "accepted_mime": "text/plain",      // "" = the target has not accepted (yet)
 "action": "copy"}                   // negotiated action, "none" until both sides agree
```

`get_state.last_drop` tells how the last drag ended, `null` before the first:

```jsonc
{"source": "wayland", "source_window_id": 2, "target_window_id": 3,
 "mime": "text/plain", "action": "copy",
 "result": "finished"}               // "finished": the target took the data and said so,
                                     // "dropped": dropped, the target has not finished (yet),
                                     // "cancelled": nobody accepted it, Escape, or the source went away
```

| Method | Parameters | Reply |
|--------|------------|-------|
| `drop` | `x`,`y` or `target`; one of `text`, `files` (absolute paths) or `mime` + `data`; `action?` (`copy` (default), `move`, `ask`, or a comma list such as `copy,move`), `timeout_ms?` (default 3000) | `{dropped, finished, window_id, mime, action}` |

`drop` drags data from outside the desktop onto the window at the point, as a file manager or
another app would: it enters the window there, waits until the app accepts a mime type and an
action, drops, and waits until the app calls `finish`. `text` is offered as
`text/plain;charset=utf-8`, `text/plain`, `UTF8_STRING`, `STRING` and `TEXT`; `files` as
`text/uri-list` (`file://` URIs, percent-encoded); `mime` + `data` as that one type. The
pointer stays at the point afterwards. `dropped` is false when the app did not accept within
`timeout_ms`. `finished` is false when it took the drop but did not call `finish` within
`timeout_ms`: some apps never do when they handle a drop themselves (KWrite opens a dropped
file but does not finish), so check the app's state too. Errors: `no window at X,Y`, a window
whose client has no `wl_data_device`, an X11 window without `XdndAware` (on it or on its
`XdndProxy`), `a drag is already in progress`.

**X11 windows** (`--xwayland`) take part through XDND version 5: drags from Wayland apps and
`drop` reach them, and their drags reach Wayland windows. Differences:

- An X11 app keeps the pointer and the keyboard during its own drag. It reads Shift and Ctrl
  itself, and Escape goes to it (it then cancels the drag).
- A drag from one X11 window to another stays between the two apps: `get_state.drag` is `null`
  while the pointer is over an X11 window, and `last_drop` does not change.
- An X11 target does not say which type it accepted. `accepted_mime` is the text type, or the
  first type, until the target reads the data.
- For an X11 target the action is copy unless Shift asks for move (or the source only moves).

## Desktop and session

| Method | Parameters | Reply |
|--------|------------|-------|
| `start_menu` | `open?` (omit to toggle) | `{open}` |
| `set_clock` | `text`: `"HH:MM"` to freeze the clock, `""` for the real time | *ok* |
| `set_scale` | `scale`: the output scale, a number from 1 to 4 (rounded to 1/120, like `--scale`); `output?`: only this output (default: every output) | `{scale, physical_width, physical_height}` (of that output, or of the primary output). Changes the scale of the running session: apps get the new `wl_output` mode and scale, `preferred_buffer_scale` and `preferred_scale`, and redraw. Window positions and sizes and all coordinates stay the same (logical); screenshots get the new physical size. The current scale is a no-op. Error `cannot change scale while recording` while a recording runs, and `cannot change scale in X native mode` with `--xwayland-native` |
| `output_add` | `width`, `height` (logical, 320x240 to 8192x8192), `x?`, `y?` (together; default: right of the rightmost output, top-aligned with it), `scale?` (1 to 4; default: the primary output's scale) | The new output, as in `get_state.outputs`. Its `wl_output` global is announced to every client; Xwayland adds a RandR monitor. The name is the next free number (`AUTODE-3` after `AUTODE-2`, also when `AUTODE-2` was removed: names are not reused). See [Output hotplug](#output-hotplug) |
| `output_remove` | `output` | *ok*. Windows on the output move to the primary output, surfaces get `wl_surface.leave`, and clients get `wl_registry.global_remove`. Error `cannot remove the primary output` |
| `output_configure` | `output`, `width?`, `height?`, `x?`, `y?` | The output, as in `get_state.outputs`. A new size and/or position: clients get the `wl_output` geometry and mode and the `zxdg_output_v1` position again. Fullscreen and maximized windows on the output fill it again; other windows move with it and are clamped to it |
| `view` | `zoom?` (0.1 to 4), `input?`, `strip?`, `output?` | `{mode, output, input, strip, zoom, outputs: [{output, width, height, zoom}]}`. The nested view (`--nested`, `--interactive`): `mode` is `windows` (one host window per output) or `single` (`--nested=single`: one window that shows one output at a time; `output` is the shown output, `""` in `windows` mode). `output` shows that output in the single window and gives `every output has its own window` in `windows` mode. `zoom` sizes every host window to the output's logical size times `zoom`, plus the control strip (a tiling host may keep its own size). `input` turns forwarding of host mouse and keyboard input on or off (off releases the keys and buttons the host pressed). `strip` shows or hides the control strip. In the reply, `width`/`height` are each host window's size and `zoom` its image pixels per session pixel; the top-level `zoom` is the primary output's. Errors: `no nested view` in a headless session, `host cannot scale the view` (`zoom`, `strip`) when the host lacks `wp_viewporter` or `wl_subcompositor`. `get_state.view` has the same object (`null` when headless) |
| `clipboard_get` | `primary?` (`true`: the [primary selection](USAGE.md#clipboard-and-primary-selection) instead of the clipboard) | `{text, mime}`. Both are `null` when it is empty. With `--xwayland` it also reads the X `CLIPBOARD` or `PRIMARY` when an X app owns it |
| `clipboard_set` | `text`, `primary?` | *ok*. Paste it with `key combo=ctrl+v`, or with `primary=true` by a middle click. With `--xwayland`, X apps can paste it too |
| `ping` | none | `"pong"` |
| `quit` | none | *ok*. Then the session exits |

### Output hotplug

`output_add`, `output_remove` and `output_configure` change the layout of a running session.
Each change keeps the layout rules of `--output` (no overlaps, no negative positions, the
layout starts at x 0 and y 0) and is refused with the rule it breaks, for example
`AUTODE-3 overlaps AUTODE-1` or `the layout must start at x 0 and y 0`. All three are refused
while a recording runs (`cannot change outputs while recording`). With `--nested`,
`output_add` opens a host window for the new output and `output_remove` closes its window.

A window on a removed output moves to the primary output: at the same position relative to
the output's top-left corner, clamped to the primary's work area so the title bar stays
visible. A fullscreen window becomes fullscreen on the primary output, and a maximized window
is maximized there; their restore rectangles move along. A pointer that is left outside every
output moves to the nearest point of the nearest output.

## Recording

| Method | Parameters | Reply |
|--------|------------|-------|
| `record_start` | `path` (`.mp4`, `.webm`, `.mkv`, `.mov` through ffmpeg, or `.y4m` without it), `fps?` (default 30), `window_id?` (follow one window), `region?` or `output?`, `include_cursor?` (default true) | `{path, fps, x, y, width, height, scale}`. `x`, `y`: logical position. `width`, `height`: the frame size of the video, in physical pixels (even). `scale`: video pixels per logical pixel (the output scale) |
| `record_stop` | none | `{path, frames, dropped, duration_ms}`, once the file is complete |

Only one recording runs at a time. `set_scale` and the output hotplug methods are refused while
a recording runs, because the frame size of the video cannot change.

## Element ids

`get_state.elements` lists every desktop widget that is visible now. Ids are stable: scripts
and agents can depend on them.

| Id | Kind | What it is |
|----|------|-----------|
| `desktop` | `desktop` | The desktop background of the primary output (above the taskbar) |
| `desktop.<output>` | `desktop` | The desktop of another output, for example `desktop.AUTODE-2` (the whole output) |
| `taskbar` | `taskbar` | The taskbar, at the bottom of the primary output. It and its elements are gone while the topmost window of the primary output is fullscreen there |
| `taskbar.start` | `start_button` | The Start button |
| `taskbar.window.<id>` | `taskbar_button` | The taskbar button of window `<id>`. Click it to focus, minimize or restore |
| `taskbar.clock` | `clock` | The clock. Its `label` is the time shown |
| `startmenu` | `start_menu` | The open Start menu |
| `startmenu.item.<n>` | `menu_item` | Start menu entry `n`, from 0. Its `label` is the entry's name |
| `startmenu.empty` | `menu_item` | Shown instead of the items when no apps are configured |
| `window.<id>.frame` | `window_frame` | The window border |
| `window.<id>.titlebar` | `title_bar` | The title bar. Drag it to move the window |
| `window.<id>.minimize` | `minimize_button` | Title bar buttons |
| `window.<id>.maximize` | `maximize_button` | Its `label` is `Restore` when the window is maximized |
| `window.<id>.close` | `close_button` | |

`window.<id>.*` elements exist only for windows with server-side decorations
(`"decorations": "server"`). In addition to these ids, `target` accepts `window.<id>`: the
center of the window's content.

## Key names

Key names are case-insensitive. A single character (`a`, `7`, `/`) is also a key, and `#30` or
`code:30` is a raw evdev key code.

| Group | Names |
|-------|-------|
| Modifiers | `ctrl` `control` `lctrl` `rctrl`, `shift` `lshift` `rshift`, `alt` `lalt` `ralt` `altgr`, `super` `meta` `win` `cmd` `lsuper` `rsuper` |
| Editing | `enter` `return`, `esc` `escape`, `tab`, `space`, `backspace`, `insert` `ins`, `delete` `del` |
| Navigation | `up` `down` `left` `right`, `home` `end`, `pageup` `pgup`, `pagedown` `pgdn` |
| Function | `f1` to `f12`, `print` `printscreen`, `scrolllock`, `pause`, `menu`, `capslock`, `numlock` |
| Punctuation | `minus`, `equal` `plus`, `comma`, `period` `dot`, `slash`, `backslash`, `semicolon`, `apostrophe` `quote`, `grave` `backtick`, `leftbracket`, `rightbracket` |

## MCP tools

`autode mcp` turns each tool call into one control request. Tools return the reply as text.
`screenshot` returns the image itself.

| MCP tool | Control method | Notes |
|----------|----------------|-------|
| `screenshot` | `screenshot` | Without `scale`, sends `logical: true`: the image has the logical size (at output scale 1 nothing changes). `scale: 1` gives the full physical image |
| `get_state` | `get_state` | |
| `click` | `mouse_click` | |
| `mouse_move` | `mouse_move` | |
| `mouse_button` | `mouse_down` / `mouse_up` | `action`: `down` or `up` |
| `drag` | `mouse_drag` | |
| `scroll` | `scroll` | |
| `type_text` | `type_text` | |
| `press_key` | `key` | |
| `launch_app` | `launch` | `command` can also be one string; `x11: true` runs an X11 app |
| `app_output` | `app_output` | |
| `list_processes` | `processes` | |
| `kill_app` | `kill` | |
| `window_action` | `focus` / `close` / `minimize` / `maximize` / `restore` | `action` picks the method |
| `move_window` | `move` | |
| `resize_window` | `resize` | |
| `wait_for_window` | `wait_for_window` | |
| `wait_for_idle` | `wait_for_idle` | |
| `wait_for_change` | `wait_for_change` | |
| `wait_for_stable` | `wait_for_stable` | |
| `clipboard_get` | `clipboard_get` | |
| `clipboard_set` | `clipboard_set` | |
| `drop` | `drop` | |
| `start_menu` | `start_menu` | |
| `set_scale` | `set_scale` | |
| `view` | `view` | |
| `add_output` | `output_add` | |
| `remove_output` | `output_remove` | |
| `configure_output` | `output_configure` | |

Only the control socket has `key_down`, `key_up`, `release_all`, `set_clock`, `record_start`,
`record_stop`, `ping` and `quit`.
