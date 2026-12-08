#!/usr/bin/env python3
"""The bench across profiles, checked in a hidden probe.

Build first (`./build.sh`), then `python3 Tests/bench_profiles.py` from a
worktree. Uses split_view.py's harness, started hidden in a world of its own;
every window is checked to stay off screen.

Checked here:
- each tab the bench lists says its profile and its window;
- `--profile NAME` (request "profile") aims a command at that profile's
  window: what it opens lands there, signed in as that profile;
- `tabs all` lists every window's tabs, of both profiles;
- a tab's id reaches it whichever profile it is in, with no --profile;
- a profile with no window open, or none of that name, is refused;
- ./bench prints <Profile> beside each tab once two profiles are listed.
"""
import subprocess
import sys
import threading
import time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("bench-prof")
ROOT = Path(__file__).resolve().parent.parent
seen = {}


class Site(BaseHTTPRequestHandler):
    def do_GET(self):
        seen[self.path] = self.headers.get("Cookie") or ""
        headers = [("Content-Type", "text/html")]
        if self.path.startswith("/set"):
            who = self.path.split("v=", 1)[1]
            headers.append(("Set-Cookie", f"who={who}; Path=/; Max-Age=3600"))
        data = f"<!doctype html><title>{self.path.strip('/')}</title><p>{self.path}".encode()
        self.send_response(200)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers(); self.wfile.write(data)

    def log_message(self, *a): pass


srv = ThreadingHTTPServer(("127.0.0.1", 0), Site)
threading.Thread(target=srv.serve_forever, daemon=True).start()
SITE = f"http://127.0.0.1:{srv.server_port}"


def sent(path, within=6):
    until = time.time() + within
    while path not in seen and time.time() < until: time.sleep(0.1)
    return seen.get(path)


def bench_cli(*args):
    r = subprocess.run([str(ROOT / "bench"), "--world", sv.W, *args], capture_output=True, text=True, timeout=30)
    return r.stdout + r.stderr


def main():
    t = sv.T()
    try:
        sv.setup()
        sv.launch()
        print("— one profile", flush=True)
        a = sv.cmd({"do": "open", "url": f"{SITE}/set?v=personal"})
        t.ok("a tab says its profile and window", a.get("profile") == "Personal" and a.get("window") == 1, a)
        try:
            sv.cmd({"do": "tabs", "profile": "Stashit"})
            refused = ""
        except RuntimeError as e:
            refused = str(e)
        t.ok("no Stashit yet: refused, naming the profiles", "no window" in refused and "Personal" in refused, refused)

        print("— a second profile, Stashit", flush=True)
        sv.cmd({"do": "profile", "action": "new", "name": "Stashit"})
        sv.cmd({"do": "profile", "action": "window", "name": "Stashit"})
        time.sleep(1.5)
        ws = sv.cmd({"do": "windows"})["windows"]
        t.ok("no window on screen", not any(w["shown"] for w in ws), ws)
        if any(w["shown"] for w in ws):
            sys.exit("a window reached the screen: stopped")

        b = sv.cmd({"do": "open", "url": f"{SITE}/set?v=stashit", "profile": "stashit"})
        t.ok("--profile opens in that profile's window", b.get("profile") == "Stashit" and b.get("window") == 2, b)
        time.sleep(1)
        b2 = sv.cmd({"do": "open", "url": f"{SITE}/echo?st", "profile": "Stashit"})
        a2 = sv.cmd({"do": "open", "url": f"{SITE}/echo?pe"})
        t.ok("Stashit's tab sends Stashit's cookie", sent("/echo?st") == "who=stashit", seen.get("/echo?st"))
        t.ok("without --profile, Personal's", sent("/echo?pe") == "who=personal" and a2.get("profile") == "Personal",
             (seen.get("/echo?pe"), a2.get("profile")))

        mine = sv.cmd({"do": "tabs", "profile": "Stashit"})["tabs"]
        t.ok("tabs --profile Stashit: only Stashit's", mine and all(x["profile"] == "Stashit" for x in mine), mine)
        every = sv.cmd({"do": "tabs", "all": True})["tabs"]
        ids = {x["id"]: x["profile"] for x in every}
        t.ok("tabs all: both profiles' tabs, each its own",
             ids.get(a["id"]) == "Personal" and ids.get(b["id"]) == "Stashit" and ids.get(b2["id"]) == "Stashit", ids)

        v = sv.cmd({"do": "eval", "id": b2["id"], "js": "document.title"})
        t.ok("a Stashit tab's id reaches it with no --profile", v.get("value") == "echo?st", v)

        out = bench_cli("tabs", "all")
        t.ok("./bench tabs all marks each tab's profile", "<Stashit>" in out and "<Personal>" in out, out)
        out = bench_cli("--profile", "Stashit", "tabs")
        t.ok("./bench --profile Stashit tabs lists Stashit's", "echo?st" in out and "echo?pe" not in out, out)
    finally:
        sv.finish()
    t.done()
    return t


if __name__ == "__main__":
    sys.exit(1 if main().failed else 0)
