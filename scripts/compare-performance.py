"""Alternate frozen engines through the same real-NFS fixture and check host."""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import statistics
import time

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("offline_validation", ROOT / "scripts/validate-offline.py")
validation = importlib.util.module_from_spec(spec)
assert spec and spec.loader
spec.loader.exec_module(validation)


def fingerprint(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--check-binary", type=Path, required=True)
    parser.add_argument("--kind", choices=("webdav", "sftp"), required=True)
    parser.add_argument("--rounds", type=int, choices=range(1, 6), default=3)
    parser.add_argument("--files", type=int, default=4096)
    parser.add_argument("--cold-files", type=int, default=4096)
    parser.add_argument("--rtt-ms", type=int, choices=(0, 20, 80), default=0)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    if not output.is_relative_to(ROOT / ".test-work") or not 0 <= args.files <= 16384 or not 0 <= args.cold_files <= 16384:
        parser.error("Use bounded file counts and an output under .test-work")
    output.parent.mkdir(parents=True, exist_ok=True)
    binaries = {"baseline": args.baseline.resolve(), "candidate": args.candidate.resolve(), "host": args.check_binary.resolve()}
    hashes = {name: fingerprint(path) for name, path in binaries.items()}
    report = {"kind": args.kind, "files": args.files, "cold_files": args.cold_files,
              "rtt_ms": args.rtt_ms, "delay_ms": args.delay_ms, "binary_sha256": hashes,
              "scope": "Alternating isolated fixtures; live local writes, clean remote queue and every remote byte; no user remote.",
              "runs": [], "passed": False}
    started = time.monotonic()
    for round_index in range(args.rounds):
        order = ("baseline", "candidate") if round_index % 2 == 0 else ("candidate", "baseline")
        for label in order:
            if hashes != {name: fingerprint(path) for name, path in binaries.items()}:
                raise RuntimeError("Frozen binaries changed; discard comparison")
            name = f"{output.stem}-{round_index + 1}-{label}"
            print(f"Comparison round {round_index + 1}/{args.rounds}: {label} {args.kind}", flush=True)
            path = output.with_name(name + ".json")
            run = validation.run_case(args.kind, args.files, path, delay_ms=args.delay_ms,
                cold_files=args.cold_files, online_only=True, rtt_ms=args.rtt_ms,
                service_binary=binaries[label], check_binary=binaries["host"])
            report["runs"].append({"round": round_index + 1, "label": label, "result": str(path),
                "passed": run.get("passed", False), "timings": run.get("phases", {}).get("online", {}).get("timings", {}),
                "requests": run.get("protocol_totals", {}).get("requests"), "rss_kib": run.get("service_peak_rss_kib")})
            output.write_text(json.dumps(report, indent=2) + "\n")
    measures = ("local_small_save_seconds", "remote_queue_finish_seconds", "save_to_remote_total_seconds",
                "remote_cold_first_4k_seconds", "remote_cold_large_read_seconds", "directory_warm_p95_milliseconds")
    report["medians"] = {}
    for measure in measures:
        values = {label: [run["timings"][measure] for run in report["runs"] if run["label"] == label and run["passed"] and measure in run["timings"]]
                  for label in ("baseline", "candidate")}
        if all(values.values()):
            old, new = (statistics.median(values[label]) for label in ("baseline", "candidate"))
            report["medians"][measure] = {"baseline": old, "candidate": new, "change_percent": (new / old - 1) * 100 if old else None}
    report["elapsed_seconds"] = time.monotonic() - started
    report["passed"] = len(report["runs"]) == args.rounds * 2 and all(run["passed"] for run in report["runs"])
    report["directory_target_passed"] = all(run["timings"].get("directory_warm_p95_milliseconds", float("inf")) <= 50 for run in report["runs"] if run["label"] == "candidate")
    report["regression_over_10_percent"] = [name for name in ("local_small_save_seconds", "remote_cold_large_read_seconds")
        if report["medians"].get(name, {}).get("change_percent", 0) > 10]
    output.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({key: report[key] for key in ("passed", "directory_target_passed", "medians", "regression_over_10_percent")}, indent=2), flush=True)
    if not report["passed"] or not report["directory_target_passed"] or report["regression_over_10_percent"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
