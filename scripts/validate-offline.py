"""Real Darwin NFS offline validation using isolated protocol fixtures."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import subprocess
import threading
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UV = shutil.which("uv") or str(Path.home() / ".local" / "bin" / "uv")


def binary_fingerprints(service_binary: Path | None = None, check_binary: Path | None = None) -> dict[str, str]:
    fingerprints = {}
    for name in ("Engine/bin/cloudmount-service", ".build/debug/cloudmount-offline-check"):
        value = hashlib.sha256()
        source = service_binary if name.startswith("Engine/") and service_binary else ROOT / name
        if name.startswith(".build/") and check_binary:
            source = check_binary
        with source.open("rb") as binary:
            for chunk in iter(lambda: binary.read(1024 * 1024), b""):
                value.update(chunk)
        fingerprints[name] = value.hexdigest()
    return fingerprints


def available_port() -> int:
    with socket.socket() as connection:
        connection.bind(("127.0.0.1", 0))
        return int(connection.getsockname()[1])


def run_case(kind: str, files: int, output: Path, delay_ms: int = 0,
             rate_kib: float = 0, ignore_conditions: bool = False, cold_files: int = 0,
             cpu_profile: bool = False, directory_ttl: int = 1, pause_save: bool = False,
             online_only: bool = False, remote_deadline: int = 180,
             rtt_ms: int = 0, service_binary: Path | None = None,
             check_binary: Path | None = None, followups: bool = False) -> dict:
    if rtt_ms and kind != "sftp":
        raise ValueError("TCP RTT validation currently supports SFTP only")
    work = ROOT / ".test-work" / "offline" / f"{kind}-{uuid.uuid4().hex[:10]}"
    work.mkdir(parents=True)
    (work / "remote").mkdir()
    if cold_files:
        seed = work / "remote" / "preexisting"
        (seed / "small").mkdir(parents=True)
        for index in range(cold_files):
            (seed / "small" / f"{index:05d}.bin").write_bytes(bytes([index % 251]) * 4096)
        with (seed / "cold-large.bin").open("wb") as large:
            for _ in range(64):
                large.write(b"\x53" * (1024 * 1024))
    port = available_port()
    server_port = available_port() if rtt_ms else port
    server: subprocess.Popen | None = None
    proxy: subprocess.Popen | None = None
    server_log = (work / "server.log").open("w")
    ready = work / "server-ready.json"
    key = work / "server-key"
    known_hosts = work / "known-hosts"
    server_runs = []
    proxy_runs = []
    memory_samples: dict[str, int] = {}
    monitor_stop = threading.Event()

    def sample_memory() -> None:
        while not monitor_stop.wait(0.25):
            for journal in sorted((work / "app" / "Sessions").glob("*.json")):
                try:
                    identity = json.loads(journal.read_text())
                    pid = identity["pid"]
                    sample = subprocess.run(["ps", "-p", str(pid), "-o", "rss=,comm="],
                                            text=True, stdout=subprocess.PIPE, check=False)
                    values = sample.stdout.strip().split(maxsplit=1)
                    if len(values) == 2 and Path(values[1]).name == Path(identity["binaryPath"]).name:
                        memory_samples[str(pid)] = max(memory_samples.get(str(pid), 0), int(values[0]))
                except (OSError, ValueError, KeyError):
                    continue

    monitor = threading.Thread(target=sample_memory, daemon=True)
    monitor.start()

    def start_server() -> None:
        nonlocal server, proxy
        ready.unlink(missing_ok=True)
        protocol_ready = work / "protocol-ready.json" if rtt_ms else ready
        protocol_ready.unlink(missing_ok=True)
        command = [UV, "run", "python", "scripts/protocol-fixture.py", kind,
                   "--root", str(work / "remote"), "--port", str(server_port),
                   "--ready", str(protocol_ready), "--key", str(key), "--stats", str(work / "requests.json")]
        if delay_ms:
            command += ["--delay-ms", str(delay_ms)]
        if rate_kib:
            command += ["--rate-kib", str(rate_kib)]
        if ignore_conditions:
            command += ["--ignore-conditions"]
        server = subprocess.Popen(command, cwd=ROOT, stdout=server_log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 20
        while not protocol_ready.exists():
            if server.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError(f"{kind} fixture failed; see {work / 'server.log'}")
            time.sleep(0.05)
        if rtt_ms:
            proxy_ready = work / "proxy-ready.json"
            proxy_ready.unlink(missing_ok=True)
            proxy = subprocess.Popen([UV, "run", "python", "scripts/latency-proxy.py",
                "--port", str(port), "--target-port", str(server_port), "--rtt-ms", str(rtt_ms),
                "--ready", str(proxy_ready), "--stats", str(work / "proxy-stats.json")],
                cwd=ROOT, stdout=server_log, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 20
            while not proxy_ready.exists():
                if proxy.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(f"latency proxy failed; see {work / 'server.log'}")
                time.sleep(0.05)
            state = json.loads(proxy_ready.read_text())
            ready.write_text(json.dumps({"pid": state["pid"], "port": port, "kind": kind,
                "target_port": server_port, "rtt_ms": rtt_ms}))
        if kind == "sftp":
            import asyncssh
            public_key = asyncssh.read_private_key(str(key)).export_public_key("openssh").decode().strip()
            known_hosts.write_text(f"[127.0.0.1]:{port} {public_key}\n")
            known_hosts.chmod(0o600)

    def stop_server() -> None:
        nonlocal server, proxy
        if proxy is not None:
            proxy.terminate()
            try:
                proxy.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proxy.kill()
                proxy.wait(timeout=5)
            proxy = None
            proxy_stats = work / "proxy-stats.json"
            if proxy_stats.exists():
                proxy_runs.append(json.loads(proxy_stats.read_text()))
        if server is not None and server.poll() is None:
            # uv forwards SIGTERM to its own isolated fixture child.
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait(timeout=5)
        server = None
        stats_file = work / "requests.json"
        if stats_file.exists():
            stats = json.loads(stats_file.read_text())
            if not any(run["pid"] == stats["pid"] for run in server_runs):
                server_runs.append(stats)

    reports: dict = {"kind": kind, "files": files, "delay_ms": delay_ms, "rate_kib": rate_kib,
                     "ignore_conditions": ignore_conditions, "cold_files": cold_files,
                     "rtt_ms": rtt_ms, "delay_model": "TCP propagation queue" if rtt_ms else "filesystem hook delay",
                     "service_binary": str(service_binary or ROOT / "Engine/bin/cloudmount-service"),
                     "directory_ttl_seconds": directory_ttl,
                     "save_mode": "paused-diagnostic" if pause_save else "live",
                     "remote_deadline_seconds": remote_deadline,
                     "phases_requested": ["online"] if online_only else ["online", "offline", "resume"] + (["followups"] if followups else []),
                     "host_load_average_start": os.getloadavg(),
                     "work": str(work), "phases": {}}
    try:
        reports["binary_sha256"] = binary_fingerprints(service_binary, check_binary)
        start_server()
        for phase in reports["phases_requested"]:
            if binary_fingerprints(service_binary, check_binary) != reports["binary_sha256"]:
                raise RuntimeError("Validation binaries changed between phases; rerun with frozen binaries")
            if phase == "offline":
                stop_server()
            elif phase == "resume":
                start_server()
            report = work / f"{phase}.json"
            command = [str(check_binary or ROOT / ".build" / "debug" / "cloudmount-offline-check"),
                       "--kind", kind, "--port", str(port), "--work", str(work),
                       "--report", str(report), "--files", str(files), "--phase", phase]
            command += ["--directory-ttl", str(directory_ttl)]
            command += ["--remote-deadline", str(remote_deadline)]
            if pause_save:
                command += ["--save-mode", "paused"]
            if kind == "sftp":
                command += ["--key", str(known_hosts)]
            if cold_files:
                command += ["--cold-fixture-files", str(cold_files)]
            print(f"{kind}: {phase} ({files} small files)", flush=True)
            environment = dict(os.environ)
            if service_binary:
                environment["CLOUDMOUNT_TEST_SERVICE_BINARY"] = str(service_binary.resolve())
            if cpu_profile:
                environment["CLOUDMOUNT_TEST_PROFILE_DIR"] = str(work / "profiles" / phase)
            result = subprocess.run(command, cwd=ROOT, text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, env=environment,
                                    timeout=max(600, remote_deadline + 180, files * delay_ms / 1000 * 6 + 180))
            if binary_fingerprints(service_binary, check_binary) != reports["binary_sha256"]:
                raise RuntimeError("Validation binaries changed during a phase; discard this run")
            (work / f"{phase}.log").write_text(result.stdout)
            if report.exists():
                reports["phases"][phase] = json.loads(report.read_text())
            if result.returncode:
                raise RuntimeError(f"{kind} {phase} failed; see {work / (phase + '.log')}")
        reports["passed"] = True
    except Exception as error:
        reports["passed"] = False
        reports["error"] = str(error)
    finally:
        stop_server()
        monitor_stop.set()
        monitor.join(timeout=5)
        reports["protocol_server_runs"] = server_runs
        reports["proxy_runs"] = proxy_runs
        reports["protocol_totals"] = {name: sum(run.get(name, 0) for run in server_runs)
                                      for name in ("requests", "operations", "bytes_uploaded", "bytes_downloaded",
                                                   "connections", "authenticated", "sftp_sessions", "errors")}
        reports["service_peak_rss_kib"] = max(memory_samples.values(), default=0)
        reports["host_load_average_finish"] = os.getloadavg()
        reports["service_rss_by_pid_kib"] = memory_samples
        server_log.close()
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(reports, indent=2, ensure_ascii=False) + "\n")
    return reports


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--kind", choices=["webdav", "ftp", "sftp", "all"], default="all")
    parser.add_argument("--files", type=int, default=32)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--rtt-ms", type=int, choices=[0, 20, 80], default=0,
                        help="SFTP TCP propagation RTT; distinct from per-operation --delay-ms")
    parser.add_argument("--service-binary", type=Path, help="Frozen service binary to compare")
    parser.add_argument("--check-binary", type=Path, help="Frozen validation host to keep comparisons stable")
    parser.add_argument("--rate-kib", type=float, default=0)
    parser.add_argument("--ignore-conditions", action="store_true")
    parser.add_argument("--cold-files", type=int, default=0)
    parser.add_argument("--cpu-profile", action="store_true")
    parser.add_argument("--pause-save", action="store_true", help="Diagnostic only: pause background sync during local saves")
    parser.add_argument("--followups", action="store_true",
                        help="After resume, also clear an identical conflict copy and save a merged text on the real mount")
    parser.add_argument("--online-only", action="store_true", help="Performance diagnostics only; does not certify offline/restart behavior")
    parser.add_argument("--remote-deadline", type=int, choices=range(1, 3601), default=180,
                        metavar="1..3600", help="Functional settlement window; does not relax performance gates")
    parser.add_argument("--directory-ttl", type=int, choices=range(1, 301), default=1,
                        metavar="1..300", help="Directory TTL; offline validation waits beyond it")
    parser.add_argument("--output", type=Path, default=ROOT / "docs" / "validation-offline.json")
    args = parser.parse_args()
    kinds = ["webdav", "ftp", "sftp"] if args.kind == "all" else [args.kind]
    reports = []
    for kind in kinds:
        per_case = args.output.with_name(args.output.stem + "-" + kind + ".json")
        if args.ignore_conditions and kind != "webdav":
            parser.error("--ignore-conditions applies only to WebDAV")
        reports.append(run_case(kind, args.files, per_case, args.delay_ms,
                                args.rate_kib, args.ignore_conditions, args.cold_files,
                                args.cpu_profile, args.directory_ttl, args.pause_save, args.online_only,
                                args.remote_deadline, args.rtt_ms, args.service_binary, args.check_binary,
                                args.followups))
    args.output.write_text(json.dumps(reports, indent=2, ensure_ascii=False) + "\n")
    if not all(report["passed"] for report in reports):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
