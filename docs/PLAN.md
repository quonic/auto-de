# Auto DE — Project Plan

> Status (2026-11-29): milestones 1–9 implemented, including Xwayland
> ([Milestone 9](#milestone-9-xwayland)). See README.md and docs/COMPATIBILITY.md.

## Context

Auto DE is a Wayland compositor and minimal desktop environment for one job: running GUI applications under automation. A script (CLI / JSON socket) or an AI agent (MCP) must be able to:
- drive the keyboard and mouse,
- see the screen (screenshots and video),
- understand what's on screen (windows and DE elements as structured data).

It is not a daily-driver DE. It only has the features automated testing needs. The look is Win95/2000-style: teal desktop, bottom taskbar with a Start button, beveled gray windows with blue title bars. High contrast, always text-labeled, no ambiguity, so agents can identify UI easily. Original artwork, no copied logos.

Repo today: only `README.md`.

### Decisions (confirmed with the user)
- **Language: Odin** (`dev-2026-11` installed at `~/Odin`). Odin core already provides `core:image/png` (writer), `core:compress/deflate`, `core:encoding/json|xml|ini|base64`, and `core:sys/linux` (socket, sendmsg/recvmsg + SCM_RIGHTS, epoll, timerfd, signalfd, mmap, memfd). **Target: zero linked C libraries** beyond what the Odin runtime itself needs.
- **Wayland protocol: pure Odin.** We write our own wire layer plus a code generator from protocol XML. No libwayland.
- **Backends in v1: headless** (CI) **+ nested** (runs as a window inside the user's desktop for live watching). No DRM/KMS.
- **Video:** pipe raw frames to `ffmpeg` (runtime-optional, never linked). Without ffmpeg, write a `.y4m` file or a PNG sequence.
- **Client support:** native Wayland over wl_shm **and** GPU clients over linux-dmabuf.
  - **Zero-dependency dmabuf approach:** advertise only `DRM_FORMAT_MOD_LINEAR` (ARGB8888/XRGB8888/ABGR8888/XBGR8888) through linux-dmabuf v4 feedback, with main_device = `/dev/dri/renderD128` (its `dev_t` comes from `stat`).
  - Composite by `mmap`ing the dmabuf fd and bracketing reads with `DMA_BUF_IOCTL_SYNC`, which also waits on implicit fences. No GBM/EGL.
  - Fallback for tiled-only drivers is out of scope: those clients can use `LIBGL_ALWAYS_SOFTWARE=1`, where Mesa's swrast renders through wl_shm.
- **Out of scope for v1:** Xwayland (now milestone 9), DRM/KMS on real hardware, multi-output, HiDPI/fractional scale, AT-SPI accessibility trees, IME/text-input.

## Architecture

```
            agent (MCP stdio)        script / CI
                  │                       │
          autode mcp  ──────┐     autode ctl <method> '<json>'
                            ▼        ▼
                 control socket  ($XDG_RUNTIME_DIR/autode-N.ctl, JSON lines)
                            │
┌───────────────────────── autode run (single process, single thread, epoll) ─────────────────────────┐
│ automation: input injection, screenshot, recorder, waits, app launcher (fork/exec + stdout capture) │
│ de:   window manager (stacking/focus/move/resize/min/max), decorations, taskbar, start menu, cursor │
│ compositor: surfaces, buffers (shm + dmabuf), xdg-shell roles, seat, output, data-device            │
│ render: software compositor on an XRGB8888 framebuffer, damage tracking, bitmap font, bevel widgets │
│ wl: wire protocol (marshal/unmarshal, fd passing, object maps), generated protocol bindings         │
│ backend: headless (timerfd 60 Hz, only renders when damaged) | nested (Wayland client of the host)  │
└──────────────────────────────────────────────────────────────────────────────────────────────────────┘
                            ▲  WAYLAND_DISPLAY=autode-N
                     apps under test
```

One binary, `autode`, with subcommands:
- `autode run [--headless|--nested] [--size 1920x1080] [--config autode.ini] [-- app args...]`
- `autode ctl <method> [json-params]` — one-shot client for shell scripts. Prints JSON; screenshots are written to `--out file.png`.
- `autode mcp [--attach <ctl-socket>]` — MCP stdio server. By default it spawns its own headless `autode run` child, so an agent needs nothing else running.

## Directory layout

```
build.sh                     # odin build wrappers: scanner → generate → autode; tests
protocols/                   # vendored XMLs (no runtime dependency on wayland-protocols)
  wayland.xml xdg-shell.xml xdg-decoration-unstable-v1.xml linux-dmabuf-v1.xml
  viewporter.xml cursor-shape-v1.xml single-pixel-buffer-v1.xml
tools/scanner/               # Odin program: protocol XML → Odin (core:encoding/xml)
assets/
  font/                      # public-domain bitmap font (X11 misc-fixed 6x13 + bold), BDF → .odin via tools/fontgen
  keymap_us.xkb              # static XKB v1 text keymap, sent to clients via memfd
src/
  main.odin ctl.odin         # package main: subcommands (run, ctl, later mcp)
  wl/                        # wire protocol runtime + generated proto_*.odin (server and client side)
  render/                    # pure pixel ops: images, blending, (later) font + bevel widgets
  server/                    # compositor + DE + automation in ONE package (Odin forbids import
                             # cycles and these parts reference each other constantly).
                             # Files are grouped by prefix/topic: server.odin (loop, clients, globals),
                             # surface.odin (surfaces, shm), xdg.odin (xdg-shell), wm.odin (window
                             # management, frame timer, compositing), control.odin + methods.odin
                             # (control socket API), launcher.odin (app processes + output capture)
  mcp/                       # (milestone 6) MCP stdio server proxying to the control socket
tests/       unit (odin test) + integration (golden screenshots)
  test_client/                               # tiny Odin Wayland client built on src/wl (client side)
```

## Key design points

**Wire layer (`src/wl`)**
- 32-bit word messages: header = object id + (size<<16 | opcode).
- Argument types: int, uint, fixed, string, object, new_id, array, fd.
- Per-client receive buffer plus an fd queue (SCM_RIGHTS via `recvmsg`); buffered `sendmsg` flushed once per loop iteration.
- Server and client sides share the code. The nested backend and the test client reuse it.
- The generator emits, per interface: opcode enums, typed event senders, a request decoder into a typed dispatch table, version tables, and enums.
- Protocol errors go through `wl_display.error`, then the client is disconnected.

**Compositor core**
- Double-buffered surface state (pending → current on commit), subsurface sync/desync, frame callbacks (fired after a frame that showed the surface), buffer release.
- wl_shm pools are mmapped and remapped on resize. SIGBUS from a truncated pool is guarded the usual way: a SIGBUS handler maps zero pages.
- xdg-shell: wm_base ping/pong, toplevel configure/ack, min/max size, maximize/minimize/fullscreen requests, popups with a simplified positioner (anchor/gravity plus flip/slide constraint adjustment inside the output), popup grabs.
- xdg-decoration: prefer server-side, so we draw Win95-style frames. Apps with their own decorations (GTK) still get a taskbar entry, focus, and a thin focus frame.
- wl_data_device: clipboard between apps and set/get through automation. Drag-and-drop in a basic form.
- Output: one fixed-size wl_output, scale 1, 60 Hz.

**Input**
- No libinput. All input is either injected by automation or forwarded from the host (nested mode).
- Keyboard: a static US keymap (`assets/keymap_us.xkb`, generated once with `xkbcli compile-keymap --layout us` and committed) sent through memfd. The compositor tracks modifier state itself (Shift/Ctrl/Alt/Super/Caps/Num) and sends `wl_keyboard.modifiers`.
- `type_text` maps ASCII → (evdev keycode, shift). Non-ASCII text is a later feature using the keymap-swap trick.
- Pointer: focus follows the window under the cursor; enter/leave/motion/button/axis (+ axis_source/frame); implicit grab during a button press. Click-to-focus and raise.
- Cursor: drawn in software. Supports client cursor surfaces and cursor-shape-v1, mapped to built-in bitmaps. Screenshots include it optionally (default off).

**Rendering**
- CPU compositing into a single framebuffer, painter's order: desktop → windows (bottom→top, each with its decorations) → popups → taskbar → start menu → cursor.
- Premultiplied ARGB "over" blending; XRGB is opaque fast-path memcpy; damage-region tracking; renders only when something changed.
- Bitmap font, so text rendering is **deterministic** and screenshots are stable for golden-image tests.

**DE (Win95/2000-style)**
- Desktop: solid teal. No icons in v1.
- Taskbar (28 px, bottom): beveled "Start" button, one button per toplevel (sunken = focused), clock at the right (can be frozen through config/automation for deterministic screenshots).
- Start menu: entries from `autode.ini` (`[app.N] name=, exec=`) plus "Run…", which opens a small built-in prompt.
- Windows: 3D bevel border, title bar (active navy→blue, inactive gray), title text, minimize/maximize/close buttons. Drag the title to move, edges to resize, double-click to maximize. Maximize uses the work area above the taskbar.
- **Deterministic placement:** new windows cascade from (32,32) by +24 px. A new toplevel gets focus.
- Every DE element has a stable ID and bounding box (`taskbar.start`, `taskbar.window.<id>`, `startmenu.item.<n>`, `window.<id>.close`, …) for structured queries.

**Automation API** (JSON lines over the control socket; MCP tools mirror it 1:1)
- Screen:
  - `screenshot{window_id?, region?, scale?, include_cursor?}` → PNG.
  - `get_state` → output size; windows (id, title, app_id, pid, geometry, state, focused, z); DE elements with bounding boxes; pointer position; modifiers.
- Input:
  - `mouse_move{x,y}`, `mouse_click{x,y,button,count}`, `mouse_down/up`, `mouse_drag{from,to,steps}`, `scroll{dx,dy}`.
  - `key{combo:"ctrl+shift+t"}`, `key_down/up`, `type_text{text, delay_ms}`.
  - Optional `target:"window.<id>.close"`-style element IDs instead of coordinates.
- Windows: `focus|move|resize|maximize|minimize|restore|close{window_id}`.
- Apps: `launch{cmd,args,env,cwd}` → pid, `processes`, `kill{pid}`, `app_output{pid, tail}` (captured stdout/stderr).
  - Launched apps get `WAYLAND_DISPLAY`, `GDK_BACKEND=wayland`, `QT_QPA_PLATFORM=wayland`, `SDL_VIDEODRIVER=wayland`, `MOZ_ENABLE_WAYLAND=1`, `ELECTRON_OZONE_PLATFORM_HINT=wayland`, `XDG_CURRENT_DESKTOP=AutoDE`. `DISPLAY` is unset.
- Sync:
  - `wait_for_window{title?/app_id? regex, timeout_ms}`.
  - `wait_for_idle{quiet_ms, timeout_ms}`: no commits or damage for quiet_ms.
  - `wait_for_change{region?, timeout_ms}`.
- Clipboard: `clipboard_get`, `clipboard_set{text}`.
- Recording: `record_start{path, fps, region?}`, `record_stop`. ffmpeg pipe (`-f rawvideo -pix_fmt bgr0`), falling back to y4m/PNG sequence.
- MCP: `initialize`, `tools/list`, `tools/call`. Screenshots are returned as `image` content (base64 PNG, scaled by default to ≤1280 px wide, with the scale factor reported so coordinates can be mapped back). `get_state` is returned as text JSON.

## Milestones

1. **Wire + scanner:** `tools/scanner`, generated bindings, `src/wl` with unit tests (round-trip marshal, fd passing over a socketpair). `build.sh`.
2. **Headless compositor MVP:** display/registry/compositor/surface/region/shm/xdg-shell/output, software render, control socket with `screenshot` + `get_state`, `autode ctl`. Test client draws a known pattern → golden PNG.
3. **Input:** seat/pointer/keyboard, keymap, injection methods, focus rules.
4. **DE shell:** theme, font, decorations, WM ops, taskbar, start menu, cursor, element IDs.
5. **Automation completeness:** launcher + output capture, waits, clipboard (data-device), window ops.
6. **MCP server** (`autode mcp`).
7. **Recording + nested backend** (host xdg_toplevel showing our framebuffer; forwards host input when `--interactive`).
8. **GPU + compat:** linux-dmabuf v4 (linear/mmap), viewporter, cursor-shape, single-pixel-buffer, subsurfaces hardening. Compatibility matrix with installed apps: gtk3-demo (GTK3), kwrite/kate/konsole (Qt6), alacritty/kitty (EGL → dmabuf), firefox, chromium-browser.

9. **Xwayland:** X11 apps through a rootless Xwayland child process, with autode as the X11 window manager. See [Milestone 9](#milestone-9-xwayland).

Each milestone ends with a working, testable binary. Milestones 1–4 are the critical path; 5–8 can be reordered.

## Verification

- **Unit:** `odin test tests/...` for the wire codec, region math, the positioner, blending, PNG output, and JSON-RPC parsing.
- **Integration (scripted):** `tests/run_integration.sh` does the following:
  1. starts `autode run --headless --size 1024x768`;
  2. launches `tests/test_client`, `wait_for_window`, and screenshots → compares with a golden PNG (deterministic font/placement/frozen clock);
  3. injects clicks/keys and asserts on the test client's reported events through `app_output`;
  4. checks that the start menu opens, launches an app, and that its taskbar button appears in `get_state`.
- **Compat:** per app in the matrix: launch → `wait_for_window` → `type_text` → screenshot. Check visually and in `get_state`. Run alacritty/kitty to confirm the dmabuf path.
- **Agent end-to-end:** register `autode mcp` in Claude Code (`claude mcp add autode -- /path/autode mcp`), then ask the agent to open kwrite, type a sentence, and screenshot it.
- **Nested:** `autode run --nested` inside the user's current desktop and watch a test run live. `record_start/stop` produces a playable mp4.

## Milestone 9: Xwayland

Goal: X11-only apps (and toolkits forced to X11) run in a session and can be driven, inspected
and screenshotted like Wayland apps.

### How it works

Xwayland is an external binary, started as a child process (like ffmpeg). It is never linked.
autode becomes its X11 window manager (the "XWM"). The X11 protocol code is pure Odin, the same
as the Wayland side.

```
autode ──WAYLAND_SOCKET socketpair──► Xwayland -rootless -shm -wm FD -listenfd FD -displayfd FD
autode ◄──X11 protocol on the -wm fd── (XWM: our window manager connection)
X apps ──/tmp/.X11-unix/XN──────────► Xwayland   (DISPLAY=:N)
```

In rootless mode Xwayland makes one plain `wl_surface` (no role) per X window. The XWM gets
the X events (MapRequest, ConfigureRequest, PropertyNotify, ...). It pairs each X window with its
`wl_surface` through `WL_SURFACE_SERIAL` and `xwayland_surface_v1.set_serial`.

### Decisions (confirmed with the user)

- **Opt-in.** `autode run --xwayland` or `[session] xwayland = on`. When it is off, nothing
  changes: `DISPLAY` stays unset. If `DISPLAY` were set, some apps that pick Wayland today
  (Chromium, Electron) could switch to X11. When it is on, launched apps also get
  `XDG_SESSION_TYPE=wayland`, and the compatibility matrix is run again.
- **Lazy start.** autode listens on the X socket itself and starts Xwayland on the first X
  connection. It passes the listen fd with `-listenfd`. Sessions that do not use X pay nothing.
- **`-shm`, no glamor.** Xwayland sends wl_shm buffers. This fits CPU compositing and keeps
  output deterministic. X GL apps render in software. Glamor over linear dmabuf can come later.
- **`xwayland_shell_v1` only.** Minimum Xwayland 23.1 (Fedora 45 has 24.1.15). The legacy
  `WL_SURFACE_ID` method is racy and is not implemented.
- **Hand-written X11 subset** in `src/x11/` (about 40 requests and 20 events). No generator for
  xcb-proto.
- **The X11 client is fully asynchronous.** Replies are matched to sequence numbers and go to
  callbacks. The XWM never waits for a reply. Xwayland can be waiting on our Wayland connection
  at the same time, and a blocking round trip in our single thread would deadlock.

### Work packages

Each package is one PR. Packages 9.1 to 9.3 are refactors that must not change behavior: all
goldens stay byte-identical. Each PR updates the docs for what it adds (CONTROL.md, USAGE.md,
COMPATIBILITY.md, `TOOLS` in `src/mcp.odin`) and passes `./build.sh && ./build.sh test`.

```
9.1 window backends ──────────────┐
9.2 async clipboard ──────────────┼──────────────────► 9.7 clipboard bridge
9.3 spawn/globals/sockets ─► 9.5 Xwayland + XWM ─► 9.6 managed windows ─► 9.8 override-redirect
9.4 src/x11 package ──────────────┘                    │                          │
                                                       └──────────► 9.9 compat + docs ◄┘
```

9.1, 9.2, 9.3 and 9.4 do not depend on each other and can be done in parallel.

#### 9.1 Window backends (refactor)

`Window` assumes an xdg toplevel (`w.xdg`, `w.toplevel`, `w.client`) in about 40 places across
wm, seat, shell, methods, decoration and nested.

- [x] Give `Window` a backend union (`Xdg_Toplevel | X11_Window`). Only the xdg variant exists for now.
- [x] Add `window_surface(w)` and `window_geometry(w)`. They replace `w.xdg.surface` and
      `xdg_geometry(w.xdg)`, including in `window_content_rect`.
- [x] Add `window_configure(w)`. It replaces the direct calls to `toplevel_send_configure`.
- [x] Add `window_close(w)`. It replaces the direct calls to `xdg_toplevel_send_close`.
- [x] Add `window_pid(w)`. It replaces `w.client.pid` in `window_info`.
- [x] Add `window_set_position(w, x, y)` with a backend hook, and use it for every move
      (cascade, `move` method, interactive move/resize, maximize/restore).
- [x] Add a backend-neutral surface-to-window link. Use it in `surface_screen_pos`,
      `window_of_surface`, click-to-focus and `update_keyboard_focus`. (The `.Xwayland` role
      came with 9.5; the X11 cases of the link come with 9.6.)
- [x] Turn `srv.popups` into an overlay list that can also hold surfaces at absolute screen
      positions (for X override-redirect windows). Keep drawing and hit-test order as now.

Done when: no behavior change, all goldens identical, and no code outside `xdg.odin` reads
`w.xdg` or `w.toplevel`.

#### 9.2 Async clipboard writes (fixes a bug we have today)

`write_all_blocking` (`data_device.odin`) puts the pipe in blocking mode. A client that does not
read a payload larger than the pipe buffer (64 KiB) stalls the whole compositor.

- [x] Add a non-blocking pipe writer job on the epoll loop, with a timeout.
- [x] Give `Data_Source` a kind (Wayland client, automation, later X11) and a `send(mime, fd)` callback.
- [x] Integration test: `clipboard_set` with more than 64 KiB of text. A client that never reads
      the pipe must not block `get_state`.

#### 9.3 Spawn helper, per-client globals, socket helpers

- [x] Move the fork/exec core of `launch_app` into a `spawn` helper. It gets a list of fds that
      stay open across exec (clear `CLOEXEC` in the child).
- [x] Add system children. They are not listed in `processes` and cannot be killed with `kill`.
      Their exit calls a callback ("Xwayland died").
- [x] Add an optional filter to `Global`, so a global is advertised to one client only.
- [x] Add a lock-file helper based on `open_display_socket`. It picks a free X display with
      `/tmp/.XN-lock` (pid in the standard `%10d\n` format, stale-lock check with `kill(pid, 0)`).
      `/tmp/.X11-unix` is shared by everything on the machine.
- [x] Add a `bind` with a computed address length, so the abstract socket
      `@/tmp/.X11-unix/XN` can be bound. (`linux.bind` always passes `size_of(Sock_Addr_Un)`.)
      Use the filesystem socket if the abstract one fails; xcb falls back to it.

#### 9.4 `src/x11` package

- [x] Connection setup handshake (no auth on the `-wm` fd). Parse the setup reply: root, visuals,
      resource id base/mask.
- [x] Non-blocking connection with a write buffer, flushed from `after_dispatch` like Wayland clients.
- [x] Request encoders: InternAtom, CreateWindow, ChangeWindowAttributes, GetProperty,
      ChangeProperty, DeleteProperty, MapWindow, UnmapWindow, ConfigureWindow, SetInputFocus,
      SendEvent, KillClient, GetSelectionOwner, SetSelectionOwner, ConvertSelection,
      QueryExtension, and Composite RedirectSubwindows, XFixes SelectSelectionInput.
- [x] Sequence tracking: a reply callback per request, errors sent to the same callback.
- [x] Event decoding: Create/Destroy/Map/Unmap/Configure Notify, MapRequest, ConfigureRequest,
      PropertyNotify, ClientMessage, FocusIn, SelectionNotify/Request/Clear, XFixes SelectionNotify.
- [x] Atom cache, helpers to read STRING/UTF8_STRING/CARDINAL/ATOM/WINDOW properties.
- [x] Unit tests in `tests/x11`: encode/decode round trips, reply matching over a socketpair.

#### 9.5 Xwayland startup and XWM bootstrap

- [x] Vendor `xwayland-shell-v1.xml` into `protocols/`, add it to `PROTOCOLS` in `build.sh`,
      run `./build.sh gen`, commit the generated file.
- [x] `--xwayland` flag and `[session] xwayland = on`. Usage text, USAGE.md.
- [x] Listen on the X socket(s). On the first connection, spawn
      `Xwayland :N -rootless -shm -wm FD -listenfd FD -displayfd FD`. Its Wayland connection is a
      socketpair given as `WAYLAND_SOCKET`; mark that client as the Xwayland client.
- [x] Advertise `xwayland_shell_v1` only to the Xwayland client. Store serials from
      `set_serial` for pairing.
- [x] Wait for `-displayfd` asynchronously, then connect the XWM: SubstructureRedirect and
      SubstructureNotify on the root, Composite RedirectSubwindows (manual), the
      `_NET_SUPPORTING_WM_CHECK` window, `_NET_SUPPORTED`.
- [x] Launched apps get `DISPLAY=:N` when Xwayland is enabled. `XAUTHORITY` is removed.
- [x] If Xwayland exits: log it, listen again (lazy restart); if it never got ready, refuse X
      clients from then on. On session exit: stop Xwayland, remove the socket and lock file.
      (Dropping its windows comes with 9.6.)
- [x] Own `WM_S0` (and `_NET_WM_CM_S0`). Xwayland started with `-wm` accepts no X client until
      a window manager owns `WM_S0`, so no app can map a window before the XWM is ready.
- [x] `get_state.xwayland` = `{display, state}`; the ready line adds `xdisplay=:N`.
- [x] Integration test (skipped if `Xwayland` is not installed): `--xwayland` session, an X
      client connects, Xwayland starts, the XWM gets ready.

#### 9.6 Managed X windows

- [x] `X11_Window` backend: MapRequest, ConfigureRequest (honor size, ignore position: the
      deterministic cascade places the window), DestroyNotify, UnmapNotify.
- [x] Pair X window and surface by serial. The window maps only after it is paired and has a
      committed buffer.
- [x] Properties: `_NET_WM_NAME`/`WM_NAME` (title), `WM_CLASS` (app_id), `_NET_WM_PID` (pid),
      `WM_NORMAL_HINTS` (min/max size), `_MOTIF_WM_HINTS` (server frame or none),
      `WM_TRANSIENT_FOR`, `_NET_WM_WINDOW_TYPE`, `WM_PROTOCOLS`, `WM_HINTS` (input).
- [x] `window_set_position` and `window_configure` send ConfigureWindow plus a synthetic
      ConfigureNotify, so X root coordinates always match screen coordinates.
- [x] Focus: SetInputFocus and/or `WM_TAKE_FOCUS` (ICCCM input model), `_NET_ACTIVE_WINDOW`,
      Wayland keyboard enter on the paired surface.
- [x] Close: `WM_DELETE_WINDOW` if supported, else KillClient. Minimize: `WM_STATE` Iconic.
- [x] Client requests: `_NET_WM_STATE` (maximize; fullscreen is ignored, see below),
      `_NET_WM_MOVERESIZE` (uses the existing interactive move/resize).
- [x] `get_state`: each window gets `backend: "wayland" | "x11"`. CONTROL.md, MCP descriptions.
- [x] `launch` gets `x11: true`: sets `GDK_BACKEND=x11`, `QT_QPA_PLATFORM=xcb`,
      `SDL_VIDEODRIVER=x11` and removes `WAYLAND_DISPLAY`. CONTROL.md, `TOOLS`, `tests/mcp_smoke.py`.
- [x] `tests/x11_client`: a minimal X client on `src/x11`. It sets title and class, draws a known
      pattern with PutImage, and prints key and button events to stdout.
- [x] Integration tests: golden screenshot of the X client in a frame; click and `type_text`
      events (X keycode = evdev keycode + 8); no key repeat; `close` through `WM_DELETE_WINDOW`;
      `wait_for_window` by title and app_id; pid in `get_state`.

Notes on what was built (`src/server/xwm_window.odin`):

- Every top-level X window gets a record at CreateNotify (override-redirect ones too, for 9.8).
  A Window exists only while the X window is managed: from MapRequest to UnmapNotify. An
  unmap is an ICCCM withdrawal, so the Window goes away; a new MapRequest makes a new Window
  with a new id (GTK on Wayland does the same when it hides a window).
- The window is shown when it is paired, its surface has content, and the properties asked for
  at MapRequest have arrived (a GetInputFocus after them marks the end of the batch). Title,
  frame (`_MOTIF_WM_HINTS`) and size hints are therefore known before the cascade places it,
  whichever of the X and Wayland connections is read first.
- The managed-window atoms are a second enum (`Xwm_Win_Atom`), interned before the root setup,
  so `xwm.odin` changes stay small. Also implemented: `WM_CHANGE_STATE` (iconify),
  `_NET_CLOSE_WINDOW`, `_NET_FRAME_EXTENTS`, `_NET_WM_STATE_FOCUSED`/`_HIDDEN`, and giving the
  X focus back when a client moves it to another top-level window.
- When a Wayland window (or nothing) is focused, the X focus is set to None.
- `_NET_WM_STATE_FULLSCREEN` is ignored: there is no fullscreen state for Wayland windows
  either (`xdg_toplevel.set_fullscreen` is a no-op). It can come with fullscreen support.
- BadWindow errors are logged only with `--debug`: they are the normal race of a client
  destroying a window while our requests are on the way.
- `tests/x11_client` got `--drag-move` (sends `_NET_WM_MOVERESIZE` on a left press) to test
  client-requested moves.

#### 9.7 Clipboard bridge (CLIPBOARD only)

PRIMARY is not bridged, because there is no primary-selection protocol on the Wayland side.

- [x] X owner to Wayland: XFixes selection events → an X11 `Data_Source` with the mapped mime
      types → ConvertSelection on `receive` → async write to the fd.
- [x] Wayland owner to X: SetSelectionOwner on a hidden XWM window → on SelectionRequest, read
      from the Wayland source through a pipe (async) → ChangeProperty + SelectionNotify.
- [x] `TARGETS`, and the mapping `UTF8_STRING`/`STRING`/`TEXT` ↔ `text/plain;charset=utf-8`/`text/plain`.
- [x] INCR transfers in both directions.
- [x] `clipboard_get` and `clipboard_set` work while an X app owns the selection.
- [x] Integration tests: X client → `clipboard_get`, `clipboard_set` → X client, X ↔ Wayland
      test client.

Notes (as built, `src/server/xwm_selection.odin`):
- All text types are UTF-8 on the Wayland side: `text/plain;charset=utf-8`, `text/plain`,
  `UTF8_STRING` and `TEXT` map to the best text target of the X owner (`UTF8_STRING`, else
  `STRING` converted from Latin-1, else `TEXT`). The `STRING` mime is the raw Latin-1 target.
  X targets and Wayland mime types that contain `/` pass through unchanged. `MULTIPLE` is refused.
- X to Wayland transfers use a pool of 8 properties on a hidden XWM window (more wait in a
  queue). Every transfer times out 5 s after its last progress.
- Our own XFixes notifications are ignored, and a TARGETS reply is dropped if the owner changed
  in between, so ownership never bounces between X and Wayland.
- INCR to an X requestor selects PropertyChange on its window and restores the mask after.
  `xsel_base_event_mask` returns 0 for now; 9.6 must return the mask the XWM keeps on managed
  windows there.
- `tests/test_client` got `--copy TEXT` (a Wayland source) and `--paste print` for the tests.
  A manual check with xterm waits for 9.6 (input to X windows).

#### 9.8 Override-redirect windows

- [x] Override-redirect X windows (menus, tooltips, dropdowns) go into the overlay list at their
      X position. They never take focus and get no frame or taskbar button.
- [x] Test: the X client opens an override-redirect window; golden screenshot; clicks reach it.
- [x] A click outside an open X menu closes it. X apps grab the pointer while a menu is open,
      but Xwayland only sees events on its own surfaces. While an override-redirect window
      typed as a menu, dropdown or combo (`_NET_WM_WINDOW_TYPE`) is open, a press outside all
      Xwayland surfaces goes to the menu's surface; X delivers it to the grabbing app, which
      closes the menu. Tooltips are not menus, so they never swallow clicks. (`src/x11` gained
      GrabPointer/UngrabPointer for the test client's `--popup-menu`.)

#### 9.9 Compatibility and docs

- [x] Compatibility matrix: xterm, gtk3-demo with `GDK_BACKEND=x11`, a Qt app on xcb. Then run
      the existing Wayland matrix again with `--xwayland` to confirm that no app changes backend.
- [x] COMPATIBILITY.md: X11 rows and known limitations (see below). Remove "No Xwayland".
- [x] Found while testing: a window resized right before its MapRequest (GTK dialogs, zenity)
      was managed with its creation size (1x1), because the ConfigureNotify came after the
      MapRequest. Pass-through ConfigureRequests now update the recorded geometry at once.
- Not done: `_GTK_FRAME_EXTENTS` (the shadow margin of GTK client-side decorations on X11) is
  not read, so such windows' `content` includes the shadow. Only matters for GTK apps forced
  onto X11; documented in COMPATIBILITY.md.
- [x] X apps can open windows larger than the screen (gtk3-widget-factory: 1366x741 on a
      1280x800 screen): Wayland apps get `configure_bounds`, X apps nothing. Decided with the
      user: no clamping (an app that does not fit, does not fit; its minimum size is respected);
      instead the default screen is now 1920x1080, where most apps fit.
- [x] README, USAGE.md, `.claude/skills/autode/SKILL.md`, the `MCP_INSTRUCTIONS`, and the
      "Planned for later" list in AGENTS.md.

### Known limitations to document

- Xwayland needs `xkbcomp` at run time to compile the keymap.
- The first X app starts a few hundred milliseconds later, because Xwayland starts lazily.
- No glamor: X OpenGL apps render in software.
- No PRIMARY selection, no drag-and-drop between X and Wayland.

### Done when

- `autode run --xwayland` runs xterm and the X test client. They can be moved, resized,
  focused, typed into, closed and screenshotted like Wayland windows, with byte-identical
  screenshots between runs.
- Copy and paste work between X apps, Wayland apps and the automation API.
- Without `--xwayland`, the behavior and all existing goldens are unchanged.
- `./build.sh && ./build.sh test` passes with and without Xwayland installed (X tests skip).
