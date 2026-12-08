#!/usr/bin/env python3
"""Zoom is the tab's own: zooming one of two tabs of the same site leaves
the other as it was, through a reload and a new page, and the zoomed one
keeps its size as it goes from page to page and across a relaunch.

Build first (`./build.sh`), then `python3 Tests/tab_zoom.py`. It uses the
split suite's harness: started hidden, no window made or shown, everything
removed afterwards.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("bug-tab-zoom")
t = sv.T()


def zoom(id):
    return sv.cmd({"do": "magnify", "id": id}).get("zoom")


def by_url(end):
    for tab in sv.cmd({"do": "tabs"}).get("tabs", []):
        if str(tab.get("url", "")).endswith(end):
            return tab["id"]
    return None


try:
    sv.setup()
    sv.launch()
    a = sv.page("a")
    b = sv.page("b")
    z = sv.cmd({"do": "magnify", "id": a, "zoom": 1.5}).get("zoom")
    t.ok("one tab zoomed", abs(z - 1.5) < 0.01, z)
    t.ok("the other tab of the same site is not", abs(zoom(b) - 1) < 0.01, zoom(b))

    sv.cmd({"do": "go", "id": b, "url": f"{sv.BASE}/b2"}); time.sleep(1.2)
    t.ok("nor after it loads another page of the site", abs(zoom(b) - 1) < 0.01, zoom(b))
    c = sv.page("c")
    t.ok("a new tab of the site opens at the size in Settings", abs(zoom(c) - 1) < 0.01, zoom(c))

    sv.cmd({"do": "go", "id": a, "url": f"{sv.BASE}/a2"}); time.sleep(1.2)
    t.ok("the zoomed tab keeps its size on its next page", abs(zoom(a) - 1.5) < 0.01, zoom(a))

    time.sleep(1.5)
    sv.quit(); time.sleep(1)
    entries = sv.session()["tabs"]
    kept = {e["url"].rsplit("/", 1)[-1]: e.get("zoom") for e in entries}
    t.ok("the session keeps the zoomed tab's size, and no other",
         kept.get("a2") == 1.5 and kept.get("b2") is None and kept.get("c") is None, kept)

    sv.launch(); time.sleep(2)
    a = by_url("/a2")
    sv.cmd({"do": "select", "id": a}); sv.cmd({"do": "wait", "id": a, "seconds": 5})
    t.ok("and it is still zoomed after a relaunch", a is not None and abs(zoom(a) - 1.5) < 0.01, a and zoom(a))
finally:
    sv.finish()
t.done()
sys.exit(1 if t.failed else 0)
