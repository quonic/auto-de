# Usage guide

This guide shows how to run Auto DE sessions and drive apps from scripts and AI agents. For
every method and its parameters, see the [control API reference](CONTROL.md).

- [Start a session](#start-a-session)
- [Send commands](#send-commands)
- [The test loop](#the-test-loop)
- [Target things on screen](#target-things-on-screen)
- [Wait instead of sleeping](#wait-instead-of-sleeping)
- [Launch apps](#launch-apps)
- [Configuration file](#configuration-file)
- [Multiple outputs](#multiple-outputs)
- [Record video](#record-video)
- [Watch or take over a session](#watch-or-take-over-a-session)
- [Use from an AI agent (MCP)](#use-from-an-ai-agent-mcp)
- [Example: a golden-screenshot test](#example-a-golden-screenshot-test)

## Start a session

```sh
autode run --clock 12:00 --quiet &                 # 1920x1080 unless --size says otherwise
# AUTODE_READY display=autode-0 control=/run/user/1000/autode-0.ctl
```

`autode run` prints one `AUTODE_READY` line on stdout when the compositor and the control
socket are ready. Wait for that line before you send commands. Apps connect to the Wayland
display `autode-N`, and scripts connect to the control socket
`$XDG_RUNTIME_DIR/autode-N.ctl`.

| Option | Meaning |
|--------|---------|
| `--size WxH` | Screen size. Default `1920x1080` (most apps fit), from 320x240 to 8192x8192. An app larger than the screen is not shrunk |
| `--output WxH[@N][+X+Y]` | An output (monitor); repeat it for more. Not with `--size`. See [Multiple outputs](#multiple-outputs) |
| `--scale N` | Output scale from 1 to 4, also fractional such as 1.25 or 1.5 (default 1). See [HiDPI](#hidpi-output-scale) |
| `--clock HH:MM` | Freeze the taskbar clock, for deterministic screenshots |
| `--config FILE` | INI file with the Start menu entries and session settings (see [below](#configuration-file)) |
| `--isolate-home` | Launch every app with a fresh, empty `HOME` |
| `--nested` | Also show the session on your desktop, one window per output (input off). `--nested=single`: one window for all outputs |
| `--interactive` | Like `--nested`, with your mouse and keyboard forwarded into the session (input on). `--interactive=single`: one window |
| `--xwayland` | Run X11 apps through Xwayland (see [X11 apps](#x11-apps-xwayland)) |
| `--xwayland-native` | `--xwayland` in X native mode: at a scale above 1, X apps render at the physical size (see [HiDPI](#x11-apps-at-a-scale-above-1)) |
| `--quiet` | Do not echo the output of launched apps to the terminal |
| `--debug` | Log all Wayland protocol traffic on stderr |
| `-- command args...` | Launch this app when the session starts |

Stop a session with `autode ctl quit`.

> [!TIP]
> To run several sessions side by side, or to keep tests away from a session you started by
> hand, give each one its own `XDG_RUNTIME_DIR`. Keep that path short: a Unix socket path must
> be shorter than 108 bytes. If it is too long, `autode run` prints `socket path too long` and
> exits without `AUTODE_READY`.
>
> ```sh
> export XDG_RUNTIME_DIR=$(mktemp -d /tmp/ade.XXXX)
> ```

## Send commands

`autode ctl` sends one request to the control socket and prints the JSON reply:

```sh
autode ctl <method> key=value ...          # simple parameters
autode ctl <method> '{"json": "object"}'   # any parameters
```

- In `key=value` form, a value that parses as JSON (`3`, `true`, `[...]`, `{...}`) is used as
  is. Anything else is sent as a string, so `title=Untitled` needs no JSON quotes.
- `--out FILE` writes a screenshot to `FILE` as a PNG, instead of printing base64.
- `--socket PATH` picks the session. Without it, `ctl` uses `$AUTODE_CTL`, or the
  lowest-numbered `$XDG_RUNTIME_DIR/autode-N.ctl` that accepts a connection.
- `ctl` prints only the `result` of the reply. If the reply is an error, it prints the error to
  stderr and exits with status 1, so `set -e` scripts stop at the first failed step.

### The socket protocol

The control socket is a Unix stream socket that speaks newline-delimited JSON. You can talk to
it from any language, without `autode ctl`:

```text
-> {"id": 1, "method": "mouse_click", "params": {"target": "taskbar.start"}}
<- {"id": 1, "result": {"x": 30, "y": 786, "window_id": 0}}
-> {"id": 2, "method": "wait_for_window", "params": {"title": "Nope", "timeout_ms": 500}}
<- {"id": 2, "error": {"message": "wait_for_window timed out", "timeout": true}}
```

One connection can send many requests. Slow requests (waits, `record_stop`, `clipboard_get`)
are answered when they finish, and other requests on other connections keep working meanwhile.

## The test loop

Every automated step follows the same pattern:

1. **Launch** an app: `autode ctl launch '{"command":["kwrite"]}'` returns `{"pid": N}`.
2. **Wait for its window**: `autode ctl wait_for_window app_id=kwrite` returns the window,
   including its `id`.
3. **Let it settle**: `autode ctl wait_for_idle quiet_ms=300`.
4. **Look**: `autode ctl --out shot.png screenshot`, or `autode ctl get_state` for exact
   geometry and ids.
5. **Act**: `mouse_click`, `type_text`, `key`, `scroll`, `mouse_drag`, `drop`.
6. **Wait again**, then check the result with a screenshot or `get_state`.

Apps redraw asynchronously. Always wait after a launch, a click or typing, before you look.

## Target things on screen

Coordinates are full-screen pixels, with the origin at the top left. Two ways avoid hard-coded
coordinates:

- **Element ids.** Every desktop widget has a stable id in `get_state.elements`. Pass it as
  `target` to `mouse_move`, `mouse_click`, `mouse_down`, `mouse_up` or `scroll`:

  ```sh
  autode ctl mouse_click target=taskbar.start
  autode ctl mouse_click target=startmenu.item.0
  autode ctl mouse_click target=window.3.close
  ```

  ![Every element on the desktop, outlined and labeled with its id](images/elements.png)

  The full list of ids is in the [reference](CONTROL.md#element-ids).

- **`window.<id>`** targets the center of a window's content, or its first visible point if
  something covers the center.

To click inside an app, add an offset to the window's `content` rectangle from `get_state`.
Take a screenshot of the window (`screenshot window_id=3`) to find the offset.

Apps that draw their own title bar (GTK header bars, Firefox) show `"decorations": "client"`
in `get_state` and have no `window.<id>.*` elements. Use `minimize`, `maximize`, `close`,
`move` and `resize` with their `window_id`, or drag the app's own header bar with `mouse_drag`.

**Scaled and cropped screenshots.** `screenshot` accepts `scale` (for example `0.5`),
`window_id` or `region`. Its reply gives the `x`, `y` and `scale` of the image (`scale` is
image pixels per screen pixel, so it includes the [output scale](#hidpi-output-scale)), and a
point in the image maps back to the screen like this:

```text
screen_x = x + image_x / scale
screen_y = y + image_y / scale
```

## Wait instead of sleeping

| Wait | Returns when | Use it |
|------|--------------|--------|
| `wait_for_window {title?, app_id?, match?}` | A mapped window matches (`contains`, `exact` or `regex`) | After `launch`, or after an action that opens a dialog |
| `wait_for_idle {quiet_ms?}` | No app has visibly changed for `quiet_ms` | After typing or clicking. Ignores identical repaints and blinking carets |
| `wait_for_change {window_id? \| region?}` | Pixels differ from when you called it | When you expect a specific area to update |
| `wait_for_stable {window_id? \| region?, quiet_ms?}` | Pixels have not changed for `quiet_ms` | Before a golden screenshot of one area |

All waits take `timeout_ms` (default 10000). On timeout they reply with an error that contains
`"timeout": true`. `wait_for_idle strict=true` counts every redraw, and `wait_for_stable` sees
carets, so give it a region without one. See
[known limitations](COMPATIBILITY.md#known-limitations).

## Launch apps

```sh
autode ctl launch '{"command":["firefox","--new-instance","about:blank"],"isolate_home":true}'
autode ctl launch '{"command":["./myapp"],"cwd":"/src/myapp","env":{"MYAPP_DEBUG":"1"}}'
```

- `command` is an argv array. (The MCP tool `launch_app` also accepts a string.)
- Apps get `WAYLAND_DISPLAY` and the toolkit variables that make them use Wayland
  (`GDK_BACKEND`, `QT_QPA_PLATFORM`, `SDL_VIDEODRIVER`, `MOZ_ENABLE_WAYLAND`, ...). `DISPLAY`
  and `XAUTHORITY` are removed, unless the session runs with `--xwayland`: then `DISPLAY`
  points to its X display.
- `GSK_RENDERER=gl` is set too, because GTK 4's default Vulkan renderer needs an extra copy of
  each frame here (see [known limitations](COMPATIBILITY.md#known-limitations)). A value from the
  environment of `autode run` is ignored; `env` overrides it.
- `x11: true` runs the app as an X11 client (needs `--xwayland`), see
  [X11 apps](#x11-apps-xwayland).
- `isolate_home: true` (or `autode run --isolate-home`) gives the app a fresh, empty `HOME`, so
  your own settings, profiles and recent files never leak into a test. The reply contains the
  `home` directory it used.
- `processes` lists launched apps. `app_output {pid}` returns their captured stdout and stderr.
  `kill {pid}` sends SIGTERM to the app's process group.

## Configuration file

```ini
[session]
clock = 12:00              ; freeze the clock for deterministic screenshots
xwayland = on              ; like --xwayland
xwayland_scale = native    ; like --xwayland-native ("magnified" is the default)
scale = 2                  ; like --scale

[output.1]                 ; outputs, like --output (in the order of N)
size = 1920x1080
[output.2]
size = 1280x1024
position = 1920,0          ; optional: right of the previous output, top-aligned
scale = 1                  ; optional: the session scale

[app.1-terminal]           ; Start menu entries, sorted by section name
name = Terminal
exec = alacritty --option value

[app.2-editor]
name = Text Editor
exec = kwrite
```

Pass it with `autode run --config autode.ini`. `exec` is split on whitespace and honors
`'...'` and `"..."` quoting. Without a config, the Start menu lists common apps found in
`PATH`. `--size` or `--output` on the command line replace the `[output.N]` sections.

## Multiple outputs

A session can have several outputs (monitors), to test how apps place windows, menus and
fullscreen views on more than one screen:

```sh
autode run --output 1920x1080 --output 1280x1024 --clock 12:00 &
# AUTODE_READY display=autode-0 control=... outputs=2
autode run --output 1280x1024+0+0 --output 1920x1080+1280+0 &   # explicit positions
```

- The outputs are named `AUTODE-1`, `AUTODE-2`, ... in the order given. The first is the
  primary output: it has the taskbar and the Start menu. The others show only the desktop.
- An output without `+X+Y` goes to the right of the previous one, top-aligned. Outputs must not
  overlap, positions are never negative, and the layout starts at x 0 and y 0. Gaps are allowed.
- All outputs share one coordinate space, so `get_state`, `mouse_*`, `move` and `region` work
  as with one output. `get_state.outputs` lists the outputs, and each window has the `output`
  that holds the largest part of its frame.
- Each output can have its own scale: `--output 1920x1080 --output 1280x720@2` (`@N`, or
  `scale =` in `[output.N]`; without it, `--scale`). See [Mixed scales](#mixed-scales) below.
- Each output is a `wl_output` (and `zxdg_output_v1`) for the apps. Surfaces get
  `wl_surface.enter` and `leave` as they move over outputs. X11 apps see one RandR monitor per
  output on an X screen that covers the whole layout.

What the window manager does with several outputs:

- A new window opens on the output that has the pointer, in that output's own cascade. The
  pointer starts at the center of the primary output. A dialog opens on its parent's output.
- Maximize fills the window's output (above the taskbar on the primary output).
- Fullscreen (`xdg_toplevel.set_fullscreen`, `_NET_WM_STATE_FULLSCREEN`) covers the output the
  app asks for, or the window's output. While the topmost window of the primary output is
  fullscreen, the taskbar is hidden. `restore` ends fullscreen.
- Menus and other popups stay on the output of their window when the app allows it (the flip
  and slide adjustments of `xdg_positioner`): near the edge they flip or slide instead of
  crossing to the next output. A popup without these adjustments can cross the edge (seen with
  Chromium's `<select>` lists).
- The pointer cannot get lost in a gap: a point outside every output moves to the nearest
  point of the nearest output.

```sh
autode ctl mouse_move x=2200 y=300                    # put the pointer on AUTODE-2 ...
autode ctl launch command=kwrite                      # ... and kwrite opens there
autode ctl move window_id=2 output=AUTODE-1           # move it back
autode ctl --out out2.png screenshot output=AUTODE-2  # one output (default: all of them)
```

A screenshot or recording without `window_id`, `region` or `output` covers the whole layout,
black where no output is. `wait_for_change` and `wait_for_stable` take `output` too.
With `--nested`, each output has its own window on your desktop (see
[Watch or take over a session](#watch-or-take-over-a-session)).

<a id="mixed-scales"></a>**Mixed scales.** With outputs of different scales, as with a laptop
panel next to an external monitor, a window renders at the scale of its main output (the one
with the largest part of its frame). When it moves to an output of another scale, the app gets
the new `preferred_buffer_scale` (when `ceil(scale)` changes) and
`wp_fractional_scale_v1.preferred_scale`, and should draw again. A window across two outputs is
drawn by each output at its own scale from the same buffer: sharp on its main output, magnified
or reduced on the other.

```sh
autode run --output 1280x720 --output 1280x720@2 --clock 12:00 &
autode ctl move window_id=2 output=AUTODE-2               # the app now renders at 2
autode ctl set_scale scale=1.5 output=AUTODE-2            # one output's scale
autode ctl --out all.png screenshot                       # at 2: AUTODE-1 magnified 2x
```

A capture over several scales has the highest one; the parts from the other outputs are
magnified nearest-neighbour (the same bytes in every run). `screenshot output=AUTODE-1` has that
output's scale. X11 apps in the default (magnified) mode work at mixed scales; X native mode
(`--xwayland-native`) needs one scale on every output and refuses to start otherwise
(`X native mode needs one scale on all outputs`).

**Plugging outputs in and out.** To test how an app handles a monitor that appears, goes away
or changes size while it runs:

```sh
autode ctl output_add width=1280 height=1024           # AUTODE-2, right of AUTODE-1
autode ctl output_configure output=AUTODE-2 x=0 y=1080 # move it below the primary
autode ctl output_configure output=AUTODE-2 width=1920 height=1080
autode ctl output_remove output=AUTODE-2               # its windows move to AUTODE-1
```

- Running apps get the new `wl_output` global (`wl_registry.global`) and, on removal,
  `wl_surface.leave` and `wl_registry.global_remove`. X11 apps see the RandR monitors and the
  X screen change.
- A window on a removed output moves to the primary output, at the same place relative to the
  output's corner (kept inside). Fullscreen and maximized windows stay fullscreen or maximized
  there. When an output changes, its fullscreen and maximized windows fill it again and its
  other windows move with it.
- Names are not reused: after `AUTODE-2` is removed, the next output is `AUTODE-3`. The primary
  output cannot be removed.
- Every change must keep the layout rules above. The changes are refused while a recording
  runs. With `--nested`, an added output gets its own window and a removed one's window closes.

**Testing an app on several outputs.** These are the checks behind the
[compatibility table](COMPATIBILITY.md#multiple-outputs). Give the second output another scale
to cover HiDPI in the same run:

```sh
autode run --output 1280x720 --output 1280x720@1.5 --clock 12:00 --isolate-home &
autode ctl mouse_move x=1920 y=360                    # 1. the pointer on AUTODE-2:
autode ctl launch command=myapp                       #    the window opens there
autode ctl get_state | jq -c '.windows[] | {id, output}'
autode ctl move window_id=1 x=900 y=100               # 2. across the edge: open a menu
                                                      #    near x 1280 and screenshot it
autode ctl move window_id=1 output=AUTODE-1 x=40 y=40 # 3. drag the title bar to AUTODE-2
autode ctl mouse_drag x1=300 y1=55 x2=1580 y2=75 steps=30 duration_ms=900
autode ctl --out o2.png screenshot output=AUTODE-2    #    redrawn at 1.5: sharp text
autode ctl key combo=f11                              # 4. fullscreen covers AUTODE-2 only
autode ctl key combo=f11
autode ctl output_remove output=AUTODE-2              # 5. the window moves to AUTODE-1
autode ctl output_add width=1280 height=720 scale=1.5 #    and a new AUTODE-3 comes back
```

A whole-desktop screenshot of this layout is 3840x1080 (both outputs at 1.5). Pass `output` to
look at one output, or a `region` around the edge between them.

## HiDPI (output scale)

```sh
autode run --size 960x540 --scale 2 --clock 12:00 &
# AUTODE_READY display=autode-0 control=/run/user/1000/autode-0.ctl scale=2
```

At `--scale 2` apps render as on a real HiDPI screen: `wl_output` reports scale 2 and the
physical mode (1920x1080 here), every surface gets `wl_surface.enter` and
`preferred_buffer_scale 2`, and an app that renders at buffer scale 2 is copied 1:1 (sharp).
An app that ignores the scale is magnified (pixel-doubled), and so is the desktop itself.

- **Coordinates stay logical.** `--size`, `get_state` (windows, elements, pointer), `mouse_*`,
  `region`, `move` and `resize` have the values they have at scale 1, so scripts written at
  scale 1 keep working. `get_state.output` adds `scale`, `physical_width` and
  `physical_height`. `xdg_output` gives apps the logical size (960x540) and position (0, 0).
- **Images are physical.** A full screenshot here is 1920x1080, with reply `scale` 2. Use
  `screen_x = x + image_x / scale` as always. `scale=0.5` (or `logical=true`) reduces it to
  the logical size with an area average. The MCP `screenshot` tool returns the logical size by
  default. Recordings have the physical size; `record_start` replies with `scale`.
- **X11 apps** see a scale-1 screen of the logical size and are magnified, unless the session
  runs in X native mode (see [below](#x11-apps-at-a-scale-above-1)).
- Launched apps do not inherit the host's `GDK_SCALE`, `GDK_DPI_SCALE`, `QT_SCALE_FACTOR`,
  `QT_SCREEN_SCALE_FACTORS`, `QT_AUTO_SCREEN_SCALE_FACTOR` or `ELM_SCALE`. Set them with
  `launch {env}` to test them.
- `--nested` shows each output at its logical size (at 100%), from a physical buffer that your
  desktop scales into the window.

**Fractional scales** (`--scale 1.25`, `1.5`, `1.75`; any value is rounded to the nearest
1/120, and `get_state.output.scale` gives the value in use). At 1.5, a 640x480 session is
960x720 physical. Apps get:

- `wp_fractional_scale_v1.preferred_scale` 180 (in 120ths). An app that supports it (for
  example recent GTK4 and Qt6) renders a buffer of the physical size (logical size × scale,
  rounded half up) and sets a `wp_viewport` destination of its logical size; that buffer is
  copied 1:1 (sharp). A buffer of any other size is resampled.
- `wl_output.scale` and `preferred_buffer_scale` 2 (`ceil(scale)`). An app that supports only
  integer scales (GTK3, older Qt) renders at 2 and is reduced with an area average (a little
  soft, as on other compositors). An app that ignores the scale is magnified.
- The desktop is the scale-1 desktop magnified: lines and glyph strokes are 1 or 2 physical
  pixels wide, the same in every run.
- `--nested` needs `wp_viewporter` on the host (the host window gets the logical size through
  a viewport); without it the session fails with
  `nested fractional scale needs wp_viewporter on the host`.

**Changing the scale while apps run.** `set_scale` changes the output scale of a running
session, so a test can check how an app handles a scale change (for example a window moved to
a screen with another scale):

```sh
autode ctl set_scale scale=1.5
# {"scale":1.5,"physical_width":960,"physical_height":720}
autode ctl wait_for_idle
```

Apps get the new `wl_output` mode and scale, `xdg_output`, `preferred_buffer_scale` (when
`ceil(scale)` changes) and `wp_fractional_scale_v1.preferred_scale`, and should redraw at the
new scale. Windows keep their logical positions and sizes, so element ids and coordinates do
not change; screenshots get the new physical size. A `wait_for_change` that is running fires,
because every pixel changes. A `--nested` window keeps its logical size. `set_scale` is refused
while a recording runs (`cannot change scale while recording`) and in X native mode
(`cannot change scale in X native mode`, see below).

**Testing an app at HiDPI.**

1. Start the session at the scale to test, with the logical `--size` of your scale-1 tests:
   `autode run --size 960x540 --scale 1.5`. Coordinates and element ids stay the same, so the
   scale-1 script runs unchanged.
2. Check that the app takes the scale: launch it once with `"env": {"WAYLAND_DEBUG": "1"}`
   and read `app_output pid=N stream=stderr`. Look for `preferred_scale` (fractional),
   `set_buffer_scale` (integer), the buffer size (`create_buffer`, `create_immed`) and
   `wp_viewport.set_destination`. A buffer of the physical size (logical size × scale, rounded
   half up) is copied 1:1 and is sharp. `WAYLAND_DEBUG` makes the app slow; leave it out for
   the real test.
3. Look at the full physical screenshot (`autode ctl --out shot.png screenshot window_id=N`):
   blurry, pixelated or wrongly sized text shows there. A logical (downscaled) screenshot, the
   MCP default, hides it.
4. Click known elements by their logical position and check the effect (a selected row, an
   opened menu at the right place). Wrong click positions are a typical HiDPI bug.
5. Optionally `set_scale` to another value, `wait_for_idle`, and check that the app drew again
   at the new scale.

Screenshots at any scale are byte-identical between runs, so golden-image tests work as at
scale 1. [COMPATIBILITY.md](COMPATIBILITY.md#hidpi) lists what real apps do at 2 and 1.5.

### X11 apps at a scale above 1

X11 has no output scale. autode has two modes for X apps, chosen when the session starts
(`get_state.xwayland.mode`):

- **Magnified** (the default). Xwayland sees a scale-1 screen of the logical size. X apps
  render as at scale 1 and are magnified (pixelated at 2, uneven at 1.5). The X root, RandR
  and X event coordinates are logical, the same values as in the control API.
- **Native** (`--xwayland-native` or `[session] xwayland_scale = native`; it turns on
  Xwayland too). Xwayland sees a scale-1 screen of the *physical* size (1920x1080 for
  `--size 960x540 --scale 2`), and autode sets `Xft.dpi` to 96 × scale (192 here) in the
  root window's `RESOURCE_MANAGER`. Apps that read `Xft.dpi` (Qt, GTK fonts, Xft fonts in
  xterm) render large and sharp: X buffers are copied 1:1. Apps that ignore it render small.
  X coordinates (root, RandR, events, `WM_NORMAL_HINTS`, `_NET_FRAME_EXTENTS`) are physical;
  the control API stays logical: a window of 640x480 X pixels at scale 2 is 320x240 in
  `get_state`. At a fractional scale an X size that no logical size maps to is changed to the
  next one that does (481 X pixels at 1.5 become 482, logical 321). At scale 1 native mode
  changes nothing.

GTK 3 on X11 takes only its font size from `Xft.dpi`; launch it with
`"env": {"GDK_SCALE": "2", "GDK_DPI_SCALE": "0.5"}` at scale 2 for full-size widgets.

## X11 apps (Xwayland)

```sh
autode run --xwayland --clock 12:00 &
# AUTODE_READY display=autode-0 control=/run/user/1000/autode-0.ctl xdisplay=:2
autode ctl launch '{"command":["xterm"],"x11":true}'
autode ctl wait_for_window app_id=XTerm
```

- autode reserves a free X display `:N` (lock file `/tmp/.XN-lock`, socket
  `/tmp/.X11-unix/XN`) and adds `xdisplay=:N` to the ready line.
- Xwayland starts on the first X connection, so sessions that run no X11 app pay nothing. It
  runs rootless with wl_shm buffers (`-shm`, no GPU), and autode is its window manager.
- Launched apps get `DISPLAY=:N`. Toolkits that support Wayland still pick Wayland, because
  the Wayland variables are set too. `launch` with `x11: true` runs an app as an X11 client: it
  sets `GDK_BACKEND=x11`, `QT_QPA_PLATFORM=xcb`, `SDL_VIDEODRIVER=x11` (and the other toolkit
  variables) and removes `WAYLAND_DISPLAY`.
- X11 windows get the same frame, cascade placement, focus, taskbar button, move, resize,
  maximize, minimize and close as Wayland windows, and are driven with the same methods.
  `get_state` marks them with `"backend": "x11"`. `title` comes from `_NET_WM_NAME`/`WM_NAME`,
  `app_id` from the class in `WM_CLASS` (`XTerm`, not `xterm`). Positions an app asks for are
  ignored: the cascade places every window, so screenshots are deterministic.
- Menus, tooltips and dropdowns (override-redirect windows) are drawn at their own position
  above all windows and the taskbar. They are not windows: they have no id, never take focus,
  and `get_state.pointer.window_id` is `0` over them. Clicks inside them reach the app. While
  an X menu is open, a click anywhere outside the app's windows (the desktop, the taskbar, a
  Wayland window) only closes the menu, as on an X desktop.
- `close` sends `WM_DELETE_WINDOW`, or disconnects the app when it does not support it.
  `minimize` sets `WM_STATE` to Iconic.
- `get_state.xwayland` shows `{display, state, mode}`. `mode` is `magnified` or `native` (see
  [X11 apps at a scale above 1](#x11-apps-at-a-scale-above-1)). `state` is `listening` (not started),
  `starting`, `ready`, or `failed` (Xwayland exited before it was ready; X clients are then
  refused). If Xwayland dies later, autode listens again and restarts it on the next X client.
- `--debug` shows Xwayland's own output.
- **Clipboard.** The X `CLIPBOARD` selection and the Wayland clipboard are one clipboard, and
  X `PRIMARY` and the Wayland primary selection are one
  [primary selection](#clipboard-and-primary-selection).
  Text copied in an X app can be pasted in a Wayland app and read with `clipboard_get`, and
  `clipboard_set` or a copy in a Wayland app can be pasted in an X app. Text is exchanged as
  UTF-8 (`UTF8_STRING`, `TEXT`; `STRING` is converted to and from Latin-1). Other types whose
  names are mime types (`text/html`, `image/png`, ...) pass through unchanged. Large
  transfers (INCR) work in both directions.

## Clipboard and primary selection

```sh
autode ctl clipboard_set text="some text"       # then: key combo=ctrl+v
autode ctl clipboard_get                        # what an app copied
autode ctl clipboard_get primary=true           # what is selected in an app, without a copy
autode ctl clipboard_set text="some text" primary=true
autode ctl mouse_click x=300 y=200 button=middle   # paste the primary selection
```

The primary selection is the second clipboard of Linux desktops: selecting text sets it, and a
middle click pastes it. It never changes the clipboard. Some apps do not paste it, or set it only
for some ways to select text: see [COMPATIBILITY.md](COMPATIBILITY.md).

## Drag and drop

Drag between apps with the mouse, slowly enough for the toolkit to start its drag and
accept the drop, then read the result from `get_state.last_drop`:

```sh
autode ctl mouse_drag x1=120 y1=86 x2=900 y2=500 steps=20 duration_ms=800
autode ctl get_state      # "last_drop": {"result": "finished", "mime": "text/plain", "action": "copy", ...}
```

Hold Shift to move or Ctrl to copy, and press Escape to cancel, as on any desktop:

```sh
autode ctl mouse_drag x1=120 y1=86 x2=900 y2=500 steps=20 duration_ms=800 drop_modifiers=shift
autode ctl key combo=esc  # between mouse_down and mouse_up: "last_drop": {"result": "cancelled", ...}
```

`get_state.drag` shows a running drag (between `mouse_down` and `mouse_up`): which window is
under the pointer and whether it accepted. To drop something that does not come from an app on
the desktop, such as files from a file manager, use `drop`:

```sh
autode ctl drop x=300 y=300 text="hello"
autode ctl drop '{"x":300,"y":300,"files":["/home/me/report.pdf"]}'   # text/uri-list
autode ctl drop '{"target":"window.3","mime":"text/html","data":"<b>hi</b>","action":"move"}'
```

It replies when the app has taken the data: `{"dropped": true, "finished": true, "mime":
"text/uri-list", "action": "copy", "window_id": 3}`. X11 windows (`--xwayland`) take part in
all of this too; a drag between two X11 apps does not show in `get_state`. See
[CONTROL.md](CONTROL.md#drag-and-drop).

## Record video

```sh
autode ctl record_start path=run.mp4 fps=30        # .mp4 .webm .mkv .mov use ffmpeg
autode ctl record_start path=run.y4m               # .y4m needs no external tools
autode ctl record_start path=win.mp4 window_id=3   # follow one window
autode ctl record_stop                             # {"path", "frames", "dropped", "duration_ms"}
```

`region={"x":0,"y":0,"width":640,"height":480}` records part of the screen. The pointer is
drawn into the video unless you pass `include_cursor=false`. ffmpeg is started as a child
process only while recording. It is never linked.

## Watch or take over a session

```sh
autode run --nested           # show the session in a window on your desktop
autode run --interactive      # ...and forward your mouse and keyboard into it
autode mcp --nested           # watch an AI agent work
```

Each output of the session gets its own window on your desktop, titled
`Auto DE (autode-1, AUTODE-2)`, so you can arrange them as you like. The windows are normal
Wayland clients of your desktop; the session keeps its own size and stays deterministic.

- **Resize** a window freely: the session image is scaled to fit, with its aspect ratio kept
  (the rest of the window is grey). Your desktop does the scaling, so it costs autode nothing.
- **The control strip** at the top of each window has `100%` and `50%` (the window size: the
  output's size or half of it), `Input` (pressed: your mouse and keyboard go into the session),
  and the output's name, size and scale. The strip is not part of the session: screenshots and
  recordings never show it.
- **Input** starts off with `--nested` and on with `--interactive`. With input on, clicks and
  wheel turns on the image and keys typed into any of the windows go into the session, at the
  position under your pointer (through the scaling). With input off, the window shows where
  the automation pointer is instead, and turning it off releases anything you held down.
- A script or agent can do the same with `view`:

  ```sh
  autode ctl view zoom=0.5          # every window at half size
  autode ctl view input=false       # take your hands off the session
  autode ctl view strip=false       # hide the control strip
  autode ctl view                   # {"mode":"windows","input":false,"zoom":0.5,...}
  ```

- Closing any of the windows ends the session.
- **One window for all outputs**, for a small screen: `--nested=single` (or
  `--interactive=single`, or `view = single` in `[session]` of the config file) opens one
  window that shows one output at a time. The strip gets `◀` and `▶` to switch to the output
  before or after, and while the pointer is on another output it says so
  (`AUTODE-2 (pointer on AUTODE-1)`). The view never switches by itself; `view output=AUTODE-2`
  switches it from a script. The window takes the size of the shown output (at the zoom), and
  an added output opens no window.
- Without `wp_viewporter` or `wl_subcompositor` on your desktop, each window has the fixed size
  of its output, without strip or zoom (`view zoom` gives `host cannot scale the view`).

## Use from an AI agent (MCP)

```sh
claude mcp add autode -- /path/to/auto-de/build/autode mcp
```

`autode mcp` is an MCP server on stdio. It starts its own headless session (and stops it on
exit), so the agent needs nothing else running. It accepts the session options `--size` or
`--output`, `--scale`, `--config`, `--clock`, `--isolate-home`, `--nested[=single]`,
`--xwayland` and `--xwayland-native`. To share a session with a script, start
`autode run` yourself and pass `--attach <control socket>`.

Each MCP tool call becomes one control request. The tool names and their mapping to control
methods are in the [reference](CONTROL.md#mcp-tools). The server sends instructions that
explain the workflow, coordinates and element ids to the agent. For Claude Code, the
[autode skill](../.claude/skills/autode/SKILL.md) in this repository adds detailed guidance.

## Example: a golden-screenshot test

A complete test script, suitable for CI. It needs no display and no GPU.

```sh
#!/usr/bin/env bash
set -euo pipefail
export XDG_RUNTIME_DIR=$(mktemp -d /tmp/ade.XXXX)
trap 'autode ctl quit >/dev/null 2>&1 || true; rm -rf "$XDG_RUNTIME_DIR"' EXIT

autode run --size 1024x768 --clock 12:00 --isolate-home --quiet > "$XDG_RUNTIME_DIR/out" &
until grep -q AUTODE_READY "$XDG_RUNTIME_DIR/out" 2>/dev/null; do sleep 0.1; done

autode ctl launch '{"command":["./build/myapp"]}' >/dev/null
win=$(autode ctl wait_for_window app_id=myapp | jq .id)
autode ctl mouse_click target="window.$win" >/dev/null
autode ctl type_text text="hello" >/dev/null
autode ctl wait_for_idle quiet_ms=300 >/dev/null
autode ctl --out actual.png screenshot window_id="$win" >/dev/null

cmp actual.png tests/golden/myapp_hello.png
```

Screenshots of Auto DE's own desktop are byte-identical between runs. Your app's pixels are
deterministic only if the app is, so pin its fonts, theme and data, and use `isolate_home`.
The [integration tests](../tests/run_integration.sh) of this repository follow the same pattern.
