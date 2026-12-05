"""Render the product film and README artwork with Chrome/Chromium and FFmpeg."""
from __future__ import annotations

import argparse
import base64
import struct
import logging
import shutil
import subprocess
import tempfile
from contextlib import contextmanager
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

STILLS = ("hero", "finder", "offline", "conflict")
log = logging.getLogger("capture")


@contextmanager
def stage_url(source: str):
    if source.startswith(("http://", "https://")):
        yield source
        return
    handler = partial(SimpleHTTPRequestHandler, directory=Path(source).resolve())
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/stage.html"
        finally:
            server.shutdown()
            thread.join()


def open_stage(page: Page, stage: str, query: str) -> None:
    page.goto(f"{stage}?{query}")
    page.wait_for_function("window.ready === true || window.failed !== undefined", timeout=30_000)
    failed = page.evaluate("window.failed")
    if failed:
        raise RuntimeError(f"stage did not load: {failed}")


def capture_stills(page: Page, stage: str, output: Path) -> None:
    for name in STILLS:
        open_stage(page, stage, f"still={name}")
        page.screenshot(path=output / f"{name}.png")
        log.info("captured %s.png", name)


def capture_video(page: Page, stage: str, output: Path, fps: int, start: float, end: float | None) -> Path:
    open_stage(page, stage, "t=0")
    duration = end if end is not None else page.evaluate("window.DURATION")
    frame_count = round((duration - start) * fps)
    if frame_count < 1:
        raise ValueError("the selected interval must contain at least one frame")
    target = output / "harborleaf-demo.mp4"
    cdp = page.context.new_cdp_session(page)
    width, height, dpr = page.evaluate("[innerWidth, innerHeight, devicePixelRatio]")
    expected = round(width * dpr), round(height * dpr)
    # CDP and Playwright can attach with different device-metrics overrides.
    # Measure CDP's pixel output, then supply a clip scale for the requested master.
    probe = base64.b64decode(cdp.send("Page.captureScreenshot", {"format": "png"})["data"])
    default_width = struct.unpack_from(">I", probe, 16)[0]
    clip = {"x": 0, "y": 0, "width": width, "height": height, "scale": expected[0] / default_width}
    with tempfile.TemporaryDirectory(prefix="harborleaf-frames-") as directory:
        work = Path(directory)
        captures: list[tuple[int, str]] = []
        for index in range(frame_count):
            changed = page.evaluate("""t => {
                window.render(t);
                const frame = document.getElementById('stage').innerHTML;
                const changed = frame !== window.lastFrame;
                window.lastFrame = frame;
                return changed;
            }""", start + index / fps)
            if changed:
                name = f"{index}.png"
                result = cdp.send("Page.captureScreenshot", {"format": "png", "clip": clip, "optimizeForSpeed": True})
                png = base64.b64decode(result["data"])
                if struct.unpack_from(">II", png, 16) != expected:
                    raise RuntimeError(f"capture dimensions do not match the requested {expected} master")
                (work / name).write_bytes(png)
                captures.append((index, name))
            if index % (fps * 5) == 0:
                log.info("capturing frame %d / %d", index, frame_count)

        # A held frame needs only one lossless capture. Give each PNG its frame
        # time base so the concat demuxer does not round its timestamp to 1/25 s.
        entries = ["ffconcat version 1.0"]
        for i, (index, name) in enumerate(captures):
            next_index = captures[i + 1][0] if i + 1 < len(captures) else frame_count
            entries.extend([f"file {name}", f"option framerate {fps}", f"duration {(next_index - index) / fps:.9f}"])
        entries.extend([f"file {captures[-1][1]}", f"option framerate {fps}"])
        manifest = work / "frames.ffconcat"
        manifest.write_text("\n".join(entries) + "\n")
        log.info("encoding %d unique frames at %d fps", len(captures), fps)
        subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0",
                        "-i", str(manifest), "-vf", f"fps={fps},scale=out_color_matrix=bt709,format=yuv420p",
                        "-frames:v", str(frame_count), "-c:v", "libx264", "-preset", "veryfast", "-crf", "16",
                        "-threads", "4", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                        "-movflags", "+faststart", str(target)], check=True)
    log.info("video -> %s", target)
    return target


def capture_frames(page: Page, stage: str, output: Path, times: list[float]) -> None:
    open_stage(page, stage, "t=0")
    for moment in times:
        page.evaluate("t => window.render(t)", moment)
        page.screenshot(path=output / f"frame-{moment:05.1f}.png")


def capture_gif(page: Page, video: Path) -> None:
    ranges = page.evaluate("window.GIF_RANGES")
    select = "+".join(f"gte(t,{start})*lt(t,{end})" for start, end in ranges)
    sample = f"fps=12,select='{select}',setpts=N/(12*TB),scale=1600:-1:flags=lanczos"
    args = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-threads", "4", "-i", str(video)]
    with tempfile.TemporaryDirectory() as directory:
        palette = str(Path(directory) / "palette.png")
        subprocess.run([*args, "-vf", sample + ",palettegen=stats_mode=full", "-frames:v", "1", palette], check=True)
        subprocess.run([*args, "-i", palette, "-filter_complex",
                        f"[0:v]{sample}[v];[v][1:v]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle",
                        "-loop", "0", str(video.with_suffix(".gif"))], check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", help="folder containing stage.html, or an HTTP URL to stage.html")
    parser.add_argument("output", type=Path)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--scale", type=int, default=3, choices=(1, 2, 3), help="3 renders at 3840 × 2160")
    parser.add_argument("--browser", type=Path)
    parser.add_argument("--skip-video", action="store_true")
    parser.add_argument("--skip-stills", action="store_true")
    parser.add_argument("--start", type=float, default=0)
    parser.add_argument("--end", type=float)
    parser.add_argument("--frames", default="", help="capture selected times (comma-separated seconds) only")
    parser.add_argument("--gif", action="store_true")
    args = parser.parse_args()
    if args.fps <= 0 or args.start < 0 or (args.end is not None and args.end <= args.start):
        parser.error("choose a positive frame rate and a valid time interval")
    if args.gif and (args.skip_video or args.frames or args.start != 0 or args.end is not None):
        parser.error("--gif requires the full video")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S")
    args.output.mkdir(parents=True, exist_ok=True)
    executable = args.browser or shutil.which("chromium") or shutil.which("google-chrome")
    launch = {"executable_path": str(executable)} if executable else {"channel": "chrome"}
    with stage_url(args.stage) as stage, sync_playwright() as playwright:
        browser = playwright.chromium.launch(**launch, headless=True)
        page = browser.new_page(viewport={"width": 1280, "height": 720}, device_scale_factor=args.scale)
        if args.frames:
            capture_frames(page, stage, args.output, [float(x) for x in args.frames.split(",")])
        else:
            if not args.skip_stills:
                capture_stills(page, stage, args.output)
            if not args.skip_video:
                video = capture_video(page, stage, args.output, args.fps, args.start, args.end)
                if args.gif:
                    capture_gif(page, video)
        browser.close()


if __name__ == "__main__":
    main()
