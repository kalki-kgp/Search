#!/usr/bin/env python3
"""bench's actions telling the truth, and its outline saying what it can't see.

Build first (`./build.sh`), then `python3 Tests/bench_actions.py`. A page on
127.0.0.1 has a cookie banner over a button, a disabled button, a button
that takes only a hand's click, selects (one with a disabled option, one
that takes several), a button in a same-origin frame pushed down the page, a
button in an open shadow root, another site's frame, a canvas, a span that
is clicked though nothing says it is, links with no words, a search box two
sections deep, a main with a long lead and parts after it, a feed that loads
rows as it scrolls, and a menu that opens on hover.

Why (Dec 2026, BENCH_IMPROVEMENT_REPORT.md): tap said ok for a covered
button that never got the press; type on a select threw; an action took
half a second however little it did; opening a big section listed its
lead's links and hid its parts; another site's frame and a canvas looked
like nothing at all.
"""
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("bench-actions")

INNER = b"""<!doctype html><meta charset=utf-8><title>inner</title>
<body style="margin:0"><div style="height:70px"></div>
<button id=ib style="margin-left:120px" onclick="parent.hitInner = (parent.hitInner || 0) + 1">Inner button</button></body>"""

PAGE = """<!doctype html><meta charset=utf-8><title>actions</title>
<style>
  body { margin: 0; font: 16px sans-serif }
  #veil { position: fixed; inset: 0; background: rgba(240,240,240,.97); z-index: 10; padding: 40px }
  #feed { height: 200px; overflow: auto; border: 1px solid #999 }
  #feed li { height: 40px }
  #sub { display: none }
</style>
<div id=veil><p>We use cookies to make this site work.</p><button id=accept onclick="document.getElementById('veil').remove()">Accept</button></div>
<h1>Actions</h1>
<nav aria-label="Tools"><form role=search><input id=q aria-label="Find a thing"><button type=button>Go</button></form></nav>
<button id=under onclick="window.hitUnder = (window.hitUnder || 0) + 1">Under the banner</button>
<button id=off disabled onclick="window.hitOff = 1">Off</button>
<button id=trusted>Trusted only</button>
<select id=size aria-label="Size"><option value=s>Small</option><option value=m>Medium</option><option value=l disabled>Large</option></select>
<select id=tops aria-label="Toppings" multiple><option value=c>Cheese</option><option value=o>Olives</option><option value=p>Peppers</option></select>
<input type=checkbox id=cb aria-label="Agree">
<a href="/wiki/Main_Page" id=logo><svg width=20 height=20><rect width=20 height=20></rect></svg></a>
<a href="/somewhere" id=pic><img alt="Company logo" width=20 height=20 src="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='20' height='20'/%3E"></a>
<span id=fake style="cursor:pointer" onclick="window.hitFake = 1">Show more</span>
<canvas id=cv aria-label="Sales chart" width=200 height=100></canvas>
<div id=menu style="width:120px">Menu<div id=sub><a href="#x">Hidden item</a></div></div>
<div id=host></div>
<div id=feed><ul id=rows aria-label="rows">ROWS</ul></div>
<main>
  <p>LEAD</p>
  <h2>Early life</h2><p>Born somewhere a long time ago, and that is where this part of the story starts to be told.</p>
  <h2>Career</h2><p>Worked at many places over the years, and this is the part where the work is told in some detail.</p>
  <h2>Legacy</h2><p>Remembered for many things, and this is the part that tells which ones and why they matter.</p>
</main>
<div style="height:900px"></div>
<iframe id=same src="/inner" width=320 height=160 style="margin-left:60px;border:8px solid #333"></iframe>
<iframe id=other src="http://localhost:PORT/inner" width=320 height=160></iframe>
<script>
  document.getElementById('trusted').addEventListener('click', function (e) { if (e.isTrusted) this.textContent = 'Pressed by hand'; });
  document.getElementById('menu').addEventListener('mouseenter', function () { document.getElementById('sub').style.display = 'block'; });
  var root = document.getElementById('host').attachShadow({ mode: 'open' });
  root.innerHTML = '<button id=sb>Shadow button</button>';
  root.getElementById('sb').onclick = function () { window.hitShadow = (window.hitShadow || 0) + 1; };
  var feed = document.getElementById('feed'), rows = document.getElementById('rows'), n = 10;
  feed.addEventListener('scroll', function () {
    if (feed.scrollTop + feed.clientHeight >= feed.scrollHeight - 50 && n < 40) {
      for (var i = 0; i < 10; i++) { n++; var li = document.createElement('li'); li.innerHTML = '<a href="#r' + n + '">Row ' + n + '</a>'; rows.appendChild(li); }
    }
  });
</script>
"""
ROWS = "".join(f'<li><a href="#r{i}">Row {i}</a></li>' for i in range(1, 11))
LEAD = " ".join(f'<a href="/wiki/Lead_{i}">lead {i}</a>' for i in range(1, 21))


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/inner"):
            body = INNER
        else:
            body = PAGE.replace("ROWS", ROWS).replace("LEAD", LEAD).replace("PORT", str(self.server.server_port)).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def number(text, words):
    line = next((l for l in text.splitlines() if words in l and not l.startswith("!")), "")
    m = re.search(r"\[(\d+)\]", line)
    return "@" + m.group(1) if m else None


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    t = sv.T()
    sv.setup()
    sv.launch()
    try:
        tab = sv.cmd({"do": "open", "url": f"http://127.0.0.1:{srv.server_port}/page"})["id"]
        sv.cmd({"do": "wait", "id": tab, "seconds": 10})
        time.sleep(0.5)
        ev = lambda js: sv.cmd({"do": "eval", "id": tab, "js": js}).get("value")
        see = lambda **k: sv.cmd({"do": "see", "id": tab, **k})["page"]

        def refused(req):
            try:
                r = sv.cmd(req)
                return "", r
            except RuntimeError as e:
                return str(e), None

        # ---- tap: covered, disabled, then through
        err, r = refused({"do": "tap", "id": tab, "selector": "#under"})
        t.ok("tap refuses a button the cookie banner covers, and says what covers it",
             "blocked" in err and "We use cookies" in err and not ev("window.hitUnder || 0"), (err, r))
        err, _ = refused({"do": "tap", "id": tab, "selector": "#off"})
        t.ok("tap refuses a disabled button", "blocked" in err and "disabled" in err, err)
        err, _ = refused({"do": "click", "id": tab, "selector": "#off"})
        t.ok("…and so does a script's click", "blocked" in err and "disabled" in err, err)
        r = sv.cmd({"do": "tap", "id": tab, "selector": "#accept"})
        t.ok("tap on the banner's own button goes through, and says it was a tap", r.get("how") == "tap" and not ev("!!document.getElementById('veil')"), r)
        r = sv.cmd({"do": "tap", "id": tab, "selector": "#under"})
        t.ok("…and then the button under it takes a tap", ev("window.hitUnder || 0") == 1, r)

        # ---- what was pressed, and whether the page took it
        r = sv.cmd({"do": "click", "id": tab, "selector": "#trusted"})
        t.ok("a script's click a page ignores is said to have changed nothing, with tap to try",
             r.get("how") == "script click" and "nothing visible changed" in r.get("after", "") and "try tap" in r.get("after", ""), r)
        r = sv.cmd({"do": "tap", "id": tab, "selector": "#trusted"})
        t.ok("…and tap gets through", ev("document.getElementById('trusted').textContent") == "Pressed by hand", r)

        # ---- the outline
        page = see(max=200)
        t.ok("a select is listed with what it says and its options",
             'combobox "Size" ="Small" (3 options: "Small", "Medium", "Large" (disabled))' in page or
             'select "Size" ="Small" (3 options: "Small", "Medium", "Large" (disabled))' in page, page)
        t.ok("a link with no words is called by where it goes", 'link "(Main Page)"' in page, page)
        t.ok("a link with a picture is called by the picture's alt", 'link "Company logo"' in page, page)
        t.ok("a span made to be clicked is listed as clickable", 'clickable "Show more"' in page, page)
        t.ok("a canvas is listed, as pixels", 'canvas "Sales chart" 200×100, drawn: no words to read' in page, page)
        page = see(max=40)
        t.ok("what the outline can't read is said: another site's frame and a canvas",
             "not in this outline:" in page and "1 frame from another site (localhost:" in page and "1 canvas" in page, page)
        t.ok("a search box two sections down is shown open", 'textbox "Find a thing"' in page, page)
        main_ = see(open=["main"])
        lines = [l for l in main_.splitlines() if re.match(r"\s+\[\d+\]", l)]
        t.ok("opening a section with parts lists a few controls, then its parts",
             len(lines) <= 8 and "§early-life" in main_ and "§legacy" in main_ and "see ID §main all" in main_, main_)
        every = see(open=["main"], all=True, max=200)
        t.ok("…and all lists every control in it", 'link "lead 20"' in every, every)

        # ---- selects and fields
        page = see(max=200)
        size, tops, box = number(page, '"Size"'), number(page, '"Toppings"'), number(page, '"Agree"')
        r = sv.cmd({"do": "type", "id": tab, "selector": size, "text": "Medium"})
        t.ok("type chooses a select's option by what it says", ev("document.getElementById('size').value") == "m" and 'now "Medium"' in r.get("after", ""), r)
        r = sv.cmd({"do": "type", "id": tab, "selector": size, "text": "s"})
        t.ok("…or by its value", ev("document.getElementById('size').value") == "s", r)
        err, _ = refused({"do": "type", "id": tab, "selector": size, "text": "Large"})
        t.ok("a disabled option is refused", "blocked" in err and "disabled" in err, err)
        err, _ = refused({"do": "type", "id": tab, "selector": size, "text": "Huge"})
        t.ok("an option that isn't there is refused with the ones that are", 'no option "Huge"' in err and '"Medium"' in err, err)
        sv.cmd({"do": "type", "id": tab, "selector": tops, "text": "Cheese | Peppers"})
        t.ok("a select that takes several takes them", ev("Array.from(document.getElementById('tops').selectedOptions).map(o => o.value).join()") == "c,p")
        err, _ = refused({"do": "type", "id": tab, "selector": box, "text": "yes"})
        t.ok("typing into a checkbox says what to use instead", "type fills in text" in err and "pick" in err, err)

        # ---- frames and shadow roots
        page = see(max=200)
        r = sv.cmd({"do": "tap", "id": tab, "selector": number(page, '"Inner button"')})
        t.ok("tap reaches a button in a frame down the page", ev("window.hitInner || 0") == 1, r)
        r = sv.cmd({"do": "tap", "id": tab, "selector": number(page, '"Shadow button"')})
        t.ok("tap reaches a button in a shadow root", ev("window.hitShadow || 0") == 1, r)
        r = sv.cmd({"do": "click", "id": tab, "selector": number(page, '"Show more"')})
        t.ok("the clickable span can be clicked by its number", ev("window.hitFake || 0") == 1, r)

        # ---- hover and scroll
        r = sv.cmd({"do": "hover", "id": tab, "selector": "#menu"})
        t.ok("hover opens a menu that opens on hover, and says what it brought out",
             "shows now:" in r.get("after", "") and "Hidden item" in r.get("after", ""), r)
        see(max=200)
        r = sv.cmd({"do": "scroll", "id": tab, "selector": number(page, '"Row 1"'), "how": "bottom"})
        t.ok("scroll moves the box around a row, and says the rows it loaded",
             ev("document.querySelectorAll('#rows li').length") == 20 and "+10 rows" in r.get("after", ""), r)
        r = sv.cmd({"do": "scroll", "id": tab, "how": "top"})
        t.ok("scroll top takes the page to its top", ev("scrollY") == 0, r)

        # ---- speed: an action that changes little answers fast
        q = number(see(max=200), '"Find a thing"')
        took = []
        for word in ("one", "two", "three"):
            t0 = time.time()
            sv.cmd({"do": "type", "id": tab, "selector": q, "text": word})
            took.append(time.time() - t0)
        t.ok("typing into a field answers in well under the old 0.4 s floor", sorted(took)[1] < 0.3, took)

        sv.cmd({"do": "close", "id": tab})
    finally:
        t.done()
        sv.finish()
    sys.exit(1 if t.failed else 0)


if __name__ == "__main__":
    main()
