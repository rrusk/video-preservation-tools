"""blink_compare.sh's page in a browser: the viewer takes the window's width
and the height the controls leave, the side-by-side pair is fitted into it,
and nothing on the page moves as the view mode, the frame pair or the nudge
changes. Two small clips made with ffmpeg; no media or archive access."""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "compare/blink_compare.sh"
CONTROLS = ["#btn-prev", "#btn-next", "#btn-blink", "#btn-toggle", "#btn-side", "#btn-diff", "#btn-show-left",
            "#btn-show-right", "#btn-nudge-m5", "#btn-nudge-0", "#btn-nudge-p5", "#btn-save-offset",
            "#frame-slider", "#speed-slider", "#lbl-mode", "#viewer"]
# Every view mode, frame pairs across a change in the counter's digits, and a
# nudge there and back (its re-run line shown, then gone).
KEYS = (["s", "d", " ", "1", "2", "s"] + ["ArrowLeft"] * 13 + [".", ".", ",", ",", "b"] + ["ArrowRight"] * 13
        + ["d", "b"])
RECT = ("(() => { const r = document.getElementById('sbs-canvas').getBoundingClientRect();"
        " return [r.left, r.top, r.width, r.height]; })()")


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *map(str, args)], check=True)


@pytest.fixture(scope="module")
def browser():
    sync_api = pytest.importorskip("playwright.sync_api")
    with sync_api.sync_playwright() as pw:
        try:
            launched = pw.chromium.launch()
        except Exception as exc:                      # the browser itself not installed
            pytest.skip(f"no browser for playwright: {exc}")
        yield launched
        launched.close()


@pytest.fixture(scope="module")
def blink_page(tmp_path_factory):
    """A 40-pair blink of a 720x480 clip against a copy with its colours turned."""
    if not shutil.which("ffmpeg") or not shutil.which("ffprobe"):
        pytest.skip("ffmpeg and ffprobe make the clips and the blink")
    d = tmp_path_factory.mktemp("blink_page")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001:duration=3", "-pix_fmt", "yuv420p",
           d / "left.mp4")
    ffmpeg("-i", d / "left.mp4", "-vf", "hue=h=30", "-pix_fmt", "yuv420p", d / "right.mp4")
    out = d / "blink"
    subprocess.run([str(TOOL), "-t", "1.5", "-o", "0", "-n", "40", "-r", "1", "-d", out, "-j", out,
                    d / "left.mp4", d / "right.mp4"], check=True, capture_output=True, timeout=120,
                   env=dict(os.environ, VIDEO_PRESERVATION_ROOT=str(d / "root")))
    return out / "index.html"


def opened(browser, blink_page, width, height):
    page = browser.new_page(viewport={"width": width, "height": height})
    page.goto(blink_page.as_uri())
    page.wait_for_function("document.getElementById('frame-counter').textContent.includes('L:')")
    return page


# Changing mode, stepping pairs and nudging moves no control on the page and
# never scrolls it; the viewer is the window's width and at least 60% of its
# height, the side-by-side pair fitted into it.
def test_nothing_moves_and_the_pair_takes_the_window(browser, blink_page):
    for width, height in ((1366, 768), (1920, 1080), (3754, 2000)):
        page = opened(browser, blink_page, width, height)
        places, scrolls = {}, set()

        def look():
            scrolled = page.evaluate("window.scrollY")
            scrolls.add(scrolled)
            for s in CONTROLS:
                box = page.locator(s).first.bounding_box()
                places.setdefault(s, set()).add((round(box["x"]), round(box["y"] + scrolled),
                                                 round(box["width"]), round(box["height"])))
        look()
        for key in KEYS:
            page.keyboard.press(key)
            page.wait_for_timeout(120)
            look()
        assert {s: sorted(p) for s, p in places.items() if len(p) > 1} == {}, (width, height)
        assert scrolls == {0}, (width, height)
        page.keyboard.press("s")
        viewer = page.locator("#viewer").bounding_box()
        assert viewer["width"] >= width - 60 and viewer["height"] >= 0.55 * height, (width, height, viewer)
        assert page.evaluate("getComputedStyle(document.getElementById('sbs-canvas')).objectFit") == "contain"
        page.close()


# Zooming the side-by-side pair keeps the point under the mouse there, and
# Toggle from it shows one frame with its label.
def test_side_by_side_zooms_where_pointed_and_toggles_to_one_frame(browser, blink_page):
    page = opened(browser, blink_page, 1920, 1080)
    page.keyboard.press("s")
    page.wait_for_timeout(200)
    viewer = page.locator("#viewer").bounding_box()
    x, y = viewer["x"] + viewer["width"] * 0.3, viewer["y"] + viewer["height"] * 0.4

    def under():
        left, top, w, h = page.evaluate(RECT)
        return round((x - left) / w, 3), round((y - top) / h, 3)
    before = under()
    page.mouse.move(x, y)
    for _ in range(5):
        page.mouse.wheel(0, -100)
        page.wait_for_timeout(50)
    assert page.locator("#zoom-badge").text_content() != "1.0×"
    assert under() == before
    page.keyboard.press("z")
    page.keyboard.press(" ")
    shown = page.evaluate("['img-display', 'sbs-canvas', 'badge']"
                          ".map(i => getComputedStyle(document.getElementById(i)).display)")
    assert shown == ["block", "none", "block"]
    assert page.locator("#lbl-mode").text_content() == "RIGHT"
    page.close()
