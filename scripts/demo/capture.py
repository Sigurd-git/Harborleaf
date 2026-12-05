"""Captures README stills and the demo video from scripts/demo/stage.html.

Run through scripts/make-demo.sh, which prepares the stage folder. Uses the
installed Google Chrome through Playwright (no browser download) and ffmpeg.
Every frame is drawn by calling render(t) in the page, so the output does not
depend on how fast the machine is.
"""
from __future__ import annotations

import argparse
import base64
import logging
import subprocess
import time
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

# README stills and their crop (x, y, width, height) on the 1920 x 1080 stage; None keeps the whole frame.
STILLS = {"hero": None, "finder": (100, 190, 1800, 740), "offline": (100, 190, 1700, 740), "conflict": None}
log = logging.getLogger("capture")


def open_stage(page: Page, stage: str, query: str) -> None:
    page.goto(f"{stage}?{query}")
    page.wait_for_function("window.ready === true || window.failed !== undefined", timeout=30_000)
    failed = page.evaluate("window.failed")
    if failed:
        raise RuntimeError(f"stage did not load: {failed}")


def capture_stills(page: Page, stage: str, output: Path) -> None:
    for name, crop in STILLS.items():
        open_stage(page, stage, f"still={name}")
        target = output / f"{name}.png"
        clip = dict(zip(("x", "y", "width", "height"), crop)) if crop else None
        page.screenshot(path=str(target), clip=clip)
        log.info("still %s -> %s", name, target)


def capture_video(page: Page, stage: str, output: Path, fps: int, start: float, end: float | None) -> Path:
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
    cdp = page.context.new_cdp_session(page)
    began = time.monotonic()
    screenshot = b""
    for index in range(frames):
        changed = page.evaluate(
            """t => {
                window.render(t);
                const frame = document.getElementById('stage').innerHTML;
                const changed = frame !== window.lastCapturedFrame;
                window.lastCapturedFrame = frame;
                return changed;
            }""",
            start + index / fps,
        )
        # The timeline owns all motion. Reuse the screenshot while the stage holds.
        if changed:
            result = cdp.send("Page.captureScreenshot", {"format": "png", "optimizeForSpeed": True})
            screenshot = base64.b64decode(result["data"])
        encoder.stdin.write(screenshot)
        if index % (fps * 5) == 0:
            log.info("frame %d / %d (%.0f s elapsed)", index, frames, time.monotonic() - began)
    encoder.stdin.close()
    if encoder.wait() != 0:
        raise RuntimeError("ffmpeg failed to encode the video")
    log.info("video -> %s (%d frames)", target, frames)
    return target


def capture_frames(page: Page, stage: str, output: Path, times: list[float]) -> None:
    open_stage(page, stage, "t=0")
    for moment in times:
        page.evaluate("t => window.render(t)", moment)
        target = output / f"frame-{moment:05.1f}.png"
        page.screenshot(path=str(target))
        log.info("frame %.1f s -> %s", moment, target)


def capture_gif(page: Page, video: Path) -> None:
    ranges = page.evaluate("window.GIF_RANGES")
    target = video.with_suffix(".gif")
    filters = [
        f"[0:v]trim=start={start}:end={end},setpts=PTS-STARTPTS[clip{index}]"
        for index, (start, end) in enumerate(ranges)
    ]
    clips = "".join(f"[clip{index}]" for index in range(len(ranges)))
    filters.extend([
        f"{clips}concat=n={len(ranges)}:v=1:a=0,fps=10,scale=960:-1:flags=lanczos,split[a][b]",
        "[a]palettegen=max_colors=128:stats_mode=diff[p]",
        "[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle",
    ])
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(video),
         "-filter_complex", ";".join(filters), str(target)],
        check=True,
    )
    log.info("README animation -> %s", target)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", help="folder with stage.html, ui/ and assets/, or HTTP URL to stage.html")
    parser.add_argument("output", type=Path)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--browser", type=Path, help="Chromium executable (defaults to Google Chrome)")
    parser.add_argument("--skip-video", action="store_true")
    parser.add_argument("--skip-stills", action="store_true")
    parser.add_argument("--start", type=float, default=0.0, help="video start (s), for previews")
    parser.add_argument("--end", type=float, default=None, help="video end (s), for previews")
    parser.add_argument("--frames", default="", help="comma-separated times (s): save only these frames, for review")
    parser.add_argument("--gif", action="store_true", help="also capture the README animation from the full video")
    args = parser.parse_args()
    if args.gif and (args.skip_video or args.frames or args.start != 0 or args.end is not None):
        parser.error("--gif requires the full video")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(message)s", datefmt="%H:%M:%S")
    args.output.mkdir(parents=True, exist_ok=True)
    stage = args.stage if args.stage.startswith(("http://", "https://")) else (Path(args.stage).resolve() / "stage.html").as_uri()
    with sync_playwright() as playwright:
        browser_options = {"executable_path": str(args.browser)} if args.browser else {"channel": "chrome"}
        browser = playwright.chromium.launch(**browser_options, headless=True)
        page = browser.new_page(viewport={"width": 1920, "height": 1080}, device_scale_factor=1)
        if args.frames:
            capture_frames(page, stage, args.output, [float(x) for x in args.frames.split(",")])
            browser.close()
            return
        if not args.skip_stills:
            capture_stills(page, stage, args.output)
        if not args.skip_video:
            video = capture_video(page, stage, args.output, args.fps, args.start, args.end)
            if args.gif:
                capture_gif(page, video)
        browser.close()


if __name__ == "__main__":
    main()
