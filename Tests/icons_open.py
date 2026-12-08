#!/usr/bin/env python3
"""The icons opened over the page by the pointer (idea 1604), in a hidden
probe.

Build first (`./build.sh`), then `python3 Tests/icons_open.py`. It uses the
split suite's harness: started hidden in a world of its own, no window made,
shown or brought forward, everything removed afterwards.

Checked through the bench (`icons` with "opened", which holds the titles out
as the pointer on the icons does): with ⌘S having made the column icons only,
the titles come in the room beside the tiles, back, forward and reload go
in a row beside the lights and the rows rise into the room their stack took
(every tile the same across and in size), and a pinned square's name is
beside its square, which keeps its cell across. The hover that opens them, and
the grace before they go, are the fold's own and are checked in
`swift test --filter FoldIconsEdgeTests`; this is the drawn result, in the
built app.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("icons-open")

t = sv.T()


def icons(**f):
    return sv.cmd({"do": "icons", **f})


def frames(rows):
    return {x["id"]: x["frame"] for x in rows}


def close_enough(a, b, within=0.6):
    return abs(a - b) <= within


try:
    sv.setup(sidebar=True, **{"sidebar.foldIcons": True})
    sv.launch()
    pages = [sv.page(n) for n in ("a", "b", "c")]
    pinned = sv.page("pinned")
    sv.cmd({"do": "pin", "id": pinned})
    time.sleep(0.5)

    # ⌘S makes the column icons only, as fold_to_icons.py checks in full.
    sv.cmd({"do": "foldtime"})
    time.sleep(0.6)
    r = icons()
    t.ok("start: the column icons only", r["on"] is True and r["columnWidth"] == 52, r["columnWidth"])
    t.ok("start: no titles drawn", r["opened"] is False and not r["titles"], r["titles"])
    shut = frames(r["tiles"])
    t.ok("start: the window's buttons put away", r.get("lightsTucked") is True, r.get("lightsTucked"))
    t.ok("start: a tile for every tab", all(x in shut for x in pages), (pages, sorted(shut)))

    # Opened over the page: the titles come beside the tiles, and the
    # square's name beside its square.
    r = icons(opened=True)
    t.ok("opened: the titles are out", r["opened"] is True, r["opened"])
    t.ok("opened: the column has its full width", r["on"] is False and r["columnWidth"] == r["sideWidth"] and r["columnWidth"] >= 176, r)
    wide = frames(r["tiles"])
    t.ok("opened: the window's buttons back", r.get("lightsTucked") is False, r.get("lightsTucked"))
    t.ok("opened: the window's buttons in a row", len(r["lights"]) == 3 and len({y for _, y in r["lights"]}) == 1
         and r["lights"][0][0] < r["lights"][1][0] < r["lights"][2][0], r["lights"])
    t.ok("opened: the same tiles", set(wide) == set(shut), sorted(wide))
    # Back, forward and reload go in a row beside the lights, and the rows
    # rise into the room their stack took: every tile the same across and
    # in size, all of them up by the same amount.
    rises = {round(shut[x][1] - wide[x][1], 1) for x in shut if x in wide}
    across = [x for x in shut if x in wide and (wide[x][0], wide[x][2], wide[x][3]) != (shut[x][0], shut[x][2], shut[x][3])]
    t.ok("opened: every tile the same across, the same size", not across,
         [(x, shut[x], wide.get(x)) for x in across])
    t.ok("opened: the tiles all rise by the doors' stack", len(rises) == 1 and next(iter(rises)) > 40, rises)

    titles = frames(r["titles"])
    t.ok("opened: a title beside every tab", all(x in titles for x in pages), (pages, sorted(titles)))
    off = []
    for x in pages:
        tile, title = wide.get(x), titles.get(x)
        if tile is None or title is None:
            continue
        # The column's left margin, the tile, its air, then the name: to the
        # right of the tile, and level with its middle.
        if not (close_enough(title[0], tile[0] + tile[2] + 8) and close_enough(title[1] + title[3] / 2, tile[1] + tile[3] / 2, 1.5)):
            off.append((x, tile, title))
    t.ok("opened: each title right of its tile, level with its middle", not off, off)
    t.ok("opened: the titles are the room beside the icons, not the page",
         all(title[0] + title[2] <= r["columnWidth"] - 10 + 0.6 for title in titles.values()), titles)

    pins = frames(r["pinTitles"])
    t.ok("opened: the pinned square's name beside its square", pinned in pins, (pinned, sorted(pins)))
    if pinned in pins:
        # The square's cell: 10 in, 32 across, and the name 8 after it.
        t.ok("opened: the square keeps the icons' cell", close_enough(pins[pinned][0], 50), pins[pinned])

    # Closed: the tiles are where they were, and the titles are gone.
    r = icons(opened=False)
    time.sleep(0.4)
    r = icons()
    t.ok("closed: the icons are back", r["on"] is True and r["columnWidth"] == 52 and r["opened"] is False, r)
    back = frames(r["tiles"])
    moved = [x for x in shut if back.get(x) != shut[x]]
    t.ok("closed: every tile in the same place again", not moved,
         [(x, shut[x], back.get(x)) for x in moved])
    t.ok("closed: the window's buttons put away again", r.get("lightsTucked") is True, r.get("lightsTucked"))
    t.ok("closed: no titles left", not r["titles"] and not r["pinTitles"], (r["titles"], r["pinTitles"]))
finally:
    sv.finish()
t.done()
sys.exit(1 if t.failed else 0)
