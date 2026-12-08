#!/usr/bin/env python3
"""A tab's own volume, from the slider by its icon (TabMedia.swift), in a
hidden probe.

Build first (`./build.sh`), then `python3 Tests/tab_volume.py`. It uses the
split suite's harness: started hidden, no window made or shown, everything
removed afterwards. The slider is moved through the bench's `volume`, as a
drag on it does.

NOTHING HERE MAY BE HEARD: the tab is muted with its speaker before any
play(), and the only tone is half a minute of zero samples (media_player.py's).

Checked: nothing reaches the page before the slider is touched; the level
goes on what is in the page; on what plays after, in the page and out of it
(a `new Audio()`); and on the next document of the tab, after a reload.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import split_view as sv  # noqa: E402

sv.use("tab-volume")

# media_player.py's silent tone and its guard.
MAKE = """function (doc) {
  var r = 8000, n = r * 30, b = new ArrayBuffer(44 + n * 2), d = new DataView(b);
  function s(o, t) { for (var i = 0; i < t.length; i++) d.setUint8(o + i, t.charCodeAt(i)) }
  s(0, 'RIFF'); d.setUint32(4, 36 + n * 2, true); s(8, 'WAVEfmt '); d.setUint32(16, 16, true);
  d.setUint16(20, 1, true); d.setUint16(22, 1, true); d.setUint32(24, r, true); d.setUint32(28, r * 2, true);
  d.setUint16(32, 2, true); d.setUint16(34, 16, true); s(36, 'data'); d.setUint32(40, n * 2, true);
  for (var i = 0; i < n; i++) d.setInt16(44 + i * 2, 0, true);
  for (var i = 0; i < n; i++) if (d.getInt16(44 + i * 2, true) !== 0) throw 'not silent';
  var w = doc.defaultView;
  w.__silent = URL.createObjectURL(new Blob([b], { type: 'audio/wav' }));
  var a = doc.createElement('audio'); a.id = 't'; a.src = w.__silent;
  doc.body.appendChild(a); return 1;
}"""
# Played only if its source is the silence above.
SAFE = "(function (a) { if (!a || a.src !== a.ownerDocument.defaultView.__silent) throw 'not the silent tone'; var p = a.play(); if (p && p.catch) p.catch(function () {}); return 1 })"

t = sv.T()


def vol(id, **f):
    return sv.cmd({"do": "volume", "id": id, **f})


def near(a, b):
    return a is not None and abs(float(a) - b) < 0.01


try:
    sv.setup(sidebar=True)
    sv.launch()
    a = sv.page("a")
    sv.cmd({"do": "select", "id": a})
    sv.cmd({"do": "wait", "id": a, "seconds": 5})
    m = sv.cmd({"do": "mute", "id": a})
    assert m.get("muted") is True, m

    sv.ev(a, f"({MAKE})(document)")
    r = vol(a)
    t.ok("untouched: no volume of the tab's own", r["volume"] is None, r)
    t.ok("untouched: nothing in the page", sv.ev(a, "typeof window.__searchVol") == "undefined")
    t.ok("untouched: the page's media at full", near(sv.ev(a, "document.getElementById('t').volume"), 1))

    r = vol(a, level=0.3)
    t.ok("set: the tab's volume is the slider's", near(r["volume"], 0.3), r)
    time.sleep(0.3)
    t.ok("set: the media in the page goes to it", near(sv.ev(a, "document.getElementById('t').volume"), 0.3))

    # One made after, never put in the page, takes it as it plays.
    later = sv.ev(a, f"""(function () {{
        var o = new Audio(window.__silent); o.volume = 1;
        {SAFE}(o);
        return o.volume }})()""")
    t.ok("set: what plays after takes it, out of the page too", near(later, 0.3), later)

    # The next document of the tab: the scripts are armed once the slider rests.
    time.sleep(0.8)
    sv.ev(a, "location.reload(), 1")
    time.sleep(1.5)
    sv.cmd({"do": "wait", "id": a, "seconds": 5})
    t.ok("reloaded: the level is there before the page's scripts", near(sv.ev(a, "window.__searchVol"), 0.3))
    sv.ev(a, f"({MAKE})(document)")
    played = sv.ev(a, f"(function (a) {{ a.volume = 1; {SAFE}(a); return a.volume }})(document.getElementById('t'))")
    t.ok("reloaded: what plays takes it", near(played, 0.3), played)

    # The page may still set its own after it plays.
    own = sv.ev(a, "(function (a) { a.volume = 0.7; return a.volume })(document.getElementById('t'))")
    t.ok("the page's own change after play stands", near(own, 0.7), own)
finally:
    sv.finish()
t.done()
sys.exit(1 if t.failed else 0)
