"""Isolated actual Darwin NFS large reads. Use uv run python and explicit --binary.

Only --run starts processes. All generated artifacts stay under .test-work.
Reuse Service/Fixture without changing the existing validation harness.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import secrets
import shutil
import sqlite3
import subprocess
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
WORK_ROOT = ROOT / ".test-work" / "large-read"
UV = str(Path.home() / ".local" / "bin" / "uv")
SPEC = importlib.util.spec_from_file_location("large_read_helpers", ROOT / "scripts" / "validate-offline-faults.py")
HELPERS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(HELPERS)
require = HELPERS.require


def file_hash(source: Path) -> str:
    value = hashlib.sha256()
    with source.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


def save(destination: Path, value: dict) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def cache_evidence(store: Path, name: str) -> dict:
    with sqlite3.connect((store / "state.sqlite").as_uri() + "?mode=ro", uri=True, timeout=10) as db:
        db.row_factory = sqlite3.Row
        node = dict(db.execute("SELECT id,size,complete,generation FROM nodes WHERE name=? AND deleted=0", (name,)).fetchone())
        node["ranges"] = [list(row) for row in db.execute("SELECT start,end FROM ranges WHERE node=? ORDER BY start", (node["id"],))]
        content = store / "content" / f"{node['id']}.bin"
        metadata = content.stat() if content.exists() else None
        node.update(allocated_bytes=metadata.st_blocks * 512 if metadata else 0,
                    logical_bytes=metadata.st_size if metadata else 0,
                    integrity_check=db.execute("PRAGMA integrity_check").fetchone()[0])
        return node


def seed(work: Path, mode: str) -> tuple[str, int, str]:
    name = "sequential-1GiB.bin" if mode == "sequential" else "seek-10GiB.bin"
    size = 1 << 30 if mode == "sequential" else 10 << 30
    with (work / "remote" / name).open("wb") as stream:
        if mode == "sequential":
            chunk = bytes(range(256)) * 4096
            digest = hashlib.sha256()
            for _ in range(size // len(chunk)):
                stream.write(chunk)
                digest.update(chunk)
            expected = digest.hexdigest()
        else:
            tail = bytes((index * 31 + 17) % 256 for index in range(4096))
            stream.write(b"PREFIX-MUST-NOT-BE-READ\n")
            stream.seek(size - len(tail))
            stream.write(tail)
            expected = hashlib.sha256(tail).hexdigest()
        stream.flush()
        os.fsync(stream.fileno())
    return name, size, expected


def mount(port: int, target: Path) -> dict:
    options = f"port={port},mountport={port},tcp,nolocks,noatime,vers=3,soft,ro,nobrowse,rsize=131072"
    result = subprocess.run(["/sbin/mount", "-t", "nfs", "-o", options, "127.0.0.1:/", str(target)], capture_output=True, text=True, timeout=25)
    require(result.returncode == 0 and target.is_mount(), f"Darwin mount failed: {result.stdout}{result.stderr}")
    return {"exit_code": result.returncode, "options": options}


def unmount(target: Path) -> dict:
    result = subprocess.run(["/sbin/umount", str(target)], capture_output=True, text=True, timeout=25)
    require(result.returncode == 0 and not target.is_mount(), f"normal unmount failed: {result.stdout}{result.stderr}")
    return {"exit_code": result.returncode}


def read_mounted(target: Path, mode: str, size: int) -> dict:
    started = time.monotonic()
    digest = hashlib.sha256()
    count = 0
    with target.open("rb", buffering=0) as stream:
        if mode == "seek":
            stream.seek(size - 4096)
        data = stream.read(4096)
        first_seconds = time.monotonic() - started
        count += len(data)
        digest.update(data)
        if mode == "sequential":
            for data in iter(lambda: stream.read(1 << 20), b""):
                count += len(data)
                digest.update(data)
    return {"bytes": count, "sha256": digest.hexdigest(), "first_4KiB_seconds": first_seconds, "seconds": time.monotonic() - started}


def mounted_helper(target: Path, mode: str, size: int, timeout: float) -> dict:
    result = subprocess.run([UV, "run", "python", str(Path(__file__).resolve()), "--read-mounted", str(target), "--mode", mode, "--size", str(size)], cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    require(result.returncode == 0, f"mounted read failed: {result.stderr}")
    return json.loads(result.stdout)


def run_case(binary: Path, session: Path, kind: str, mode: str, args) -> dict:
    work = session / f"{kind}-{mode}"
    work.mkdir(mode=0o700)
    for directory in ("remote", "mount"):
        (work / directory).mkdir(mode=0o700)
    report = dict(kind=kind, mode=mode, work=str(work), passed=False, cleanup={})
    fixture = HELPERS.Fixture(kind, work)
    services = []
    proxy = None
    proxy_log = None
    stopped = threading.Event()
    rss = {"peak_kib": 0, "samples": 0}
    monitor = None
    mount_path = work / "mount"
    try:
        name, size, expected = seed(work, mode)
        report.update(name=name, size=size, expected_sha256=expected)
        remote = fixture.start()
        if args.rtt_ms:
            ready = work / "proxy-ready.json"
            proxy_log = (work / "proxy.log").open("w")
            proxy = subprocess.Popen([UV, "run", "python", "scripts/latency-proxy.py", "--target-port", str(fixture.port), "--rtt-ms", str(args.rtt_ms), "--ready", str(ready), "--stats", str(work / "proxy-stats.json")], cwd=ROOT, stdout=proxy_log, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 20
            while not ready.exists():
                require(proxy.poll() is None and time.monotonic() < deadline, "owned proxy readiness failed")
                time.sleep(0.05)
            state = json.loads(ready.read_text())
            remote["options"]["port"] = str(state["port"])
            known = Path(remote["options"]["known_hosts_file"])
            known.write_text(known.read_text().replace(f"]:{fixture.port} ", f"]:{state['port']} "))
            report["proxy_ready"] = state
        ports = HELPERS.available_ports()
        config = dict(version=2, volumeID=str(uuid.uuid4()), identity=hashlib.sha256(str(work).encode()).hexdigest(), storePath=str(work / "store"), mountPath=str(mount_path), token=secrets.token_hex(32), readOnly=True, cacheBytes=2 << 30, minFreeBytes=1, directoryTTLSeconds=3600, transfers=4, readAheadBytes=64 << 20, remote=remote)
        online = HELPERS.Service(binary, config, ports, work, "online")
        services.append(online)
        report["initial_status"] = online.wait_status(lambda item: item["online"] and item["initialized"], 40)

        def sample_rss():
            while not stopped.wait(0.1):
                sample = subprocess.run(["ps", "-p", str(online.process.pid), "-o", "rss="], capture_output=True, text=True, timeout=5)
                if sample.stdout.strip():
                    rss["peak_kib"] = max(rss["peak_kib"], int(sample.stdout.strip()))
                    rss["samples"] += 1

        monitor = threading.Thread(target=sample_rss, daemon=True)
        monitor.start()
        report["online_mount"] = mount(ports[0], mount_path)
        report["online_read"] = mounted_helper(mount_path / name, mode, size, args.timeout)
        require(report["online_read"]["sha256"] == expected and report["online_read"]["bytes"] == (size if mode == "sequential" else 4096), "online bytes/hash differ")
        online.action("flush")
        report["online_status"] = online.wait_status()
        report["online_cache"] = cache_evidence(work / "store", name)
        require(report["online_cache"]["integrity_check"] == "ok", "SQLite integrity failed")
        if mode == "sequential":
            require(report["online_cache"]["complete"] == 1, "coherent sequential file not complete")
        else:
            ranges = report["online_cache"]["ranges"]
            require(ranges and all(lo > 0 for lo, hi in ranges), "first tail seek cached a prefix")
            require(any(lo <= size - 4096 and hi >= size for lo, hi in ranges), "tail not durable")
            require(not report["online_cache"]["complete"], "tail incorrectly marked complete")
            require(sum(hi - lo for lo, hi in ranges) <= 32 << 20, "tail seek fetched unbounded ranges")
            require(report["online_cache"]["allocated_bytes"] <= 32 << 20, "sparse cache allocated excessive disk")
        report["online_unmount"] = unmount(mount_path)
        online.stop()
        stopped.set()
        monitor.join(timeout=6)
        require(online.process.returncode == 0 and not online.shutdown_evidence.get("fallback_sigterm"), "online service did not stop gracefully")
        fixture.stop()
        require(fixture.process.returncode == 0, "owned fixture did not stop cleanly")
        if proxy is not None:
            proxy.terminate()
            proxy.wait(timeout=10)
            require(proxy.returncode == 0, "owned latency proxy did not stop cleanly")
        report["fixture_stats"] = json.loads((work / "fixture-stats.json").read_text())
        if mode == "seek":
            require(report["fixture_stats"]["bytes_downloaded"] <= 32 << 20, "tail seek downloaded skipped prefix/too many bytes")
        offline = HELPERS.Service(binary, config, ports, work, "offline")
        services.append(offline)
        report["offline_status"] = offline.wait_status()
        require(not report["offline_status"]["online"], "offline restart unexpectedly online")
        report["offline_mount"] = mount(ports[0], mount_path)
        report["offline_read"] = mounted_helper(mount_path / name, "seek", size, 40)
        with (work / "remote" / name).open("rb") as stream:
            stream.seek(size - 4096)
            tail_hash = hashlib.sha256(stream.read(4096)).hexdigest()
        require(report["offline_read"]["bytes"] == 4096 and report["offline_read"]["sha256"] == tail_hash, "offline cached tail differs")
        report["offline_unmount"] = unmount(mount_path)
        offline.stop()
        require(offline.process.returncode == 0 and not offline.shutdown_evidence.get("fallback_sigterm"), "offline service did not stop gracefully")
        report["offline_cache"] = cache_evidence(work / "store", name)
        report["passed"] = True
    except Exception as error:
        report["error"] = f"{type(error).__name__}: {error}"
    finally:
        stopped.set()
        if monitor:
            monitor.join(timeout=6)
        if mount_path.is_mount():
            try:
                report["cleanup"]["unmount"] = unmount(mount_path)
            except Exception as error:
                report["cleanup"]["unmount_error"] = str(error)
        remaining = mount_path.is_mount()
        report["cleanup"]["mount_remaining"] = remaining
        if not remaining:
            for service in reversed(services):
                service.stop()
            fixture.stop()
            if proxy is not None and proxy.poll() is None:
                proxy.terminate()
                try:
                    proxy.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proxy.kill()
                    proxy.wait(timeout=5)
        else:
            report["passed"] = False
            report["cleanup"]["retained_owned_pids"] = [service.process.pid for service in services if service.process.poll() is None]
        if proxy_log:
            proxy_log.close()
        report["rss"] = rss
        report["cleanup"]["service_exit_codes"] = [service.process.poll() for service in services]
        report["cleanup"]["shutdown"] = [service.shutdown_evidence for service in services]
        report["cleanup"]["fixture_exit_code"] = fixture.process.poll() if fixture.process else None
        for key, filename in (("fixture_stats", "fixture-stats.json"), ("proxy_stats", "proxy-stats.json")):
            if (work / filename).exists():
                report[key] = json.loads((work / filename).read_text())
        save(work / "result.json", report)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, help="Required explicit executable, copied and fingerprinted")
    parser.add_argument("--run", action="store_true")
    parser.add_argument("--kind", choices=("sftp", "webdav", "ftp", "all"), default="sftp")
    parser.add_argument("--case", choices=("all", "sequential", "seek"), default="all")
    parser.add_argument("--rtt-ms", type=int, choices=(0, 80), default=0)
    parser.add_argument("--timeout", type=float, default=300)
    parser.add_argument("--output", type=Path, default=WORK_ROOT / "latest.json")
    parser.add_argument("--read-mounted", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--mode", choices=("sequential", "seek"), help=argparse.SUPPRESS)
    parser.add_argument("--size", type=int, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.read_mounted:
        target = args.read_mounted.absolute()
        require(target.is_relative_to(WORK_ROOT.resolve()) and target.parent.is_mount(), "reader only accepts this harness's actual mount")
        require(target.name in ("sequential-1GiB.bin", "seek-10GiB.bin") and args.mode is not None and args.size in (1 << 30, 10 << 30), "invalid read helper arguments")
        print(json.dumps(read_mounted(target, args.mode, args.size)))
        return
    require(args.binary is not None, "--binary is required; no default production binary")
    binary = args.binary.resolve()
    require(binary.is_file() and os.access(binary, os.X_OK), "explicit binary must exist and be executable")
    require(args.output.resolve().is_relative_to((ROOT / ".test-work").resolve()), "output must stay under .test-work")
    require(args.timeout > 0, "timeout must be positive")
    require(not args.rtt_ms or args.kind == "sftp", "80ms RTT supports --kind sftp only")
    report = dict(state="prepared", binary=str(binary), sha256=file_hash(binary), rtt_ms=args.rtt_ms,
                  timestamp=datetime.now(timezone.utc).isoformat(), cases=[])
    if args.run:
        require(platform.system() == "Darwin", "Darwin required for real NFS")
        session = WORK_ROOT / uuid.uuid4().hex
        session.mkdir(parents=True, mode=0o700)
        frozen = session / "cloudmount-service"
        shutil.copy2(binary, frozen)
        require(file_hash(frozen) == report["sha256"], "binary changed during freeze")
        report.update(state="running", session=str(session), frozen_binary=str(frozen))
        save(args.output, report)
        kinds = ("sftp", "webdav", "ftp") if args.kind == "all" else (args.kind,)
        modes = ("sequential", "seek") if args.case == "all" else (args.case,)
        for kind in kinds:
            for mode in modes:
                print(f"{kind}: {mode}", flush=True)
                case = run_case(frozen, session, kind, mode, args)
                report["cases"].append(case)
                save(args.output, report)
                print(f"{'PASS' if case['passed'] else 'FAIL'}: {case.get('error', case['work'])}", flush=True)
                if case["cleanup"].get("mount_remaining"):
                    report["state"] = "failed"
                    save(args.output, report)
                    raise SystemExit(1)
        require(file_hash(frozen) == report["sha256"], "frozen binary changed")
        report["state"] = "passed" if all(case["passed"] for case in report["cases"]) else "failed"
    save(args.output, report)
    print(f"{report['state']}: {args.output}", flush=True)
    if report["state"] == "failed":
        raise SystemExit(1)


if __name__ == "__main__":
    main()
