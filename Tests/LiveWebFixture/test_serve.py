"""Exercise the real fixture with an ephemeral loopback client and no browser."""
from base64 import b64encode
from hashlib import sha256
from http.client import HTTPConnection
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from urllib.parse import urlsplit


class FixtureTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which("node"), "Node required only for browserless event checks")
    def test_search_and_toggle(self):
        from serve import ITEMS, SCRIPT
        simulated = """
const assert = require('node:assert/strict');
const data = JSON.parse(require('node:fs').readFileSync(0, 'utf8'));
const items = data.items.map(textContent => ({textContent}));
const controls = {input:{}, button:{}, h1:{}, '#empty':{hidden:true}, '#details':{hidden:true}};
for (const node of Object.values(controls)) {
  node.addEventListener = (event, listener) => node[event] = listener;
  node.setAttribute = (attribute, value) => node[attribute] = value;
}
const page = {querySelector: selector => controls[selector],
              querySelectorAll: selector => selector === 'li' ? items : []};
new Function('document', data.script)(page);
for (let pass = 0; pass < 25; pass++) {
  for (const [query, expected] of [['BLUE',1], ['field trip',2], ['absent',0], ['<script>',0], ['',3]]) {
    controls.input.value = query;
    controls.input.input();
    assert.equal(items.filter(item => !item.hidden).length, expected);
    assert.equal(controls['#empty'].hidden, expected !== 0);
    assert.equal(page.title, 'Search · ' + expected + (expected === 1 ? ' match' : ' matches') + ' — Sidekick test');
  }
  for (const open of [true, false]) {
    controls.button.click();
    assert.equal(controls.button['aria-expanded'], String(open));
    assert.equal(controls['#details'].hidden, !open);
    assert.equal(page.title, (open ? 'Show details' : 'Details hidden') + ' — Sidekick test');
  }
}
"""
        data = dict(script=SCRIPT, items=[name + " " + value for name, value in ITEMS.items()])
        subprocess.run(["node", "-e", simulated], input=json.dumps(data), text=True, timeout=5, check=True)

    def test_disposable_fixture(self):
        path = Path(__file__).with_name("serve.py")
        proc = subprocess.Popen([sys.executable, "-B", str(path)], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
        try:
            url = urlsplit(proc.stdout.readline().strip())
            self.assertEqual(url.hostname, "127.0.0.1")
            folder = Path(proc.stdout.readline().strip())
            self.assertTrue(folder.name.startswith("Sidekick-Notes-"))
            self.assertEqual(sorted(p.name for p in folder.iterdir()),
                             ["Amber Calendar.txt", "Blue Notebook.txt", "Mint Checklist.txt"])

            def get(route, status=200, headers=None, method="GET"):
                client = HTTPConnection(url.hostname, url.port, timeout=3)
                try:
                    client.request(method, route, headers=headers or {})
                    reply = client.getresponse()
                    self.assertEqual(reply.status, status, route)
                    html = reply.read().decode()
                    if status == 200:
                        policy = reply.getheader("Content-Security-Policy")
                        self.assertIn("form-action 'none'", policy)
                        self.assertNotIn("unsafe-inline", policy)
                        for tag in ("script", "style"):
                            if f"<{tag}>" in html:
                                source = html.split(f"<{tag}>")[1].split(f"</{tag}>")[0].encode()
                                digest = b64encode(sha256(source).digest()).decode()
                                self.assertIn(f"{tag}-src 'sha256-{digest}'", policy)
                    return html
                finally:
                    client.close()

            home = get("/")
            self.assertNotIn("<form", home)
            for label in ['aria-label="Search"', 'type="button"', ">Show details</button>",
                          ">Next page</a>"]:
                self.assertEqual(home.count(label), 1)
            for _ in range(10):
                self.assertIn(">Go back</a>", get("/next"))
                self.assertIn("<title>Go back", get("/back"))
            for route in ["/../serve.py", "/serve.py", "//next", "/%2e%2e/notes", "/favicon.ico",
                          "/?q=test", "/search?q=blue", "/details"]:
                get(route, 404)
            get("/", 403, headers={"Host": "example.invalid"})
            get("/", 501, method="POST")
        finally:
            proc.terminate()
            try:
                out, err = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
                raise
        self.assertEqual((proc.returncode, out, err), (0, "", ""))
        self.assertFalse(folder.exists())


if __name__ == "__main__":
    unittest.main()
