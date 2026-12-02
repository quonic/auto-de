# Application compatibility

Tested on Fedora 45 (AMD GPU, Mesa radeonsi) with `autode run` headless.

| App | Toolkit | Renders via | Decorations | Notes |
|-----|---------|-------------|-------------|-------|
| gtk3-demo | GTK 3 | wl_shm | client (CSD) | Header-bar drag moves the window (paced `mouse_drag`); popup menus positioned correctly |
| KWrite / Kate | Qt 6 | wl_shm | server | Typing, copy/paste via clipboard both directions |
| Konsole | Qt 6 | wl_shm | server | |
| Alacritty | winit + EGL | linux-dmabuf (GPU) | server | Linear dmabufs; `LIBGL_ALWAYS_SOFTWARE=1` forces wl_shm |
| kitty | GLFW + EGL | linux-dmabuf (GPU) | server | |
| Firefox | GTK 3 + WebRender | linux-dmabuf (GPU) | client | Subsurfaces + viewporter; `isolate_home` gives a fresh profile |
| Chromium | Ozone/Wayland | linux-dmabuf (GPU) | server | Needs no flags; app_id `chromium-browser` |

### X11 apps (`autode run --xwayland`)

With `--xwayland`, every app above still picks Wayland (checked: none switches to X11 because
`DISPLAY` is set). Each of them also runs as an X11 client with `launch` `"x11": true`.
Xwayland runs with `-shm`, so X apps render in software and their buffers arrive as wl_shm.

| App | Toolkit | Decorations | Notes |
|-----|---------|-------------|-------|
| xterm | Xaw | server | app_id `XTerm`; typing with Shift/Ctrl; Ctrl+click menus drawn |
| zenity | GTK 3 (`x11: true`) | client | Dialogs created tiny and resized before mapping get their real size |
| gtk3-demo, gtk3-widget-factory | GTK 3 (`x11: true`) | client | Dropdowns and popups drawn; a click outside an open menu closes it |
| KWrite, Konsole | Qt 6 xcb (`x11: true`) | server | app_id `kwrite` / `konsole` (lower case, from `WM_CLASS`) |
| Alacritty, kitty | winit / GLFW (`x11: true`) | server | OpenGL through Xwayland; typing checked in kitty |
| Firefox | GTK 3 (`x11: true`) | client | |
| Chromium | Ozone/X11 (`x11: true`) | server | app_id `Chromium-browser`; address-bar suggestions (an X popup) drawn |
| glxgears | GLX | server | No `WM_CLASS`, so `app_id` is empty |

### X11 apps in X native mode (`autode run --xwayland-native --scale 2` and `1.5`)

X apps see the physical screen and `Xft.dpi` = 96 × scale, and are copied 1:1 (see
[USAGE.md](USAGE.md#x11-apps-at-a-scale-above-1)). Checked at 2 and 1.5:

| App | Toolkit | Result |
|-----|---------|--------|
| KCalc | Qt 6 xcb | Fully scaled and sharp: 640x480 logical at both scales, tooltips at the right place |
| gtk3-demo | GTK 3 (`x11: true`) | Text scaled and sharp, widgets and padding at scale-1 size (GTK 3 takes only the font DPI from `Xft.dpi`). With `env` `GDK_SCALE=2`, `GDK_DPI_SCALE=0.5` at scale 2: fully scaled and sharp, clicks land on the right rows |
| xterm | Xaw | Xft fonts (`-fa Monospace -fs 10`) scale with `Xft.dpi`; core bitmap fonts (the default) do not and render small |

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
- **Synchronized subsurfaces** are applied immediately instead of with the parent commit
  (positions do wait for the parent). This can show a torn intermediate frame, never a wrong final one.
- **X11 apps need `--xwayland`** (see [USAGE.md](USAGE.md#x11-apps-xwayland)). Without it,
  X11-only apps don't run; most toolkits pick Wayland automatically because `DISPLAY` is unset
  and `GDK_BACKEND`/`QT_QPA_PLATFORM`/`SDL_VIDEODRIVER` are set. With it, X11 windows are
  managed like Wayland windows, and menus, tooltips and dropdowns are drawn, but: fullscreen requests (`_NET_WM_STATE_FULLSCREEN`) are ignored, like on Wayland; positions
  requested by the app are ignored (cascade placement); a window that hides itself and shows
  again gets a new window id; an X app may open a window larger than the screen (X has no
  equivalent of the size bounds Wayland apps get). While an X menu is open, a click outside
  the app's windows only closes the menu (menus are recognized by `_NET_WM_WINDOW_TYPE`; a
  menu without a type, like xterm's, closes on button release anyway). GTK apps with their own
  title bar, forced onto X11, include their shadow margin in the window (`_GTK_FRAME_EXTENTS`
  is not read), so their `content` rectangle is about 10 px larger than on Wayland. No GPU
  acceleration for X apps (Xwayland runs without glamor). Xwayland's `xkbcomp` prints warnings
  about our keymap (shown with `--debug`); they are harmless. The first X app starts a few
  hundred milliseconds later, because Xwayland starts on the first X connection.
- **X11 clipboard**: only `CLIPBOARD` is shared between X and Wayland apps. `PRIMARY`
  (select, then middle-click) stays inside X, because Wayland has no primary selection here.
  `MULTIPLE` conversions are refused.
- **Text input**: `type_text` covers ASCII with a US layout. Non-ASCII text can be pasted with
  `clipboard_set` + `ctrl+v`.
- **No drag-and-drop** between apps (`start_drag` is cancelled), no touch, no tablets.
- **Single output.** Output scales 1 to 4 (`--scale`), integer or fractional
  (`wp_fractional_scale_v1`). At scale > 1, apps that ignore the scale and all X11 apps are
  magnified (pixel-doubled at 2), like the desktop itself. X apps see a logical X screen (root
  and RandR), so their coordinates are the logical ones, unless the session runs in X native
  mode (`--xwayland-native`): then X apps see the physical screen and render sharp if they
  read `Xft.dpi`, and small if they do not. GTK 3 on X11 scales only its text from
  `Xft.dpi` (`GDK_SCALE` scales the rest at integer scales). At a fractional scale, apps without
  fractional-scale support render at `ceil(scale)` and are reduced (area average, a little
  soft), and the desktop's glyph strokes have uneven widths. `set_scale` changes the scale
  while apps run (not during a recording). See [USAGE.md](USAGE.md#hidpi-output-scale).
