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
mkdir "$work"/{data,cache,state,audio,model}
touch "$work/config.toml"
model=$work/model
if [[ -n "${2:-}" ]]; then model=$(cd "$2" && pwd -P); fi
cat > "$work/probe.py" <<'PY'
import os, socket, subprocess, sys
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
elif name == "clipboard":
    import ctypes
    lib = ctypes.CDLL(None); port = ctypes.c_uint32()
    code = lib.bootstrap_look_up(ctypes.c_uint32.in_dll(lib, "bootstrap_port"), b"com.apple.pasteboard.1", ctypes.byref(port))
    if code: raise OSError(code, "no clipboard")
elif name == "serve":
    # Another process connects: the model itself may not open connections.
    s = listen(); s.settimeout(10); print(s.getsockname()[1], flush=True); s.accept()
elif name == "own": open(work + "/data/note", "w").write("x"); open(work + "/data/note").read()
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
trap 'kill $listener 2>/dev/null || true; rm -rf "$work" "$secret"' EXIT
for _ in $(seq 50); do [[ -s $port_file ]] && break; sleep 0.1; done
PROBE_PORT=$(cat "$port_file"); export PROBE_PORT
python=$runtime/python/bin/python3
free() { "$python" -IB "$work/probe.py" "$1" "$work" "$secret"; }
boxed() {
    /usr/bin/sandbox-exec -f scripts/model-sandbox.sb -D RUNTIME="$runtime" -D MODEL="$model" -D SERVER=1 \
        -D SCRIPT="$work/probe.py" -D DATA="$work/data" -D CACHE="$work/cache" -D STATE="$work/state" \
        -D CONFIG="$work/config.toml" -D AUDIO="$work/audio" "$python" -IB "$work/probe.py" "$1" "$work" "$secret"
}
failed=0
for probe in own metal; do
    boxed "$probe" >"$work/out" 2>&1 || { echo "error: blocked but needed: $probe"; tail -3 "$work/out"; failed=1; }
done
boxed serve >"$work/serve" 2>&1 & server=$!
for _ in $(seq 50); do [[ -s $work/serve ]] && break; sleep 0.1; done
/usr/bin/python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5)' "$(head -1 "$work/serve")" || failed=1
wait $server || { echo "error: blocked but needed: serve"; tail -3 "$work/serve"; failed=1; }
for probe in read list write web dns local program fork exec clipboard; do
    if ! free "$probe" >"$work/out" 2>&1; then
        # Without a connection the internet probes cannot show anything.
        if [[ $probe == web || $probe == dns ]]; then echo "skipped (offline): $probe"; continue; fi
        echo "error: probe does not work without the sandbox: $probe"; tail -3 "$work/out"; failed=1; continue
    fi
    if boxed "$probe" >"$work/out" 2>&1; then echo "error: allowed: $probe"; failed=1
    elif ! grep -qE 'PermissionError|Operation not permitted|gaierror|no clipboard' "$work/out"; then
        echo "error: $probe failed for another reason"; tail -3 "$work/out"; failed=1
    else echo "blocked: $probe"; fi
done
[[ $failed == 0 ]] || exit 1
echo "Model sandbox holds"
