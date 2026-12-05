"""Bounded namespace, stable-delete-retry, and disk-budget acceptance.

All fixtures, service stores, reports, and mountpoints live in .test-work. This
tool starts only its own fixture/service children and uses a real Darwin NFS
mount. It does not alter installed Harborleaf profiles or user mounts.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import sqlite3
import socket
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
WORK_ROOT = ROOT / ".test-work" / "offline-namespace-faults"
UV = os.environ.get("HARBORLEAF_UV", "uv")
SCENARIOS = ("namespace", "space")
REMOTE_MUTATION_BOUNDARIES = ("before-remote-mutation", "after-remote-mutation")
RESPONSE_LOSS_OPERATIONS = ("rename", "delete", "conflict-upload")


def permanent_delete_evidence(store: Path, operation_id: str) -> dict:
    """Read the committed receipt/journal state without changing SQLite."""
    connection = sqlite3.connect((store / "state.sqlite").as_uri() + "?mode=ro",
                                 uri=True, timeout=5)
    connection.row_factory = sqlite3.Row
    try:
        receipt = connection.execute(
            "SELECT operation_id,path,is_directory,accepted_at FROM permanent_deletes WHERE operation_id=?",
            (operation_id,)).fetchone()
        linked_ops = [dict(row) for row in connection.execute(
            "SELECT o.id,o.kind,o.path,o.state FROM permanent_delete_ops d "
            "JOIN ops o ON o.id=d.sync_id WHERE d.operation_id=? ORDER BY o.rowid",
            (operation_id,))]
        return {"receipt": dict(receipt) if receipt else None,
                "linked_ops": linked_ops,
                "integrity_check": connection.execute("PRAGMA integrity_check").fetchone()[0]}
    finally:
        connection.close()

_spec = importlib.util.spec_from_file_location("offline_faults", ROOT / "scripts" / "validate-offline-faults.py")
_faults = importlib.util.module_from_spec(_spec)
assert _spec and _spec.loader
_spec.loader.exec_module(_faults)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def response_loss_expected_remote(operation: str, name: str, destination: str,
                                  initial: bytes) -> dict:
    if operation == "rename":
        return {destination: {"bytes": len(initial), "sha256": digest(initial)}}
    if operation == "delete":
        return {name: {"bytes": len(initial), "sha256": digest(initial)}}
    raise ValueError(f"unsupported response-loss operation: {operation}")


def response_loss_database_name(operation: str, name: str, destination: str) -> str:
    if operation == "rename":
        return destination
    if operation == "delete":
        return name
    raise ValueError(f"unsupported response-loss operation: {operation}")


def conflict_copy_name(name: str, operation_id: str) -> str:
    """Mirror the stable conflict-copy naming contract for evidence lookup."""
    source = Path(name)
    return str(source.with_name(
        f"{source.stem} (Harborleaf 冲突 {operation_id[:12]}){source.suffix}"))


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def ports() -> tuple[int, int]:
    with socket.socket() as nfs, socket.socket() as control:
        nfs.bind(("127.0.0.1", 0))
        control.bind(("127.0.0.1", 0))
        return nfs.getsockname()[1], control.getsockname()[1]


def mounted_read(mount: Path, relative: str) -> bytes:
    return (mount / relative).read_bytes()


def mount_test_export(port: int, mount: Path) -> dict:
    options = f"port={port},mountport={port},tcp,nolocks,noatime,vers=3,soft,nobrowse"
    completed = subprocess.run(["/sbin/mount", "-t", "nfs", "-o", options,
                                "127.0.0.1:/", str(mount)], capture_output=True,
                               text=True, timeout=20)
    return {"exit_code": completed.returncode,
            "output": completed.stdout + completed.stderr, "options": options}


class ResponseLossFixture(_faults.Fixture):
    """Per-run protocol server with a single path-scoped post-mutation drop."""
    def start(self, operation: str, path: str) -> dict:
        self.log = (self.work / "fixture.log").open("w")
        ready = self.work / "fixture-ready.json"
        key = self.work / "fixture-key"
        self.events = self.work / "fault-events.json"
        self.fault_used = self.work / "fault-used"
        self.process = subprocess.Popen(
            [UV, "run", "python", "Tests/OfflineFaultTooling/response_loss_fixture.py",
             self.kind, operation, "--path", path, "--root", str(self.work / "remote"),
             "--port", "0", "--ready", str(ready), "--key", str(key),
             "--stats", str(self.work / "fixture-stats.json"), "--events", str(self.events),
             "--fault-used", str(self.fault_used)],
            cwd=ROOT, stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 25
        while not ready.exists():
            require(self.process.poll() is None, "response-loss fixture exited before ready")
            require(time.monotonic() < deadline, "response-loss fixture readiness timed out")
            time.sleep(0.05)
        state = json.loads(ready.read_text())
        require(state["kind"] == self.kind and state["pid"] > 0,
                "invalid response-loss fixture readiness")
        self.port = state["port"]
        rclone = ROOT / "Vendor" / "rclone" / ("arm64" if __import__("platform").machine() == "arm64" else "amd64") / "rclone"
        password = subprocess.run([str(rclone), "obscure", "local-fixture-only"],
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
        return {"kind": self.kind, "name": "isolated-response-loss-" + self.kind,
                "root": "", "options": options}


def run_case(scenario: str, kind: str, binary: Path, fingerprint: str,
             session: Path, timeout: float, cache_bytes: int,
             boundary: str | None = None, response_loss: str | None = None,
             delete_failpoint: str | None = None) -> dict:
    case = session / f"{scenario}-{kind}-{uuid.uuid4().hex[:8]}"
    case.mkdir(mode=0o700)
    remote = case / "remote"
    remote.mkdir(mode=0o700)
    mount = case / "mount"
    mount.mkdir(mode=0o700)
    name = "namespace-proof.bin"
    initial = b"original namespace bytes\n"
    (remote / name).write_bytes(initial)
    delete_payload = b"mutation must survive its lost response\n"
    fault_path = ("rename-loss-proof.bin" if response_loss == "rename" else
                  "delete-loss-proof.bin" if response_loss == "delete" else name)
    if response_loss == "delete":
        # Seed before the protocol server and service start so directory
        # enumeration observes a stable fixture object from its first view.
        (remote / fault_path).write_bytes(delete_payload)
    if scenario == "space":
        (remote / "budget-trigger.bin").write_bytes(bytes(range(256)) * 1024)
    fixture = (ResponseLossFixture(kind, case) if response_loss
               else _faults.Fixture(kind, case))
    fixture_ready = False
    services: list[_faults.Service] = []
    is_mounted = False
    result = {"scenario": scenario, "kind": kind, "passed": False,
              "work": str(case), "evidence": {}, "cleanup": {}}
    evidence = result["evidence"]
    nfs_port, control_port = ports()
    try:
        if response_loss:
            fixture_path = ((name if kind == "webdav" else fault_path)
                            if response_loss == "rename" else fault_path)
            remote_config = fixture.start(response_loss, fixture_path)
        else:
            remote_config = fixture.start()
        fixture_ready = True
        config = {"version": 2, "volumeID": str(uuid.uuid4()),
                  "identity": digest(f"{case}:{uuid.uuid4()}".encode()),
                  "storePath": str(case / "store"), "mountPath": str(mount),
                  "token": secrets.token_hex(32), "readOnly": False,
                  "cacheBytes": cache_bytes, "minFreeBytes": 1,
                  "directoryTTLSeconds": 3600, "transfers": 1, "remote": remote_config}
        if scenario == "space":
            # Force the real reserveSpace admission path on the next uncached
            # remote read, while local NFS writes remain acknowledged and durable.
            config["minFreeBytes"] = shutil.disk_usage(case).free + 1
        service = _faults.Service(binary, config, (nfs_port, control_port), case, "main", boundary)
        services.append(service)
        status = service.wait_status(lambda value: value["initialized"] and value["online"], timeout)
        evidence["initial_status"] = status
        mount_result = mount_test_export(nfs_port, mount)
        evidence["darwin_nfs_mount"] = mount_result
        is_mounted = mount.is_mount()
        require(mount_result["exit_code"] == 0 and is_mounted,
                "actual Darwin NFS mount failed; see evidence.darwin_nfs_mount")
        if scenario == "namespace":
            require(mounted_read(mount, name) == initial, "fixture namespace did not appear through NFS")

        if scenario == "namespace" and response_loss == "conflict-upload":
            # Queue an offline local edit, then create a competing remote
            # version. The sync conflict preserves the edit under its stable
            # conflict path and uploads that copy; the fixture drops the
            # response to the final remote commit only.
            service.action("pause")
            remote_version = b"remote version must remain at original path\n"
            local_version = b"local conflict copy must survive lost commit response\n"
            (mount / name).write_bytes(local_version)
            service.action("flush")
            queue_deadline = time.monotonic() + timeout
            queued_db = None
            original_uploads = []
            while time.monotonic() < queue_deadline:
                try:
                    queued_db = _faults.database_evidence(case / "store", name)
                    original_uploads = [item for item in queued_db["operations"]
                                        if item["kind"] == "upload" and item["path"] == name
                                        and item["state"] in ("queued", "retry")]
                    if len(original_uploads) == 1:
                        break
                except (StopIteration, sqlite3.Error):
                    pass
                require(service.process.poll() is None,
                        "service exited before the conflicting upload was durably queued")
                time.sleep(0.05)
            evidence["queued_local_edit"] = queued_db
            require(len(original_uploads) == 1,
                    "expected one queued upload before introducing the remote conflict")
            original_operation_id = original_uploads[0]["id"]
            conflict_path = conflict_copy_name(name, original_operation_id)
            evidence["original_operation_id"] = original_operation_id
            evidence["expected_conflict_path"] = conflict_path
            evidence["local_conflict_sha256"] = digest(local_version)
            require(queued_db["local_sha256"] == digest(local_version),
                    "queued local edit differs from the expected conflict bytes")
            (remote / name).write_bytes(remote_version)
            service.action("resume")

            events_path = fixture.events
            deadline = time.monotonic() + timeout
            while not events_path.exists() and time.monotonic() < deadline:
                require(fixture.process.poll() is None,
                        "response-loss fixture exited before conflict-copy commit")
                time.sleep(0.05)
            events = json.loads(events_path.read_text()) if events_path.exists() else []
            evidence["fixture_fault_events"] = events
            require(len(events) == 1 and events[0].get("protocol") == kind
                    and events[0].get("operation") == "conflict-upload"
                    and events[0].get("path") == conflict_path
                    and events[0].get("mutation_completed_before_drop") is True
                    and isinstance(events[0].get("time_ns"), int),
                    "fixture did not drop exactly one committed conflict-copy response")

            failed_status = service.wait_status(
                lambda value: value["conflicts"] == 1 and value["uploading"] == 0
                and any(item["kind"] == "upload" and item["path"] == conflict_path
                        and item["state"] == "verify" for item in value["transfers"]), timeout)
            evidence["status_after_lost_conflict_copy_response"] = failed_status
            expected_remote = {
                name: {"bytes": len(remote_version), "sha256": digest(remote_version)},
                conflict_path: {"bytes": len(local_version), "sha256": digest(local_version)},
            }
            remote_after_drop = _faults.remote_evidence(remote)
            evidence["remote_after_lost_conflict_copy_response"] = remote_after_drop
            require(remote_after_drop == expected_remote,
                    "server did not commit exactly the remote version and one conflict copy")
            db_after_drop = _faults.database_evidence(case / "store", Path(conflict_path).name)
            evidence["database_after_lost_conflict_copy_response"] = db_after_drop
            require(db_after_drop["integrity_check"] == "ok"
                    and db_after_drop["local_sha256"] == digest(local_version),
                    "conflict-copy bytes or SQLite integrity changed after the lost response")
            conflict_uploads = [item for item in db_after_drop["operations"]
                                if item["kind"] == "upload" and item["path"] == conflict_path]
            require(len(conflict_uploads) == 1 and conflict_uploads[0]["state"] == "verify",
                    "lost conflict-copy response did not retain exactly one verifying upload")
            conflict_operation_id = conflict_uploads[0]["id"]
            evidence["conflict_upload_operation_id"] = conflict_operation_id

            service.stop()
            require(service.process.returncode == 0,
                    "service did not shut down normally before conflict-copy recovery restart")
            service = _faults.Service(binary, config, (nfs_port, control_port), case,
                                      "conflict-upload-recovery")
            services.append(service)
            recovered_status = service.wait_status(
                lambda value: value["initialized"] and value["online"]
                and value["queued"] == 0 and value["uploading"] == 0
                and value["conflicts"] == 1, timeout)
            evidence["recovered_status"] = recovered_status
            remote_after_restart = _faults.remote_evidence(remote)
            evidence["remote_after_restart"] = remote_after_restart
            require(remote_after_restart == expected_remote,
                    "restart changed the remote original or duplicated the conflict copy")
            final_db = _faults.database_evidence(case / "store", Path(conflict_path).name)
            evidence["database_after_restart"] = final_db
            require(final_db["integrity_check"] == "ok"
                    and final_db["local_sha256"] == digest(local_version),
                    "restart lost durable conflict-copy bytes or SQLite integrity")
            original_operations = [item for item in final_db["operations"]
                                   if item["id"] == original_operation_id]
            require(len(original_operations) == 1
                    and original_operations[0]["kind"] == "upload"
                    and original_operations[0]["path"] == name
                    and original_operations[0]["state"] == "conflict",
                    "original conflicting upload ID/state changed after recovery")
            final_uploads = [item for item in final_db["operations"]
                             if item["kind"] == "upload" and item["path"] == conflict_path]
            require(len(final_uploads) == 1 and final_uploads[0]["id"] == conflict_operation_id
                    and final_uploads[0]["state"] == "done",
                    "conflict-copy upload operation ID changed or was duplicated after restart")
            # The live Darwin mount survives this server restart. Its vnode
            # attribute/data and directory caches can briefly retain the
            # pre-conflict version; require exact eventual NFS visibility too,
            # without unmounting, bypassing the client, or weakening the oracle.
            visibility_started = time.monotonic()
            visibility_deadline = visibility_started + timeout
            observations = []
            local_conflict_names = []
            visible = False
            while time.monotonic() < visibility_deadline:
                require(service.process.poll() is None,
                        "service exited while waiting for NFS conflict visibility")
                observation = {"elapsed_seconds": time.monotonic() - visibility_started}
                try:
                    original_bytes = mounted_read(mount, name)
                    conflict_bytes = mounted_read(mount, conflict_path)
                    local_conflict_names = sorted(item.name for item in mount.iterdir()
                                                  if "Harborleaf 冲突" in item.name)
                    observation.update(original_bytes=len(original_bytes),
                        original_sha256=digest(original_bytes),
                        conflict_bytes=len(conflict_bytes),
                        conflict_sha256=digest(conflict_bytes),
                        conflict_names=local_conflict_names)
                    visible = (original_bytes == remote_version and conflict_bytes == local_version
                               and local_conflict_names == [Path(conflict_path).name])
                except OSError as error:
                    observation["errno"] = error.errno
                observations.append(observation)
                if visible:
                    break
                time.sleep(0.25)
            evidence["nfs_visibility_after_restart"] = observations
            require(visible, "NFS did not retain the remote original and exact local conflict bytes")
            evidence["local_conflict_copy_count"] = len(local_conflict_names)
            require(local_conflict_names == [Path(conflict_path).name],
                    "local namespace contains missing or duplicate conflict copies")
            result["passed"] = True
            return result

        if scenario == "namespace" and response_loss:
            starting_path = fault_path if response_loss == "delete" else name
            destination = fault_path if response_loss == "rename" else "unused-destination.bin"
            if response_loss == "delete":
                deletion_read = mounted_read(mount, starting_path)
                evidence["delete_target_read_before_unlink"] = {
                    "bytes": len(deletion_read), "sha256": digest(deletion_read)}
                require(deletion_read == delete_payload,
                        "fixture delete target did not yield its expected bytes before unlink")
                (mount / starting_path).unlink()
            else:
                rename_error = None
                try:
                    (mount / starting_path).rename(mount / destination)
                except OSError as error:
                    rename_error = f"{type(error).__name__}: {error}"
                evidence["client_rename_response_error"] = rename_error
            fault_events = fixture.events
            deadline = time.monotonic() + timeout
            while not fault_events.exists() and time.monotonic() < deadline:
                require(fixture.process.poll() is None, "response-loss fixture exited during operation")
                time.sleep(0.05)
            events = json.loads(fault_events.read_text()) if fault_events.exists() else []
            evidence["fixture_fault_events"] = events
            fixture_path = ((name if kind == "webdav" else destination)
                            if response_loss == "rename" else fault_path)
            require(len(events) == 1 and events[0].get("protocol") == kind
                    and events[0].get("operation") == response_loss
                    and events[0].get("path") == fixture_path
                    and events[0].get("mutation_completed_before_drop") is True
                    and isinstance(events[0].get("time_ns"), int),
                    "fixture did not record exactly one matching post-mutation response loss")
            expected_remote = response_loss_expected_remote(response_loss, name,
                                                            destination, initial)
            service.wait_status(lambda value: value["queued"] == 0 and value["uploading"] == 0
                                and value["conflicts"] == 0, timeout)
            evidence["remote_after_lost_response_recovery"] = _faults.remote_evidence(remote)
            require(evidence["remote_after_lost_response_recovery"] == expected_remote,
                    "remote namespace did not converge exactly once after lost response")
            # A successful rename removes the old live node name; inspect the
            # destination node. For delete, the unrelated original node remains.
            evidence_name = response_loss_database_name(response_loss, name, destination)
            db = _faults.database_evidence(case / "store", evidence_name)
            evidence["database_after_lost_response_recovery"] = db
            require(db["integrity_check"] == "ok", "SQLite integrity failed after response loss")
            if fixture.fault_used.exists():
                require(len(events) == 1, "one-shot fault was triggered more than once")
            result["passed"] = True
            return result

        if scenario == "namespace":
            # Exercise an actual NFS rename and prove the remote namespace and
            # exact bytes settle without an extra conflict copy.
            renamed = "renamed-proof.bin"
            rename_error = None
            try:
                (mount / name).rename(mount / renamed)
            except OSError as error:
                rename_error = f"{type(error).__name__}: {error}"
            evidence["rename_request_error"] = rename_error
            evidence["rename_observed_through_nfs"] = sorted(p.name for p in mount.iterdir())
            if boundary:
                exit_code = service.process.wait(timeout=timeout)
                evidence["rename_crash_exit_code"] = exit_code
                evidence["rename_crash_boundary_log"] = [line for line in service.log_path.read_text().splitlines()
                                                          if "TEST crash boundary:" in line]
                require(exit_code == 91, "rename failpoint did not exit with code 91")
                require(len(evidence["rename_crash_boundary_log"]) == 1 and
                        evidence["rename_crash_boundary_log"][0].endswith(
                            "TEST crash boundary: " + boundary),
                        "rename crash log does not match requested boundary")
                service.stop()
                unmount_after_crash = subprocess.run(["/sbin/umount", str(mount)],
                                                     capture_output=True, text=True, timeout=20)
                require(unmount_after_crash.returncode == 0 and not mount.is_mount(),
                        "normal NFS unmount after rename crash failed")
                service = _faults.Service(binary, config, (nfs_port, control_port), case, "rename-recovery")
                services.append(service)
                recovered_mount = mount_test_export(nfs_port, mount)
                evidence["nfs_remount_after_rename_crash"] = recovered_mount
                is_mounted = mount.is_mount()
                require(recovered_mount["exit_code"] == 0 and is_mounted,
                        "normal NFS remount after rename recovery failed")
            service.wait_status(lambda value: value["queued"] == 0 and value["uploading"] == 0
                                and value["conflicts"] == 0 and value["errors"] == 0, timeout)
            evidence["remote_after_rename"] = _faults.remote_evidence(remote)
            require(evidence["remote_after_rename"] == {renamed: {"bytes": len(initial),
                    "sha256": digest(initial)}}, "remote rename did not settle exactly once")

            # A permanent-delete receipt is stable across a lost client reply.
            operation_id = str(uuid.uuid4())
            if delete_failpoint:
                # Restart on the same durable store and arm the failpoint only
                # after the preceding rename is fully settled, so the crash is
                # unambiguously in the permanent-delete remote mutation.
                service.stop()
                require(service.process.returncode == 0,
                        "service did not shut down cleanly before delete crash test")
                service = _faults.Service(binary, config, (nfs_port, control_port), case,
                                          "delete-crashing", delete_failpoint)
                services.append(service)
                evidence["delete_crash_service_status"] = service.wait_status(
                    lambda value: value["initialized"] and value["online"], timeout)
                first = service.http("/v1/action", {"action": "delete", "path": renamed,
                                                    "operationID": operation_id})
                evidence["delete_first_response"] = first
                require(first.get("ok") is True and first["item"]["operationID"] == operation_id,
                        "permanent delete did not return its stable operation receipt")
                exit_code = service.process.wait(timeout=timeout)
                evidence["delete_crash_exit_code"] = exit_code
                evidence["delete_crash_boundary_log"] = [line for line in service.log_path.read_text().splitlines()
                                                          if "TEST crash boundary:" in line]
                require(exit_code == 91, "delete remote-mutation failpoint did not exit with code 91")
                require(len(evidence["delete_crash_boundary_log"]) == 1 and
                        evidence["delete_crash_boundary_log"][0].endswith(
                            "TEST crash boundary: " + delete_failpoint),
                        "delete crash log does not match requested boundary")
                evidence["delete_receipt_after_crash"] = permanent_delete_evidence(
                    case / "store", operation_id)
                receipt = first["item"]
                durable_receipt = evidence["delete_receipt_after_crash"]["receipt"]
                require(durable_receipt == {"operation_id": operation_id, "path": renamed,
                        "is_directory": False, "accepted_at": receipt["acceptedAt"]},
                        "committed permanent-delete receipt differs after remote-mutation crash")
                require(evidence["delete_receipt_after_crash"]["integrity_check"] == "ok",
                        "SQLite integrity failed after permanent-delete crash")
                require(renamed not in _faults.remote_evidence(remote),
                        "after-remote-mutation crash occurred before remote deletion")
                crashed_unmount = subprocess.run(["/sbin/umount", str(mount)],
                                                 capture_output=True, text=True, timeout=20)
                require(crashed_unmount.returncode == 0 and not mount.is_mount(),
                        "normal NFS unmount after permanent-delete crash failed")
                service = _faults.Service(binary, config, (nfs_port, control_port), case,
                                          "delete-recovery")
                services.append(service)
                recovery_mount = mount_test_export(nfs_port, mount)
                evidence["nfs_remount_after_delete_crash"] = recovery_mount
                is_mounted = mount.is_mount()
                require(recovery_mount["exit_code"] == 0 and is_mounted,
                        "normal NFS remount after permanent-delete recovery failed")
                service.wait_status(lambda value: value["initialized"] and value["online"]
                                    and value["queued"] == 0 and value["uploading"] == 0, timeout)
                evidence["remote_after_delete_recovery"] = _faults.remote_evidence(remote)
                require(renamed not in evidence["remote_after_delete_recovery"],
                        "remote deletion did not remain committed after restart")
            else:
                first = service.http("/v1/action", {"action": "delete", "path": renamed,
                                                     "operationID": operation_id})
            evidence["delete_first_response"] = first
            require(first.get("ok") is True and first["item"]["operationID"] == operation_id,
                    "permanent delete did not return its stable operation receipt")
            deleted_status = service.wait_status(lambda value: value["queued"] == 0
                                                  and value["uploading"] == 0, timeout)
            evidence["delete_before_recreate_status"] = deleted_status
            unmount = subprocess.run(["/sbin/umount", str(mount)], capture_output=True,
                                     text=True, timeout=20)
            require(unmount.returncode == 0 and not mount.is_mount(),
                    "normal NFS unmount before same-path recreation failed")
            remounted = mount_test_export(nfs_port, mount)
            evidence["nfs_remount_before_recreate"] = remounted
            is_mounted = mount.is_mount()
            require(remounted["exit_code"] == 0 and is_mounted,
                    "normal NFS remount before same-path recreation failed")
            (mount / renamed).write_bytes(b"new same-path object survives retry\n")
            replacement = (mount / renamed).read_bytes()
            retry = service.http("/v1/action", {"action": "delete", "path": renamed,
                                                 "operationID": operation_id})
            evidence["delete_retry_response"] = retry
            require(retry == first, "same operation ID did not return the original delete receipt")
            require((mount / renamed).read_bytes() == replacement,
                    "retry of old delete operation removed the recreated same-path object")
            status = service.wait_status(lambda value: value["queued"] == 0 and value["uploading"] == 0
                                         and value["conflicts"] == 0 and value["errors"] == 0, timeout)
            evidence["delete_settled_status"] = status
            require(_faults.remote_evidence(remote).get(renamed) ==
                    {"bytes": len(replacement), "sha256": digest(replacement)},
                    "old delete retry removed or modified the recreated remote object")

            # Make an independent remote edit while the local write is queued.
            service.action("pause")
            local_change = b"acknowledged local edit retained through remote conflict\n"
            (mount / renamed).write_bytes(local_change)
            service.action("flush")
            evidence["queued_local_before_remote_change"] = _faults.database_evidence(case / "store", renamed)
            (remote / renamed).write_bytes(b"independent remote edit\n")
            service.action("resume")
            conflict = service.wait_status(lambda value: value["conflicts"] > 0 or value["errors"] > 0,
                                           timeout)
            evidence["remote_change_conflict_status"] = conflict
            require(conflict["conflicts"] > 0, "independent remote change did not become a conflict")
            local_names = sorted(item.name for item in mount.iterdir())
            evidence["conflict_local_names"] = local_names
            require(len([item for item in local_names if "conflict" in item.lower()]) <= 1,
                    "more than one local conflict copy appeared")
            require(any((mount / item).is_file() and (mount / item).read_bytes() == local_change
                        for item in local_names), "acknowledged local bytes were lost after conflict")
            evidence["conflict_database_before_restart"] = _faults.database_evidence(case / "store", renamed)
            conflict_nodes = [node for node in evidence["conflict_database_before_restart"]["nodes"]
                              if node["conflict"] and not node["deleted"]]
            require(len(conflict_nodes) <= 1, "SQLite contains repeated conflict nodes")
            # Restart the same store and ensure retries do not multiply copies.
            service.stop()
            require(service.process.returncode == 0, "service did not shut down cleanly before restart")
            restarted = _faults.Service(binary, config, (nfs_port, control_port), case, "restart")
            services.append(restarted)
            after = restarted.wait_status(lambda value: value["initialized"], timeout)
            time.sleep(0.5)
            evidence["conflict_after_restart"] = restarted.wait_status()
            require(evidence["conflict_after_restart"]["conflicts"] == after["conflicts"],
                    "conflict state changed unexpectedly during restart")
            final_names = sorted(item.name for item in mount.iterdir())
            evidence["conflict_names_after_restart"] = final_names
            require(len(final_names) == len(set(final_names)) and
                    len([item for item in final_names if "conflict" in item.lower()]) <= 1,
                    "restart created repeated conflict copies")
            evidence["conflict_database_after_restart"] = _faults.database_evidence(case / "store", renamed)
            final_conflicts = [node for node in evidence["conflict_database_after_restart"]["nodes"]
                               if node["conflict"] and not node["deleted"]]
            require(len(final_conflicts) <= 1, "restart created repeated SQLite conflict nodes")
        else:
            require(cache_bytes > 0, "disk budget must be positive")
            target = mount / "budget-proof.bin"
            acknowledged = bytes((index * 31 + 7) % 256 for index in range(256 * 1024))
            with target.open("wb") as stream:
                require(stream.write(acknowledged) == len(acknowledged),
                        "local write returned a short count")
                stream.flush()
                __import__("os").fsync(stream.fileno())
            acknowledged_size = len(acknowledged)
            evidence["acknowledged_bytes"] = acknowledged_size
            evidence["acknowledged_sha256"] = digest(acknowledged)
            require(target.read_bytes() == acknowledged,
                    "NFS write acknowledgement readback differs")
            budget_read_error = None
            try:
                (mount / "budget-trigger.bin").read_bytes()
            except OSError as error:
                budget_read_error = f"{type(error).__name__}: {error}"
            evidence["uncached_remote_read_error"] = budget_read_error
            require(budget_read_error is not None,
                    "reserved-space policy did not block the uncached remote download")
            budget_status = service.wait_status(lambda value: value["outOfSpace"], timeout)
            evidence["budget_reached_status"] = budget_status
            service.action("pause")
            service.stop()
            require(service.process.returncode == 0, "service did not shut down cleanly with pending local bytes")
            restarted = _faults.Service(binary, config, (nfs_port, control_port), case, "offline-restart")
            services.append(restarted)
            offline = restarted.wait_status(lambda value: value["initialized"], timeout)
            require(not offline["online"], "budget recovery restart unexpectedly connected")
            reread = mounted_read(mount, "budget-proof.bin")
            durable_readback = reread
            evidence["bytes_after_offline_restart"] = len(durable_readback)
            evidence["sha256_after_offline_restart"] = digest(durable_readback)
            require(durable_readback == acknowledged,
                    "local bytes acknowledged before budget pause were discarded after restart")
            db = _faults.database_evidence(case / "store", "budget-proof.bin")
            evidence["database_after_offline_restart"] = db
            require(db["local_size"] == acknowledged_size and
                    db["local_sha256"] == digest(acknowledged),
                    "durable SQLite/content/journal view lost acknowledged local bytes")
        result["passed"] = True
    except Exception as error:
        result["error"] = f"{type(error).__name__}: {error}"
    finally:
        if is_mounted or mount.is_mount():
            try:
                unmount = subprocess.run(["/sbin/umount", str(mount)], capture_output=True,
                                         text=True, timeout=20)
                result["cleanup"]["unmount"] = {"exit_code": unmount.returncode,
                                                 "output": unmount.stdout + unmount.stderr}
                is_mounted = mount.is_mount()
            except Exception as error:
                result["cleanup"]["unmount_error"] = str(error)
                is_mounted = True
        result["cleanup"]["mount_remaining"] = is_mounted
        if not is_mounted:
            for item in reversed(services):
                item.stop()
        if fixture_ready:
            fixture.stop()
            result["cleanup"]["fixture_exit_code"] = fixture.process.poll()
        result["cleanup"]["service_exit_codes"] = [item.process.poll() for item in services]
        result["cleanup"]["shutdown"] = [item.shutdown_evidence for item in services]
        if is_mounted:
            result["passed"] = False
            result["cleanup"]["retained_owned_pids"] = [item.process.pid for item in services]
        (case / "result.json").write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", action="store_true", help="Run isolated fixtures and actual Darwin NFS")
    parser.add_argument("--scenarios", choices=SCENARIOS, nargs="+", default=["namespace"],
                        help="Run one or both isolated scenarios; all results are recorded by default")
    parser.add_argument("--failpoint", choices=REMOTE_MUTATION_BOUNDARIES,
                        help="Crash at an existing remote-mutation boundary during the real NFS rename")
    parser.add_argument("--response-loss", choices=RESPONSE_LOSS_OPERATIONS,
                        help="Drop exactly one protocol response after the named remote mutation")
    parser.add_argument("--delete-failpoint", choices=("after-remote-mutation",),
                        help="Crash after the permanent delete reaches the remote, then restart and replay its UUID")
    parser.add_argument("--fail-fast", action="store_true",
                        help="Stop after the first failed case (default: record every case)")
    parser.add_argument("--kind", choices=(*_faults.KINDS, "all"), default="all")
    parser.add_argument("--binary", type=Path, required=True,
                        help="Exact service binary to fingerprint and run")
    parser.add_argument("--timeout", type=float, default=45)
    parser.add_argument("--cache-bytes", type=int, default=1 << 20)
    parser.add_argument("--output", type=Path, default=WORK_ROOT / "latest.json")
    args = parser.parse_args()
    output = args.output.resolve()
    require(output.is_relative_to((ROOT / ".test-work").resolve()), "report output must stay under .test-work")
    binary = args.binary.resolve()
    require(binary.is_file() and binary.stat().st_mode & 0o111, "binary must exist and be executable")
    fingerprint = digest(binary.read_bytes())
    require(not (args.failpoint and "namespace" not in args.scenarios),
            "--failpoint applies only to the namespace scenario")
    require(not (args.response_loss and "namespace" not in args.scenarios),
            "--response-loss applies only to the namespace scenario")
    require(not (args.delete_failpoint and "namespace" not in args.scenarios),
            "--delete-failpoint applies only to the namespace scenario")
    require(not (args.delete_failpoint and args.failpoint),
            "--delete-failpoint cannot be combined with the rename --failpoint")
    require(not (args.response_loss and (args.failpoint or args.delete_failpoint)),
            "--response-loss runs separately from crash failpoints")
    report = {"state": "prepared", "passed": None,
              "timestamp": datetime.now(timezone.utc).isoformat(), "scenarios": args.scenarios,
              "service_path": str(binary), "service_sha256": fingerprint, "cases": [],
              "remote_mutation_failpoints": list(REMOTE_MUTATION_BOUNDARIES),
              "permanent_delete_failpoint": args.delete_failpoint,
              "response_loss_operations": list(RESPONSE_LOSS_OPERATIONS),
              "coverage_limits": [
                  "An optional remote-mutation failpoint is applied to the actual NFS rename and verified by exit code, log, restart, and settled state.",
                  "Optional response loss is injected once after a fixture commit for rename, delete, or conflict-copy upload.",
                  "No hardware power-loss or physical storage failure claim is made.",
              ]}
    if not args.run:
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(report, indent=2) + "\n")
        print(f"Prepared only; service_sha256={fingerprint}; no fixture or service started")
        return
    require(__import__("platform").system() == "Darwin", "actual namespace acceptance requires Darwin NFS")
    require(args.timeout > 0 and args.cache_bytes >= 1024, "timeout and cache budget are out of range")
    require(Path(UV).is_file(), f"uv is required at {UV}")
    session = WORK_ROOT / uuid.uuid4().hex
    session.mkdir(parents=True, mode=0o700)
    report["session"] = str(session)
    report["state"] = "running"
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(report, indent=2) + "\n")
    kinds = _faults.KINDS if args.kind == "all" else (args.kind,)
    for scenario in args.scenarios:
        for kind in kinds:
            require(digest(binary.read_bytes()) == fingerprint,
                    "service binary changed during acceptance; stop and rerun against one frozen binary")
            case = run_case(scenario, kind, binary, fingerprint, session,
                            args.timeout, args.cache_bytes,
                            args.failpoint if scenario == "namespace" else None,
                            args.response_loss if scenario == "namespace" else None,
                            args.delete_failpoint if scenario == "namespace" else None)
            case["service_sha256_after"] = digest(binary.read_bytes())
            if case["service_sha256_after"] != fingerprint:
                case["passed"] = False
                case["error"] = "service binary changed during this case; run used a nonconstant fingerprint"
            report["cases"].append(case)
            report["passed"] = all(item["passed"] for item in report["cases"])
            report["state"] = "running"
            output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
            print(f"{scenario}/{kind}: {'PASS' if case['passed'] else 'FAIL'} {case.get('error', case['work'])}", flush=True)
            if args.fail_fast and not case["passed"]:
                break
        if args.fail_fast and report["cases"] and not report["cases"][-1]["passed"]:
            break
    report["passed"] = all(case["passed"] for case in report["cases"])
    report["state"] = "passed" if report["passed"] else "failed"
    report["completed_at"] = datetime.now(timezone.utc).isoformat()
    output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    if not report["passed"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
