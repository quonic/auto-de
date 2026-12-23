# Auto DE — Project Plan

> Status (2026-12-02): milestones 1–10 implemented, including Xwayland
> ([Milestone 9](#milestone-9-xwayland)) and HiDPI with integer and fractional output scale
> ([Milestone 10](#milestone-10-hidpi)). See README.md and docs/COMPATIBILITY.md.

## Context

Auto DE is a Wayland compositor and minimal desktop environment for one job: running GUI applications under automation. A script (CLI / JSON socket) or an AI agent (MCP) must be able to:
- drive the keyboard and mouse,
- see the screen (screenshots and video),
- understand what's on screen (windows and DE elements as structured data).

It is not a daily-driver DE. It only has the features automated testing needs. The look is Win95/2000-style: teal desktop, bottom taskbar with a Start button, beveled gray windows with blue title bars. High contrast, always text-labeled, no ambiguity, so agents can identify UI easily. Original artwork, no copied logos.

Repo today: only `README.md`.

### Decisions (confirmed with the user)
- **Language: Odin** (`dev-2026-11` installed at `~/Odin`). Odin core already provides `core:image/png` (writer), `core:compress/deflate`, `core:encoding/json|xml|ini|base64`, and `core:sys/linux` (socket, sendmsg/recvmsg + SCM_RIGHTS, epoll, timerfd, signalfd, mmap, memfd). **Target: zero linked C libraries** beyond what the Odin runtime itself needs. Relaxed on 2026-12-23: packages from Odin's `vendor:` collection are allowed; other C libraries are not.
- **Wayland protocol: pure Odin.** We write our own wire layer plus a code generator from protocol XML. No libwayland.
- **Backends in v1: headless** (CI) **+ nested** (runs as a window inside the user's desktop for live watching). No DRM/KMS.
- **Video:** pipe raw frames to `ffmpeg` (runtime-optional, never linked). Without ffmpeg, write a `.y4m` file or a PNG sequence.
- **Client support:** native Wayland over wl_shm **and** GPU clients over linux-dmabuf.
  - **Zero-dependency dmabuf approach:** advertise only `DRM_FORMAT_MOD_LINEAR` (ARGB8888/XRGB8888/ABGR8888/XBGR8888) through linux-dmabuf v4 feedback, with main_device = `/dev/dri/renderD128` (its `dev_t` comes from `stat`). Clients with a Mesa Vulkan driver loaded get device 0 instead, so that Mesa copies their frames to memory the CPU can map (`dmabuf_device_for`).
  - Composite by `mmap`ing the dmabuf fd and bracketing reads with `DMA_BUF_IOCTL_SYNC`, which also waits on implicit fences. No GBM/EGL.
  - Fallback for tiled-only drivers is out of scope: those clients can use `LIBGL_ALWAYS_SOFTWARE=1`, where Mesa's swrast renders through wl_shm.
- **Out of scope for v1:** Xwayland (now milestone 9), DRM/KMS on real hardware, multi-output, HiDPI/fractional scale (now milestone 10), AT-SPI accessibility trees, IME/text-input.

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
  viewporter.xml cursor-shape-v1.xml single-pixel-buffer-v1.xml xwayland-shell-v1.xml
  xdg-output-unstable-v1.xml primary-selection-unstable-v1.xml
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
- wl_data_device and primary-selection: clipboard and primary selection between apps and set/get through automation. Drag-and-drop between Wayland apps (version 3: actions, icons, finish) and `drop` from automation (`dnd.odin`).
- Output: one or more wl_outputs in one logical space, 60 Hz, added, removed and changed from the control API (Milestone 11). Scale 1 to 4, integer or fractional (Milestone 10), per output (11.6).

**Input**
- No libinput. All input is either injected by automation or forwarded from the host (nested mode).
- Keyboard: a static US keymap (`assets/keymap_us.xkb`, generated once with `xkbcli compile-keymap --layout us` and committed) sent through memfd. The compositor tracks modifier state itself (Shift/Ctrl/Alt/Super/Caps/Num) and sends `wl_keyboard.modifiers`.
- `type_text` maps ASCII → (evdev keycode, shift). Other characters use the keymap-swap trick: the US keymap plus up to 13 spare keys (XKB keycodes <= 255 without symbols, so Xwayland can use them), each bound to one character's keysym. The new keymap is a job step, sent to all keyboards right before the first key that needs it (`plan_typing`, `seat_set_extra_keys`).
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
- Clipboard: `clipboard_get{primary?}`, `clipboard_set{text, primary?}`.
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
10. **HiDPI:** integer and fractional output scale, with a logical coordinate space for the WM and the control API. See [Milestone 10](#milestone-10-hidpi).
11. **Multiple outputs:** several virtual outputs in one global logical space, hotplug, a scale per output, and nested views with one resizable host window per output. See [Milestone 11](#milestone-11-multiple-outputs).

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

#### 9.7 Clipboard bridge

PRIMARY was added later, together with the primary-selection protocol on the Wayland side.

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
- [x] `_GTK_FRAME_EXTENTS` (the shadow margin of GTK client-side decorations on X11), added
      later: it is advertised in `_NET_SUPPORTED`, and the margin is not part of `content`.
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

### Done when

- `autode run --xwayland` runs xterm and the X test client. They can be moved, resized,
  focused, typed into, closed and screenshotted like Wayland windows, with byte-identical
  screenshots between runs.
- Copy and paste work between X apps, Wayland apps and the automation API.
- Without `--xwayland`, the behavior and all existing goldens are unchanged.
- `./build.sh && ./build.sh test` passes with and without Xwayland installed (X tests skip).

## Milestone 10: HiDPI

Goal: a session can run at an output scale above 1 (integer such as 2, or fractional such as
1.25, 1.5, 1.75). Apps render at that scale, as they do on a real HiDPI screen. Tests can find
HiDPI bugs (blurry text, wrong sizes, wrong click positions) with byte-identical screenshots.

### How it works

There are two coordinate spaces:

- **Logical:** the window manager, the shell layout, input and the control API. `--size` is
  the logical size. A window at (32, 32) with a size of 640x480 has these values at every scale.
- **Physical:** the framebuffer, screenshots, recordings and the nested host buffer. The
  physical size is the logical size multiplied by the scale.

Only the render pass, the capture paths (screenshot, recording, `wait_for_change`) and the
nested backend use physical pixels. All other code stays logical, so most of the compositor
does not change.

```
logical (WM, shell layout, input, control API)
   │  phys(): integer math, scale stored as 120ths
   ▼
physical framebuffer ──► screenshot / recorder / wait_for_change / nested host buffer
   ▲
client buffers: buffer_scale N, or a viewport plus wp_fractional_scale_v1
```

The scale is stored as an integer in 120ths (`scale120`: 1 = 120, 1.5 = 180, 2 = 240), the
same unit as wp_fractional_scale_v1. The conversion uses integer math only, so the result does
not depend on floating-point rounding:

- `phys(v) = (v * scale120 + 60) / 120` (round half up).
- A logical rect maps through its two edges: `[phys(x), phys(x + w))`. Adjacent shell
  elements therefore tile with no gaps and no overlaps.
- A client surface is placed at `phys(x)`. Its physical size is `phys(w)` x `phys(h)`, which
  is the buffer size that wp_fractional_scale_v1 tells the client to use. When the buffer size
  is equal to the physical size, the surface is copied 1:1 with no resampling. This is the
  sharp path that HiDPI-aware apps get.
- The cascade positions (32 + n·24) map to whole physical pixels at 1.25, 1.5, 1.75 and 2.

### Decisions (confirmed with the user)

- **Integer and fractional scale.** Integer scale is built first, then fractional scale is
  added in a later package. Most real HiDPI bugs show up at fractional scales.
- **The control API uses logical coordinates.** `get_state` geometry, element bounding boxes,
  `mouse_*` x/y, `region` parameters and `move`/`resize` keep the values they have at scale 1.
  Scripts written at scale 1 keep working. `mouse_*` already accepts fractional x/y
  (`param_f64`), so a script can address one physical pixel.
- **Screenshots are physical.** A full screenshot at scale 2 of a 1920x1080 session is
  3840x2160. The reply's `scale` is the number of image pixels per logical pixel (2 here, or
  2 × the requested downscale). The rule that agents use today stays correct:
  `screen x = x + image_x / scale`.
- **X11 apps: magnified first, native later.** First, Xwayland sees a scale-1 output of the
  logical size and the compositor magnifies X windows (pixelated, but correct and
  deterministic). Later, an opt-in native mode lets X apps render sharp at physical size
  (package 10.6). Rootless Xwayland has no `-hidpi` mode (`-hidpi` works only rootful).
- **The scale can change while the session runs** (`set_scale`), as a late package. Startup
  options come first. Tests can then check how an app handles a live scale change.

### Design decisions (proposed in this plan)

- **The shell is the scale-1 desktop, magnified.** Shell primitives (rects, bevels, gradients,
  patterns, glyphs, the software cursor) take logical coordinates and map each logical pixel
  through `phys()`. At scale 2 the desktop is pixel-doubled: the Win95 look stays sharp and the
  bitmap font needs no second size. At fractional scales some glyph strokes are 1 px wide and
  some are 2 px wide. This is legible and deterministic, and it is a documented limitation.
  At scale 1 the output must be byte-identical to today (a fast path when `scale120 == 120`).
- **Resampling of client buffers:** 1:1 copy when the sizes match. Nearest-neighbour when the
  buffer is magnified (a scale-1 app on a scale-2 output looks pixel-doubled, like the shell).
  Area average in integer fixed-point when the buffer is reduced (for example GTK3, which
  renders at scale 2 on a 1.5 output). Area average is deterministic and is easier to read
  than nearest-neighbour when an image is reduced.
- **`wl_output.scale` is `ceil(scale)`.** Integer-only clients (GTK3, older Qt) render at 2 on
  a 1.5 output, and the compositor reduces their buffers. `wl_output.mode` is the physical size.
  `wl_output.geometry` keeps the physical size in mm of a 96 dpi logical screen: a HiDPI screen
  is the same size, with more pixels.
- **MCP screenshots default to the logical size.** At scale > 1, the `screenshot` tool uses a
  default downscale of `1 / scale` (area average), so the image size matches the coordinates
  the agent clicks, and the token cost stays the same as at scale 1. An agent can ask for
  `scale: 1` to get the full physical image. `autode ctl screenshot` keeps the full physical
  image by default.
- **The host's scale variables are removed for launched apps.** `GDK_SCALE`, `GDK_DPI_SCALE`,
  `QT_SCALE_FACTOR`, `QT_SCREEN_SCALE_FACTORS`, `QT_AUTO_SCREEN_SCALE_FACTOR` and
  `ELM_SCALE` are removed from the inherited environment, so the host's settings do not change
  the result. `launch{env}` can still set them explicitly.

### Work packages

Each package is one PR. 10.1 is a refactor: all goldens stay byte-identical. Each PR updates
the docs for what it adds (CONTROL.md, USAGE.md, COMPATIBILITY.md, `TOOLS` and
`MCP_INSTRUCTIONS` in `src/mcp.odin`) and passes `./build.sh && ./build.sh test`.

```
10.1 scale model ─► 10.2 integer scale ─┬─► 10.3 xdg_output + Xwayland ─┐
                                        │                               ├─┬─► 10.5 set_scale ─────┐
                                        └─► 10.4 fractional scale ──────┘ └─► 10.6 X native mode ─┴─► 10.7 compat + docs
```

10.3 and 10.4 do not depend on each other and can be done in parallel. 10.5 and 10.6 need both,
and can also be done in parallel.

#### 10.1 Scale model and render canvas (refactor)

- [x] `srv.scale120` (always 120 in this package), `srv.phys_w`/`srv.phys_h`, and the
      helpers `phys(v)`, `phys_rect(r)` (edge mapping) and `phys_size(w, h)`. Unit tests: rects
      tile with no gaps at 1.25/1.5/1.75/2, and rounding is half up.
- [x] `render.Canvas` (`Image` + `scale120`). The shell primitives (`fill_rect`, `stroke_rect`,
      `draw_bevel`, gradients, `draw_pattern`, `draw_text`, caption buttons, cursors) take a
      canvas and logical coordinates. The fast path at 120 is the code of today.
- [x] The framebuffer is `phys_w` x `phys_h`. `render_frame` places surfaces at `phys(x)`.
      `draw_surface` chooses the destination size with `phys_size`.
- [x] Screenshot, recorder and `wait_for_change` convert logical areas (window frame,
      `region`) to physical areas with `phys_rect` in one helper.
- [x] The nested backend uses the physical size for its buffers (equal to the logical size here).

Done when: no behavior change, all goldens are identical, and no code outside the render pass,
the capture paths and `nested.odin` reads `srv.fb` size or uses physical pixels.

Notes on what was built:

- The integer math is in `src/render/canvas.odin` (`to_phys(v, scale120)`,
  `to_phys_rect(r, scale120)`), so the canvas and the server share one implementation. The
  server helpers `phys`, `phys_rect`, `phys_size`, `set_scale120`, `screen_rect`,
  `screen_canvas`, `capture_rect` and `capture_canvas` are in `src/server/scale.odin` and use
  `srv.scale120`. `phys` uses floor division, so negative coordinates (windows partly off
  screen) also round half up and the mapping stays monotonic.
- `render.Canvas` has a physical origin (`ox`, `oy`) as well. A screenshot or a recording
  frame is a crop of the framebuffer; the cursor is drawn into it at its logical screen
  position through a canvas whose origin is the crop position (`capture_canvas`).
- `fill_rect` and `stroke_rect` are overload groups: a canvas with logical coordinates, or an
  `Image` with physical pixels (`image_fill_rect`, `image_stroke_rect`; used by `render_frame`
  for the desktop background and by tests).
- New primitive `draw_checker` for the active taskbar button, which wrote framebuffer pixels
  directly. Its pattern is the same as before (relative to the rect's x).
- `draw_surface` and `draw_surface_tree` take a canvas and a logical position; the clip
  parameter is gone (it was always the whole image).
- The canvas fast path at 120 is in `canvas_rect` (a translation), `draw_text` and
  `draw_checker`. The other primitives are built on `fill_rect` and need no fast path of their
  own. The general path maps every logical pixel through its edges; unit tests at 1.25, 1.5,
  1.75 and 2 compare every primitive with an edge-mapped magnification of the scale-1 image.
- `capture_rect(area, clip = true)`: a recording of a window is not clipped (it can move, the
  parts outside the screen are black). The recorder keeps the physical area. The
  `record_start` reply has the logical `x`, `y` and the physical frame `width`, `height` (the
  video size); these are the same at scale 1. 10.2 can revisit this.
- Waits keep logical regions and convert them when they hash (10.5 needs this).
- Not changed: `wl_output` (geometry, mode) still uses the logical size; that is 10.2.
- Verification: the Odin nightly `dev-2026-12` writes a different zlib header byte (FLEVEL) in
  `core:image/png`, so every committed golden PNG differs from new output by that one byte
  (the pixels are equal). Goldens were not updated in this package. Output of this package was
  compared byte for byte with output of the base commit built by the same compiler: all
  goldens, plus screenshots with the cursor, `region` and `window_id` screenshots, a
  downscaled screenshot, the first frame of window and region recordings, and a view-only
  nested session with its cursor.

#### 10.2 Integer scale

- [x] `--scale N` and `[session] scale = N`. Accepted: 1 ≤ N ≤ 4. Here only integers; a
      fractional value gives the error `fractional scale not supported yet`. Usage text,
      USAGE.md. The ready line adds `scale=N` when the scale is not 1.
- [x] `wl_output`: `scale`, physical `mode`, geometry in mm from the logical size.
- [x] `wl_surface.enter` for every surface that becomes visible on the output: toplevels
      (today), popups, subsurfaces, overlays and cursor surfaces. GTK3 chooses its scale from
      the outputs its surface entered.
- [x] `wl_surface.preferred_buffer_scale` (wl_surface v6; we advertise wl_compositor v6
      already) and `preferred_buffer_transform` (normal), sent with the first enter.
- [x] Compositing: 1:1 copy when the buffer size is equal to the physical size, else
      nearest-neighbour (`blit_scaled`). A scale-1 client on a scale-2 output is pixel-doubled.
- [x] The shell and the software cursor at scale 2 through the canvas (pixel-doubled).
      Client cursor surfaces follow their buffer scale; cursor-shape bitmaps are magnified.
- [x] `get_state.output` adds `scale` (number), `physical_width` and `physical_height`.
      `width`/`height` stay logical.
- [x] Screenshot reply `scale` = output scale × requested downscale. The `scale` parameter
      stays a downscale factor in (0, 1] of the physical image. MCP default `1 / scale` (see
      above). Update the `MCP_INSTRUCTIONS` text about coordinates.
- [x] Recordings are physical size. The `region` is logical.
- [x] Nested: the host window keeps the logical size. The host buffer is physical, with
      `wl_surface.set_buffer_scale(scale)`. Host pointer coordinates are logical already.
- [x] Remove the host scale variables from the environment of launched apps (see above).
- [x] Xwayland, for now: the Xwayland client sees `wl_output` scale 1 and the logical size as
      its mode, so X apps behave as at scale 1 and are magnified (per-client output events,
      based on the global filter from 9.3).
- [x] `tests/test_client`: `--scale N` (sets `buffer_scale N`, draws its pattern at N×) and
      prints `enter`, `preferred_buffer_scale` and the output scale it gets.
- [x] Integration tests at scale 2: golden of the desktop with a scale-1 client (magnified) and
      a scale-2 client (1:1); `get_state` values are logical; a `mouse_click` at a logical
      point arrives at the expected surface-local position; screenshot reply `scale` is 2;
      `region` screenshot and `wait_for_change` with a logical region. All scale-1 goldens stay
      identical. `tests/mcp_smoke.py`: screenshot at scale 2 (default logical size, `scale: 1`
      gives the physical size).

Notes on what was built:

- `parse_scale` (`src/server/config.odin`) is shared by `--scale` and `[session] scale`;
  values outside 1 to 4 fail with `scale must be from 1 to 4`. `--scale` wins over the config.
  `autode mcp` passes `--scale` on.
- `client_buffer_scale(client)` (`scale.odin`) is the integer scale a client is told to render
  at: `ceil(scale)`, and 1 for Xwayland. It is used by `wl_output.scale` and
  `preferred_buffer_scale`. `bind_output` sends Xwayland the logical size as its mode; the
  other clients get the physical mode. `wl_output` events now follow the bound version
  (`scale`/`done` from v2, `name`/`description` from v4).
- `surface_enter_output(s)` (`scale.odin`) sends `wl_surface.enter` once per surface, with
  `preferred_buffer_scale` and `preferred_buffer_transform` (v6) the first time, and descends
  into subsurfaces. Called when a toplevel maps, a popup maps, an X override-redirect window
  is shown or paired, a subsurface is added to a parent that entered, and a surface becomes
  the cursor. A `wl_output` bound later is entered by the client's surfaces that entered.
  There is no `leave` (one output).
- Compositing, the shell, the software cursor and client cursor surfaces needed no change
  after 10.1 (`draw_surface` already chooses 1:1 or nearest-neighbour by size).
- Screenshots: the control method has a new parameter `logical: true` (downscale to the
  logical size); the MCP tool sends it when the agent gives no `scale`, so the MCP side needs
  no session state. At output scale 1 the downscale stays `scale_nearest` (byte-identical
  to before); at a larger scale it is the new `render.scale_area`, an exact integer area
  average for any factor in (0, 1] (10.4 can build `blit_scaled_area` on its `area_taps`).
- The `record_start` reply has `scale` (video pixels per logical pixel) besides the logical
  `x`, `y` and the physical `width`, `height`.
- Nested: `set_buffer_scale(N)` on the host surface; the host must have `wl_compositor` v3
  (else an error at startup).
- `test_client --scale N` draws the same logical pattern plus a 1-physical-pixel checkerboard
  in the red quadrant, so a golden shows whether the buffer was copied 1:1. It binds
  `wl_compositor` v6 and `wl_output` and always prints `output_mode`, `output_scale`,
  `surface_enter` and `preferred_buffer_scale`.
- Golden `scale2_desktop.png`: checked pixel by pixel, the whole screen is exact 2x2 blocks
  except the 16x16 logical checkerboard of the scale-2 client (1 px alternation).
- Found on the way (separate commit): a session never rendered its first frame until
  something damaged the screen, so a session with no clients was black (also in a view-only
  `--nested` window). The `desktop_empty` golden had recorded that black image since
  milestone 2; it now shows the desktop.

#### 10.3 xdg_output and Xwayland at scale > 1

- [x] Vendor `xdg-output-unstable-v1.xml`, add it to `PROTOCOLS`, `./build.sh gen`.
- [x] `zxdg_output_manager_v1` v3: logical position (0, 0), logical size, name and
      description, `done` through `wl_output.done` (v3 rule).
- [x] Verify with Xwayland 24.1 that a rootless X root is the logical size at scale 2 (with
      the scale-1 per-client output from 10.2), and that RandR reports the logical size. X
      windows, override-redirect windows and `_NET_WM_MOVERESIZE` land on the correct logical
      positions.
- [x] Integration test (skipped without Xwayland): `x11_client` at scale 2, golden (magnified),
      click and key events arrive at the correct X coordinates.

Notes on what was built:

- `src/server/xdg_output.odin`. Every client, Xwayland included, gets the logical position
  (0, 0) and the logical size (`xdg_output_logical_size(client)`, the hook for 10.6), and the
  name and description of `wl_output`. The events end with `xdg_output.done` for v1/v2 and
  with `wl_output.done` for v3 (none when the `wl_output` is v1, which has no `done`).
  The xdg_outputs are kept in `xdg_outputs` (with their `wl_output` in `data`), so 10.5 can
  send them again with `xdg_output_send`.
- Xwayland 24.1.15 binds `zxdg_output_manager_v1` and sizes its X screen from
  `logical_size`, not from the `wl_output` mode: with a test value of 600x400 for Xwayland
  only, `xdpyinfo` showed `dimensions: 600x400` and `xrandr` `current 600 x 400`. With the
  real value at `--size 640x480 --scale 2`: `xdpyinfo` `dimensions: 640x480 pixels
  (169x127 millimeters)`, `resolution: 96x96 dots per inch`; `xrandr` `current 640 x 480`,
  `AUTODE-1 connected 640x480+0+0 ... 169mm x 127mm`, mode `640x480` current and preferred.
  `wayland-info` (a Wayland client) shows mode 1280x960, scale 2 and xdg_output
  `logical_width: 640, logical_height: 480`.
- No XWM change was needed: X coordinates are logical at scale 2, so managed windows,
  override-redirect windows and `_NET_WM_MOVERESIZE` work as at scale 1.
- `x11_client` prints `screen W H` (the root size) as its first line.
- Integration test "X windows at output scale 2": root 640x480; RandR (when `xrandr` is
  installed); the window at the cascade position (`configure 320 240 20 39 synthetic`, logical
  `get_state`); a click at logical (100, 100) arrives at X (80, 61); `type_text`; `move`;
  `_NET_WM_MOVERESIZE` sent at the logical root position and moving the window by the
  logical drag distance; an override-redirect popup at X (300, 400) drawn at physical
  (600, 800) and hit by a click at logical (320, 420). Goldens `scale2_x11_window` (exactly
  `x11_client_window` pixel-doubled, checked pixel by pixel) and
  `scale2_x11_override_redirect`.

#### 10.4 Fractional scale

- [x] Vendor `fractional-scale-v1.xml` (staging), add it to `PROTOCOLS`, `./build.sh gen`.
- [x] `wp_fractional_scale_manager_v1` v1: `get_fractional_scale` → `preferred_scale(scale120)`,
      sent at once and again when the scale changes. `fractional_scale_exists` error.
- [x] `--scale` accepts fractional values. The value is rounded to the nearest 1/120; the
      effective value is in `get_state.output.scale`. `wl_output.scale` and
      `preferred_buffer_scale` are `ceil(scale)`.
- [x] `render.blit_scaled_area`: area average in integer fixed-point, used when a buffer is
      reduced. Unit test: the same input gives the same bytes; a 2:1 reduction of a pattern
      gives exact averages.
- [x] The shell at fractional scales through the canvas (uneven strokes, see above).
- [x] Nested at a fractional scale: the host surface gets a `wp_viewport` with the logical
      size as its destination. If the host has no `wp_viewporter`: error
      `nested fractional scale needs wp_viewporter on the host`.
- [x] `tests/test_client --fractional`: binds wp_fractional_scale_v1 and wp_viewporter,
      renders at the preferred scale into a buffer of `phys_size`, sets the viewport
      destination to its logical size, and prints `fractional_scale 180`.
- [x] Integration tests at 1.5: golden with a fractional client (1:1, sharp), a scale-2 client
      (reduced) and a scale-1 client (magnified); the same run twice gives byte-identical PNGs.

Notes on what was built:

- The protocol is in `src/server/fractional.odin`. `Surface.fractional` holds the
  `wp_fractional_scale_v1`, so the list of objects is `srv.surfaces`.
  `fractional_scale_send_all()` resends `preferred_scale` to every surface that has one (for
  10.5 `set_scale`); `client_scale120(client)` is the value: `srv.scale120`, and 120 for
  Xwayland (X apps are magnified, like `client_buffer_scale`).
- `draw_surface` chooses: 1:1 when the buffer is `phys_size` (no viewport source); the area
  average (`render.blit_scaled_area`) when the source is at least the destination size on both
  axes and is whole pixels inside the buffer; else nearest-neighbour. A buffer reduced on one
  axis and magnified on the other, or a fractional viewport source, stays nearest-neighbour.
  At scale 1 the only change is that a buffer or viewport source larger than its destination
  (buffer scale 2 on a scale-1 output, a viewport that reduces) is now area-averaged instead of
  nearest; no golden had such a surface, and all goldens are unchanged.
- `blit_scaled_area` and `scale_area` share one row helper (`area_row`); `scale_area` gives
  the same bytes as before (the scale-2 golden and the MCP smoke test are unchanged).
- `parse_scale` accepts any value from 1 to 4 and rounds it to 1/120 (`1.5004` is 1.5).
  `[session] scale` too.
- Nested at a fractional scale: no `set_buffer_scale`; the host surface gets a `wp_viewport`
  with the logical size as destination (the `wl_compositor` v3 check is for integer scales
  only). Checked by hand inside an autode host at 1.5: a host screenshot of the nested window
  equals the nested session's own screenshot except for the nested cursor (1:1). The error
  without `wp_viewporter` on the host is not tested (autode always has it).
- `test_client --fractional` maps buffer pixel `b` to logical pixel `(b * 120 + 59) / s120`
  (the exact inverse of `phys`), so its pattern edges are the shell's edges. It redraws when
  `preferred_scale` changes after the first frame (10.5 can test this).
- Golden `scale15_desktop.png`: checked pixel by pixel with an independent decoder: the
  fractional client is an exact 1:1 copy (1 px checkerboard), the scale-2 client is the exact
  4:3 integer area average of its buffer, the scale-1 client is the nearest-neighbour
  magnification. The integration test runs the session twice (`--scale 1.5` and `1.5004`) and
  compares the two screenshots byte for byte.

#### 10.5 `set_scale`

- [x] Control method `set_scale{scale}` and MCP tool `set_scale`. It sets `scale120`, sizes
      the framebuffer again, sends `wl_output` `scale`/`mode`/`done` and the `xdg_output`
      events, `preferred_buffer_scale` and `preferred_scale` to all surfaces, and damages all.
      Window positions and sizes do not change (they are logical).
- [x] Nested: make the host buffers again; the host window keeps its logical size.
- [x] Refused while a recording runs (`cannot change scale while recording`): the frame
      size of the video cannot change. In X native mode (10.6), refused with
      `cannot change scale in X native mode` (added when 10.6 was stacked on 10.5).
- [x] Waits that are running keep their logical regions. A `wait_for_change` that is running
      fires, because every pixel changes.
- [x] Tests: `set_scale` 1 → 2 → 1.5 with the test client in `--scale` and `--fractional`
      modes; the client prints the new scales; goldens after each change; `get_state` values
      stay logical. CONTROL.md, `TOOLS`, `tests/mcp_smoke.py`.

Notes on what was built:

- `method_set_scale` and `change_scale` are in `src/server/scale.odin`. `set_scale` takes a
  number (`param_f64`) and validates it with `scale120_from_f64` (`config.odin`, now shared
  with `parse_scale`), so the errors are those of `--scale`. The current scale is a no-op that
  answers ok (also during a recording). The reply is `{scale, physical_width,
  physical_height}`.
- `output_send_mode(obj, client)` (`server.odin`) is the mode and scale part of `bind_output`
  (with the Xwayland branch), so `bind_output` and `set_scale` share it.
  `outputs_send_scale_change()` sends to every bound `wl_output` its mode and scale, then the
  events of its `xdg_output`s (`xdg_output_send`), then `wl_output.done` (from v2; not again
  when a v3 `xdg_output` sent it).
- `preferred_buffer_scale` is sent again only when `client_buffer_scale` changes for that
  surface (1.5 → 2 keeps 2), and only to surfaces that entered the output (v6). Then
  `fractional_scale_send_all()` and `damage_all()`.
- Nested: `nested_check_scale` (the checks of `nested_init`; `set_scale` answers with the
  same error text before it changes anything), `nested_set_surface_scale` (buffer scale, or a
  `wp_viewport` kept in `nested.viewport`, destroyed again at an integer scale) and
  `nested_rebuild` (destroys the old buffers and their mapping, makes new ones, forces a
  present). Checked by hand: with host and nested at the same scale (2, 1.5, 1, then 2
  again), a host screenshot of the nested window equals the nested session's own screenshot
  with its cursor, 0 pixels differ.
- Waits needed no change: `wait_for_change` hashes the physical area, which changes with the
  scale, so a running one fires (tested).
- `test_client --auto-scale`: `--scale` that follows `preferred_buffer_scale` and draws again.
  It always sets the buffer scale, also 1.
- Tests: a session at 1 with a scale-1 and a scale-2 client; after `set_scale 2` the screen
  is byte-identical to the existing golden `scale2_desktop` (started with `--scale 2`), and
  after adding the fractional client and `set_scale 1.5` it is byte-identical to
  `scale15_desktop`. So no near-duplicate goldens. New golden `set_scale_back_to_1` after
  `set_scale 1` with an auto-scale client (it drew at 2, then at 1: no checkerboard). Also:
  client events after each change, `get_state` and screenshot sizes, unchanged geometry and
  click positions, errors, the no-op, the recording refusal, and nested 2 → 1.5 → 1 inside
  a scale-2 host (a new frame each time, logical window size). `tests/mcp_smoke.py`: 1.5 → 2.
- Not done here: the refusal in X native mode (10.6 is built in parallel). It belongs in
  `method_set_scale`, next to the recording check.

#### 10.6 X native mode (opt-in)

Sharp X apps, the way KWin does it. Off by default; `[session] xwayland_scale = native` or
`--xwayland-native`.

- [x] The Xwayland client sees `wl_output` scale 1 and the physical size; `xdg_output` gives
      the physical size too. The X root is physical.
- [x] Surfaces of the Xwayland client count as buffer scale `scale` (physical buffer, logical
      size = buffer size / scale). At fractional scales the size uses `phys_size` in reverse.
- [x] The XWM converts at its boundary: ConfigureWindow and synthetic ConfigureNotify
      (logical → X), ConfigureRequest, override-redirect positions, `WM_NORMAL_HINTS`,
      `_NET_WM_MOVERESIZE` and `_NET_FRAME_EXTENTS` (X → logical, and back).
- [x] `Xft.dpi: 96 × scale` in the `RESOURCE_MANAGER` property of the root, so GTK and Qt
      X apps scale their content. Apps that do not read it render small (documented).
- [x] Tests: `x11_client` at scale 2 and 1.5 in native mode (sharp golden, events at physical
      X coordinates), plus the magnified mode unchanged.

Notes on what was built:

- `src/server/xwm_scale.odin`. `xwayland_native()` is the mode (the option, at any scale;
  10.5 `set_scale` refuses with it). `x_physical()` is true in native mode at a scale other
  than 1; every conversion is the identity otherwise, so native mode at scale 1 changes
  nothing. `get_state.xwayland.mode` is `magnified` or `native` (`""` when Xwayland is off).
  `[session] xwayland_scale = native | magnified`; any other value is a config error.
- Conversion rules: logical → X is `phys(v)` (positions and lengths, the frame extents per
  inset); X → logical is the new `render.to_logical(p)`, the smallest logical value whose
  `phys` is at least `p` (`ceil((120p - 60) / scale120)`). It is the exact inverse on the
  values `phys` gives, so `to_logical(phys(L)) == L` at every scale (unit test). A maximum size
  hint uses the largest logical value whose `phys` is at most it. X sizes that no logical size
  maps to (481 at 1.5) are changed on the next ConfigureWindow to `phys` of the next logical
  size (482, logical 321), with the synthetic ConfigureNotify, so the X size is always `phys`
  of the logical size and the frame fits it.
- Deviation, surfaces: instead of a buffer scale on the Xwayland surfaces, they are drawn by
  a separate path. `surface_size` maps their X size back with `to_logical` (for the WM and the
  frame), but they are drawn 1:1 at their *physical* X position (`draw_x_native`), hit tested
  in physical pixels, and the pointer goes to them as `pointer × scale - X position`
  (`surface_local`). So an override-redirect window at an X position no logical position maps
  to (301 at 1.5) is drawn exactly there, an odd-sized menu is never resampled, and X root
  coordinates of events equal the physical pointer position. X cursor images and hotspots are
  physical too. A managed window's X position is `phys` of its logical content position.
- `_NET_WM_MOVERESIZE`: the root position in the message is not used (the move starts at the
  pointer), so it needs no conversion; the test checks that the client sees the physical root
  position and that the window moves by the logical distance.
- `Xft.dpi`: in native mode the XWM reads `RESOURCE_MANAGER` of the root asynchronously,
  replaces or adds the `Xft.dpi` line (`xft_dpi_resources`, unit test) and writes it back
  before it takes `WM_S0`, so every X client sees it. The value is `round(96 × scale)`:
  192 at 2, 144 at 1.5.
- `x11_client` prints `xft_dpi N` (or `none`) as its second line and has `--checker` (a
  16x16 1-pixel checkerboard in the red quadrant).
- Integration tests "X native mode at output scale 2 / 1.5" (the 1.5 one through the config
  key): root, RandR and `Xft.dpi`; window, click, move, resize, `_NET_FRAME_EXTENTS`,
  `_NET_WM_MOVERESIZE`, minimum size hint, an odd X size, and override-redirect popups at
  physical positions. Goldens `native2_x11_window`, `native2_x11_override_redirect`,
  `native15_x11_window`, `native15_x11_override_redirect`: checked pixel by pixel against an
  independent rendering of the x11_client patterns, all X windows and popups are exact 1:1
  copies. The magnified tests and goldens are unchanged (they now also check `mode` and that
  no `Xft.dpi` is set).
- Checked by hand: KCalc (Qt 6 xcb) is fully scaled and sharp at 2 and 1.5; gtk3-demo on X11
  scales only its text (GTK 3 reads `Xft.dpi` for fonts), and is fully scaled with
  `GDK_SCALE=2 GDK_DPI_SCALE=0.5`; xterm scales Xft fonts, not core fonts. See
  COMPATIBILITY.md.

#### 10.7 Compatibility and docs

- [x] Compatibility matrix at 2 and 1.5: gtk3-demo (integer, reduced at 1.5), gtk4-demo
      (fractional), a Qt6 app (fractional), Chromium/Electron, Firefox, foot or alacritty,
      kitty; X apps magnified and native. Check text sharpness, click positions and popup
      positions.
- [x] COMPATIBILITY.md: a HiDPI section with rows and known limitations (below).
- [x] README (a scale-2 screenshot), USAGE.md (a HiDPI testing workflow), CONTROL.md,
      `.claude/skills/autode/SKILL.md`, `MCP_INSTRUCTIONS`, and remove HiDPI from "Planned for
      later" in AGENTS.md.

Notes on what was built:

- Matrix (COMPATIBILITY.md, "HiDPI"): gtk3-demo, adwaita-1-demo (GTK 4.24; gtk4-demo is not
  installed on the test machine), KWrite, Chromium 158, Visual Studio Code (Electron), Firefox
  161, Alacritty, kitty, and KCalc, gtk3-demo and xterm on X11 in both modes. foot is not
  installed. Every Wayland app that supports fractional scaling (GTK 4, Qt 6, Chromium,
  Electron, Firefox, Alacritty, kitty) renders a buffer of exactly `phys_size` with a viewport
  and is copied 1:1 at 1.5 and 2; GTK 3 uses buffer scale 2 and is reduced at 1.5. Clicks at
  logical positions and menus or popups were correct in every app at both scales. `set_scale`
  2 → 1.5 → 1 redraws GTK 4 and Qt 6 at once with the new buffer sizes.
- Found and fixed (separate commit): `wl_surface.set_input_region` was ignored. Firefox 161
  gives its content subsurface an empty input region, so no click reached Firefox at any scale.
  Input regions now take part in hit testing (`surface_accepts_input`); `test_client
  --subsurface` and the subsurface integration test check an empty region and an add/subtract
  region.
- Found, not fixed (not HiDPI): GTK 4's default Vulkan renderer allocates linear dmabufs that
  amdgpu does not let the CPU map (`mmap` `EPERM`), so autode disconnects the client; GTK 4 apps
  run with `GSK_RENDERER=ngl` (documented). Chromium's `<select>` fade-in sometimes stopped
  half-transparent until the next pointer motion at 1.5 (2 of 3 tries; frame callbacks were
  sent). VS Code opens a window of the full screen size, and its menu bar needs a hover before
  the click (also at scale 1).
- `tools/readme_images.sh hidpi` makes `docs/images/hidpi.png` (a 960x540 session at scale 2,
  saved at 1920x1080) for the README.

### Known limitations to document

- X apps are magnified (pixelated) unless X native mode is on. In native mode, X apps that do
  not read `Xft.dpi` render small.
- The shell text at fractional scales has strokes of uneven width (a magnified bitmap font).
- Apps without fractional-scale support render at `ceil(scale)` and are reduced, so they are a
  little soft at 1.25/1.5/1.75 (the same as on other compositors).
- Physical screenshots and recordings at scale 2 have 4× the pixels. MCP screenshots default to
  the logical size.
- One scale for the whole session (one output). No per-window or per-output scale.

### Done when

- `autode run --scale 2` and `--scale 1.5` run the Wayland test client in all three modes
  (scale 1, integer, fractional) and the X test client, with byte-identical screenshots between
  runs.
- Scripts written for scale 1 (logical coordinates, element ids) work unchanged at scale 2.
- `set_scale` changes the scale of a running session, and apps get the new scale.
- At scale 1 the behavior and all existing goldens are unchanged.
- `./build.sh && ./build.sh test` passes with and without Xwayland installed.

## Milestone 11: Multiple outputs

Goal: a session can have two or more virtual outputs in a fixed layout, each with its own size
and, later, its own scale. Tests can check how apps place windows and popups per output, how
they handle fullscreen on a given output, outputs that are added and removed, and windows that
move between outputs of different scales. A user who watches a session in nested mode can
arrange, resize and switch the views of the outputs.

### How it works

All outputs share one **global logical coordinate space** (the desktop), as in other Wayland
compositors. Each output is a logical rect in it. The primary output is the first output and
is at (0, 0) in the default layout, so scripts written for one output keep their coordinates.

```
global logical space (WM, shell layout, input, control API)
 ┌──────────────────────┬────────────────┐
 │ AUTODE-1 (primary)   │ AUTODE-2       │
 │ 0,0 1920x1080 @1     │ 1920,0         │
 │                      │ 1280x1024 @1.5 │
 │ [Start][taskbar....] ├────────────────┘
 └──────────────────────┘
        │ per output: canvas with origin phys(output.x, output.y) and the output's scale
        ▼
 framebuffer per output ──► screenshot / recorder / wait_for_change / nested host window
```

- Every output has its own framebuffer of its physical size. The render pass draws the scene
  once per damaged output, clipped to the output's rect, through a canvas whose origin is the
  output's position. The canvas origin (10.1) already exists for captures, so most of the
  render code does not change. A window that spans two outputs is drawn in both, each part at
  that output's scale.
- A capture (screenshot, recording, `wait_for_change`) of an area composes the parts of the
  output framebuffers that it covers. With one output this is the crop of today.
- Each output is one `wl_output` global (`AUTODE-1`, `AUTODE-2`, ...) and one `zxdg_output_v1`
  with its logical position and size. Surfaces get `wl_surface.enter` and `leave` as they move
  over outputs.

### Decisions (confirmed with the user)

- **Nested mode shows one host window per output** by default. The user arranges them on the
  host desktop. Each window uses the scale of its output. `--nested=single` instead opens one
  host window that shows one output at a time, for small host screens.
- **Host windows are resizable.** The image is scaled to fit the window (aspect ratio kept,
  letterboxed), and host input is mapped back to session coordinates. An output that is larger
  than the host monitor therefore still fits.
- **A control strip in each host window**, above the session image: zoom presets, a toggle
  for input forwarding and, in single mode, the output switcher. It is not in the session
  framebuffer, so screenshots and recordings never show it. No host keyboard shortcuts: in
  interactive mode every key goes to the session.
- **A `view` control method** (and MCP tool), so a script or agent can show the user the
  output under test, set the zoom, or turn input forwarding on or off.
- **Mixed DPI is in this milestone, as a late package.** First all outputs share one scale.
  Then a package adds a scale per output, with per-surface preferred scales that change when a
  window moves to an output of another scale.
- **The taskbar is on the primary output only** (like Windows 98/2000). It lists the windows of
  all outputs. Existing element ids do not change. The other outputs show only the desktop, and
  a window maximized there uses the full output.

### Design decisions (proposed in this plan)

- **Layout syntax:** `--output WxH[@SCALE][+X+Y]`, repeatable; the first one is the primary.
  `--size WxH` stays the short form for one output, and `--size` with `--output` is an error.
  An output without a position goes to the right of the previous output, top-aligned. `--scale`
  is the default scale of an output without `@SCALE`. The config file gets `[output.N]
  size=, scale=, position=` sections. Rules, checked at startup with short errors: outputs do
  not overlap, positions are ≥ 0, and the smallest x and the smallest y of the layout are 0
  (Xwayland's X screen starts at (0, 0) and the global space has no negative coordinates).
  Gaps between outputs are allowed.
- **Names are fixed:** `AUTODE-1` ... `AUTODE-N` in the order given. An output added at run time
  gets the next free number. Names are not reused while the session runs.
- **New windows open on the output that has the pointer**, like KWin and Mutter, with one
  cascade counter per output. The pointer starts at the center of the primary output, so a
  script that does not move the pointer gets the placement of today. Dialogs with a parent open
  on the parent's output.
- **The pointer cannot get lost in a gap:** a position outside every output moves to the
  nearest point of the nearest output (today it is clamped to the screen).
- **The main output of a surface** is the output with the largest overlap (on a tie, the lower
  number; no overlap: the nearest output). It decides maximize, fullscreen without an output
  argument, popup constraints, `configure_bounds`, and (11.6) the preferred scale. Popups are
  constrained to the main output of their parent, so a menu does not open across two outputs.
- **`xdg_toplevel.set_fullscreen(output)` is implemented** (it is a no-op today): the window
  covers the given output, or its main output, without decorations, above the taskbar.
- **A capture over outputs of different scales** (11.6) is composed at the highest scale it
  covers. The parts from outputs with a lower scale are magnified nearest-neighbour, so their
  pixels stay unchanged, only enlarged. The reply's `scale` is that highest scale. The result
  is deterministic and never an error. A capture of one output has that output's scale.
- **A whole-desktop capture** covers the bounding box of the layout. Gaps and the parts beside a
  smaller output are black. With one output this is the screenshot of today.
- **`get_state` keeps `output`** (the primary output, unchanged) and adds `outputs`. Each window
  gets `output` (the name of its main output).
- **Output hotplug from the control API.** A window on a removed output moves to the primary
  output, at the same position relative to the output's top-left corner, clamped so the title
  bar is visible. The primary output cannot be removed. Output changes are refused while a
  recording runs (the same rule as `set_scale`).
- **One code path for nested input.** The host seat is always bound. The input toggle decides if
  host input on the session image goes to the session. `--nested` starts with it off,
  `--interactive` with it on. Clicks on the control strip always work, also in view-only mode.
- **Host-side scaling for the fit.** The session image is a subsurface with a `wp_viewport`, so
  the host compositor scales it. The host buffer stays the output's physical framebuffer, so a
  resize costs no CPU. Without `wp_viewporter` and `wl_subcompositor` on the host, the windows
  have a fixed size and no strip, as today.

### Work packages

Each package is one PR. 11.1 is a refactor: all goldens stay byte-identical. Each PR updates
the docs for what it adds (CONTROL.md, USAGE.md, COMPATIBILITY.md, `TOOLS` and
`MCP_INSTRUCTIONS` in `src/mcp.odin`, the autode skill) and passes
`./build.sh && ./build.sh test`.

```
11.1 output model ─► 11.2 multiple outputs ─┬─► 11.3 hotplug ───────────────────────────┐
                                            ├─► 11.4 nested views ─► 11.5 single view ──┼─► 11.7 compat + docs
                                            └─► 11.6 mixed DPI ─────────────────────────┘
```

11.3, 11.4 and 11.6 do not depend on each other and can be done in parallel. 11.4 and 11.6
both touch the scale of a host window: the one that lands second makes each host window
follow its own output's scale. 11.3 and 11.4 both touch host windows for added and removed
outputs: the same rule applies.

#### 11.1 Output model (refactor)

- [x] `Output` struct (`src/server/output.odin`): name, logical rect, `scale120`, physical size,
      framebuffer, damage flag, its bound `wl_output` objects and `zxdg_output_v1` objects.
      `srv.outputs` becomes `[dynamic]^Output` with one output; the list of bound `wl_output`
      objects moves into the output. `srv.width`, `srv.height`, `srv.scale120`, `srv.phys_*`
      and `srv.fb` are removed; the code uses `primary_output()` or the output it works on.
- [x] The scale helpers (`phys`, `phys_rect`, `capture_canvas`, `client_buffer_scale`) take the
      output, or the scale, instead of reading the global. `screen_rect()` becomes
      `desktop_rect()` (the bounding box of the layout).
- [x] `render_frame` loops over the outputs that have damage. Damage that is a logical rect sets
      the flag of every output it touches.
- [x] The capture paths compose from the output framebuffers through one helper
      (`capture_compose(area, scale120) -> Image`). With one output this is the crop of today.
- [x] `bind_output`, `xdg_output_send`, `surface_enter_output`, `outputs_send_scale_change`
      work per output. Names and events are unchanged.
- [x] The nested backend reads the primary output.

Done when: no behavior change, all goldens are identical, and only `output.odin`, the render
pass, the capture helper and `nested.odin` touch a framebuffer.

Notes on what was built:

- `src/server/output.odin`: `Output` (`name`, logical `rect`, `scale120`, `phys_w`/`phys_h`,
  `fb`, `damaged`, `binds`, `xdg_outputs`), `output_create`, `output_destroy` (for 11.3),
  `primary_output`, `output_set_scale`, `output_phys_rect`, `output_canvas`, `desktop_rect`,
  `outputs_damaged`, the capture helpers and the `wl_output` code (moved from `server.odin`).
  A `wl_output` object's `data` is its `Output`; a `zxdg_output_v1`'s `data` stays its
  `wl_output` (nil once destroyed).
- An output's physical rect is `to_phys_rect(rect, scale)`, so outputs side by side at the
  same scale tile in physical space too. Its canvas origin is the top-left of that rect;
  `render_output` draws the whole scene in global logical coordinates and the canvas clips it.
  `render_damaged` runs `shell_layout` once and renders each damaged output; one call is one
  frame (`frame_count`). It replaces `render_frame` and the `srv.damaged` flag.
- The global helpers `phys`, `phys_rect`, `phys_size`, `screen_rect`, `screen_canvas`,
  `set_scale120` and `capture_rect` are gone. Code that needs a scale now names it:
  `client_buffer_scale(client, scale120)`, `scale_f64(scale120)`, `scale_text(scale120)`,
  `surface_scale120(s)` (the primary's scale until 11.6), `preferred_scale120(s)`
  (wp_fractional_scale), and `x_scale120()` for X native mode (one scale on all outputs).
- Captures: `capture_scale120(area)` (highest scale the area covers), `capture_copy(dst, pa,
  scale)` (black where no output is; outputs of another scale are skipped until 11.6),
  `capture_image`, `capture_canvas(img, pa, scale)`. Screenshots and the recorder use them; the
  recorder keeps the scale of its start. `waiter_hash` hashes each output's part of the area
  in place (no composed image) and mixes in the logical area instead of the physical one.
- Not changed yet, left for 11.2: work area, taskbar, popup bounds, pointer start and nested
  pointer input use the primary output; the pointer clamp uses `desktop_rect`; `bind_output`
  binds the primary output (one global); `surface_enter_output` still enters once.
- Verification: all goldens identical. Built from main with the same compiler and compared
  byte for byte at scales 1, 1.5 and 2: full, cursor, `window_id`, `region`, downscaled and
  `logical` screenshots, the first frames of a screen and a window `.y4m` recording, the
  `get_state.output` values, and a view-only `--nested` session inside a host session (host
  screenshot at 1 and 1.5).

#### 11.2 Multiple outputs, one scale

- [x] `--output WxH[@SCALE][+X+Y]` (repeatable) and `[output.N]` in the config file, with the
      layout rules above. A `@SCALE` that is not equal to the session scale gives
      `mixed output scales not supported yet` until 11.6. `autode mcp` passes `--output` on.
      Usage text, USAGE.md. The ready line adds `outputs=N` when there is more than one.
- [x] One `wl_output` global per output: `geometry` x/y = logical position, physical size in mm
      from the logical size, mode, scale, `name`/`description`. One `zxdg_output_v1` per output
      with the logical position and size.
- [x] `wl_surface.enter`/`leave` from the overlap of a surface with each output, updated when a
      window maps, unmaps, moves or resizes, when a popup or subsurface moves, and when the
      cursor surface moves to another output. Replace the "once per surface" rule of 10.2.
- [x] Window manager: per-output cascade on the output with the pointer, dialogs on the
      parent's output, maximize to the main output (work area above the taskbar on the
      primary, the full output elsewhere), `configure_bounds` from the main output.
- [x] `xdg_toplevel.set_fullscreen(output)` and `unset_fullscreen` (fullscreen state, the
      output's rect, no frame, stacked above the taskbar). X windows: `_NET_WM_STATE_FULLSCREEN`
      the same way.
- [x] Popup constraints use the main output of the parent (`popup_compute_position`). X
      override-redirect windows are not moved (X clients place them).
- [x] Pointer clamp to the nearest output. `mouse_*` and element targets keep global logical
      coordinates.
- [x] Shell: the taskbar and the Start menu on the primary output. New elements
      `desktop.AUTODE-2` ... for the other outputs (kind `Desktop`, the output's rect).
      `desktop` stays the work area of the primary output. CONTROL.md "Element ids".
- [x] Control API: `get_state.outputs` (`name`, `x`, `y`, `width`, `height`, `scale`,
      `physical_width`, `physical_height`, `primary`), `output` on each window.
      `screenshot{output?}`, `record_start{output?}`, `wait_for_change{output?}` (a whole output;
      not together with `region` or `window_id`). `move{window_id, output}`: the same position
      relative to the new output's top-left corner, clamped. Unknown name: `no output AUTODE-7`.
- [x] Xwayland: check that rootless Xwayland makes one RandR output per `wl_output` with the
      positions from `zxdg_output_v1`, and that its X screen is the bounding box of the layout
      (`xrandr` in the X test client, or `x11_client --randr`). X windows map at the logical
      positions in both outputs.
- [x] `tests/test_client` prints `surface_enter`/`surface_leave` with the output name.
      `x11_client` prints its RandR outputs.
- [x] Integration tests with two outputs (`--output 640x480 --output 320x240`): golden of the
      whole desktop (the black area beside the small output), a golden per output, a window
      moved to the second output gets `leave` + `enter`, a window across both outputs gets two
      `enter`s, a new window opens on the output with the pointer, maximize on each output,
      a popup near the right edge of the first output flips instead of crossing, fullscreen on
      `AUTODE-2`, `get_state.outputs`, pointer clamp across the gap, layout errors.

Note: until 11.4, `--nested` with more than one output fails at startup with
`--nested supports one output for now`.

Notes on what was built:

- Layout: `Output_Spec` and `parse_output_spec` / `parse_size` in `config.odin`,
  `output_layout` in `output.odin` (rules and auto positions, up to `MAX_OUTPUTS` = 16).
  `--size` and `--output` on the command line replace `[output.N]` from the config; both
  together are an error. The log lists every output after the first.
- Globals: `Global.data` is given to the bound object (`id.data`) by the registry, so
  `bind_output` knows its `Output`. The `wl_output` globals are registered in layout order.
- Enter/leave: `Surface.entered` is an `Output_Set` (a bit set by `Output.slot`). One
  procedure, `outputs_sweep`, computes for every surface the outputs it overlaps (toplevels
  with subsurfaces, overlays, the cursor surface, the drag icon) and sends the differences.
  It runs before every frame and at once where a surface becomes visible (map, popup map,
  set_cursor, new subsurface, X overlays), so the first enter still arrives before the first
  frame. A surface without content counts as a 1x1 point (a cursor surface learns its scale
  before it draws). A minimized window keeps its outputs; an unmapped surface leaves all.
  `preferred_buffer_scale` is still sent once, with the first enter (`preferred_sent`).
- Main output: `output_of_rect` (largest overlap, first listed on a tie, else nearest),
  `window_output`, `output_at`, `output_nearest`. Placement: `placement_output` (the parent's
  output, else the pointer's); `window_target_output` (while not placed). `Window.parent_id`
  comes from `xdg_toplevel.set_parent` (it was ignored before); X11 uses `WM_TRANSIENT_FOR`.
- Fullscreen: `window_set_fullscreen(w, on, output)`, `Window.fs_output`, `fs_restore`.
  `decor_insets` is empty while fullscreen; `frame_insets` gives the normal frame. A window
  that maps fullscreen cascades on its fullscreen output without counting its size, and
  goes there when it leaves fullscreen. `maximize` while fullscreen only replies; `restore`
  and `move` without an output end fullscreen. `taskbar_hidden()`: the topmost visible window
  whose main output is the primary is fullscreen there (no taskbar drawing, elements or
  hits; the Start menu closes). X11: `_NET_WM_STATE_FULLSCREEN` in the initial state and in
  client messages, written back in `_NET_WM_STATE`; `_NET_FRAME_EXTENTS` follow.
- `window_set_maximized` takes an optional output (`move` of a maximized window).
- `output_phys_rect` decides the framebuffer size too (`phys_w`/`phys_h`), so outputs at a
  fractional scale and an odd position tile without a gap and captures never read past a
  framebuffer (11.1 used `phys(w)`, which can differ by a pixel; found here, unit-tested). The
  Xwayland `zxdg_output_v1` in X native mode goes through the edges the same way.
- Control: `output_param` / `output_area_param` (`no output X`, `output cannot be combined
  with window_id or region`). `move{output}` with optional relative x/y, `window_move_to_output`.
  `restore` ends fullscreen. `get_state.outputs`, and `output` / `fullscreen` per window.
- Test clients: `test_client` prints `surface_enter NAME` / `surface_leave NAME` and has
  `--popup` (a right press opens a flipping 120x90 popup at the pointer) and `--fullscreen
  NAME|any`. `x11_client` has `--randr` (RandR 1.5 `GetMonitors`, new `src/x11/randr.odin`)
  and `--fullscreen`.
- Xwayland (checked, integration test): rootless Xwayland makes one RandR monitor per
  `wl_output`, named after it, at the `zxdg_output_v1` position, on an X screen of the
  bounding box (960x480 for 640x480 + 320x240).
- Not done here: popups of X apps are placed by the app (as planned); the cascade of a
  dialog does not center it on its parent (it uses the parent's output's cascade).

#### 11.3 Output hotplug

- [x] `output_add{width, height, scale?, x?, y?}` → the output (as in `get_state.outputs`). No
      position: right of the rightmost output, top-aligned. The new `wl_output` global is
      announced to every client (`wl_registry.global`); Xwayland gets it like any client.
- [x] `output_remove{output}`: windows move to the primary output (see above), surfaces get
      `leave`, the global is removed (`wl_registry.global_remove`), and requests on the bound
      `wl_output` objects are ignored until the client releases them. `cannot remove the
      primary output`.
- [x] `output_configure{output, width?, height?, x?, y?}`: a new mode and/or position.
      `wl_output` `geometry`/`mode`/`done` and `zxdg_output_v1` events are sent again;
      maximized and fullscreen windows on the output get a new configure; other windows are
      clamped to it.
- [x] Layout rules are checked for every change; a change that breaks them is refused with
      the reason. All three are refused while a recording runs.
- [x] MCP tools `add_output`, `remove_output`, `configure_output`. CONTROL.md, USAGE.md.
- [x] Tests: add an output and open a window on it, remove it and the window is on the primary
      output with `leave`/`enter`; a client that binds the new output; resize an output with a
      maximized window on it; `x11_client` sees the RandR change.

Notes on what was built:

- The size is `width` and `height` (integers, like `resize`), not a `size` string: simpler for
  JSON and the MCP schema. `scale` is accepted but must equal the other outputs' scale until
  11.6, so the MCP tool leaves it out for now.
- `srv.registries` holds every client's `wl_registry`, for `announce_global` and
  `remove_global`. Globals are never taken out of `srv.globals`, so global names are not
  reused. A removed global stays bindable: a client that binds it before it reads
  `global_remove` gets an inert `wl_output` (no data, no events) instead of a protocol error.
  `output_detach` also leaves the output's bound `wl_output` and `zxdg_output_v1` objects
  without data; `get_xdg_output` on such a `wl_output` makes an inert `zxdg_output_v1`.
- Output names come from a counter (`output_number`), so they are not reused. Output slots
  (the `Output_Set` bit) are reused; a surface leaves the removed output (and loses its bit)
  before the output is dropped.
- `output_rules` is the layout check shared by `output_layout` (startup) and the hotplug
  methods (`output_check` builds the layout as it would be after the change). A removal can
  break the rules too: with the primary at y 240 and the only output at y 0 removed, the
  layout no longer starts at y 0, and the removal is refused.
- `window_move_from(w, old_rect, o)` is the common path of `move` with `output`,
  `output_remove` (to the primary) and `output_configure` (the same output, with its old
  rect). A fullscreen window's `fs_restore` moves along like the maximize restore rect.
- `output_send_change` now sends `wl_output.geometry` too (the position can change).
- Refused with `--nested` at first; 11.4 opens and closes a host window per output instead.
- Not done here: restore rects of windows on *other* outputs that point into a removed output
  are not moved (such a window restores to where the output was).

#### 11.4 Nested views: one host window per output, resize, control strip

- [x] One host `xdg_toplevel` per output. Title `Auto DE (wayland-1, AUTODE-2)`; app_id `autode`.
      Each host window shows one output with the buffer scale or viewport of 10.x. Closing any
      host window ends the session (as today). With 11.3: `output_add` opens a host window,
      `output_remove` closes it.
- [x] Host window structure: the toplevel surface carries the control strip and the letterbox
      background; the session image is a subsurface with a `wp_viewport`. The image is scaled to
      fit below the strip, aspect ratio kept, centered. The initial window size is the output's
      logical size plus the strip.
- [x] Input mapping: host pointer positions on the image subsurface map to global logical
      coordinates through the fit (`output.x + local_x * output.w / shown_w`). Events on the
      strip surface go to the strip. Keys from any host window go to the session when the
      input toggle is on. The automation pointer overlay is drawn in the window of the output
      that has the pointer.
- [x] The host seat is always bound; the input toggle replaces the view-only rule. `--nested`
      starts with input off, `--interactive` with input on. When input turns off, keys and
      buttons pressed through the host are released in the session (as on host leave today).
- [x] Control strip (Win95 style, drawn with `src/render`): zoom buttons `100%` and `50%`
      (they set the host window size; a tiling host can refuse), an `Input` toggle button, and
      the output name, size and scale as text. The strip is rendered at the host surface's
      preferred buffer scale when the host sends one.
- [x] `view{zoom?, input?, strip?}` method → `{mode, input, zoom, outputs}`. `no nested view` in a
      headless session. MCP tool `view`. `get_state.view` when a nested view is open.
- [x] No `wp_viewporter` or `wl_subcompositor` on the host: fixed-size windows without a strip, as
      today, and `view{zoom}` gives `host cannot scale the view`.
- [x] Tests: the host side needs a host compositor, so it runs a second `autode run` as the
      host (`WAYLAND_DISPLAY` of the first session) and screenshots the host session: one host
      window per output, the strip, the fit after a host `resize`, a click on the scaled image
      arriving at the right session position, the input toggle. The session's own goldens
      do not change.

Notes on what was built:

- `nested.odin` keeps one `Nested_View` per output: the toplevel surface (strip and
  letterbox, a one-shot shm buffer per redraw, at the host's `preferred_buffer_scale`) and the
  image surface, a **desync** subsurface, so image frames do not wait for a toplevel commit.
  The image has buffer scale 1 and a `wp_viewport` destination of the fit; its two buffers are
  the output's physical framebuffer size.
- Window size: the first configure with 0x0 gets the zoom size (the output's logical size ×
  zoom, plus the strip; at least 160x114). A configure size wins when it differs from the size
  of the configure before, or comes with a maximized, fullscreen or tiled state. A repeat of the
  same size (hosts send one with every focus change) does not undo a zoom.
- The strip toggle (`view{strip}`) grows or shrinks each window by the strip height, so the image
  keeps its size.
- The host cursor is the default `wp_cursor_shape_v1` shape when the host has it.
- A button or key release goes where its press went (`host_buttons`, `host_keys`), so turning
  input off mid-press never leaves anything held in the session.
- The automation pointer is drawn into every view's image with input off; each view clips it to
  its output, so a pointer on the edge shows in both windows.
- The window title is `Auto DE (autode-1, AUTODE-1)` in both modes (it used to end in
  `interactive` or `view only`; the strip's `Input` button shows that now).
- `output_configure` and `set_scale` make the view's image buffers again (`nested_output_changed`)
  and keep the host window size.
- The fallback without `wp_viewporter` or `wl_subcompositor` (fixed-size windows, no strip) is
  the old single-window code per view. The test host (autode) has both, so only the fit path is
  covered by the integration tests.
- The strip text is the bitmap font at the strip's buffer scale (magnified on a HiDPI host, like
  the desktop's own text).

#### 11.5 Single view

- [x] `--nested=single` and `--interactive=single` (or `[session] view = single`): one host window
      that shows one output at a time. The window size follows the shown output.
- [x] The strip gets the output switcher: `◀` / `▶` buttons and the name of the shown output.
- [x] `view{output}` shows that output. In per-output mode, `view{output}` gives
      `every output has its own window` (a Wayland client cannot raise its own window without
      an activation token).
- [x] When the automation pointer moves to an output that is not shown, the view does not switch
      by itself (the user or `view` decides). The strip shows the pointer's output name.
- [x] Tests with the host session: switch outputs with the strip and with `view{output}`,
      input mapping on the second output.

Notes on what was built:

- Single mode is one `Nested_View` whose output changes (`nested_view_show`): new image
  buffers of the output's physical size, the title `Auto DE (autode-1, AUTODE-2)`, and the
  output's zoom size (unless the host fixes the size with a maximized, fullscreen or tiled
  state). `◀` / `▶` wrap around.
- The strip says `AUTODE-2 (pointer on AUTODE-1)` while the pointer is on another output (the
  size and scale are left out then, so it fits a narrow window), checked in `nested_tick`.
- `view` replies `output` (the shown output, `""` in windows mode); `get_state.view` too.
- In single mode `output_add` opens no window; `output_remove` of the shown output shows the
  primary output.
- The strip buttons got narrower (they now fit `◀` / `▶` and the text at 320 pixels); the
  11.4 golden changed with them.

#### 11.6 Mixed DPI (a scale per output)

- [x] `@SCALE` per output in `--output` and `[output.N] scale=`. `output_add{scale}`.
- [x] Per-surface scale from the main output: `wl_surface.preferred_buffer_scale` and
      `wp_fractional_scale_v1.preferred_scale` are sent again when the main output changes
      to one with another scale. `wl_output.scale` per output. `client_buffer_scale` takes
      the surface.
- [x] A window that spans outputs: each output draws its part at its own scale from the same
      buffer (1:1, magnified or reduced, as in 10.x).
- [x] Captures over mixed scales composed at the highest scale (see above). MCP screenshots
      with `logical` stay at the logical size.
- [x] `set_scale{scale, output?}`: without `output`, every output; with it, one output.
- [x] Xwayland, magnified mode: the X screen stays logical, each output magnifies X windows at
      its own scale (this comes from per-output rendering). X native mode needs one scale on
      every output: `--xwayland-native` with mixed scales fails at startup, and a change that
      makes the scales mixed is refused (`X native mode needs one scale on all outputs`).
- [x] Nested: each host window takes the buffer scale or viewport of its output.
- [x] Tests: outputs at 1 and 2, then 1 and 1.5. `test_client --scale` follows the preferred
      scale when moved between outputs (it prints the new value and redraws); goldens of a
      window that spans both outputs and of a whole-desktop capture; `set_scale{output}`.

Notes on what was built:

- `Surface.main_output` is set in `outputs_sweep`: a window's main output (largest part of its
  frame) for the window and all its subsurfaces, a popup's own main output, the pointer's
  output for the cursor and the drag icon. A surface that is not shown keeps it. A surface
  that was never shown renders at the scale of the output with the pointer (where a new
  window opens). `surface_scale120(s)` is its scale.
- `surface_rescale(s)` sends `preferred_buffer_scale` and `preferred_scale` again when the value
  differs from the one the surface got last (`told_buffer_scale`, `told_fractional`). It runs
  when the main output changes and after `set_scale`, which replaces the per-surface
  bookkeeping of 10.4 and `fractional_scale_send_all`.
- `capture_copy` places each output at the capture scale (`to_phys_rect(o.rect, scale)`) and
  maps capture pixel d to the output's pixel `floor(d * o.scale / scale)`: a 2x2 block per
  pixel at 1 → 2, an uneven nearest-neighbour pattern at 1 → 1.5.
- The layout rules no longer require one scale. `output_add {scale}` is in the MCP tool too.
- X native mode: mixed scales at startup and an `output_add` with another scale fail with
  `X native mode needs one scale on all outputs` (`set_scale` was already refused there).
- Nested: nothing new was needed for fit mode (each view's image buffer is its output's
  framebuffer); `nested_init` and `output_add` check each output's scale for the fallback.
  `nested_rebuild` is gone (`change_scale` calls `nested_output_changed` per output).
- The integration tests for Xwayland with two outputs and for nested views now run with the
  second output at scale 2, with the same logical results.

#### 11.7 Compatibility and docs

- [x] Compatibility matrix with two outputs, at one scale and at 1 + 1.5: GTK 3, GTK 4, a Qt 6
      app, Chromium/Electron, Firefox, a terminal, and X apps in both X modes. Check: windows
      open where expected, menus and popups near the edge between outputs, fullscreen on the
      second output (a video in Firefox, F11 in Chromium), dragging a window between outputs,
      the redraw at the new scale, and apps on an output that is removed.
- [x] COMPATIBILITY.md: a "Multiple outputs" section with rows and the known limitations
      (below).
- [x] README (a two-output screenshot and a nested view screenshot), USAGE.md (a multi-output
      testing workflow, the nested view and its controls), CONTROL.md, the autode skill,
      `MCP_INSTRUCTIONS` (screenshots of the whole desktop are wide: use `output`), and remove
      "multiple outputs" from "Planned for later" in AGENTS.md.

Notes on what was done:

- The matrix ran with gtk3-widget-factory, adwaita-1-demo, KWrite, Konsole, kitty, Firefox,
  Chromium, VS Code, and xterm, gtk3-widget-factory, KCalc and Chromium on X11 (default mode at
  1 + 1 and 1 + 1.5, native mode at 2 + 2). The results are in COMPATIBILITY.md.
- Three bugs turned up, none specific to several outputs, and were fixed here:
  `xdg_toplevel.wm_capabilities` was never sent (kitty refused fullscreen); GTK's
  `_NET_WM_MOVERESIZE_CANCEL`, sent when Xwayland reports a release as the window manager takes
  the pointer, ended X11 header-bar drags at once (now ignored while a button is down); and a
  dmabuf commit read GPU memory with 4-byte loads (over 500 ms for 1000x700 on amdgpu), now one
  bulk copy into a reused buffer. `test_client` prints `wm_capabilities`; `x11_client
  --drag-move` cancels on release like GTK, so the existing drag test covers the fix.
- `tools/readme_images.sh outputs nested` makes the two new README images; the nested one runs
  a guest session with `--nested` inside a headless host session.

### Known limitations to document

- Outputs cannot overlap, so there is no mirroring. No rotation or transform. Every output runs
  at 60 Hz.
- The taskbar is on the primary output only.
- Layout positions are ≥ 0 and the layout starts at (0, 0).
- A capture over outputs of different scales magnifies the parts at the lower scale.
- X native mode needs one scale on every output.
- In single view, the user does not see the outputs that are not shown.
- The host window's zoom presets depend on the host: a tiling host can refuse a size.

### Done when

- A session with two or three outputs runs the Wayland and X test clients with byte-identical
  screenshots between runs, in headless mode.
- Scripts written for one output (coordinates, element ids, `get_state.output`) work unchanged.
- Windows open, maximize, go fullscreen and show popups on the right output; surfaces get the
  right `enter`/`leave` and, at mixed scales, the right preferred scale.
- Outputs can be added, changed and removed at run time.
- `--nested` and `--interactive` show one resizable host window per output with the control
  strip; `--nested=single` shows one output at a time; `view` works from scripts and MCP.
- With one output, the behavior and all existing goldens are unchanged.
- `./build.sh && ./build.sh test` passes with and without Xwayland installed.
