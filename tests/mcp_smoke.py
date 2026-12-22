#!/usr/bin/env python3
"""MCP smoke test: drive `autode mcp` over stdio like an agent would."""
import base64, json, subprocess, sys, time

proc = subprocess.Popen(["./build/autode", "mcp", "--size", "1024x768", "--clock", "12:00"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
next_id = 0

def rpc(method, params=None, notify=False):
    global next_id
    msg = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        msg["params"] = params
    if not notify:
        next_id += 1
        msg["id"] = next_id
    proc.stdin.write(json.dumps(msg) + "\n")
    proc.stdin.flush()
    if notify:
        return None
    resp = json.loads(proc.stdout.readline())
    assert resp.get("id") == next_id, resp
    if "error" in resp:
        raise SystemExit(f"FAIL {method}: {resp['error']}")
    return resp["result"]

def tool(name, **args):
    res = rpc("tools/call", {"name": name, "arguments": args})
    if res.get("isError"):
        raise SystemExit(f"FAIL tool {name}: {res['content'][0]['text']}")
    return res

def text(res):
    return json.loads(res["content"][0]["text"])

def wait_output(pid, *expected):
    """Poll a client's stdout until it has every string: it prints an event some
    time after the tool call that caused it has returned."""
    deadline = time.monotonic() + 5
    while True:
        out = text(tool("app_output", pid=pid))["stdout"]
        missing = [e for e in expected if e not in out]
        if not missing:
            return
        if time.monotonic() > deadline:
            raise SystemExit(f"FAIL client {pid} did not print {missing}, only:\n{out}")
        time.sleep(0.05)

init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
assert init["serverInfo"]["name"] == "autode" and "tools" in init["capabilities"], init
rpc("notifications/initialized", notify=True)
tools = {t["name"] for t in rpc("tools/list")["tools"]}
for t in ("screenshot", "get_state", "click", "type_text", "press_key", "launch_app", "wait_for_window"):
    assert t in tools, f"missing tool {t}"
print(f"ok: initialize + tools/list ({len(tools)} tools)")

pid = text(tool("launch_app", command="./build/test_client --title 'MCP Window'"))["pid"]
win = text(tool("wait_for_window", title="MCP Window", timeout_ms=5000))
print("ok: launched pid", pid, "window", win["id"], "at", win["x"], win["y"])

tool("click", target=f"window.{win['id']}")
tool("type_text", text="hi")
tool("press_key", combo="ctrl+s")
wait_output(pid, "button 272 pressed", "key 35 pressed", "key 31 pressed")
print("ok: click/type/key delivered")

shot = tool("screenshot", scale=0.5)
img = shot["content"][0]
assert img["type"] == "image" and img["mimeType"] == "image/png"
png = base64.b64decode(img["data"])
assert png[:8] == b"\x89PNG\r\n\x1a\n"
meta = shot["content"][1]["text"]
assert '"width":512' in meta.replace(" ", ""), meta
print("ok: screenshot", len(png), "bytes;", meta[:60], "...")

state = text(tool("get_state"))
assert any(e["id"] == "taskbar.start" for e in state["elements"])
err = rpc("tools/call", {"name": "click", "arguments": {"target": "nope"}})
assert err["isError"] and "unknown target" in err["content"][0]["text"]
err = rpc("tools/call", {"name": "drag", "arguments": {"x1": 1, "y1": 1, "x2": 2, "y2": 2, "drop_modifiers": "a"}})
assert err["isError"] and "must be modifier keys" in err["content"][0]["text"], err
err = rpc("tools/call", {"name": "launch_app", "arguments": {"command": "true", "x11": True}})
assert err["isError"] and "Xwayland" in err["content"][0]["text"], err
print("ok: get_state + error reporting")

dpid = text(tool("launch_app", command=["./build/test_client", "--drop", "accept", "--title", "MCP Drop"]))["pid"]
dwin = text(tool("wait_for_window", title="MCP Drop", timeout_ms=5000))
r = text(tool("drop", target=f"window.{dwin['id']}", text="dropped by mcp"))
assert (r["dropped"], r["finished"], r["window_id"], r["action"]) == (True, True, dwin["id"], "copy"), r
wait_output(dpid, "drop_data text/plain;charset=utf-8 dropped by mcp")
assert text(tool("get_state"))["last_drop"]["result"] == "finished"
print("ok: drop onto window", dwin["id"])

tool("clipboard_set", text="clip by mcp")
tool("clipboard_set", text="primary by mcp", primary=True)
got = [text(tool("clipboard_get"))["text"], text(tool("clipboard_get", primary=True))["text"]]
assert got == ["clip by mcp", "primary by mcp"], got
print("ok: clipboard and primary selection")

proc.stdin.close()
proc.wait(timeout=5)

# Output scale 2: screenshots default to the logical size; scale=1 is the physical image.
proc = subprocess.Popen(["./build/autode", "mcp", "--size", "640x480", "--scale", "2", "--clock", "12:00"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
rpc("notifications/initialized", notify=True)
out = text(tool("get_state"))["output"]
assert (out["width"], out["height"], out["scale"], out["physical_width"]) == (640, 480, 2, 1280), out
def shot_meta(**args):
    res = tool("screenshot", **args)
    assert base64.b64decode(res["content"][0]["data"])[:8] == b"\x89PNG\r\n\x1a\n"
    return json.loads(res["content"][1]["text"].split(" (")[0])
m = shot_meta()
assert (m["width"], m["height"], m["scale"]) == (640, 480, 1), m
m = shot_meta(scale=1)
assert (m["width"], m["height"], m["scale"]) == (1280, 960, 2), m
print("ok: scale 2 screenshots (default logical 640x480, scale=1 physical 1280x960)")
proc.stdin.close()
proc.wait(timeout=5)

# Fractional output scale 1.5: the same rules, with a physical image of 960x720.
proc = subprocess.Popen(["./build/autode", "mcp", "--size", "640x480", "--scale", "1.5", "--clock", "12:00"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
rpc("notifications/initialized", notify=True)
out = text(tool("get_state"))["output"]
assert (out["width"], out["height"], out["scale"], out["physical_width"]) == (640, 480, 1.5, 960), out
m = shot_meta()
assert (m["width"], m["height"], m["scale"]) == (640, 480, 1), m
m = shot_meta(scale=1)
assert (m["width"], m["height"], m["scale"]) == (960, 720, 1.5), m
print("ok: scale 1.5 screenshots (default logical 640x480, scale=1 physical 960x720)")
r = text(tool("set_scale", scale=2))
assert (r["scale"], r["physical_width"], r["physical_height"]) == (2, 1280, 960), r
out = text(tool("get_state"))["output"]
assert (out["width"], out["height"], out["scale"], out["physical_width"]) == (640, 480, 2, 1280), out
m = shot_meta()
assert (m["width"], m["height"], m["scale"]) == (640, 480, 1), m
m = shot_meta(scale=1)
assert (m["width"], m["height"], m["scale"]) == (1280, 960, 2), m
err = rpc("tools/call", {"name": "set_scale", "arguments": {"scale": 5}})
assert err["isError"] and "scale must be from 1 to 4" in err["content"][0]["text"], err
print("ok: set_scale 1.5 -> 2 (screenshots follow, out of range refused)")
proc.stdin.close()
proc.wait(timeout=5)

# Two outputs: autode mcp passes --output on; get_state.outputs, output screenshots,
# move_window to an output.
proc = subprocess.Popen(["./build/autode", "mcp", "--output", "640x480", "--output", "320x240", "--clock", "12:00"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
rpc("notifications/initialized", notify=True)
schemas = {t["name"]: t["inputSchema"] for t in rpc("tools/list")["tools"]}
for name in ("screenshot", "move_window", "wait_for_change", "wait_for_stable"):
    assert "output" in schemas[name]["properties"], name
outs = text(tool("get_state"))["outputs"]
assert [(o["name"], o["x"], o["width"], o["primary"]) for o in outs] == [("AUTODE-1", 0, 640, True), ("AUTODE-2", 640, 320, False)], outs
m = shot_meta()
assert (m["width"], m["height"]) == (960, 480), m
m = shot_meta(output="AUTODE-2")
assert (m["x"], m["width"], m["height"]) == (640, 320, 240), m
tool("launch_app", command=["./build/test_client", "--size", "200x150"])
win = text(tool("wait_for_window", title="Auto DE Test Client"))
assert win["output"] == "AUTODE-1", win
w = text(tool("move_window", window_id=win["id"], output="AUTODE-2"))
assert (w["x"], w["output"]) == (656, "AUTODE-2"), w
print("ok: two outputs (get_state.outputs, output screenshot, move_window output)")
o = text(tool("add_output", width=400, height=300))
assert (o["name"], o["x"], o["y"], o["width"]) == ("AUTODE-3", 960, 0, 400), o
o = text(tool("configure_output", output="AUTODE-3", y=100))
assert (o["x"], o["y"]) == (960, 100), o
err = rpc("tools/call", {"name": "remove_output", "arguments": {"output": "AUTODE-1"}})
assert err["isError"] and "cannot remove the primary output" in err["content"][0]["text"], err
tool("remove_output", output="AUTODE-2")
st = text(tool("get_state"))
assert [o["name"] for o in st["outputs"]] == ["AUTODE-1", "AUTODE-3"], st["outputs"]
w = next(x for x in st["windows"] if x["id"] == win["id"])
assert (w["x"], w["output"]) == (16, "AUTODE-1"), w
print("ok: add_output, configure_output, remove_output (window moved to the primary)")
err = rpc("tools/call", {"name": "view", "arguments": {"zoom": 0.5}})
assert err["isError"] and "no nested view" in err["content"][0]["text"], err
print("ok: view in a headless session is refused")
proc.stdin.close()
proc.wait(timeout=5)

# The ready line gains xdisplay= with --xwayland; the control path must still parse.
import shutil
if shutil.which("Xwayland"):
    proc = subprocess.Popen(["./build/autode", "mcp", "--xwayland"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}})
    rpc("notifications/initialized", notify=True)
    xw = text(tool("get_state"))["xwayland"]
    assert xw["display"].startswith(":") and xw["state"] == "listening", xw
    print("ok: --xwayland session", xw["display"])
    pid = text(tool("launch_app", command=["./build/x11_client", "--title", "MCP X11"], x11=True))["pid"]
    win = text(tool("wait_for_window", title="MCP X11", timeout_ms=10000))
    assert win["backend"] == "x11" and win["pid"] == pid and win["mapped"], win
    print("ok: launch_app x11=true, window", win["id"], "backend", win["backend"])
    proc.stdin.close()
    proc.wait(timeout=5)

print("mcp smoke test passed")
