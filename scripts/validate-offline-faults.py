"""Isolated, real-process crash recovery; run with uv run python.

Preparation is the default. --run starts fixtures and service children only in
.test-work/offline-faults. No existing application, mount or process is touched.
The service configuration and Bearer token travel through private pipes only.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
import platform
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import time
from urllib import request
from urllib.error import URLError
import uuid

ROOT = Path(__file__).resolve().parent.parent
BOUNDARIES = (
    "after-snapshot-commit", "before-remote-mutation", "after-remote-mutation",
    "after-base-rename", "before-upload-commit", "after-upload-commit",
)
KINDS = ("webdav", "ftp", "sftp")
EARLY = BOUNDARIES[:2]
DEFAULT_OUTPUT = ROOT / ".test-work" / "offline-faults" / "latest.json"
UV = os.environ.get("HARBORLEAF_UV") or shutil.which("uv") or str(Path.home() / ".local/bin/uv")


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def available_ports() -> tuple[int, int]:
    # Hold both reservations together to prevent selecting the same port twice.
    with socket.socket() as nfs, socket.socket() as control:
        nfs.bind(("127.0.0.1", 0))
        control.bind(("127.0.0.1", 0))
        return nfs.getsockname()[1], control.getsockname()[1]


def database_evidence(store: Path, name: str) -> dict:
    """Read actual committed SQLite/WAL state; never change the tested store."""
    connection = sqlite3.connect((store / "state.sqlite").as_uri() + "?mode=ro",
                                 uri=True, timeout=5)
    connection.row_factory = sqlite3.Row
    try:
        operations = [dict(row) for row in connection.execute(
            "SELECT id,node,kind,path,state,generation,size,hash,tries,bytes,error "
            "FROM ops ORDER BY rowid")]
        nodes = [dict(row) for row in connection.execute(
            "SELECT id,parent,name,dir,size,generation,complete,deleted,conflict "
            "FROM nodes ORDER BY id")]
        meta = dict(connection.execute(
            "SELECT key,value FROM meta WHERE key IN ('volume','identity','paused','initialized')"))
        target = next(row for row in nodes if row["name"] == name and not row["deleted"])
        content = store / "content" / f"{target['id']}.bin"
        data = bytearray(content.read_bytes() if content.exists() else b"")
        chunks = list(connection.execute(
            "SELECT offset,length,data FROM chunks WHERE node=? ORDER BY seq", (target["id"],)))
        for chunk in chunks:
            offset, length, payload = chunk
            if offset < 0:  # Persistent truncate records store the size in length.
                data = data[:length]
                if len(data) < length:
                    data.extend(bytes(length - len(data)))
            else:
                require(len(payload) == length, "journal payload length differs")
                end = offset + length
                if len(data) < end:
                    data.extend(bytes(end - len(data)))
                data[offset:end] = payload
        if len(data) < target["size"]:
            data.extend(bytes(target["size"] - len(data)))
        data = data[:target["size"]]
        return {"meta": meta, "operations": operations, "nodes": nodes,
                "journal_chunks": len(chunks), "local_size": len(data),
                "local_sha256": digest(data),
                "content_sha256": digest(content.read_bytes()) if content.exists() else None,
                "snapshots": [{"name": item.name, "bytes": item.stat().st_size,
                               "sha256": digest(item.read_bytes())}
                              for item in sorted((store / "snapshots").glob("*.bin"))],
                "integrity_check": connection.execute("PRAGMA integrity_check").fetchone()[0]}
    finally:
        connection.close()


def remote_evidence(remote: Path) -> dict:
    return {item.relative_to(remote).as_posix():
            {"bytes": item.stat().st_size, "sha256": digest(item.read_bytes())}
            for item in sorted(remote.glob("**/*")) if item.is_file()}


def verify_database(evidence: dict, operation_id: str, volume: str,
                    identity: str, expected_hash: str, done: bool = False) -> None:
    require(evidence["integrity_check"] == "ok", "SQLite integrity check failed")
    require(evidence["meta"]["volume"] == volume, "volume UUID changed")
    require(evidence["meta"]["identity"] == identity, "remote identity changed")
    require([item["id"] for item in evidence["operations"]] == [operation_id],
            "operation ID changed or a duplicate operation/conflict copy appeared")
    require(evidence["local_sha256"] == expected_hash, "durable local bytes differ")
    require(not any(item["conflict"] for item in evidence["nodes"]), "conflict node appeared")
    if done:
        require(evidence["operations"][0]["state"] == "done", "operation did not commit done")
        require(evidence["journal_chunks"] == 0, "acknowledged upload retained journal chunks")
        require(evidence["content_sha256"] == expected_hash, "committed local base differs")


class Fixture:
    def __init__(self, kind: str, work: Path, rclone: Path):
        self.kind, self.work = kind, work
        self.rclone = rclone
        self.process = None
        self.log = None
        self.port = 0

    def start(self) -> dict:
        self.log = (self.work / "fixture.log").open("w")
        ready = self.work / "fixture-ready.json"
        key = self.work / "fixture-key"
        self.process = subprocess.Popen(
            [UV, "run", "python", "scripts/protocol-fixture.py", self.kind,
             "--root", str(self.work / "remote"), "--port", "0", "--ready", str(ready),
             "--key", str(key), "--stats", str(self.work / "fixture-stats.json")],
            cwd=ROOT, stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 25
        while not ready.exists():
            require(self.process.poll() is None, "owned fixture exited before ready")
            require(time.monotonic() < deadline, "owned fixture readiness timed out")
            time.sleep(0.05)
        state = json.loads(ready.read_text())
        require(state["kind"] == self.kind and state["pid"] > 0, "invalid fixture readiness")
        self.port = state["port"]
        require(0 < self.port <= 65535, "fixture did not bind a random loopback port")
        # Only the fixture's documented test password is passed to obscure.
        password = subprocess.run([str(self.rclone), "obscure", "local-fixture-only"],
                                  capture_output=True, text=True, check=True, timeout=10).stdout.strip()
        options = {"host": "127.0.0.1", "port": str(self.port),
                   "user": "harborleaf-test", "pass": password}
        if self.kind == "webdav":
            options.update(url=f"http://127.0.0.1:{self.port}/", vendor="other",
                           pacer_min_sleep="1ms")
        if self.kind == "sftp":
            import asyncssh
            public = asyncssh.read_private_key(str(key)).export_public_key("openssh").decode().strip()
            known = self.work / "known-hosts"
            known.write_text(f"[127.0.0.1]:{self.port} {public}\n")
            known.chmod(0o600)
            options.update(known_hosts_file=str(known), disable_hashcheck="true", shell_type="none")
        return {"kind": self.kind, "name": "isolated-fault-" + self.kind,
                "root": "", "options": options}

    def stop(self) -> None:
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        if self.log is not None:
            self.log.close()


class Service:
    def __init__(self, executable: Path, config: dict, ports: tuple[int, int],
                 work: Path, label: str, boundary: str | None = None):
        self.token = config["token"]
        self.port = ports[1]
        self.shutdown_evidence = {}
        self.log_path = work / f"service-{label}.log"
        self.log = self.log_path.open("w")
        command = [str(executable), "--nfs-port", str(ports[0]), "--control-port", str(ports[1])]
        if boundary:
            command += ["--test-failpoint", boundary]
        self.process = subprocess.Popen(command, cwd=ROOT, stdin=subprocess.PIPE,
                                        stdout=self.log, stderr=subprocess.STDOUT)
        try:
            self.process.stdin.write(json.dumps(config).encode() + b"\n")
            self.process.stdin.close()
        except BaseException:
            self.stop()
            raise

    def http(self, path: str, body: dict | None = None) -> dict:
        data = json.dumps(body).encode() if body is not None else None
        query = request.Request(f"http://127.0.0.1:{self.port}{path}", data=data,
                                headers={"Authorization": "Bearer " + self.token,
                                         "Content-Type": "application/json"})
        # Ignore system proxy settings for this strictly loopback connection.
        with request.build_opener(request.ProxyHandler({})).open(query, timeout=5) as response:
            return json.load(response)

    def action(self, action: str, **values) -> dict:
        response = self.http("/v1/action", dict(action=action, **values))
        require(response == {"ok": True}, f"{action} returned an unexpected result")
        return response

    def wait_status(self, predicate=lambda status: True, timeout: float = 30) -> dict:
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            require(self.process.poll() is None,
                    f"owned service exited {self.process.returncode}; see {self.log_path}")
            try:
                last = self.http("/v1/status")
                require(last["pid"] == self.process.pid, "control port belongs to another process")
                if predicate(last):
                    return last
            except (URLError, TimeoutError, ConnectionError):
                pass
            time.sleep(0.05)
        raise RuntimeError(f"service status deadline expired; last status={last}")

    def stop(self) -> None:
        if self.process.poll() is None:
            started = time.monotonic()
            try:
                self.action("shutdown")
                self.shutdown_evidence["http_shutdown_acknowledged"] = True
                self.process.wait(timeout=20)
            except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired):
                self.shutdown_evidence["graceful_shutdown_deadline_seconds"] = 20
                if self.process.poll() is None:
                    self.shutdown_evidence["fallback_sigterm"] = True
                    self.process.terminate()
                    try:
                        self.process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        self.process.kill()
                        self.process.wait(timeout=5)
            self.shutdown_evidence["elapsed_seconds"] = round(time.monotonic() - started, 3)
            self.shutdown_evidence["exit_code"] = self.process.poll()
        self.log.close()


def run_case(kind: str, boundary: str, executable: Path, session: Path,
             timeout: float, rclone: Path) -> dict:
    work = session / f"{kind}-{boundary}-{uuid.uuid4().hex[:8]}"
    work.mkdir(mode=0o700)
    for folder in ("remote", "input", "mount"):
        (work / folder).mkdir(mode=0o700)
    volume = str(uuid.uuid4())
    identity = digest(f"isolated:{work}:{volume}".encode())
    name = "恢复 空格 %.bin"
    payload = (f"{kind}:{boundary}:{volume}\n".encode() + bytes(range(256)) * 128)
    source = work / "input" / name
    source.write_bytes(payload)
    expected_hash = digest(payload)
    report = {"kind": kind, "boundary": boundary, "passed": False,
              "upload_recovery_passed": False, "work": str(work),
              "volumeID": volume, "identity": identity, "expected_bytes": len(payload),
              "expected_sha256": expected_hash, "evidence": {}, "cleanup": {}}
    evidence = report["evidence"]
    fixture = Fixture(kind, work, rclone)
    services = []
    mounted = False
    ports = available_ports()
    report["ports"] = {"nfs": ports[0], "control": ports[1]}
    try:
        remote_config = fixture.start()
        report["ports"]["fixture"] = fixture.port
        config = dict(version=2, volumeID=volume, identity=identity,
                      storePath=str(work / "store"), mountPath=str(work / "mount"),
                      token=secrets.token_hex(32), readOnly=False, cacheBytes=64 << 20,
                      minFreeBytes=1, directoryTTLSeconds=3600, transfers=1, remote=remote_config)
        crashing = Service(executable, config, ports, work, "crash", boundary)
        services.append(crashing)
        evidence["initial_status"] = crashing.wait_status()
        crashing.action("pause")
        crashing.wait_status(lambda item: item["paused"] and item["uploading"] == 0)
        evidence["import_response"] = crashing.action("import", source=str(source), path="")
        evidence["paused_status"] = crashing.wait_status()
        paused = evidence["paused_status"]
        require(paused["paused"] and paused["queued"] == 1 and paused["uploading"] == 0,
                "HTTP import did not durably queue one paused upload")
        require(len(paused["transfers"]) == 1, "unexpected queue after single-file import")
        operation_id = paused["transfers"][0]["id"]
        uuid.UUID(operation_id)
        report["operationID"] = operation_id
        crashing.action("flush")
        evidence["before_crash_db"] = database_evidence(work / "store", name)
        verify_database(evidence["before_crash_db"], operation_id, volume, identity, expected_hash)
        evidence["before_crash_remote"] = remote_evidence(work / "remote")
        require(not evidence["before_crash_remote"], "pause allowed an unexpected remote mutation")
        try:
            evidence["resume_response"] = crashing.action("resume")
        except (OSError, ValueError):
            # Exit may race HTTP response delivery. Only code 91 + boundary log
            # and committed store evidence establish the requested crash.
            evidence["resume_response"] = "connection closed before response"
        evidence["crash_exit_code"] = crashing.process.wait(timeout=timeout)
        evidence["crash_boundary_log"] = [line for line in crashing.log_path.read_text().splitlines()
                                           if "TEST crash boundary:" in line]
        require(evidence["crash_exit_code"] == 91, "requested failpoint did not exit with code 91")
        require(len(evidence["crash_boundary_log"]) == 1 and
                evidence["crash_boundary_log"][0].endswith("TEST crash boundary: " + boundary),
                "actual logged crash boundary differs from requested boundary")
        evidence["crashed_db"] = database_evidence(work / "store", name)
        verify_database(evidence["crashed_db"], operation_id, volume, identity, expected_hash,
                        done=boundary == "after-upload-commit")
        require(evidence["crashed_db"]["operations"][0]["state"] ==
                ("done" if boundary == "after-upload-commit" else "uploading"),
                "crash boundary persisted an unexpected operation state")
        evidence["crashed_remote"] = remote_evidence(work / "remote")
        expected_remote = {} if boundary in EARLY else {
            name: {"bytes": len(payload), "sha256": expected_hash}}
        require(evidence["crashed_remote"] == expected_remote,
                "remote mutation at crash differs from actual boundary expectation")
        recovered = Service(executable, config, ports, work, "recovery")
        services.append(recovered)
        evidence["recovery_ready_status"] = recovered.wait_status()
        evidence["settled_status"] = recovered.wait_status(
            lambda item: item["online"] and item["queued"] == 0 and item["uploading"] == 0
            and item["conflicts"] == 0 and item["errors"] == 0 and not item["transfers"], timeout)
        recovered.action("flush")
        evidence["recovered_db"] = database_evidence(work / "store", name)
        verify_database(evidence["recovered_db"], operation_id, volume, identity, expected_hash, done=True)
        evidence["recovered_remote"] = remote_evidence(work / "remote")
        require(evidence["recovered_remote"] == {name: {"bytes": len(payload), "sha256": expected_hash}},
                "recovery created duplicate/conflict files or remote bytes differ")
        recovered.stop()
        require(recovered.process.returncode == 0, "recovered shutdown did not exit cleanly")
        # A second restart with the remote actually stopped proves local NFS
        # reads and idempotent completion independent of a fresh download.
        fixture.stop()
        evidence["fixture_stopped_exit_code"] = fixture.process.returncode
        offline = Service(executable, config, ports, work, "offline-restart")
        services.append(offline)
        evidence["offline_restart_status"] = offline.wait_status()
        require(not evidence["offline_restart_status"]["online"], "offline restart unexpectedly online")
        options = f"port={ports[0]},mountport={ports[0]},tcp,nolocks,noatime,vers=3,soft,ro,nobrowse"
        mounting = subprocess.run(["/sbin/mount", "-t", "nfs", "-o", options,
                                  "127.0.0.1:/", str(work / "mount")],
                                 capture_output=True, text=True, timeout=20)
        evidence["darwin_mount"] = {"exit_code": mounting.returncode,
                                   "output": mounting.stdout + mounting.stderr, "options": options}
        mounted = (work / "mount").is_mount()
        require(mounting.returncode == 0 and mounted, "real Darwin NFS mount failed")
        reading = subprocess.run([UV, "run", "python", str(Path(__file__).resolve()),
                                  "--read-mounted", str(work / "mount"), "--file-name", name],
                                 cwd=ROOT, capture_output=True, text=True, timeout=25)
        require(reading.returncode == 0, f"mounted offline read failed: {reading.stderr}")
        evidence["darwin_offline_read"] = json.loads(reading.stdout)
        require(evidence["darwin_offline_read"] == {
            "names": [name], "bytes": len(payload), "sha256": expected_hash},
            "mounted local bytes/names differ or duplicate conflict copy appeared")
        evidence["offline_restart_db"] = database_evidence(work / "store", name)
        verify_database(evidence["offline_restart_db"], operation_id, volume, identity, expected_hash, done=True)
        final_status = offline.wait_status()
        evidence["final_status"] = final_status
        require(final_status["queued"] == final_status["uploading"] == final_status["conflicts"] ==
                final_status["errors"] == 0 and not final_status["transfers"], "final pending is not zero")
        report["upload_recovery_passed"] = True
        report["passed"] = True
    except Exception as error:
        report["error"] = f"{type(error).__name__}: {error}"
    finally:
        if mounted or (work / "mount").is_mount():
            try:
                unmount = subprocess.run(["/sbin/umount", str(work / "mount")],
                                         capture_output=True, text=True, timeout=20)
                report["cleanup"]["unmount"] = {"exit_code": unmount.returncode,
                                               "output": unmount.stdout + unmount.stderr}
                mounted = (work / "mount").is_mount()
            except Exception as error:
                report["cleanup"]["unmount_error"] = str(error)
                mounted = True
        # Keep the test-owned service alive if normal unmount fails. No force
        # unmount, production PID manipulation or broad process-name kill.
        report["cleanup"]["mount_remaining"] = mounted
        for service in reversed(services):
            if not mounted or service.process.poll() is not None:
                service.stop()
        fixture.stop()
        report["cleanup"]["service_exit_codes"] = [item.process.poll() for item in services]
        report["cleanup"]["service_shutdown_evidence"] = [item.shutdown_evidence for item in services]
        if mounted:
            report["passed"] = False
            report["cleanup"]["retained_test_service_pid"] = services[-1].process.pid if services else None
        if (work / "fixture-stats.json").exists():
            report["fixture_stats"] = json.loads((work / "fixture-stats.json").read_text())
        if report["passed"] and report["cleanup"]["service_exit_codes"] != [91, 0, 0]:
            report["passed"] = False
            report["error"] = "owned services did not all terminate with expected exit codes [91, 0, 0]"
        if report["passed"] and fixture.process.poll() != 0:
            report["passed"] = False
            report["error"] = "owned fixture did not terminate cleanly"
        (work / "result.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    return report


def save_report(report: dict, output: Path) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    lines = ["# Harborleaf 独立真实服务故障恢复验收", "",
             f"状态：`{report['state']}`。运行时间：{report['timestamp']}。", "",
             "使用独立 loopback 协议 fixture、私有 stdin 配置和每项独立 Store/volume UUID。",
             "通过条件：真实服务以 91 退出且边界日志匹配；队列 ID 稳定，SQLite/WAL 完整，",
             "本地与远端字节一致，无重复冲突副本，远端停机后的 Darwin NFS 实际读取一致，",
             "最终 pending=0，测试挂载与进程正常清理。", "",
             f"服务 SHA-256：`{report.get('service_sha256', '尚未运行')}`。", "",
             "| 实际崩溃边界 | WebDAV | FTP | SFTP | 实际退出码 |",
             "|---|---|---|---|---:|"]
    for boundary in BOUNDARIES:
        cases = [case for case in report["cases"] if case["boundary"] == boundary]
        if not cases:
            continue
        cells = []
        for kind in KINDS:
            case = next((item for item in cases if item["kind"] == kind), None)
            if case is None:
                cells.append("未运行")
            else:
                result = "通过" if case["passed"] else "失败"
                cells.append(f"[{result}]({case['work']}/result.json)")
        codes = sorted({str(case["evidence"].get("crash_exit_code", "未到达")) for case in cases})
        lines.append(f"| {boundary} | {' | '.join(cells)} | {', '.join(codes)} |")
    failures = sorted({case.get("error", "清理失败") for case in report["cases"] if not case["passed"]})
    for failure in failures:
        lines += ["", f"失败证据：{failure}"]
    if not report["cases"]:
        lines += ["", "尚未启动 fixture 或服务，不能据此判断任何边界通过。"]
    for finding in report.get("findings", []):
        lines += ["", f"发现：{finding['description']}",
                  f"位置：{', '.join(finding['locations'])}。", f"建议：{finding['recommendation']}"]
    lines += ["", "执行：`uv run python scripts/validate-offline-faults.py --run --kind all`。",
              "`--kind webdav/ftp/sftp` 或 `--boundary 边界` 可限定复验；默认仅准备。",
              "每个 result.json 保存原始状态与持久化证据；总报告 cases[].evidence 保存相同证据。",
              "脚本与 Swift 0.2 宿主均给离线服务正常关闭最多 20 秒；超时行为单列为发现。",
              "进程清理仅针对本次启动的 Popen；仅正常卸载本次 NFS 测试挂载。",
              "未操作生产 Harborleaf、rclone、用户挂载或 UI。",
              "本验收覆盖单文件上传的六个边界，不代表 rename/delete、冲突解决或断电硬件持久性验收。", ""]
    output.with_suffix(".md").write_text("\n".join(lines))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", action="store_true", help="Start isolated actual service acceptance")
    parser.add_argument("--kind", choices=(*KINDS, "all"), default="all")
    parser.add_argument("--boundary", choices=BOUNDARIES)
    parser.add_argument("--fail-fast", action="store_true",
                        help="Stop after the first failed protocol/boundary case (default: record all cases)")
    parser.add_argument("--timeout", type=float, default=45)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--binary", type=Path,
                        default=ROOT / "Engine" / "bin" / "harborleaf-service",
                        help="Exact service executable to validate (fingerprinted for the full run)")
    vendor_arch = "arm64" if platform.machine() == "arm64" else "amd64"
    parser.add_argument("--rclone-binary", type=Path,
                        default=ROOT / "Vendor/rclone" / vendor_arch / "rclone",
                        help="Bundled rclone binary used to obscure the fixture password")
    parser.add_argument("--read-mounted", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--file-name", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.read_mounted is not None:
        mount = args.read_mounted.resolve()
        require(mount.is_relative_to(ROOT / ".test-work" / "offline-faults") and mount.is_mount(),
                "read helper accepts only this harness's mounted test directory")
        require(args.file_name is not None and args.file_name not in ("", ".", "..")
                and Path(args.file_name).name == args.file_name,
                "read helper requires one basename inside the mounted test directory")
        data = (mount / args.file_name).read_bytes()
        print(json.dumps({"names": [item.name for item in sorted(mount.glob("*"))],
                          "bytes": len(data), "sha256": digest(data)}))
        return
    output = args.output.resolve()
    work_root = (ROOT / ".test-work").resolve()
    require(output.is_relative_to(work_root), "report output must stay under .test-work")
    binary = args.binary.resolve()
    require(binary.is_file() and binary.stat().st_mode & 0o111,
            "service binary must exist and be executable")
    binary_hash = digest(binary.read_bytes())
    report = {"state": "prepared", "passed": None,
              "timestamp": datetime.now(timezone.utc).isoformat(), "cases": [],
              "shutdown_deadline_seconds": 20,
              "boundaries": list(BOUNDARIES), "protocols": list(KINDS),
              "service_path": str(binary), "service_sha256": binary_hash}
    if not args.run:
        save_report(report, output)
        print("Prepared; no fixtures/services started. Add --run after coordinating performance tests.")
        return
    require(platform.system() == "Darwin", "Darwin is required for actual mount acceptance")
    require(args.timeout > 0, "timeout must be positive")
    require(Path(UV).is_file(), "uv is required")
    require(os.access(args.rclone_binary, os.X_OK), "Fixture rclone binary must be executable")
    executable = binary
    session = ROOT / ".test-work" / "offline-faults" / uuid.uuid4().hex
    session.mkdir(parents=True, mode=0o700)
    report["session"] = str(session)
    report["state"] = "running"
    save_report(report, output)
    kinds = KINDS if args.kind == "all" else (args.kind,)
    boundaries = (args.boundary,) if args.boundary else BOUNDARIES
    for kind in kinds:
        for boundary in boundaries:
            # Don't silently mix different executable revisions if another
            # agent rebuilds while the matrix is running.
            require(digest(executable.read_bytes()) == report["service_sha256"],
                    "service binary changed during acceptance; rerun with one fixed executable")
            print(f"{kind}: {boundary}", flush=True)
            case = run_case(kind, boundary, executable, session, args.timeout, args.rclone_binary.resolve())
            case["service_sha256_after"] = digest(executable.read_bytes())
            if case["service_sha256_after"] != binary_hash:
                case["passed"] = False
                case["error"] = "service binary changed during this case; run used a nonconstant fingerprint"
            report["cases"].append(case)
            save_report(report, output)
            print(f"  {'PASS' if case['passed'] else 'FAIL'}: {case.get('error', case['work'])}", flush=True)
            if args.fail_fast and not case["passed"]:
                break
    report["passed"] = all(case["passed"] for case in report["cases"])
    report["upload_recovery_passed"] = all(case["upload_recovery_passed"] for case in report["cases"])
    slow = [{"boundary": case["boundary"], "work": case["work"],
             "seconds": case["cleanup"]["service_shutdown_evidence"][-1].get("elapsed_seconds")}
            for case in report["cases"] if case["kind"] == "sftp"
            and case["cleanup"]["service_shutdown_evidence"]
            and case["cleanup"]["service_shutdown_evidence"][-1].get("elapsed_seconds", 0) > 20]
    report["findings"] = [{
        "id": "sftp-offline-shutdown-exceeds-host-deadline",
        "description": f"{len(slow)} 项 SFTP 离线关闭已确认 HTTP shutdown 成功，但正常退出耗时超过 Swift 0.2 宿主的 20 秒退出期限。上传故障恢复通过；此项属于关闭时限问题。",
        "locations": ["Sources/HarborleafCore/MountEngine.swift:265",
                      "Sources/HarborleafCore/MountEngine.swift:465",
                      "Engine/internal/store/store.go:446",
                      "Engine/internal/store/sync.go:126",
                      "Engine/internal/remote/rclone.go:146"],
        "evidence": slow,
        "recommendation": "主代理核对离线重连期间的 shutdown 取消/等待路径与宿主退出期限；本代理未改 Engine 或 Swift。后台重连是静态代码所指的候选原因，尚未用堆栈确认。"
    }] if slow else []
    report["state"] = "passed" if report["passed"] else "failed"
    report["completed_at"] = datetime.now(timezone.utc).isoformat()
    save_report(report, output)
    if not report["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
