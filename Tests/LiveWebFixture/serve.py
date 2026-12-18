"""Disposable, loopback-only Safari and Finder fixture. No application automation."""
from base64 import b64encode
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import signal
from tempfile import TemporaryDirectory


ITEMS = {
    "Blue Notebook": "Meeting notes and a sketch of the ocean.",
    "Amber Calendar": "Dates for the next field trip.",
    "Mint Checklist": "A short packing list for the field trip.",
}

STYLE = """
:root {color-scheme:light dark; font:17px/1.45 system-ui; --blue:#195bd7; --line:#ced8ec}
body {margin:0; background:#f3f7ff; color:#162747}
main {max-width:38rem; margin:5vh auto; padding:1.5rem; background:white;
      border:1px solid var(--line); border-radius:20px}
p, h1 {margin:0 0 .65rem}
h1 {font-size:1.55rem}
small {color:var(--blue); font-weight:700}
nav {display:flex; flex-wrap:wrap; gap:.6rem; align-items:center; margin:1rem 0}
input, button, a {padding:.55rem .85rem; border-radius:10px; font:inherit}
input {box-sizing:border-box; width:100%; border:1px solid var(--line)}
button {background:#195bd7; color:white; border:0; cursor:pointer}
a {color:var(--blue)}
:focus-visible {outline:3px solid var(--blue); outline-offset:3px}
ul {list-style:none; padding:0; margin:0}
li {padding:.6rem 0; border-top:1px solid var(--line)}
@media (prefers-color-scheme:dark) {
  :root {--blue:#93c4ff; --line:#384863}
  body {background:#0d1625; color:#edf4ff}
  main {background:#16243b}
}
"""

SEARCH = """
<input type="search" aria-label="Search" placeholder="Search" autocomplete="off" maxlength="100">
<nav>
  <button type="button" aria-expanded="false" aria-controls="details">Show details</button>
  <a href="/next">Next page</a>
</nav>
<p id="details" hidden>All three notes are disposable local test data.</p>
<p id="empty" hidden>No matching notes.</p>
"""

SCRIPT = """
const search = document.querySelector('input');
const toggle = document.querySelector('button');
const details = document.querySelector('#details');
const empty = document.querySelector('#empty');
const items = document.querySelectorAll('li');
const heading = document.querySelector('h1');
function updateTitle(text) {
  heading.textContent = text;
  document.title = text + ' — Sidekick test';
}
search.addEventListener('input', () => {
  const query = search.value.trim().toLowerCase();
  let count = 0;
  for (const item of items) {
    item.hidden = !item.textContent.toLowerCase().includes(query);
    if (!item.hidden) count++;
  }
  empty.hidden = count !== 0;
  updateTitle('Search · ' + count + (count === 1 ? ' match' : ' matches'));
});
toggle.addEventListener('click', () => {
  details.hidden = !details.hidden;
  toggle.setAttribute('aria-expanded', String(!details.hidden));
  updateTitle(details.hidden ? 'Details hidden' : 'Show details');
});
"""


def source_hash(code):
    return "'sha256-" + b64encode(sha256(code.encode()).digest()).decode() + "'"


CSP = (f"default-src 'none'; style-src {source_hash(STYLE)}; script-src {source_hash(SCRIPT)}; "
       "form-action 'none'; base-uri 'none'; frame-ancestors 'none'")


def render(path):
    """Generate markup in memory. No path is used for file access."""
    if path == "/next":
        title = "Next page"
        body = '<p>Page two is ready.</p><a href="/back">Go back</a>'
    else:
        title = "Go back" if path == "/back" else "Browse notes"
        body = SEARCH + "<ul>" + "".join(
            f"<li><strong>{name}</strong> <br>{detail}</li>" for name, detail in ITEMS.items()
        ) + f"</ul><script>{SCRIPT}</script>"
    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title} — Sidekick test</title><style>{STYLE}</style></head>
<body><main><small>Sidekick · Local fixture</small><h1>{title}</h1>{body}</main></body></html>""".encode()


class Handler(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *args):
        pass

    def do_GET(self):
        hosts = self.headers.get_all("Host")
        if hosts != [f"127.0.0.1:{self.server.server_port}"]:
            return self.reply(403)
        if self.requestline.split()[1] != self.path or self.path not in {"/", "/next", "/back"}:
            return self.reply(404)
        self.reply(200, render(self.path))

    def reply(self, status, data=b""):
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)


class Fixture(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)

    def handle_error(self, request, client_address):
        # Never dump a request or query on a closed browser connection.
        pass


def make_notes(folder):
    for name, detail in ITEMS.items():
        (folder / (name + ".txt")).write_text(detail + "\n", encoding="utf-8")


def stop(*_):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop)
    try:
        with Fixture() as server, TemporaryDirectory(prefix="Sidekick-Notes-") as temp:
            folder = Path(temp).resolve()
            make_notes(folder)
            print(f"http://127.0.0.1:{server.server_port}/", flush=True)
            print(folder, flush=True)
            server.serve_forever()
    except KeyboardInterrupt:
        pass
