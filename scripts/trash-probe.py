"""Isolated macOS NFS trash matrix. Leaves all fixture data and logs for review."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[1]
UV = os.environ.get("HARBORLEAF_UV", "uv")
GO = os.environ.get("HARBORLEAF_GO", "go")


def port() -> int:
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def run(args: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, **kwargs)


def snapshot(path: Path) -> dict[str, str]:
    if path.is_file():
        return {".": hashlib.sha256(path.read_bytes()).hexdigest()}
    return {str(child.relative_to(path)): hashlib.sha256(child.read_bytes()).hexdigest()
            for child in sorted(path.rglob("*")) if child.is_file()}


def stage_recovery(mount: Path) -> list[dict]:
    records = []
    for relative in ["alpha/same.txt", "beta/same.txt", "bundle"]:
        source = mount / relative
        envelope = mount / ".Trashes" / str(os.getuid()) / uuid.uuid4().hex
        target = envelope / "item"
        record = {"original": relative, "target": str(target.relative_to(mount)),
                  "inode": source.stat().st_ino, "sha256": snapshot(source)}
        envelope.mkdir(mode=0o700)
        # Prototype journal precedes rename. Production needs a single store transaction.
        with (envelope / "manifest.json").open("x") as manifest:
            json.dump(record, manifest)
            manifest.flush()
            os.fsync(manifest.fileno())
        assert not target.exists()
        os.rename(source, target)
        record["stagedBytesMatch"] = snapshot(target) == record["sha256"]
        record["stagedInodePreserved"] = target.stat().st_ino == record["inode"]
        record["originalAbsent"] = not source.exists()
        records.append(record)
    return records


def restore_recovery(mount: Path, records: list[dict], swift: Path) -> None:
    # Keep both versions in a collision. No file removal and no overwrite.
    first = records[0]
    occupied = mount / first["original"]
    with occupied.open("xb") as output:
        output.write(b"new-version-must-survive\n")
    collision_probe = run([str(swift), str(mount), "restore-collision", first["target"]])
    first["collisionProbe"] = json.loads(collision_probe.stdout)
    first["collisionRefused"] = "collisionError" in first["collisionProbe"]
    assert first["collisionRefused"] and occupied.read_bytes() == b"new-version-must-survive\n"
    assert snapshot(mount / first["target"]) == first["sha256"]
    collision = occupied.with_name("same-new-version-kept.txt")
    assert not collision.exists()
    os.rename(occupied, collision)
    for record in records:
        target = mount / record["target"]
        source = mount / record["original"]
        journal = json.loads((target.parent / "manifest.json").read_text())
        assert journal["original"] == record["original"]
        record["afterRestartBytesMatch"] = snapshot(target) == record["sha256"]
        record["afterRestartInodePreserved"] = target.stat().st_ino == record["inode"]
        assert not source.exists()
        os.rename(target, source)
        record["restoredBytesMatch"] = snapshot(source) == record["sha256"]
        record["restoredInodePreserved"] = source.stat().st_ino == record["inode"]
        record["trashItemAbsent"] = not target.exists()
    first["collisionVersionPreserved"] = collision.read_bytes() == b"new-version-must-survive\n"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--permissions-prototype", action="store_true", help="Modify only a temporary Engine copy to report .Trashes as sticky 1777")
    parser.add_argument("--single-case", action="store_true", help="Only the pre-existing trash case, for bounded follow-up probes")
    parser.add_argument("--apfs-control", action="store_true", help="Own new temporary disk image only; positive control for FileManager")
    parser.add_argument("--root-owned-prototype", action="store_true", help="Temporary copy only: .Trashes ownership reported as root")
    parser.add_argument("--reported-trash-mode", type=lambda value: int(value, 8), default=0o1777)
    parser.add_argument("--recovery", action="store_true", help="Manual rename prototype only: warm, stop fixture, stage, reopen SQLite, restore")
    parser.add_argument("--rclone", type=Path, help="Existing rclone executable used only to obscure the public fixture password")
    parser.add_argument("--production-mount-flags", action="store_true", help="Use exactly the current app NFS option set while the tiny fixture remains available")
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix="harborleaf-trash-probe-", dir="/private/tmp"))
    os.chmod(work, 0o700)
    print(f"Evidence: {work}", flush=True)
    binary = work / "service"
    engine = ROOT / "Engine"
    if args.permissions_prototype or args.root_owned_prototype:
        engine = work / "Engine"
        engine.mkdir()
        for relative in ["internal", "cmd"]:
            shutil.copytree(ROOT / "Engine" / relative, engine / relative)
        for relative in ["go.mod", "go.sum"]:
            shutil.copyfile(ROOT / "Engine" / relative, engine / relative)
        (engine / "third_party").symlink_to(ROOT / "Engine/third_party", target_is_directory=True)
        filesystem = engine / "internal/store/filesystem.go"
        code = filesystem.read_text()
        before = "if f.node.Dir {\n\t\treturn os.ModeDir | 0700\n\t}"
        assert before in code
        replacement = 'if f.node.Dir {\n\t\tif f.node.Name == ".Trashes" { return os.ModeDir | os.ModeSticky | ' + oct(args.reported_trash_mode).replace("0o", "0") + ' }\n\t\treturn os.ModeDir | 0700\n\t}'
        filesystem.write_text(code.replace(before, replacement, 1))
        if args.root_owned_prototype:
            code = filesystem.read_text()
            before = "v.Mtimespec = syscall.NsecToTimespec(f.node.Mtime)"
            assert before in code
            filesystem.write_text(code.replace(before, 'if f.node.Name == ".Trashes" { v.Uid = 0; v.Gid = 0 }\n\t' + before, 1))
    build = run([GO, "build", "-o", str(binary), "./cmd/harborleaf-service"], cwd=engine)
    (work / "build.log").write_text(build.stdout + build.stderr)
    build.check_returncode()
    caps = work / "caps"
    build = run(["xcrun", "clang", str(ROOT / "scripts/trash-probe-capabilities.c"), "-framework", "CoreServices", "-Wno-deprecated-declarations", "-o", str(caps)])
    build.check_returncode()
    swift = work / "probe"
    build = run(["xcrun", "swiftc", str(ROOT / "scripts/trash-probe.swift"), "-o", str(swift)])
    (work / "swift-build.log").write_text(build.stdout + build.stderr)
    build.check_returncode()
    fingerprints = {"service": hashlib.sha256(binary.read_bytes()).hexdigest(),
                    "swift": hashlib.sha256(swift.read_bytes()).hexdigest()}
    results = []
    if args.apfs_control:
        mount = work / "mount"
        mount.mkdir()
        image = work / "control.sparseimage"
        created = run(["hdiutil", "create", "-size", "128m", "-fs", "APFS", "-type", "SPARSE", "-volname", "HarborleafTrashProbe", str(image)])
        created.check_returncode()
        attached = run(["hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", str(mount), str(image)])
        attached.check_returncode()
        try:
            (mount / ".trash-probe-marker").write_text("isolated-trash-probe\n")
            probe = run([str(swift), str(mount), "trash"])
            result = {"work": str(work), "fingerprints": fingerprints, "apfsControl": True, "probe": json.loads(probe.stdout), "probeStderr": probe.stderr,
                      "capabilities": json.loads(run([str(caps), str(mount)]).stdout)}
            print(json.dumps(result, ensure_ascii=False), flush=True)
            (work / "results.json").write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
        finally:
            run(["hdiutil", "detach", str(mount)]).check_returncode()
        return
    cases = [(0o1777, "")] if args.single_case or args.recovery else [(None, ""), (0o700, ""), (0o1777, ""), (0o1777, ",noowners"), (0o1777, ",local")]
    for mode, extra in cases:
        case = work / f"case-{len(results)}"
        remote = case / "remote"
        mount = case / "mount"
        remote.mkdir(parents=True)
        mount.mkdir()
        (remote / ".trash-probe-marker").write_text("isolated-trash-probe\n")
        if args.recovery:
            for relative, payload in [("alpha/same.txt", b"alpha-original\n"), ("beta/same.txt", b"beta-original\n"),
                                      ("bundle/nested/child.bin", bytes(range(256)))]:
                child = remote / relative
                child.parent.mkdir(parents=True, exist_ok=True)
                child.write_bytes(payload)
        if mode is not None:
            (remote / ".Trashes" / str(os.getuid())).mkdir(parents=True)
            os.chmod(remote / ".Trashes", mode)
            os.chmod(remote / ".Trashes" / str(os.getuid()), 0o700)
        webport, nfsport, controlport = port(), port(), port()
        ready = case / "ready.json"
        token = secrets.token_hex(32)
        config = {"version": 2, "volumeID": str(uuid.uuid4()), "identity": f"isolated-trash-{uuid.uuid4()}",
                  "storePath": str(case / "store"), "mountPath": str(mount), "token": token,
                  "cacheBytes": 64 * 1024 * 1024, "minFreeBytes": 0, "directoryTTLSeconds": 60,
                  "transfers": 1, "remote": {"kind": "webdav", "name": "trash-probe", "root": "",
                  "options": {"url": f"http://127.0.0.1:{webport}/", "vendor": "other",
                              "user": "harborleaf-test", "pass": "", "allow_unconditional_writes": "true"}}}
        processes = []
        mounted = False
        result = {"work": str(case), "fingerprints": fingerprints, "permissionsPrototype": args.permissions_prototype,
                  "rootOwnedPrototype": args.root_owned_prototype, "reportedPrototypeMode": oct(args.reported_trash_mode),
                  "requestedTrashesMode": oct(mode) if mode is not None else None, "extraMountFlags": extra}
        try:
            with (case / "fixture.log").open("w") as fixturelog, (case / "service.log").open("w") as servicelog:
                fixture = subprocess.Popen([UV, "run", "python", "scripts/protocol-fixture.py", "webdav",
                                            "--root", str(remote), "--port", str(webport), "--ready", str(ready),
                                            "--key", str(case / "fixture-key")],
                                           cwd=ROOT, stdout=fixturelog, stderr=fixturelog)
                processes.append(fixture)
                deadline = time.monotonic() + 15
                while not ready.exists():
                    if fixture.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("fixture readiness failed")
                    time.sleep(0.05)
                # rclone obscure only the public fixture password; no user credentials.
                candidates = ([args.rclone] if args.rclone else [ROOT / "Engine/bin/rclone",
                              ROOT / ".build/Harborleaf-LockProbe.app/Contents/Resources/rclone",
                              Path("/Applications/Harborleaf.app/Contents/Resources/rclone")])
                rclone = next((candidate for candidate in candidates if candidate.is_file()), None)
                if rclone is None:
                    raise RuntimeError("Specify an existing rclone with --rclone")
                obscured = run([str(rclone), "obscure", "local-fixture-only"])
                obscured.check_returncode()
                config["remote"]["options"]["pass"] = obscured.stdout.strip()
                service = subprocess.Popen([str(binary), "-nfs-port", str(nfsport), "-control-port", str(controlport)],
                                           stdin=subprocess.PIPE, stdout=servicelog, stderr=servicelog, text=True)
                processes.append(service)
                service.stdin.write(json.dumps(config))
                service.stdin.close()
                deadline = time.monotonic() + 15
                while True:
                    try:
                        request = urllib.request.Request(f"http://127.0.0.1:{controlport}/v1/status", headers={"Authorization": f"Bearer {token}"})
                        with urllib.request.urlopen(request, timeout=1) as response:
                            json.load(response)
                        break
                    except Exception:
                        if service.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError("service readiness failed")
                        time.sleep(0.05)
                options = f"port={nfsport},mountport={nfsport},tcp,nolocks,noatime,vers=3"
                if not args.production_mount_flags:
                    options += ",soft,timeo=10,retrans=1"
                options += extra
                mount_result = run(["/sbin/mount", "-t", "nfs", "-o", options, "127.0.0.1:/", str(mount)])
                result["mount"] = {"code": mount_result.returncode, "stdout": mount_result.stdout, "stderr": mount_result.stderr, "options": options}
                if mount_result.returncode == 0:
                    mounted = True
                    probe = run([str(swift), str(mount), "trash"])
                    result["probe"] = json.loads(probe.stdout)
                    result["probeStderr"] = probe.stderr
                    capabilities = run([str(caps), str(mount)])
                    result["capabilities"] = json.loads(capabilities.stdout)
                    # Confirm remote fixture and durable queue state without mutating either.
                    time.sleep(3)
                    with urllib.request.urlopen(request, timeout=3) as response:
                        result["storeStatus"] = json.load(response)
                    result["remoteFiles"] = [str(path.relative_to(remote)) for path in sorted(remote.rglob("*"))]
                    if args.recovery:
                        # Populate only this tiny fixture's directory metadata and file chunks.
                        warmed = [str(child.relative_to(mount)) for child in sorted(mount.rglob("*"))]
                        for relative in warmed:
                            child = mount / relative
                            if child.is_file():
                                child.read_bytes()
                        pause = urllib.request.Request(f"http://127.0.0.1:{controlport}/v1/action", data=b'{"action":"pause"}',
                                                       headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
                        with urllib.request.urlopen(pause, timeout=3) as response:
                            response.read()
                        fixture.terminate()
                        fixture.wait(timeout=15)
                        records = stage_recovery(mount)
                        result["recovery"] = {"stagedOffline": True, "records": records}
                        (case / "recovery-stage.json").write_text(json.dumps(records, indent=2) + "\n")
                        run(["/sbin/umount", str(mount)]).check_returncode()
                        mounted = False
                        service.terminate()
                        service.wait(timeout=15)
                        with sqlite3.connect(f"file:{case / 'store/state.sqlite'}?mode=ro", uri=True) as database:
                            result["recovery"]["operationsAfterStop"] = database.execute("SELECT kind,path,dest,state FROM ops ORDER BY rowid").fetchall()
                            result["recovery"]["deletedNodeCount"] = database.execute("SELECT count(*) FROM nodes WHERE deleted=1").fetchone()[0]
                        service = subprocess.Popen([str(binary), "-nfs-port", str(nfsport), "-control-port", str(controlport)],
                                                   stdin=subprocess.PIPE, stdout=servicelog, stderr=servicelog, text=True)
                        processes.append(service)
                        service.stdin.write(json.dumps(config))
                        service.stdin.close()
                        deadline = time.monotonic() + 15
                        while True:
                            try:
                                with urllib.request.urlopen(request, timeout=1) as response:
                                    result["recovery"]["statusAfterReopen"] = json.load(response)
                                break
                            except Exception:
                                if service.poll() is not None or time.monotonic() > deadline:
                                    raise RuntimeError("offline reopen failed")
                                time.sleep(0.05)
                        run(["/sbin/mount", "-t", "nfs", "-o", options, "127.0.0.1:/", str(mount)]).check_returncode()
                        mounted = True
                        restore_recovery(mount, records, swift)
                print(json.dumps(result, ensure_ascii=False), flush=True)
        except Exception as error:
            result["error"] = str(error)
            print(json.dumps(result, ensure_ascii=False), flush=True)
        finally:
            if mounted:
                unmount = run(["/sbin/umount", str(mount)])
                result["unmount"] = {"code": unmount.returncode, "stderr": unmount.stderr}
                if unmount.returncode != 0:
                    raise RuntimeError(f"isolated mount still active; preserve services: {mount}")
            for process in reversed(processes):
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=15)
            results.append(result)
            (work / "results.json").write_text(json.dumps(results, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
