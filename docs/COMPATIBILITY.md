# Application compatibility

Tested on Fedora 45 (AMD GPU, Mesa radeonsi) with `autode run` headless.

| App | Toolkit | Renders via | Decorations | Notes |
|-----|---------|-------------|-------------|-------|
| gtk3-demo | GTK 3 | wl_shm | client (CSD) | Header-bar drag moves the window (paced `mouse_drag`); popup menus positioned correctly |
| adwaita-1-demo | GTK 4.24 + libadwaita | linux-dmabuf (GPU) | client (CSD) | Runs with GTK's GL renderer, because `launch` sets `GSK_RENDERER=gl`; the Vulkan renderer works too, see [known limitations](#known-limitations) |
| KWrite / Kate | Qt 6 | wl_shm | server | Typing, copy/paste via clipboard both directions, drag-and-drop of text and files (from Dolphin or `drop`) |
| Konsole | Qt 6 | wl_shm | server | |
| Alacritty | winit + EGL | linux-dmabuf (GPU) | server | Linear dmabufs; `LIBGL_ALWAYS_SOFTWARE=1` forces wl_shm |
| kitty | GLFW + EGL | linux-dmabuf (GPU) | server | |
| vkcube | Vulkan (RADV) | linux-dmabuf (GPU) | server | Also with lavapipe (software Vulkan, wl_shm) |
| mpv | Vulkan (default) or OpenGL | linux-dmabuf (GPU) | server | |
| Blender 5.3 | Vulkan (default) or OpenGL | linux-dmabuf (GPU) | server | |
| Firefox | GTK 3 + WebRender | linux-dmabuf (GPU) | client | Subsurfaces + viewporter; its content subsurface has an empty input region, so the pointer goes to the toplevel; `isolate_home` gives a fresh profile |
| Chromium | Ozone/Wayland | linux-dmabuf (GPU) | server | Needs no flags; app_id `chromium-browser` |
| Visual Studio Code | Electron (Ozone/Wayland) | linux-dmabuf (GPU) | server | app_id `com.microsoft.VSCode`; the `code` launcher detaches, so `app_output` is empty. The menu bar opens on a click only after the pointer hovered it (`mouse_move`, then `mouse_click`). Its first window has the size of the whole screen, so the frame reaches past the screen edges |

### X11 apps (`autode run --xwayland`)

With `--xwayland`, every app above still picks Wayland (checked: none switches to X11 because
`DISPLAY` is set). Each of them also runs as an X11 client with `launch` `"x11": true`.
Xwayland runs with `-shm`, so X apps render in software and their buffers arrive as wl_shm.

| App | Toolkit | Decorations | Notes |
|-----|---------|-------------|-------|
| xterm | Xaw | server | app_id `XTerm`; typing with Shift/Ctrl; Ctrl+click menus drawn |
| zenity | GTK 3 (`x11: true`) | client | Dialogs created tiny and resized before mapping get their real size |
| gtk3-demo, gtk3-widget-factory | GTK 3 (`x11: true`) | client | Dropdowns and popups drawn; a click outside an open menu closes it; a header-bar drag moves the window (`_NET_WM_MOVERESIZE`) |
| KWrite, Konsole | Qt 6 xcb (`x11: true`) | server | app_id `kwrite` / `konsole` (lower case, from `WM_CLASS`) |
| Alacritty, kitty | winit / GLFW (`x11: true`) | server | OpenGL through Xwayland; typing checked in kitty |
| Firefox | GTK 3 (`x11: true`) | client | |
| Chromium | Ozone/X11 (`x11: true`) | server | app_id `Chromium-browser`; address-bar suggestions (an X popup) drawn |
| glxgears | GLX | server | No `WM_CLASS`, so `app_id` is empty |

## HiDPI

Checked with `--size 1024x700` at scale 2 and 1.5, every app with a fresh `HOME`. For each app:
the buffer size and scale protocol from `WAYLAND_DEBUG=1` (in `launch` env), a physical
screenshot (`ctl screenshot`, full size) looked at for sharp text, a click on a known element
at its logical position (`get_state` coordinates), and a menu or popup opened.

| App | Scale 2 | Scale 1.5 | Clicks, menus and popups |
|-----|---------|-----------|--------------------------|
| gtk3-demo (GTK 3.24) | `set_buffer_scale(2)`, copied 1:1, sharp | Renders at 2 (GTK 3 has integer scales only), reduced to 1.5: legible, a little soft | Rows selected by click; the context menu opens at the pointer |
| adwaita-1-demo (GTK 4.24, `GSK_RENDERER=gl`) | `wp_fractional_scale_v1` 240 + `wp_viewport`, 1:1, sharp | Preferred scale 180: buffer 1575x1083 for 1050x722, 1:1, sharp | A sidebar row selected by click; the main-menu popover points at its button; a tooltip under its button |
| KWrite (Qt 6) | Fractional scale + viewport: 1280x960 for 640x480, sharp | 960x720, sharp | Typing; File menu under the menu bar; dialog buttons hit |
| Chromium 158 | Fractional scale + viewport, 1:1, sharp | 1506x1020 for 1004x680, 1:1; a `<select>` popup is 95x123 for 63x82, 1:1 | Page elements hit at their CSS position; the `<select>` popup opens under the control and fades in fully (it stopped half-transparent before GPU buffers were read in one bulk copy, see [Multiple outputs](#multiple-outputs)) |
| Visual Studio Code 1.148 (Electron) | Sharp | Sharp | Menus at the right place (hover first, see above) |
| Firefox 161 | Fractional scale + viewport: 2048x1344 for 1024x672, sharp | Sharp | Page elements hit; the `<select>` dropdown opens under the control |
| Alacritty 0.17 | Fractional scale: 1600x1200 for 800x600, sharp | 1200x900, sharp | Typing |
| kitty 0.48 | Fractional scale (buffer scale 1 + viewport): 1280x800, sharp | 960x600, sharp | Typing |

foot and gtk4-demo are not installed on the test machine (adwaita-1-demo stands in for GTK 4).
`set_scale` from 2 to 1.5 to 1 with adwaita-1-demo and KWrite: each app draws again at once
with the new buffer size (GTK 4: 2100x1444, 1575x1083, 1050x722; KWrite: 1280x960, 960x720,
640x480), sharp, with the same logical window geometry. Chromium kept working through
`set_scale` 2, 1, 1.5 and 1.25 (its `<select>` popup checked at 1, 1.5 and 1.25).

### X11 apps at a scale above 1

Magnified is the default; native is `--xwayland-native` (see
[USAGE.md](USAGE.md#x11-apps-at-a-scale-above-1)). Checked at 2 and 1.5:

| App | Toolkit | Magnified (2 and 1.5) | Native (2 and 1.5) |
|-----|---------|-----------------------|--------------------|
| KCalc | Qt 6 xcb | Pixel-doubled at 2, uneven at 1.5; clicks on 7 + 8 = give 15, File menu under the menu bar | Fully scaled and sharp: 640x480 logical at both scales; clicks give 15, menus and tooltips at the right place |
| gtk3-demo | GTK 3 (`x11: true`) | Pixelated; rows hit, the context menu at the pointer | Text scaled and sharp, widgets and padding at scale-1 size (GTK 3 takes only the font DPI from `Xft.dpi`). With `env` `GDK_SCALE=2`, `GDK_DPI_SCALE=0.5` at scale 2: fully scaled and sharp, clicks land on the right rows |
| xterm | Xaw | Pixelated; typing | Xft fonts (`-fa Monospace -fs 10`) scale with `Xft.dpi` and are sharp; core bitmap fonts (the default) do not and render small |

## Multiple outputs

Checked with two outputs side by side, `--output 1024x700 --output 1024x700`, then with the
second at 1.5 (`--output 1024x700@1.5`), every app with a fresh `HOME`. For each app:

1. **Open**: with the pointer on `AUTODE-2`, the window opens there.
2. **Edge**: with the window across the edge between the outputs, a menu or popup opened next
   to the edge.
3. **Drag**: the window dragged by its title bar from `AUTODE-1` to `AUTODE-2`.
4. **Fullscreen** on `AUTODE-2`, then back.
5. **New scale** (1 + 1.5 only): the scale events from `WAYLAND_DEBUG=1` while the window goes
   from 1.5 to 1 and back, and a physical screenshot at 1.5.
6. **Removed**: `output_remove` of the window's output. The window moves to `AUTODE-1` and still
   takes clicks.

Every app passed open, drag and removed, at both layouts. The other checks:

| App | Edge | Fullscreen on `AUTODE-2` | New scale (1 + 1.5) |
|-----|------|--------------------------|---------------------|
| gtk3-widget-factory, gtk3-demo (GTK 3) | A combo box menu opens at the pointer, across the edge | No shortcut (not checked) | Integer scales only: `set_buffer_scale(2)` on the 1.5 output, reduced. The widget factory is wider than one output, so it always covers the 1.5 output and stays at 2 |
| adwaita-1-demo (GTK 4, `GSK_RENDERER=gl`) | A right-click opens no menu (not checked) | No shortcut (not checked) | `preferred_scale` 180, 120, 180; sharp |
| KWrite (Qt 6) | The File menu opens under its item, next to the edge | Ctrl+Shift+F does nothing on the welcome page (not checked) | 180, 120, 180 and `preferred_buffer_scale` 2, 1, 2; sharp |
| Konsole (Qt 6) | The context menu opens at the pointer | Ctrl+Shift+F11 reaches the shell as text (not a shortcut here) | Not checked |
| kitty | No menus | Ctrl+Shift+F11 covers `AUTODE-2`, then back to its size | 180, 120, 180; sharp |
| Firefox | A `<select>` dropdown opens under the control, across the edge | A video's fullscreen button (`requestFullscreen`) covers `AUTODE-2`; Escape restores the window | Fractional scale + viewport, 120 and 180; sharp |
| Chromium | A `<select>` popup opens under the control, across the edge | F11 covers `AUTODE-2`, then back to its size | 180, 120, 180; sharp |
| Visual Studio Code (Electron) | The File menu opens next to the edge (hover first, as on one output) | F11 covers `AUTODE-2` | Sharp (the `code` launcher detaches, so no `WAYLAND_DEBUG` output) |
| xterm (X11) | Not checked | Not checked | Magnified on the 1.5 output |
| gtk3-widget-factory (X11) | A combo box menu across the edge | No shortcut (not checked) | Magnified |
| KCalc (Qt 6 xcb) | Qt keeps the File menu inside the RandR monitor of its menu bar, so near the edge the menu opens to the left | No shortcut (not checked) | Magnified, a little soft |
| Chromium (X11) | A `<select>` popup across the edge | F11 (`_NET_WM_STATE_FULLSCREEN`) covers `AUTODE-2` | Magnified |

X native mode (`--xwayland-native`) with both outputs at 2: xterm, KCalc and Chromium open on
the pointer's output, drag, go fullscreen on `AUTODE-2` (Chromium) and survive the removal;
`output_add` with another scale is refused.

Found and fixed during these checks (all of them also with one output):

- kitty refused fullscreen (`Wayland compositor does not support fullscreen`), because autode
  did not send `xdg_toplevel.wm_capabilities`. It now announces maximize, fullscreen and
  minimize.
- A header-bar drag of a GTK window on X11 moved it by a few pixels only. GTK cancels the move
  when Xwayland reports the button released, which Xwayland does as soon as the window manager
  takes the pointer. autode now ignores that cancel while the button is still down.
- GPU apps updated about twice a second: reading a dmabuf from GPU memory with 4-byte loads took
  over 500 ms for a 1000x700 buffer. One bulk copy per commit makes it a few milliseconds, so
  frame callbacks, configure replies and animations (Chromium's popup fade-in) run at normal
  speed. With a video playing, Chromium paces its frames to the video.

## Known limitations

- **GPU buffers must be LINEAR.** Only linear dmabufs are accepted (they are mapped and copied by
  the CPU). Drivers that cannot render to linear buffers fall back to software rendering; set
  `LIBGL_ALWAYS_SOFTWARE=1` in `launch` env if an app fails to start.
- **`wait_for_idle` and blinking carets.** Identical repaints and blinking carets (a small region,
  at most 64x64, toggling between exactly two states) are ignored, so `wait_for_idle` settles on
  Firefox, KWrite, kitty, GTK entries. The first blink after the caret appears or moves can't be
  told apart from a real change yet, so idle may take one extra blink period. Spinners and
  animations (more than two states) still count as activity. `strict=true` restores "any commit".
  `wait_for_stable` compares screen pixels and still sees carets: give it a region without one.
- **X11 apps need `--xwayland`** (see [USAGE.md](USAGE.md#x11-apps-xwayland)). Without it,
  X11-only apps don't run; most toolkits pick Wayland automatically because `DISPLAY` is unset
  and `GDK_BACKEND`/`QT_QPA_PLATFORM`/`SDL_VIDEODRIVER` are set. With it, X11 windows are
  managed like Wayland windows, and menus, tooltips and dropdowns are drawn, but: positions
  requested by the app are ignored (cascade placement); a window that hides itself and shows
  again gets a new window id; an X app may open a window larger than the screen (X has no
  equivalent of the size bounds Wayland apps get). While an X menu is open, a click outside
  the app's windows only closes the menu (menus are recognized by `_NET_WM_WINDOW_TYPE`; a
  menu without a type, like xterm's, closes on button release anyway). GTK apps with their own
  title bar draw the same shadow as on Wayland; it is not part of `content`, and clicks on it go
  to what is below (`_GTK_FRAME_EXTENTS`). No GPU acceleration for X apps (Xwayland runs without
  glamor). Xwayland's `xkbcomp` prints warnings about our keymap (shown with `--debug`); they
  are harmless. The first X app starts a few hundred milliseconds later, because Xwayland
  starts on the first X connection.
- **X11 clipboard**: `CLIPBOARD` and `PRIMARY` are shared between X and Wayland apps. `MULTIPLE`
  conversions are refused.
- **Primary selection** (select, then middle-click): checked with kitty, Konsole, KWrite, GTK 3, GTK 4
  (zenity) and xterm. The app decides when it sets and pastes it:
  - GTK apps paste on a middle click only when the GNOME setting `gtk-enable-primary-paste` is
    on. They set the selection in both cases.
  - KWrite sets it when text is selected by dragging, not by a double-click.
  - xterm falls back to its own last selection when the primary selection is empty.
- **Text input**: `type_text` types any Unicode text. Characters outside ASCII go through a
  temporary keymap with extra keys (see [CONTROL.md](CONTROL.md#keyboard)). Checked with
  KWrite (Qt 6, Wayland), zenity (GTK 4, Wayland) and xterm (X11): accents, Cyrillic, Greek,
  CJK and emoji arrive as typed. An app that reads raw key codes instead of the keymap
  (some games and remote-desktop clients) gets the wrong characters. Paste such text with
  `clipboard_set` + `ctrl+v`. There is no input method (IME), so compose and preedit
  behavior cannot be tested.
- **Drag-and-drop** works between Wayland apps (checked: KWrite to KWrite text, Dolphin to
  KWrite files, gtk3-demo entries, `drop` into KWrite and GTK 3), and between Wayland and
  X11 windows through XDND (checked in both directions: GTK 3, KWrite, Dolphin files to
  KWrite, Firefox, Chromium; `drop` into zenity (GTK 4)). A drag between two X apps stays
  inside Xwayland. X11 windows that only support XDND before version 3, and
  override-redirect X windows, take no drops. Qt does not call `wl_data_offer.finish` when
  the app ignores the drop event (KWrite opening a dropped file), so `drop` replies
  `"finished": false` after its timeout although the file opened. A Qt window behind a modal
  dialog refuses drops. Shift (move) and Ctrl (copy) change the action, and Escape cancels
  the drag. Wayland has no `link` action, so Ctrl+Shift does nothing. After a move, the
  source app deletes its text itself: KWrite and a GTK 3 entry kept theirs after a move to
  another app's window, although they were told `move` and `dnd_finished`.
- No touch, no tablets.
- **Multiple outputs.** A session can have several outputs (`--output`), each with its own
  scale (1 to 4, integer or fractional). A window has one scale at a time: that of its main
  output; across two outputs it is magnified or reduced on the other one. A capture over
  outputs of different scales has the highest scale and magnifies the other parts. X native
  mode (`--xwayland-native`) needs one scale on every output. Outputs cannot overlap (no
  mirroring), have no rotation or transform, and all run at 60 Hz. Positions are never
  negative and the layout starts at (0, 0). The taskbar is on the primary output only. With
  `--nested` each output has its own host window; in single view (`--nested=single`) the
  outputs that are not shown are not visible to the user. The zoom presets of a host window
  depend on the host: a tiling desktop can refuse a size. See
  [USAGE.md](USAGE.md#multiple-outputs) and [USAGE.md](USAGE.md#hidpi-output-scale).
- **Fullscreen** (`xdg_toplevel.set_fullscreen`, `_NET_WM_STATE_FULLSCREEN`) covers one whole
  output and hides the taskbar on the primary output. `_NET_WM_FULLSCREEN_MONITORS` (an X window
  across several outputs) is not supported.
- **HiDPI.** Apps that ignore the scale are magnified (pixel-doubled at 2), like the desktop
  itself. X11 apps are magnified too, unless the session runs in X native mode
  (`--xwayland-native`); in native mode, X apps that do not read `Xft.dpi` render small, and
  GTK 3 on X11 scales only its text (`GDK_SCALE` scales the rest at integer scales). At a
  fractional scale, apps without fractional-scale support (GTK 3) render at `ceil(scale)` and
  are reduced (area average, a little soft, as on other compositors), and the desktop's bitmap
  font has strokes of uneven width. Physical screenshots and recordings at scale 2 have 4× the
  pixels; MCP screenshots default to the logical size. `set_scale` is refused during a
  recording and in X native mode.
- **Vulkan apps copy each frame once more.** Mesa's Vulkan drivers can put linear buffers in memory
  that the CPU cannot read (amdgpu: `mmap` fails with `EPERM`). autode therefore names another
  GPU device to a process that has a Mesa Vulkan driver (`libvulkan_*.so`) loaded: the app still
  renders on the GPU, then Mesa copies the frame to system memory. If such a process also
  uses OpenGL on Wayland, that part renders in software. Tested only on AMD (RADV). A driver
  that ignores the device can still be disconnected, with `dmabuf import failed: the CPU cannot
  read this GPU buffer` in the log: run the app with OpenGL or software rendering. `launch` sets
  `GSK_RENDERER=gl`, so GTK 4 uses OpenGL and needs no extra copy; `launch` env can set
  another renderer (`vulkan`, `cairo`).
