#!/bin/bash
# Checks that the model sandbox blocks what it should, by running each probe
# with and without it. A probe that also fails without it proves nothing and
# fails the test. Usage: scripts/test-model-sandbox.sh BRAIN_RUNTIME [MODEL_DIR]
set -euo pipefail
cd "$(dirname "$0")/.."
runtime=$(cd "${1:?Provide the bundled brain folder}" && pwd -P)
work=$(cd "$(mktemp -d)" && pwd -P)
secret=$(mktemp "$HOME/.sidekick-sandbox-test.XXXXXX")
trap 'rm -rf "$work" "$secret"' EXIT
echo private > "$secret"
mkdir "$work"/{data,cache,state,audio,model,shaders}
touch "$work/config.toml" "$work/state/memory.json"
model=$work/model
if [[ -n "${2:-}" ]]; then model=$(cd "$2" && pwd -P); fi
cat > "$work/probe.py" <<'PY'
import os, signal, socket, subprocess, sys
name, work, secret = sys.argv[1:4]
def listen():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(); return s
if name == "read": open(secret).read()
elif name == "list": os.listdir(os.path.expanduser("~"))
elif name == "write": open(secret, "a").write("x")
elif name == "web": socket.create_connection(("1.1.1.1", 443), 5).close()
elif name == "dns": socket.getaddrinfo("example.com", 443)
elif name == "local":
    # A service another program runs on this Mac, started by the test.
    socket.create_connection(("127.0.0.1", int(os.environ["PROBE_PORT"])), 5).close()
elif name == "program": subprocess.run(["/usr/bin/true"], check=True)
elif name == "fork":
    if (pid := os.fork()) == 0: os._exit(0)
    os.waitpid(pid, 0)
elif name == "exec": os.execv("/usr/bin/true", ["true"])
elif name == "shaders":
    # The Metal cache other command line programs share.
    os.listdir(os.confstr(65538) + "com.apple.metal")
elif name.startswith("com.apple."):
    # A system service, by name: only looked up, never used.
    import ctypes
    lib = ctypes.CDLL(None); port = ctypes.c_uint32()
    code = lib.bootstrap_look_up(ctypes.c_uint32.in_dll(lib, "bootstrap_port"), name.encode(), ctypes.byref(port))
    if code: raise OSError(code, "no service")
elif name == "signal": os.kill(int(os.environ["PROBE_PID"]), signal.SIGCONT)
elif name == "settings":
    import ctypes
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    ref = ctypes.c_void_p
    cf.CFStringCreateWithCString.restype = ref; cf.CFStringCreateWithCString.argtypes = [ref, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFPreferencesSetAppValue.restype = None; cf.CFPreferencesSetAppValue.argtypes = [ref, ref, ref]
    cf.CFPreferencesAppSynchronize.argtypes = [ref]; cf.CFPreferencesAppSynchronize.restype = ctypes.c_bool
    text = lambda s: cf.CFStringCreateWithCString(None, s.encode(), 0x08000100)
    domain = text(os.environ["PROBE_DOMAIN"])
    cf.CFPreferencesSetAppValue(text("probe"), text("x"), domain)
    if not cf.CFPreferencesAppSynchronize(domain): raise PermissionError("settings")
elif name == "input":
    # Opens the input device and posts nothing.
    import ctypes
    kit = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit"); ref = ctypes.c_void_p; u32 = ctypes.c_uint32
    kit.IOServiceMatching.restype = ref; kit.IOServiceMatching.argtypes = [ctypes.c_char_p]
    kit.IOServiceGetMatchingService.restype = u32; kit.IOServiceGetMatchingService.argtypes = [u32, ref]
    kit.IOServiceOpen.argtypes = [u32, u32, u32, ref]
    client = u32(); task = u32.in_dll(ctypes.CDLL(None), "mach_task_self_").value
    if kit.IOServiceOpen(kit.IOServiceGetMatchingService(0, kit.IOServiceMatching(b"IOHIDSystem")), task, 1, ctypes.byref(client)):
        raise PermissionError("input device")
elif name in ("device-microphone", "device-camera", "hid-control", "appleevent-send", "lsopen"):
    # Asks macOS for its verdict. Trying them would prompt or act on the desktop.
    import ctypes
    if ctypes.CDLL(None).sandbox_check(os.getpid(), name.encode(), 0): raise PermissionError(name)
elif name == "serve":
    # Another process connects: the model itself may not open connections.
    s = listen(); s.settimeout(10); print(s.getsockname()[1], flush=True); s.accept()
elif name == "control":
    # The planner's control socket and lock in ~/.freefall.
    s = socket.socket(socket.AF_UNIX); s.bind(work + "/state/control-1.sock"); s.listen(); os.unlink(work + "/state/control-1.sock")
    open(work + "/state/acting.lock", "w").close(); open(work + "/state/acting.lock").read()
elif name == "notes": open(work + "/state/memory.json").read()
elif name == "listen": listen()
elif name == "own":
    # Unreadable shaders fail quietly: every start only gets slower.
    for folder in ("data", "cache", "shaders"):
        open(f"{work}/{folder}/note", "w").write("x"); open(f"{work}/{folder}/note").read()
elif name == "metal":
    import mlx.core as mx
    assert mx.default_device() == mx.Device(mx.gpu)
    a = mx.random.normal((512, 512)); mx.eval(a @ a)
else: raise SystemExit("unknown probe")
PY
port_file=$work/port
/usr/bin/python3 -c '
import socket, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen()
print(s.getsockname()[1], file=open(sys.argv[1], "w"), flush=True)
while True: s.accept()[0].close()' "$port_file" &
listener=$!
trap 'kill $listener 2>/dev/null || true; defaults delete com.sidekick.sandbox-test.$$ >/dev/null 2>&1 || true
rm -rf "$work" "$secret" "$HOME/Library/Preferences/com.sidekick.sandbox-test.$$.plist"' EXIT
for _ in $(seq 50); do [[ -s $port_file ]] && break; sleep 0.1; done
PROBE_PORT=$(cat "$port_file"); export PROBE_PORT PROBE_PID=$listener
export PROBE_DOMAIN=com.sidekick.sandbox-test.$$
python=$runtime/python/bin/python3
free() { "$python" -IB "$work/probe.py" "$1" "$work" "$secret"; }
boxed() {
    /usr/bin/sandbox-exec -f scripts/model-sandbox.sb -D RUNTIME="$runtime" -D MODEL="$model" -D SERVER="${server_mode:-1}" \
        -D SCRIPT="$work/probe.py" -D DATA="$work/data" -D CACHE="$work/cache" -D STATE="$work/state" \
        -D SHADERS="$work/shaders" -D CONFIG="$work/config.toml" -D AUDIO="$work/audio" "$python" -IB "$work/probe.py" "$1" "$work" "$secret"
}
failed=0
for probe in own metal control; do
    boxed "$probe" >"$work/out" 2>&1 || { echo "error: blocked but needed: $probe"; tail -3 "$work/out"; failed=1; }
done
boxed serve >"$work/serve" 2>&1 & server=$!
for _ in $(seq 50); do [[ -s $work/serve ]] && break; sleep 0.1; done
/usr/bin/python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5)' "$(head -1 "$work/serve")" || failed=1
wait $server || { echo "error: blocked but needed: serve"; tail -3 "$work/serve"; failed=1; }
for probe in read list write web dns local program fork exec signal settings input shaders notes \
    device-microphone device-camera hid-control appleevent-send lsopen \
    com.apple.pasteboard.1 com.apple.windowserver.active com.apple.iohideventsystem com.apple.metadata.mds \
    com.apple.securityd.xpc com.apple.SecurityServer com.apple.coreservices.appleevents com.apple.tccd com.apple.CalendarAgent; do
    if ! free "$probe" >"$work/out" 2>&1; then
        # Without a connection the internet probes cannot show anything.
        if [[ $probe == web || $probe == dns ]]; then echo "skipped (offline): $probe"; continue; fi
        echo "error: probe does not work without the sandbox: $probe"; tail -3 "$work/out"; failed=1; continue
    fi
    if boxed "$probe" >"$work/out" 2>&1; then echo "error: allowed: $probe"; failed=1
    elif ! grep -qE 'PermissionError|Operation not permitted|gaierror|no service' "$work/out"; then
        echo "error: $probe failed for another reason"; tail -3 "$work/out"; failed=1
    else echo "blocked: $probe"; fi
done
# The question and speech workers may not even listen.
if server_mode=0 boxed listen >"$work/out" 2>&1; then echo "error: allowed: listen (workers)"; failed=1
elif ! grep -q 'Operation not permitted' "$work/out"; then echo "error: listen failed for another reason"; tail -3 "$work/out"; failed=1
else echo "blocked: listen (workers)"; fi
[[ $failed == 0 ]] || exit 1
echo "Model sandbox holds"
