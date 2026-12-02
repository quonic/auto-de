package server

import "core:encoding/ini"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

// Config file (INI):
//
//   [session]
//   clock = 12:00            ; freeze the taskbar clock (deterministic screenshots)
//   xwayland = on            ; run X11 apps through Xwayland (like --xwayland)
//   xwayland_scale = native  ; X apps render at the physical size (like --xwayland-native);
//                            ; "magnified" (the default) magnifies them
//   scale = 2                ; output scale (like --scale)
//
//   [app.1-terminal]         ; start menu entries, sorted by section name
//   name = Terminal
//   exec = alacritty --option value
//
Config :: struct {
	apps:     [dynamic]App_Entry,
	clock:    string,
	xwayland: bool,
	xwayland_native: bool, // xwayland_scale = native (implies xwayland)
	scale120: int, // 0 = not set
}

// err is set for a file that was read but has an invalid value.
load_config :: proc(path: string) -> (cfg: Config, ok: bool, err: string) {
	m, lerr := ini.load_map_from_path(path, context.allocator)
	if lerr != nil {
		return {}, false, ""
	}
	if session, has := m["session"]; has {
		cfg.clock = session["clock"]
		switch session["xwayland"] {
		case "on", "true", "yes", "1":
			cfg.xwayland = true
		}
		switch session["xwayland_scale"] {
		case "", "magnified":
		case "native":
			cfg.xwayland_native = true
			cfg.xwayland = true
		case:
			return cfg, false, "xwayland_scale must be native or magnified"
		}
		if v, has_scale := session["scale"]; has_scale {
			cfg.scale120, err = parse_scale(v)
			if err != "" {
				return cfg, false, err
			}
		}
	}
	sections: [dynamic]string
	defer delete(sections)
	for name in m {
		if strings.has_prefix(name, "app.") {
			append(&sections, name)
		}
	}
	slice.sort(sections[:])
	for name in sections {
		sec := m[name]
		cmd := split_command(sec["exec"])
		if len(cmd) == 0 {
			continue
		}
		label := sec["name"]
		if label == "" {
			label = cmd[0]
		}
		append(&cfg.apps, App_Entry{name = label, command = cmd})
	}
	return cfg, true, ""
}

// Output scale from --scale or [session] scale, in 120ths: 1 to 4, rounded to the
// nearest 1/120 (the unit of wp_fractional_scale_v1), so 1.5 is 180.
parse_scale :: proc(s: string) -> (scale120: int, err: string) {
	f, ok := strconv.parse_f64(strings.trim_space(s))
	if !ok {
		return 0, fmt.tprintf("invalid scale %q", s)
	}
	return scale120_from_f64(f)
}

// Output scale as a number (--scale, [session] scale, set_scale) to 120ths: 1 to 4,
// rounded to the nearest 1/120.
scale120_from_f64 :: proc(f: f64) -> (scale120: int, err: string) {
	if !(f >= 1 && f <= 4) {
		return 0, "scale must be from 1 to 4"
	}
	return int(f * 120 + 0.5), ""
}

// Split a command line on whitespace, honoring '...' and "..." quoting.
split_command :: proc(s: string) -> []string {
	out: [dynamic]string
	b := strings.builder_make()
	quote: u8 = 0
	in_word := false
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case quote != 0 && c == quote:
			quote = 0
		case quote == 0 && (c == '\'' || c == '"'):
			quote = c
			in_word = true
		case quote == 0 && (c == ' ' || c == '\t'):
			if in_word {
				append(&out, strings.clone(strings.to_string(b)))
				strings.builder_reset(&b)
				in_word = false
			}
		case:
			strings.write_byte(&b, c)
			in_word = true
		}
	}
	if in_word {
		append(&out, strings.clone(strings.to_string(b)))
	}
	strings.builder_destroy(&b)
	return out[:]
}

// Start menu defaults when no config is given: common apps found in PATH.
default_apps :: proc() -> []App_Entry {
	Candidate :: struct {
		name:  string,
		execs: []string,
	}
	candidates := []Candidate {
		{"Terminal", {"alacritty", "kitty", "foot", "konsole", "gnome-terminal", "xfce4-terminal"}},
		{"Text Editor", {"kwrite", "gnome-text-editor", "gedit", "mousepad", "kate"}},
		{"File Manager", {"dolphin", "nautilus", "thunar", "pcmanfm"}},
		{"Calculator", {"kcalc", "gnome-calculator", "galculator"}},
		{"Web Browser", {"firefox", "chromium-browser", "chromium", "google-chrome"}},
	}
	out: [dynamic]App_Entry
	for c in candidates {
		for e in c.execs {
			if _, found := find_executable(e); found {
				cmd := make([]string, 1)
				cmd[0] = e
				append(&out, App_Entry{name = c.name, command = cmd})
				break
			}
		}
	}
	return out[:]
}
