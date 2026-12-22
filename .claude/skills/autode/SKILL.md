---
name: autode
description: Test and drive Linux GUI applications on Auto DE, a headless virtual Wayland desktop. It launches apps, clicks, types, takes screenshots, reads window and UI state, waits for windows or idle, and records video. Use when asked to test, automate, screenshot or check a GUI app (GTK, Qt, Electron, browsers, terminals), to confirm a UI change works in the real app, or to check a change to the autode compositor itself by running it.
---

# Driving apps with Auto DE

Auto DE runs a virtual Windows-95-style desktop with no display or GPU needed. You control it
through **MCP tools** (if an `autode` MCP server is connected) or the **`autode ctl` CLI** (from
Bash). Both use the same control methods. MCP tool names differ from some method names:

| MCP tool | ctl method |
|----------|------------|
| `click` | `mouse_click` |
| `press_key` | `key` |
| `launch_app` | `launch` |
| `list_processes` / `kill_app` | `processes` / `kill` |
| `mouse_button {action: down/up}` | `mouse_down` / `mouse_up` |
| `drag` | `mouse_drag` |
| `window_action {action}` | `focus` / `close` / `minimize` / `maximize` / `restore` |
| `move_window` / `resize_window` | `move` / `resize` |

Other names are the same (`screenshot`, `get_state`, `type_text`, `wait_for_*`, `clipboard_*`,
`drop`, `start_menu`, `app_output`). Only ctl has `set_clock`, `record_start`, `record_stop`,
`key_down`, `key_up`, `release_all`, `ping` and `quit`.

## 1. Start a session (CLI path)

Skip this if you use the MCP tools: `autode mcp` starts its own session.

```sh
cd <repo>; [ -x build/autode ] || ./build.sh       # build if needed
export XDG_RUNTIME_DIR=$(mktemp -d /tmp/ade.XXXX)  # private and SHORT (socket path < 108 bytes)
./build/autode run --clock 12:00 --quiet > "$XDG_RUNTIME_DIR/out" 2> "$XDG_RUNTIME_DIR/log" &
for i in $(seq 50); do grep -q AUTODE_READY "$XDG_RUNTIME_DIR/out" && break; sleep 0.1; done
cat "$XDG_RUNTIME_DIR/out"   # AUTODE_READY display=autode-0 control=/tmp/ade.XXXX/autode-0.ctl
```

- Shell state does not persist between Bash calls. In every later call, set
  `AUTODE_CTL=<control path>` or pass `--socket <path>`. Otherwise `ctl` may find a different
  session.
- If `AUTODE_READY` does not appear, read the log. `socket path too long` means that
  `XDG_RUNTIME_DIR` is too long.
- Options: `--isolate-home` gives every app a fresh empty `HOME`. `--config file.ini` sets Start
  menu entries. `--nested` shows the session on the user's desktop, one window per output (`view zoom=0.5`
  resizes them, `view input=false` takes the user's hands off the session); `--nested=single`
  shows one output at a time (`view output=AUTODE-2` switches). `--xwayland`
  lets X11 apps run (see section 6). The default screen is 1920x1080; `--size WxH` changes it.
  `--scale N` runs a HiDPI screen (see section 7). `--output WxH` (repeated) gives several
  monitors side by side: `get_state.outputs` lists them, a new window opens on the output with
  the pointer, `move window_id=N output=AUTODE-2` moves a window there, and `screenshot
  output=AUTODE-2` captures one output (the default captures all of them). `output_add
  width=W height=H`, `output_configure output=NAME ...` and `output_remove output=NAME` (MCP
  `add_output`, `configure_output`, `remove_output`) plug monitors in and out while apps run;
  the windows of a removed output move to the primary one. A screenshot of all outputs is
  wide: look at one with `output=`, or at a `region` around the edge between two. To test an
  app on several monitors, check: it opens on the pointer's output, a menu next to the edge
  opens in the right place, a title-bar drag to the other output, fullscreen on the second
  output, and `output_remove` of its output (the steps are in `docs/USAGE.md`, "Testing an app
  on several outputs").
- When you are done, run `autode ctl quit`. Always stop a session that you started.

## 2. The core loop

1. **Launch**: `ctl launch '{"command":["gtk3-demo"]}'` returns `{"pid":N}`. In ctl, `command`
   must be a JSON array. MCP `launch_app` also accepts a string. Optional: `env`, `cwd`,
   `isolate_home`.
2. **Wait for the window**: `ctl wait_for_window title="Text Editor"` (`app_id=...`,
   `match=contains|exact|regex`). It returns the window, with its `id`.
3. **Settle**: `ctl wait_for_idle quiet_ms=300`.
4. **Look**: `ctl --out shot.png screenshot`, then open the PNG with the Read tool to see it.
   Use `get_state` for exact geometry and ids.
5. **Act**: click, type, press keys.
6. **Wait again**, then screenshot or `get_state` to check the result.

Never act without a wait after a launch, a click or typing. Apps redraw asynchronously.

## 3. Targeting

- Coordinates are **full-screen logical pixels**, origin at the top left. They are the same
  at every output scale.
- Prefer `target=<element id>` to coordinates. Element ids from `get_state.elements`:
  `taskbar.start`, `taskbar.clock`, `taskbar.window.<id>`, `startmenu.item.<n>`,
  `window.<id>.titlebar|minimize|maximize|close|frame`, `desktop`.
- `target=window.<id>` clicks the center of the window's content, or the first visible point
  of the content if something covers the center.
- To click inside an app, use the window's `content` rectangle from `get_state`:
  `x = content.x + offset_x`, `y = content.y + offset_y`. Find the offset in a screenshot of
  that window.
- **Scaled or cropped screenshots**: the response has `x`, `y` and `scale`. A point in the
  image maps to `screen_x = x + image_x / scale` and `screen_y = y + image_y / scale`. Use
  `scale=0.5` to keep images small. Use `window_id=` or `region={...}` to crop.
- Apps with their own decorations (GTK header bars, Firefox) show `"decorations":"client"` and
  have **no** `window.<id>.*` elements. Use `window_action`, `move` or `resize` by id, or drag
  the app's own header bar.

## 4. Keyboard and text

- `key combo=ctrl+s`. Key names: letters, digits, `enter`, `esc`, `tab`, `space`,
  `backspace`, `delete`, `insert`, `home`, `end`, `pageup`, `pagedown`, `up`, `down`, `left`,
  `right`, `f1`...`f12`, `ctrl`, `shift`, `alt`, `super`, `menu`, and punctuation names
  (`minus`, `equal`, `comma`, `period`, `slash`, `semicolon`, ...).
- `type_text text="..."` types any Unicode text (accents, CJK, emoji). Newlines press Enter. It
  types into the window that has keyboard focus, so click the field first.
- If an app shows wrong characters for non-ASCII text (it reads raw key codes), paste
  instead: `clipboard_set text="..."`, then `key combo=ctrl+v`.
- `clipboard_get primary=true` returns the text that is selected in an app, without a copy.
  `clipboard_set text="..." primary=true`, then `mouse_click button=middle`, pastes by middle click.
- If a modifier seems stuck after `key_down`, run `release_all`.

## 5. Waits

| Use | Method |
|-----|--------|
| The app opened a window | `wait_for_window` |
| The app finished redrawing after input | `wait_for_idle quiet_ms=300` (ignores blinking carets; `strict=true` counts every redraw) |
| Something visible must change (an animation starts, a page loads) | `wait_for_change` (`window_id` or `region` optional) |
| Pixels must stop changing | `wait_for_stable` (it sees blinking carets: give it a region without a caret) |

All waits take `timeout_ms` (default 10000). A timeout is an error:
`{"error":{"message":"... timed out","timeout":true}}`, and ctl exits with status 1. After a
timeout, take a screenshot to find out why before you try again.

## 6. When an app misbehaves

- `app_output pid=N` (with `stream=stderr` and `tail=4000` optional) shows the captured output
  and whether the process still runs. `processes` lists everything that was launched.
- A GPU app does not start or shows nothing: launch it with
  `env={"LIBGL_ALWAYS_SOFTWARE":"1"}`. Only linear dmabufs are supported.
- An X11-only app (xterm, Java, Wine, old toolkits) needs a session started with `--xwayland`
  (the ready line then has `xdisplay=:N`). Apps get `DISPLAY` and still prefer Wayland when they
  can; `launch` with `"x11":true` forces X11. X windows are listed with `"backend":"x11"`,
  `app_id` is the `WM_CLASS` class (`XTerm`), and they are driven like Wayland windows. The
  clipboard and the primary selection are shared with them.
- A GTK 4 app exits at once (`app_output` shows `Lost connection to Wayland compositor`, the
  session log `dmabuf import failed: mmap failed: EPERM`): it uses GTK's Vulkan renderer,
  which makes buffers the CPU cannot read. `launch` sets `GSK_RENDERER=gl` to prevent this, so
  check that nothing sets another value, and set it yourself for an app not started with `launch`.
- The app shows the user's own profile or data: use `isolate_home=true`.
- Drag-and-drop works between apps, Wayland and X11: `drag` (`mouse_drag`) with enough `steps` and
  `duration_ms`, then check `get_state.last_drop.result` (`finished`). `drop` drops text,
  files or other data from outside onto a window. A drag between two X11 apps does not show in `get_state`.
- Touch and tablets are not supported. Each output can have its own scale (`--output 1280x720@2`); X native mode needs one scale. See
  `docs/COMPATIBILITY.md` for app-specific notes.

## 7. Testing at HiDPI

- Start the session with `--scale 2`, or a fractional `--scale 1.5` (MCP: `autode mcp
  --scale 1.5`). Keep the `--size` of the scale-1 test: it is the logical size.
  `get_state.output` shows `scale`, `physical_width` and `physical_height`.
- **Coordinates stay logical**: `get_state`, element ids, click `x`/`y`, `region`, `move` and
  `resize` have the values they have at scale 1. Never multiply by the scale.
- **Screenshots**: `ctl screenshot` gives the physical image (reply `scale` = output scale);
  `logical=true` reduces it to the logical size. The MCP `screenshot` tool gives the logical
  size by default; `scale: 1` gives the physical image. Always map with
  `screen_x = x + image_x / scale`. Judge sharpness only on a physical image (crop it with
  `window_id` or `region`): a logical image hides blur.
- **Does the app take the scale?** Launch it with `env={"WAYLAND_DEBUG":"1"}` and read
  `app_output pid=N stream=stderr`: `preferred_scale` / `set_buffer_scale` and a buffer of
  logical size × scale mean it renders sharp. Expected, not bugs: GTK 3 at 1.5 renders at 2 and
  is reduced (a little soft); apps that ignore the scale are pixel-doubled, like the desktop.
- **`set_scale scale=1.5`** changes the scale while apps run (not during a recording, not with
  `--xwayland-native`). Then `wait_for_idle` and look again: the app should draw at the new
  scale; window geometry does not change.
- **X11 apps** are magnified (pixelated) unless the session runs with `--xwayland-native`;
  then apps that read `Xft.dpi` (Qt, Xft fonts) are sharp and others are small. GTK 3 on X11
  at scale 2 needs `env={"GDK_SCALE":"2","GDK_DPI_SCALE":"0.5"}` for full-size widgets.

## 8. Recording

```sh
autode ctl record_start path=/tmp/run.mp4 fps=30   # .mp4/.mkv/.webm need ffmpeg; .y4m needs no tools
autode ctl record_stop                              # -> {path, frames, dropped, duration_ms}
```

`window_id=` or `region=` limits the recording. `include_cursor=true` draws the pointer.

## 9. Report what you verified

State what you checked and how: for example, "the screenshot shows 'hello' in the editor" or
"get_state shows the window maximized". If a step timed out or a screenshot did not match what
you expected, say so. Do not report it as a success. To compare reproducible screenshots, use
`--clock`, the same `--size` and the same launch order. Window placement and font rendering are
deterministic.

Full method and parameter list, with replies, element ids and key names: `docs/CONTROL.md`.
