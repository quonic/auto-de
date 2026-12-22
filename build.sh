#!/usr/bin/env bash
# Auto DE build script.
#   ./build.sh gen     regenerate protocol bindings (src/wl/proto_*.odin)
#   ./build.sh build   build build/autode, build/test_client and build/x11_client (default)
#   ./build.sh test    run unit tests
set -euo pipefail
cd "$(dirname "$0")"

ODIN=${ODIN:-odin}
FLAGS=(-collection:autode=src -vet -strict-style)
PROTOCOLS=(
	protocols/wayland.xml
	protocols/xdg-shell.xml
	protocols/xdg-decoration-unstable-v1.xml
	protocols/linux-dmabuf-v1.xml
	protocols/viewporter.xml
	protocols/fractional-scale-v1.xml
	protocols/cursor-shape-v1.xml
	protocols/single-pixel-buffer-v1.xml
	protocols/xwayland-shell-v1.xml
	protocols/xdg-output-unstable-v1.xml
	protocols/primary-selection-unstable-v1.xml
)

gen() {
	mkdir -p build
	"$ODIN" build tools/scanner -out:build/scanner
	rm -f src/wl/proto_*.odin
	./build/scanner src/wl "${PROTOCOLS[@]}"
}

build() {
	mkdir -p build
	"$ODIN" check src/wl -no-entry-point "${FLAGS[@]}"
	"$ODIN" check src/x11 -no-entry-point "${FLAGS[@]}"
	"$ODIN" build src -out:build/autode "${FLAGS[@]}" -debug
	"$ODIN" build tests/test_client -out:build/test_client "${FLAGS[@]}" -debug
	"$ODIN" build tests/x11_client -out:build/x11_client "${FLAGS[@]}" -debug
}

test() {
	"$ODIN" test tests/wl "${FLAGS[@]}"
	"$ODIN" test tests/x11 "${FLAGS[@]}"
	"$ODIN" test tests/render "${FLAGS[@]}"
	"$ODIN" test tests/server "${FLAGS[@]}"
	tests/run_integration.sh
	python3 -I tests/mcp_smoke.py
}

case "${1:-build}" in
	gen) gen ;;
	build) build ;;
	test) test ;;
	all) gen; build; test ;;
	*) echo "usage: $0 [gen|build|test|all]" >&2; exit 2 ;;
esac
