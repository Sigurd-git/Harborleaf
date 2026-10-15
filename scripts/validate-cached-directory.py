"""Independent cached-directory diagnostics; use uv run python with --binary.

Default: prepare one new report directory only. --run compiles the embedded
Foundation helper there and starts isolated loopback fixtures and Darwin NFS.
No content reads, existing mounts, app paths, SSH settings, or other scripts are
modified. All 100 samples, including errors and outliers, are retained.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import platform
import queue
import secrets
import shutil
import sqlite3
import subprocess
import sys
import threading
import time
import uuid

# Dynamic imports must not create bytecode beside existing validation scripts.
sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parent.parent
WORK_ROOT = ROOT / ".test-work" / "cached-directory"
UV = str(Path.home() / ".local" / "bin" / "uv")
SAMPLES = 100
FILE_COUNT = 4096
TTL_SECONDS = 30
P95_LIMIT_MS = 50.0

SWIFT_SOURCE = r'''import Foundation
import Darwin

// One process handles all online/offline and local-control batches in a case.
// Only contentsOfDirectory (including FileManager.default and returned-array
// allocation/bridging) is timed. No elapsed time is subtracted. Validation,
// sorting and JSON encoding occur after the timer, in the same autoreleasepool.
func cpuNanoseconds() -> Int64 {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
    let seconds = Int64(usage.ru_utime.tv_sec) + Int64(usage.ru_stime.tv_sec)
    let micros = Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
    return seconds * 1_000_000_000 + micros * 1_000
}

func emit(_ value: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    data.append(10)
    FileHandle.standardOutput.write(data)
}

func main() throws {
    guard CommandLine.arguments.count == 2 else {
        throw NSError(domain: "CachedDirectory", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "one private specification required"])
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    guard let spec = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let paths = spec["paths"] as? [String: String],
          let expectedNames = spec["names"] as? [String] else {
        throw NSError(domain: "CachedDirectory", code: 2)
    }
    let expected = Set(expectedNames)
    try emit(["type": "ready", "pid": ProcessInfo.processInfo.processIdentifier,
              "expected_count": expected.count])
    while let line = readLine() {
        guard let bytes = line.data(using: .utf8),
              let command = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw NSError(domain: "CachedDirectory", code: 3)
        }
        if command["shutdown"] as? Bool == true { break }
        guard let target = command["target"] as? String, let directory = paths[target],
              let phase = command["phase"] as? String,
              let count = command["samples"] as? Int, count == 1 || count == 100 else {
            throw NSError(domain: "CachedDirectory", code: 4)
        }
        for index in 0..<count {
            let record: [String: Any] = autoreleasepool {
                var names: [String] = []
                var failure: String? = nil
                let wallStart = Date().timeIntervalSince1970
                let cpuStart = cpuNanoseconds()
                let start = DispatchTime.now().uptimeNanoseconds
                do {
                    names = try FileManager.default.contentsOfDirectory(atPath: directory)
                } catch {
                    failure = String(describing: error)
                }
                let end = DispatchTime.now().uptimeNanoseconds
                let cpuEnd = cpuNanoseconds()
                let wallEnd = Date().timeIntervalSince1970
                let actual = Set(names)
                var record: [String: Any] = [
                    "type": "sample", "phase": phase, "target": target, "index": index,
                    "elapsed_ns": end - start, "process_cpu_ns": cpuStart < 0 || cpuEnd < 0 ? -1 : cpuEnd - cpuStart,
                    "wall_start_unix": wallStart, "wall_end_unix": wallEnd,
                    "count": names.count, "unique_count": actual.count,
                    "names_match": actual == expected && names.count == expectedNames.count,
                    "names": names.sorted(), "missing": expected.subtracting(actual).sorted(),
                    "unexpected": actual.subtracting(expected).sorted()
                ]
                if let failure = failure { record["error"] = failure }
                return record
            }
            // Sample output is incremental: even a later timeout leaves all
            // previously completed calls and their exact name sets inspectable.
            try emit(record)
        }
        try emit(["type": "batch_end", "phase": phase, "samples": count])
    }
}

do { try main() } catch {
    FileHandle.standardError.write(Data("Foundation helper: \(error)\n".utf8))
    exit(1)
}
'''


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def save(path: Path, value: dict) -> None:
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")
    temporary.replace(path)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


def load_helpers():
    spec = importlib.util.spec_from_file_location("cached_directory_large_helpers", ROOT / "scripts" / "validate-large-read.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.HELPERS


def command(arguments: list[str], timeout: float, **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(arguments, capture_output=True, text=True, timeout=timeout, **kwargs)


def is_mounted(path: Path) -> bool:
    # Listing the kernel's mounts avoids stat() on an unresponsive NFS path.
    result = command(["/sbin/mount"], 5)
    require(result.returncode == 0, "cannot inspect mount table")
    return any(f" on {path} (" in line for line in result.stdout.splitlines())


def mount(port: int, target: Path) -> dict:
    options = f"port={port},mountport={port},tcp,nolocks,noatime,vers=3,soft,ro,nobrowse"
    result = command(["/sbin/mount", "-t", "nfs", "-o", options, "127.0.0.1:/", str(target)], 25)
    require(result.returncode == 0 and is_mounted(target), f"read-only NFS mount failed: {result.stdout}{result.stderr}")
    return {"options": options, "exit_code": result.returncode}


def unmount(target: Path) -> dict:
    result = command(["/sbin/umount", str(target)], 25)
    require(result.returncode == 0 and not is_mounted(target), f"normal unmount failed: {result.stdout}{result.stderr}")
    return {"exit_code": result.returncode}


def stats(path: Path) -> dict:
    if not path.exists():
        return {}
    return json.loads(path.read_text())


def stats_delta(before: dict, after: dict) -> dict:
    result = {key: after.get(key, 0) - before.get(key, 0) for key in
              ("requests", "bytes_downloaded", "bytes_uploaded", "errors", "connections")}
    operations = set(before.get("operations_by_name", {})) | set(after.get("operations_by_name", {}))
    result["operations_by_name"] = {name: after.get("operations_by_name", {}).get(name, 0) - before.get("operations_by_name", {}).get(name, 0) for name in sorted(operations)}
    return result


def cache_state(store: Path, directory: str) -> dict:
    with sqlite3.connect((store / "state.sqlite").as_uri() + "?mode=ro", uri=True, timeout=5) as db:
        row = db.execute("SELECT id,enumerated,refreshed FROM nodes WHERE parent=1 AND name=? AND deleted=0", (directory,)).fetchone()
        require(row is not None, "test directory missing from durable namespace")
        count, size = db.execute("SELECT count(*),coalesce(sum(size),0) FROM nodes WHERE parent=? AND deleted=0", (row[0],)).fetchone()
        ranges = db.execute("SELECT count(*) FROM ranges").fetchone()[0]
        chunks = db.execute("SELECT count(*) FROM chunks").fetchone()[0]
    return {"id": row[0], "enumerated": bool(row[1]), "refreshed_unix_ns": row[2],
            "children": count, "children_bytes": size, "range_rows": ranges,
            "journal_chunks": chunks, "content_files": len(sorted((store / "content").glob("*.bin")))}


def environment_snapshot(service_pid: int, helper_pid: int) -> dict:
    result = command(["/bin/ps", "-p", f"{service_pid},{helper_pid}", "-o", "pid=,rss=,pcpu="], 5)
    require(result.returncode == 0, "owned-process RSS snapshot failed")
    processes = {}
    for line in result.stdout.splitlines():
        fields = line.split()
        require(len(fields) == 3, "unexpected owned-process ps output")
        processes[fields[0]] = {"rss_kib": int(fields[1]), "cpu_percent": float(fields[2])}
    return {"wall_unix": time.time(), "load_average": list(os.getloadavg()), "processes": processes,
            "rss_and_cpu_raw": result.stdout, "rss_unit": "KiB", "pids": [service_pid, helper_pid]}


def percentile(values: list[float], fraction: float) -> float | None:
    ordered = sorted(values)
    return ordered[max(0, math.ceil(fraction * len(ordered)) - 1)] if ordered else None


class FoundationHelper:
    def __init__(self, executable: Path, specification: Path, work: Path):
        self.log = (work / "foundation-stderr.log").open("w")
        self.process = subprocess.Popen([str(executable), str(specification)], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=self.log, bufsize=0)
        self.events = queue.Queue()
        self.shutdown = {}
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        try:
            ready = self.next(10)
            require(ready.get("type") == "ready" and ready.get("pid") == self.process.pid
                    and ready.get("expected_count") == FILE_COUNT, "invalid Foundation readiness")
        except BaseException:
            self.close()
            raise

    def _read(self):
        try:
            for line in iter(self.process.stdout.readline, b""):
                self.events.put(line)
        finally:
            self.events.put(None)

    def next(self, timeout: float) -> dict:
        try:
            line = self.events.get(timeout=max(0.001, timeout))
        except queue.Empty as error:
            raise TimeoutError("Foundation call/output deadline expired; partial samples retained") from error
        require(line is not None, "Foundation helper exited unexpectedly")
        return json.loads(line)

    def measure(self, target: str, phase: str, count: int, raw_path: Path, args) -> list[dict]:
        self.process.stdin.write((json.dumps(dict(target=target, phase=phase, samples=count)) + "\n").encode())
        self.process.stdin.flush()
        records = []
        deadline = time.monotonic() + args.batch_timeout
        with raw_path.open("x") as output:
            while True:
                remaining = deadline - time.monotonic()
                require(remaining > 0, "Foundation batch deadline expired; partial samples retained")
                record = self.next(min(args.call_timeout, remaining))
                output.write(json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n")
                output.flush()
                require(record.get("phase") == phase, "Foundation returned a different phase")
                if record["type"] == "batch_end":
                    require(record["samples"] == count and len(records) == count, "incomplete sample batch")
                    return records
                require(record["type"] == "sample" and record["index"] == len(records)
                        and record["target"] == target, "out-of-order or wrong-target sample")
                # Full name arrays remain in JSONL; aggregate only lightweight
                # fields in memory/report to keep the diagnostic itself bounded.
                records.append({key: value for key, value in record.items() if key != "names"})

    def close(self) -> dict:
        try:
            if self.process.poll() is None:
                try:
                    self.process.stdin.write(b'{"shutdown":true}\n')
                    self.process.stdin.flush()
                    self.process.wait(timeout=5)
                except (OSError, subprocess.TimeoutExpired):
                    self.shutdown["fallback_sigterm"] = True
                    self.process.terminate()
                    try:
                        self.process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        self.shutdown["fallback_sigkill"] = True
                        self.process.kill()
                        self.process.wait(timeout=5)
        finally:
            self.shutdown["exit_code"] = self.process.poll()
            self.log.close()
        return self.shutdown


def measure_batch(helper: FoundationHelper, service, work: Path, directory: str,
                  target: str, phase: str, args, count: int = SAMPLES) -> dict:
    raw = work / f"{phase}.jsonl"
    before_cache = cache_state(work / "store", directory)
    before_stats = stats(work / "fixture-stats.json")
    before_environment = environment_snapshot(service.process.pid, helper.process.pid)
    measurement_start = time.time()
    records = helper.measure(target, phase, count, raw, args)
    measurement_end = time.time()
    after_environment = environment_snapshot(service.process.pid, helper.process.pid)
    after_stats = stats(work / "fixture-stats.json")
    after_cache = cache_state(work / "store", directory)
    elapsed = [record["elapsed_ns"] / 1e6 for record in records]
    for record in records:
        refreshed = before_cache["refreshed_unix_ns"] / 1e9
        record["ttl_age_at_start_seconds"] = record["wall_start_unix"] - refreshed
        record["ttl_age_at_end_seconds"] = record["wall_end_unix"] - refreshed
        record["within_ttl_from_batch_start_metadata"] = 0 <= record["ttl_age_at_start_seconds"] and record["ttl_age_at_end_seconds"] < TTL_SECONDS
    refreshed = before_cache["refreshed_unix_ns"] / 1e9
    return {"phase": phase, "target": target, "raw_samples": str(raw), "sample_count": len(records),
            "samples": records, "p50_ms": percentile(elapsed, .50), "p95_ms": percentile(elapsed, .95),
            "max_ms": max(elapsed), "p95_at_most_50ms": percentile(elapsed, .95) <= P95_LIMIT_MS,
            "all_names_correct": all(record["names_match"] and not record.get("error") for record in records),
            "all_within_ttl": 0 <= measurement_start - refreshed and measurement_end - refreshed < TTL_SECONDS,
            "all_sample_calls_within_ttl": all(record["within_ttl_from_batch_start_metadata"] for record in records),
            "batch_start_ttl_age_seconds": measurement_start - refreshed,
            "batch_end_ttl_age_seconds": measurement_end - refreshed,
            "batch_wall_seconds": measurement_end - measurement_start,
            "directory_refreshed_during_batch": before_cache["refreshed_unix_ns"] != after_cache["refreshed_unix_ns"],
            "cache_before": before_cache, "cache_after": after_cache,
            "fixture_before": before_stats, "fixture_after": after_stats,
            "fixture_delta_observed": stats_delta(before_stats, after_stats),
            "fixture_delta_precision": "provisional: fixture snapshots can retain pending counters until the next operation or stop; final stopped counters are exact",
            "environment_before": before_environment, "environment_after": after_environment}


def stop_proxy(proxy, log) -> dict:
    evidence = {}
    if proxy is not None:
        if proxy.poll() is None:
            proxy.terminate()
            try:
                proxy.wait(timeout=10)
            except subprocess.TimeoutExpired:
                evidence["fallback_sigkill"] = True
                proxy.kill()
                proxy.wait(timeout=5)
        evidence["exit_code"] = proxy.poll()
    if log:
        log.close()
    return evidence


def run_case(binary: Path, helper_binary: Path, session: Path, kind: str, args, helpers) -> dict:
    work = session / f"{kind}-{uuid.uuid4().hex}"
    work.mkdir(mode=0o700)
    for name in ("remote", "local", "mount"):
        (work / name).mkdir(mode=0o700)
    directory = "cached-" + uuid.uuid4().hex
    names = [f"{index:05d}-item.bin" for index in range(FILE_COUNT)]
    report = {"kind": kind, "rtt_ms": args.rtt_ms, "work": str(work), "directory": directory,
              "state": "running", "batches": [], "cleanup": {}, "errors": []}
    result_path = work / "result.json"
    save(result_path, report)
    fixture = helpers.Fixture(kind, work)
    service = None
    helper = None
    proxy = None
    proxy_log = None
    mount_path = work / "mount"
    try:
        prepare_deadline = time.monotonic() + 60
        for parent in (work / "remote" / directory, work / "local" / directory):
            parent.mkdir(mode=0o700)
            for name in names:
                require(time.monotonic() < prepare_deadline, "4096-file preparation deadline expired")
                (parent / name).write_bytes(bytes(4096))
        specification = work / "foundation-specification.json"
        save(specification, {"paths": {"nfs": str(mount_path / directory), "local": str(work / "local" / directory)}, "names": names})
        report["expected_names"] = str(specification)
        remote = fixture.start()
        if args.rtt_ms:
            ready = work / "proxy-ready.json"
            proxy_log = (work / "proxy.log").open("w")
            proxy = subprocess.Popen([UV, "run", "python", "scripts/latency-proxy.py", "--target-port", str(fixture.port), "--rtt-ms", str(args.rtt_ms), "--ready", str(ready), "--stats", str(work / "proxy-stats.json")], cwd=ROOT, stdout=proxy_log, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 20
            while not ready.exists():
                require(proxy.poll() is None and time.monotonic() < deadline, "owned proxy readiness failed")
                time.sleep(.05)
            proxy_state = stats(ready)
            remote["options"]["port"] = str(proxy_state["port"])
            known = Path(remote["options"]["known_hosts_file"])
            known.write_text(known.read_text().replace(f"]:{fixture.port} ", f"]:{proxy_state['port']} "))
            report["proxy_ready"] = proxy_state
        ports = helpers.available_ports()
        volume = str(uuid.uuid4())
        config = dict(version=2, volumeID=volume, identity=hashlib.sha256(str(work).encode()).hexdigest(),
                      storePath=str(work / "store"), mountPath=str(mount_path), token=secrets.token_hex(32),
                      readOnly=True, cacheBytes=64 << 20, minFreeBytes=1, directoryTTLSeconds=TTL_SECONDS,
                      transfers=4, readAheadBytes=0, remote=remote)
        report["volumeID"] = volume
        report["ports"] = {"nfs": ports[0], "control": ports[1], "fixture": fixture.port}
        service = helpers.Service(binary, config, ports, work, "metadata")
        report["initial_status"] = service.wait_status(lambda value: value["online"] and value["initialized"], 40)
        report["mount"] = mount(ports[0], mount_path)
        helper = FoundationHelper(helper_binary, specification, work)
        # Initial remote enumeration is preserved as its own warmup sample;
        # cache_state for the measured directory exists only after this call.
        warm = helper.measure("nfs", "online-warm", 1, work / "online-warm.jsonl", args)
        report["online_warm"] = warm
        require(warm[0]["names_match"] and not warm[0].get("error"), "online warmup names differ")
        helper.measure("local", "local-warm", 1, work / "local-warm.jsonl", args)
        for phase in ("online", "fixture-stopped"):
            if phase == "fixture-stopped":
                fixture.stop()
                report["fixture_stop_exit_code"] = fixture.process.poll()
                require(fixture.process.poll() == 0, "owned fixture did not stop cleanly")
                report["proxy_stop"] = stop_proxy(proxy, proxy_log)
                require(not report["proxy_stop"].get("fallback_sigkill") and report["proxy_stop"].get("exit_code", 0) == 0, "owned proxy did not stop cleanly")
                report["fixture_final_exact"] = stats(work / "fixture-stats.json")
                report["protocol_fixture_stopped"] = True
            for index in range(args.batches):
                # Same helper process and API, alternating order per repeat;
                # controls have separate full 100-sample distributions.
                targets = ("local", "nfs") if index % 2 == 0 else ("nfs", "local")
                for target in targets:
                    label = f"{phase}-{index:02d}-{target}"
                    batch = measure_batch(helper, service, work, directory, target, label, args)
                    report["batches"].append(batch)
                    save(result_path, report)
                    print(f"  {kind} {label}: P50={batch['p50_ms']:.3f} P95={batch['p95_ms']:.3f} max={batch['max_ms']:.3f} ms TTL={batch['all_within_ttl']} names={batch['all_names_correct']}", flush=True)
        report["final_status"] = service.wait_status()
        report["final_cache"] = cache_state(work / "store", directory)
        require(report["final_cache"]["range_rows"] == report["final_cache"]["journal_chunks"] == report["final_cache"]["content_files"] == 0, "metadata-only test unexpectedly cached file contents")
        exact = report["fixture_final_exact"].get("operations_by_name", {})
        content_operations = ("read", "open", "open56") if kind == "sftp" else (("GET",) if kind == "webdav" else ("RETR",))
        require(all(exact.get(name, 0) == 0 for name in content_operations), "fixture observed file-content requests")
        require(all(batch["all_names_correct"] for batch in report["batches"]), "directory count/name-set mismatch")
        report["state"] = "completed"
    except Exception as error:
        report["errors"].append(f"{type(error).__name__}: {error}")
        report["state"] = "failed"
    finally:
        if helper:
            try:
                report["cleanup"]["foundation_helper"] = helper.close()
            except Exception as error:
                report["errors"].append(f"helper cleanup: {error}")
        try:
            if is_mounted(mount_path):
                report["cleanup"]["unmount"] = unmount(mount_path)
            remaining = is_mounted(mount_path)
        except Exception as error:
            report["errors"].append(f"normal unmount/mount inspection: {error}")
            remaining = True
        report["cleanup"]["mount_remaining"] = remaining
        if not remaining:
            for label, stop in (("service", service.stop if service else None), ("fixture", fixture.stop),
                                ("proxy", lambda: stop_proxy(proxy, proxy_log))):
                if stop:
                    try:
                        result = stop()
                        if result is not None:
                            report["cleanup"][label] = result
                    except Exception as error:
                        report["errors"].append(f"{label} cleanup: {error}")
        else:
            report["errors"].append("mount remains; owned service/fixture/proxy retained, no force unmount")
            report["cleanup"]["retained_owned_pids"] = [process.pid for process in
                (service.process if service else None, fixture.process, proxy) if process is not None and process.poll() is None]
        if service:
            report["cleanup"]["service_shutdown"] = service.shutdown_evidence
            report["cleanup"]["service_exit_code"] = service.process.poll()
            if service.process.poll() != 0 or service.shutdown_evidence.get("fallback_sigterm"):
                report["errors"].append("service required fallback or did not exit normally")
        if fixture.process:
            report["cleanup"]["fixture_exit_code"] = fixture.process.poll()
            if fixture.process.poll() != 0:
                report["errors"].append("fixture did not exit normally")
        if helper and (helper.process.poll() != 0 or helper.shutdown.get("fallback_sigterm")):
            report["errors"].append("Foundation helper required fallback or did not exit normally")
        report["proxy_final"] = stats(work / "proxy-stats.json")
        report["fixture_final"] = stats(work / "fixture-stats.json")
        report["raw_sample_files"] = [str(path) for path in sorted(work.glob("*.jsonl"))]
        nfs_batches = [batch for batch in report["batches"] if batch["target"] == "nfs"]
        report["all_nfs_p95_at_most_50ms"] = bool(nfs_batches) and all(batch["p95_at_most_50ms"] for batch in nfs_batches)
        report["all_online_nfs_batches_within_ttl"] = all(batch["all_within_ttl"] and not batch["directory_refreshed_during_batch"] for batch in nfs_batches if batch["phase"].startswith("online-"))
        if report["errors"]:
            report["state"] = "failed"
        elif report["state"] == "completed" and not report["all_nfs_p95_at_most_50ms"]:
            report["state"] = "completed-with-p95-exceedance"
        elif report["state"] == "completed" and not report["all_online_nfs_batches_within_ttl"]:
            report["state"] = "completed-outside-ttl"
        save(result_path, report)
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--expected-sha256", help="Reject a different service before starting any fixture")
    parser.add_argument("--run", action="store_true", help="Compile helper and start isolated actual acceptance")
    parser.add_argument("--kind", choices=("sftp", "webdav", "ftp", "all"), default="sftp")
    parser.add_argument("--rtt-ms", type=int, choices=(0, 20, 80), default=0)
    parser.add_argument("--batches", type=int, choices=range(1, 11), default=1)
    parser.add_argument("--call-timeout", type=float, default=15)
    parser.add_argument("--batch-timeout", type=float, default=120)
    parser.add_argument("--output-dir", type=Path, help="New, nonexistent directory under .test-work")
    args = parser.parse_args()
    require(not args.rtt_ms or args.kind == "sftp", "RTT proxy requires --kind sftp")
    require(math.isfinite(args.call_timeout) and math.isfinite(args.batch_timeout)
            and 0 < args.call_timeout <= 600 and 0 < args.batch_timeout <= 1800,
            "call/batch timeouts must be finite and bounded (600/1800 seconds maximum)")
    binary = args.binary.resolve()
    require(binary.is_file() and os.access(binary, os.X_OK), "explicit executable must exist")
    fingerprint = digest(binary)
    require(args.expected_sha256 is None or fingerprint == args.expected_sha256.lower(), "service SHA-256 differs from requested fingerprint")
    session = (args.output_dir or WORK_ROOT / uuid.uuid4().hex).resolve()
    require(session.is_relative_to((ROOT / ".test-work").resolve()) and session != (ROOT / ".test-work").resolve(), "output must be a new directory under .test-work")
    session.mkdir(parents=True, mode=0o700, exist_ok=False)
    report = {"state": "prepared", "timestamp": datetime.now(timezone.utc).isoformat(),
              "session": str(session), "binary": str(binary), "service_sha256": fingerprint,
              "samples_per_batch": SAMPLES, "file_count": FILE_COUNT, "file_bytes": 4096,
              "directory_ttl_seconds": TTL_SECONDS, "p95_reference_limit_ms": P95_LIMIT_MS,
              "percentile_method": "nearest rank; all samples; no trimming/subtraction/retry",
              "timer_scope": "complete FileManager.default.contentsOfDirectory call including returned-array allocation; validation/sorting/JSON excluded",
              "cpu_scope": "helper process user+system CPU; diagnostic only, not a direct scheduler-delay measurement",
              "rss_scope": "owned service/helper boundary snapshots; no ps polling during calls; not a continuous peak",
              "fixture_counter_scope": "phase deltas are observed snapshots; final stopped counters are exact; HTTP/FTP downloaded bytes may be directory metadata",
              "interpretation": "independent diagnostic; does not replace or relax the existing matrix; local controls do not prove a slow NFS call was caused by scheduling",
              "cases": []}
    report_path = session / "report.json"
    save(report_path, report)
    if not args.run:
        print(f"prepared only; no helper compiled, fixture, service or mount started: {report_path}")
        return
    require(platform.system() == "Darwin", "actual acceptance requires Darwin")
    frozen = session / "cloudmount-service"
    shutil.copy2(binary, frozen)
    require(digest(frozen) == fingerprint, "binary changed during freeze")
    source = session / "CachedDirectoryMeasurement.swift"
    source.write_text(SWIFT_SOURCE)
    executable = session / "cached-directory-measurement"
    module_cache = session / "module-cache"
    module_cache.mkdir()
    temporary = session / "tmp"
    temporary.mkdir()
    # Reused Fixture/Service launchers inherit these settings. Require already
    # installed test dependencies; do not sync the shared Python environment.
    os.environ.update(TMPDIR=str(temporary), PYTHONDONTWRITEBYTECODE="1", UV_NO_SYNC="1",
                      UV_CACHE_DIR=str(session / "uv-cache"))
    environment = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(module_cache), SWIFT_MODULECACHE_PATH=str(module_cache))
    report.update(frozen_binary=str(frozen), helper_source=str(source),
                  helper_source_sha256=hashlib.sha256(SWIFT_SOURCE.encode()).hexdigest())
    save(report_path, report)
    try:
        compiling = command(["/usr/bin/xcrun", "swiftc", "-O", "-module-cache-path", str(module_cache), str(source), "-o", str(executable)], 120, env=environment)
    except (OSError, subprocess.TimeoutExpired) as error:
        details = f"{type(error).__name__}: {error}\n"
        for captured in (getattr(error, "stdout", None), getattr(error, "stderr", None)):
            if captured:
                details += captured.decode(errors="replace") if isinstance(captured, bytes) else captured
        (session / "swift-compile.log").write_text(details)
        report.update(state="compile-failed", swift_compile_error=details, swift_compile_timeout_seconds=120)
        save(report_path, report)
        raise SystemExit(1) from error
    (session / "swift-compile.log").write_text(compiling.stdout + compiling.stderr)
    report["swift_compile_exit_code"] = compiling.returncode
    if compiling.returncode != 0:
        report["state"] = "compile-failed"
        save(report_path, report)
        raise SystemExit(1)
    report["helper_sha256"] = digest(executable)
    helpers = load_helpers()
    kinds = ("sftp", "webdav", "ftp") if args.kind == "all" else (args.kind,)
    report["state"] = "running"
    save(report_path, report)
    for kind in kinds:
        require(digest(frozen) == fingerprint, "frozen service changed")
        case = run_case(frozen, executable, session, kind, args, helpers)
        report["cases"].append(case)
        save(report_path, report)
        if case["cleanup"].get("mount_remaining"):
            break
    report["state"] = "completed" if all(case["state"] == "completed" for case in report["cases"]) else "failed-or-exceeded"
    report["completed_at"] = datetime.now(timezone.utc).isoformat()
    save(report_path, report)
    print(f"{report['state']}: {report_path}", flush=True)
    if report["state"] != "completed":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
