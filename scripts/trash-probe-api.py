"""Isolated product-trash HTTP/WebDAV check; retains evidence and fixture files."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[1]
GO = os.environ.get("HARBORLEAF_GO", "go")
UV = os.environ.get("HARBORLEAF_UV", "uv")


def port() -> int:
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def wait(predicate, description: str, seconds: int = 20):
    deadline = time.monotonic() + seconds
    while True:
        if predicate():
            return
        if time.monotonic() > deadline:
            raise RuntimeError(f"Timed out: {description}")
        time.sleep(0.05)


def main() -> None:
    work = Path(tempfile.mkdtemp(prefix="harborleaf-trash-probe-api-", dir="/private/tmp"))
    os.chmod(work, 0o700)
    print(f"Evidence: {work}", flush=True)
    binary = work / "service"
    compiled = subprocess.run([GO, "build", "-o", str(binary), "./cmd/harborleaf-service"],
                              cwd=ROOT / "Engine", capture_output=True, text=True, timeout=60)
    (work / "build.log").write_text(compiled.stdout + compiled.stderr)
    compiled.check_returncode()
    remote = work / "remote"
    remote.mkdir()
    payloads = {"alpha/same.txt": b"alpha\x00bytes", "beta/same.txt": b"beta\x00bytes",
                "bundle/nested/child.bin": bytes(range(256))}
    for relative, data in payloads.items():
        destination = remote / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
    webport, nfsport, controlport = port(), port(), port()
    token = secrets.token_hex(32)
    config = {"version": 2, "volumeID": str(uuid.uuid4()), "identity": f"trash-api-fixture-{uuid.uuid4()}",
              "storePath": str(work / "store"), "mountPath": str(work / "unused-mount"), "token": token,
              "cacheBytes": 64 << 20, "minFreeBytes": 1, "directoryTTLSeconds": 3600,
              "transfers": 2, "remote": {"kind": "webdav", "name": "trash-api-fixture", "root": "",
              "options": {"url": f"http://127.0.0.1:{webport}/", "vendor": "other", "user": "", "pass": "",
                          "allow_unconditional_writes": "true"}}}
    # Config and private token remain in this script's memory, never evidence.
    events = []
    processes = []
    logs = []

    def api(endpoint: str, body: dict | None = None, *, authorized: bool = True, expected: int = 200):
        headers = {"Content-Type": "application/json"}
        if authorized:
            headers["Authorization"] = f"Bearer {token}"
        request = urllib.request.Request(f"http://127.0.0.1:{controlport}{endpoint}", headers=headers,
                                         data=json.dumps(body).encode() if body is not None else None)
        try:
            response = urllib.request.urlopen(request, timeout=15)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            value = json.load(response)
            if response.status != expected:
                raise AssertionError(f"{endpoint}: {response.status} {value}; expected {expected}")
        events.append({"endpoint": endpoint, "request": body, "status": expected, "response": value})
        return value

    def action(kind: str, **fields):
        return api("/v1/action", {"action": kind, **fields})

    def start_fixture():
        ready = work / f"ready-{len(processes)}.json"
        log = (work / f"fixture-{len(processes)}.log").open("w")
        logs.append(log)
        process = subprocess.Popen([UV, "run", "python", "scripts/protocol-fixture.py", "webdav",
                                    "--anonymous", "--root", str(remote), "--port", str(webport),
                                    "--ready", str(ready), "--key", str(work / "fixture-key")],
                                   cwd=ROOT, stdout=log, stderr=log)
        processes.append(process)
        wait(lambda: ready.exists() or process.poll() is not None, "fixture ready")
        assert ready.exists(), "fixture exited"
        return process

    def start_service():
        log = (work / f"service-{len(processes)}.log").open("w")
        logs.append(log)
        process = subprocess.Popen([str(binary), "-nfs-port", str(nfsport), "-control-port", str(controlport)],
                                   stdin=subprocess.PIPE, stdout=log, stderr=log, text=True)
        processes.append(process)
        process.stdin.write(json.dumps(config))
        process.stdin.close()

        def ready():
            if process.poll() is not None:
                raise RuntimeError("service exited before readiness")
            try:
                api("/v1/status")
                return True
            except (urllib.error.URLError, ConnectionError):
                return False
        wait(ready, "service ready")
        return process

    def stop(process):
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=15)

    def settled():
        status = api("/v1/status")
        return status["online"] and status["queued"] == 0 and status["uploading"] == 0

    try:
        fixture = start_fixture()
        service = start_service()
        assert api("/v1/trash", authorized=False, expected=401)["error"] == "unauthorized"
        assert api("/v1/trash") == {"items": []}
        action("pause")
        receipts = []
        for relative in ("alpha/same.txt", "beta/same.txt", "bundle"):
            operation_id = str(uuid.uuid4())
            first = action("trash", path=relative, operationID=operation_id)
            assert first["ok"] is True and first["item"]["id"] == operation_id
            assert action("trash", path=relative, operationID=operation_id) == first
            receipts.append(first["item"])
        assert len(api("/v1/trash")["items"]) == 3
        action("resume")
        wait(settled, "trash remote sync")
        for receipt in receipts:
            assert not (remote / receipt["originalPath"]).exists()
            for relative, payload in payloads.items():
                if relative == receipt["originalPath"] or relative.startswith(receipt["originalPath"] + "/"):
                    suffix = relative[len(receipt["originalPath"]):].lstrip("/")
                    trashed = remote / receipt["trashedPath"]
                    if suffix:
                        trashed /= suffix
                    assert trashed.read_bytes() == payload
        action("pause")
        stop(fixture)
        # A failed explicit refresh transitions Store to the offline baseline.
        api("/v1/action", {"action": "sync", "path": ""}, expected=409)
        stop(service)
        service = start_service()
        assert api("/v1/status")["online"] is False
        assert len(api("/v1/trash")["items"]) == 3
        for receipt in receipts:
            assert action("restore", operationID=receipt["id"])["ok"] is True
            assert action("restore", operationID=receipt["id"])["ok"] is True
        assert api("/v1/trash") == {"items": []}
        local = work / "collision.txt"
        local.write_bytes(b"local recoverable collision")
        action("import", source=str(local), path="")
        collision = action("trash", path="collision.txt", operationID=str(uuid.uuid4()))["item"]
        action("import", source=str(local), path="")
        rejected = api("/v1/action", {"action": "restore", "operationID": collision["id"]}, expected=409)
        assert rejected["code"] == "exists"
        assert len(api("/v1/trash")["items"]) == 1
        fixture = start_fixture()
        action("resume")
        action("retry")
        wait(settled, "restore remote sync")
        for relative, payload in payloads.items():
            assert (remote / relative).read_bytes() == payload
        result = {"ok": True, "serviceSHA256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                  "checks": ["authentication", "HTTP contract", "stable request UUID", "same basename isolation",
                             "file and directory remote moves", "offline service restart", "offline restore",
                             "idempotent restore", "restore EEXIST", "remote restored bytes"],
                  "restoredSHA256": {relative: hashlib.sha256((remote / relative).read_bytes()).hexdigest() for relative in payloads},
                  "receipts": receipts, "events": events}
        (work / "results.json").write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
        print(json.dumps({"ok": True, "checks": result["checks"], "evidence": str(work / "results.json")}), flush=True)
    except Exception as error:
        (work / "failure.json").write_text(json.dumps({"error": repr(error), "events": events}, indent=2, ensure_ascii=False) + "\n")
        raise
    finally:
        for process in reversed(processes):
            stop(process)
        for log in logs:
            log.close()


if __name__ == "__main__":
    main()
