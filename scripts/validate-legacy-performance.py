"""Observe the isolated legacy benchmark with the same RSS sampling as v2."""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import subprocess
import threading

ROOT = Path(__file__).resolve().parent.parent


def nonnegative_finite(value: str) -> float:
    try:
        number = float(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("must be a nonnegative finite number") from error
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError("must be a nonnegative finite number")
    return number


def delay_milliseconds(value: str) -> float:
    number = nonnegative_finite(value)
    if number > 5000:
        raise argparse.ArgumentTypeError("must be in the range 0..5000 milliseconds")
    return number


def argument_number(value: float) -> str:
    return str(0.0 if value == 0 else value).removesuffix(".0")


def parse_arguments(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--delay-ms", type=delay_milliseconds,
                        help="Fixture delay per request/command in milliseconds, 0..5000 (default: 0)")
    parser.add_argument("--rate-kib", type=nonnegative_finite,
                        help="Fixture KiB/s per transfer; 0 is unlimited (default: 0)")
    parser.add_argument("--output", type=Path,
                        help="Observer JSON path; default report gets a distinct delay/rate suffix when specified")
    return parser.parse_args(argv)


def condition_arguments(args: argparse.Namespace) -> list[str]:
    values = []
    for flag, value in (("--delay-ms", args.delay_ms), ("--rate-kib", args.rate_kib)):
        if value is not None:
            values += [flag, argument_number(value)]
    return values


def default_output(args: argparse.Namespace) -> Path:
    suffix = ""
    if args.delay_ms is not None:
        suffix += f"-delay-{argument_number(args.delay_ms)}ms"
    if args.rate_kib is not None:
        suffix += f"-rate-{argument_number(args.rate_kib)}kib"
    return ROOT / f"docs/validation-legacy-webdav-4096-observed{suffix}.json"


def binary_fingerprints() -> dict[str, str]:
    architecture = "arm64" if platform.machine().lower() in {"arm64", "aarch64"} else "amd64"
    fingerprints = {}
    for name in (".build/debug/cloudmount-check", f"Vendor/rclone/{architecture}/rclone"):
        digest = hashlib.sha256()
        with (ROOT / name).open("rb") as binary:
            for chunk in iter(lambda: binary.read(1024 * 1024), b""):
                digest.update(chunk)
        fingerprints[name] = digest.hexdigest()
    return fingerprints


def main() -> None:
    args = parse_arguments()
    fingerprints = binary_fingerprints()
    existing = set((ROOT / ".test-work").glob("integration-*"))
    stopped = threading.Event()
    peaks: dict[int, int] = {}
    observed: set[Path] = set()

    def sample() -> None:
        while not stopped.wait(0.25):
            new_roots = set((ROOT / ".test-work").glob("integration-*")) - existing
            observed.update(new_roots)
            for work in sorted(new_roots):
                # Never recursively traverse a test NFS mount.
                for record in sorted(work.glob("webdav/app/Sessions/*.json")):
                    try:
                        pid = json.loads(record.read_text())["pid"]
                        if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
                            continue
                        process = subprocess.run(["ps", "-p", str(pid), "-o", "rss=,comm="],
                                                 capture_output=True, text=True, check=False)
                        values = process.stdout.strip().split(maxsplit=1)
                        if len(values) == 2 and values[1].endswith("/rclone"):
                            peaks[pid] = max(peaks.get(pid, 0), int(values[0]))
                    except (OSError, ValueError, KeyError):
                        continue

    monitor = threading.Thread(target=sample, daemon=True)
    command = [str(ROOT / ".build/debug/cloudmount-check"), "webdav", "--throughput",
               "--many-small-files", "--durable-save", "--performance-only"] + condition_arguments(args)
    monitor.start()
    host_load_start = os.getloadavg()
    result = None
    launch_error = None
    try:
        result = subprocess.run(command, cwd=ROOT, check=False)
    except OSError as error:
        launch_error = str(error)
    finally:
        host_load_finish = os.getloadavg()
        stopped.set()
        monitor.join(timeout=5)
    exit_code = result.returncode if result is not None else 127
    evidence = {"command": command, "exit_code": exit_code,
                "delay_ms": args.delay_ms if args.delay_ms is not None else 0,
                "rate_kib": args.rate_kib if args.rate_kib is not None else 0,
                "host_load_average_start": host_load_start,
                "host_load_average_finish": host_load_finish,
                "binary_sha256": fingerprints,
                "service_peak_rss_kib": max(peaks.values(), default=0),
                "service_rss_by_pid_kib": peaks, "work": [str(path) for path in sorted(observed)],
                "protocol_server_runs": []}
    if launch_error is not None:
        evidence["launch_error"] = launch_error
    for work in sorted(observed):
        # The fixture snapshots each stop; the latest aggregate is sufficient
        # for performance-only, which starts exactly one server instance.
        stats = work / "webdav/requests.json"
        if stats.exists():
            evidence["protocol_server_runs"].append(json.loads(stats.read_text()))
    output = args.output.expanduser() if args.output is not None else default_output(args)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(
        json.dumps(evidence, indent=2, ensure_ascii=False) + "\n")
    print(f"Observer report: {output}", flush=True)
    if exit_code:
        raise SystemExit(exit_code)


if __name__ == "__main__":
    main()
