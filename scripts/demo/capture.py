"""Captures README stills and the demo video from scripts/demo/stage.html.

Run through scripts/make-demo.sh, which prepares the stage folder. Uses the
installed Google Chrome through Playwright (no browser download) and ffmpeg.
Every frame is drawn by calling render(t) in the page, so the output does not
depend on how fast the machine is.
"""
from __future__ import annotations

import argparse
import logging
import subprocess
import time
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

# README stills and their crop (x, y, width, height) on the 1920 x 1080 stage; None keeps the whole frame.
STILLS = {"hero": None, "finder": (100, 120, 1750, 700), "offline": (0, 0, 1920, 950), "conflict": None}
log = logging.getLogger("capture")


def open_stage(page: Page, stage: Path, query: str) -> None:
    page.goto(f"{(stage / 'stage.html').as_uri()}?{query}")
    page.wait_for_function("window.ready === true || window.failed !== undefined", timeout=30_000)
    failed = page.evaluate("window.failed")
    if failed:
        raise RuntimeError(f"stage did not load: {failed}")


def capture_stills(page: Page, stage: Path, output: Path) -> None:
    for name, crop in STILLS.items():
        open_stage(page, stage, f"still={name}")
        target = output / f"{name}.png"
        clip = dict(zip(("x", "y", "width", "height"), crop)) if crop else None
        page.screenshot(path=str(target), clip=clip)
        log.info("still %s -> %s", name, target)


def capture_video(page: Page, stage: Path, output: Path, fps: int, start: float, end: float | None) -> Path:
    open_stage(page, stage, "t=0")
    duration = end if end is not None else page.evaluate("window.DURATION")
    frames = int(round((duration - start) * fps))
    target = output / "harborleaf-demo.mp4"
    encoder = subprocess.Popen(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "image2pipe", "-framerate", str(fps), "-i", "-",
         "-c:v", "libx264", "-preset", "slow", "-crf", "20", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(target)],
        stdin=subprocess.PIPE,
    )
    assert encoder.stdin is not None
    began = time.monotonic()
    for index in range(frames):
        page.evaluate("t => window.render(t)", start + index / fps)
        encoder.stdin.write(page.screenshot(type="png"))
        if index % (fps * 5) == 0:
            log.info("frame %d / %d (%.0f s elapsed)", index, frames, time.monotonic() - began)
    encoder.stdin.close()
    if encoder.wait() != 0:
        raise RuntimeError("ffmpeg failed to encode the video")
    log.info("video -> %s (%d frames)", target, frames)
    return target


def capture_frames(page: Page, stage: Path, output: Path, times: list[float]) -> None:
    open_stage(page, stage, "t=0")
    for moment in times:
        page.evaluate("t => window.render(t)", moment)
        target = output / f"frame-{moment:05.1f}.png"
        page.screenshot(path=str(target))
        log.info("frame %.1f s -> %s", moment, target)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", type=Path, help="folder with stage.html, ui/ and assets/")
    parser.add_argument("output", type=Path)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--skip-video", action="store_true")
    parser.add_argument("--skip-stills", action="store_true")
    parser.add_argument("--start", type=float, default=0.0, help="video start (s), for previews")
    parser.add_argument("--end", type=float, default=None, help="video end (s), for previews")
    parser.add_argument("--frames", default="", help="comma-separated times (s): save only these frames, for review")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(message)s", datefmt="%H:%M:%S")
    args.output.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(channel="chrome", headless=True)
        page = browser.new_page(viewport={"width": 1920, "height": 1080}, device_scale_factor=1)
        if args.frames:
            capture_frames(page, args.stage.resolve(), args.output, [float(x) for x in args.frames.split(",")])
            browser.close()
            return
        if not args.skip_stills:
            capture_stills(page, args.stage.resolve(), args.output)
        if not args.skip_video:
            capture_video(page, args.stage.resolve(), args.output, args.fps, args.start, args.end)
        browser.close()


if __name__ == "__main__":
    main()
