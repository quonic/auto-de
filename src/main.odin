// autode: Wayland compositor + desktop environment for automated GUI testing.
package main

import "core:fmt"
import "core:os"
import "autode:server"

USAGE :: `usage:
  autode run [--size WxH | --output WxH[@N][+X+Y] ...] [--scale N] [--config FILE] [--clock HH:MM] [--nested[=single] | --interactive[=single]] [--xwayland] [--xwayland-native] [--debug] [--quiet] [-- command args...]
      Start a session (headless by default). Prints "AUTODE_READY display=... control=..." when ready.
      --size WxH      one output of this logical size (default 1920x1080)
      --output WxH[@N][+X+Y]  an output; repeat for more. The first is the primary
                      output (with the taskbar). Without +X+Y it goes right of the
                      previous one, top-aligned. @N: its scale (default --scale)
      --scale N       output scale 1 to 4, also fractional (1.25, 1.5; rounded to 1/120): apps
                      render N times larger in physical pixels; --size, the window manager
                      and the control API stay logical
      --nested        also show the session on your desktop, one window per output
                      (input off); --nested=single: one window that shows one output
      --interactive   like --nested, with your mouse/keyboard forwarded (input on);
                      --interactive=single: one window
      --config FILE   INI file with [session] clock=/xwayland=/xwayland_scale=/scale=,
                      [output.N] size=/scale=/position= and [app.*] name=/exec= start menu entries
      --clock HH:MM   freeze the taskbar clock (for deterministic screenshots)
      --isolate-home  launch apps with a fresh empty HOME (no personal settings/data)
      --xwayland      run X11 apps through Xwayland (started on the first X connection);
                      apps get DISPLAY, and the ready line adds xdisplay=:N
      --xwayland-native  --xwayland with X native mode: at a scale above 1, X apps get a
                      physical X screen and Xft.dpi = 96 x scale and render sharp (apps that
                      ignore Xft.dpi render small); without it X apps are magnified
  autode ctl [--socket PATH] [--out FILE] <method> [{json params} | key=value ...]
      Send one control request and print the JSON response.
      --out FILE writes a screenshot's PNG to FILE instead of printing base64.
  autode mcp [--attach CTL_SOCKET] [--size WxH | --output ...] [--scale N] [--config FILE] [--clock HH:MM] [--isolate-home] [--nested[=single]] [--xwayland] [--xwayland-native]
      MCP server on stdio for AI agents. Starts its own headless session unless --attach is given.
`

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {
		fmt.eprint(USAGE)
		os.exit(2)
	}
	switch args[0] {
	case "run":
		os.exit(cmd_run(args[1:]))
	case "ctl":
		os.exit(cmd_ctl(args[1:]))
	case "mcp":
		os.exit(cmd_mcp(args[1:]))
	case "-h", "--help", "help":
		fmt.print(USAGE)
	case:
		fmt.eprintf("unknown command %q\n\n", args[0])
		fmt.eprint(USAGE)
		os.exit(2)
	}
}

cmd_run :: proc(args: []string) -> int {
	// 1080p: most apps fit; --size can go smaller (tests use small screens).
	opts := server.Options{width = 1920, height = 1080}
	config_loaded := false
	has_size := false
	outputs: [dynamic]server.Output_Spec
	config_outputs: []server.Output_Spec
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--":
			opts.command = args[i + 1:]
			i = len(args)
		case a == "--debug":
			opts.debug = true
		case a == "--quiet":
			opts.quiet = true
		case a == "--isolate-home":
			opts.isolate_home = true
		case a == "--xwayland":
			opts.xwayland = true
		case a == "--xwayland-native":
			opts.xwayland = true
			opts.xwayland_native = true
		case a == "--nested" || a == "--nested=single":
			opts.nested = true
			opts.view_single ||= a == "--nested=single"
		case a == "--interactive" || a == "--interactive=single":
			opts.nested = true
			opts.interactive = true
			opts.view_single ||= a == "--interactive=single"
		case a == "--clock" && i + 1 < len(args):
			i += 1
			opts.clock = args[i]
		case a == "--config" && i + 1 < len(args):
			i += 1
			cfg, ok, err := server.load_config(args[i])
			if err != "" {
				fmt.eprintfln("config %q: %s", args[i], err)
				return 2
			}
			if !ok {
				fmt.eprintfln("cannot read config %q", args[i])
				return 2
			}
			if opts.scale120 == 0 {
				opts.scale120 = cfg.scale120
			}
			config_loaded = true
			opts.apps = cfg.apps[:]
			if opts.clock == "" {
				opts.clock = cfg.clock
			}
			opts.xwayland = opts.xwayland || cfg.xwayland
			opts.xwayland_native = opts.xwayland_native || cfg.xwayland_native
			opts.view_single = opts.view_single || cfg.view_single
			config_outputs = cfg.outputs[:]
		case a == "--scale" && i + 1 < len(args):
			i += 1
			s, err := server.parse_scale(args[i])
			if err != "" {
				fmt.eprintln(err)
				return 2
			}
			opts.scale120 = s
		case a == "--output" && i + 1 < len(args):
			i += 1
			spec, err := server.parse_output_spec(args[i])
			if err != "" {
				fmt.eprintln(err)
				return 2
			}
			append(&outputs, spec)
		case a == "--size" && i + 1 < len(args):
			i += 1
			has_size = true
			w, h, ok := server.parse_size(args[i])
			if !ok {
				fmt.eprintfln("invalid size %q (expected WxH)", args[i])
				return 2
			}
			opts.width = w
			opts.height = h
		case:
			fmt.eprintfln("unknown option %q", a)
			return 2
		}
	}
	if !config_loaded {
		opts.apps = server.default_apps()
	}
	// --size and --output on the command line win over [output.N] in the config.
	switch {
	case has_size && len(outputs) > 0:
		fmt.eprintln("use --size or --output, not both")
		return 2
	case len(outputs) > 0:
		opts.outputs = outputs[:]
	case !has_size:
		opts.outputs = config_outputs
	}
	return server.run(opts)
}
