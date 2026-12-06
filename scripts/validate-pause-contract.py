"""Run isolated SFTP/NFS and Swift presentation checks without a kernel mount."""
from __future__ import annotations

import argparse
import csv
from contextlib import ExitStack
import importlib.util
import io
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from urllib import request
import uuid

import asyncssh

ROOT = Path(__file__).resolve().parent.parent
WORK = ROOT / ".test-work" / "pause-contract"
SUPPORT = "Tests/PauseContract"
CORE = ("Models.swift", "OpenSSH.swift", "Localization.swift", "EnglishStrings.swift",
        "OfflineStatus.swift", "ConnectionPresentation.swift")
SSH_FIELDS = ("hostname", "user", "port", "identityfile", "proxyjump", "controlpath",
              "proxycommand", "identityagent", "certificatefile")
SSH = "/usr/bin/ssh"
SSH_OPTIONS = ("BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
               "RemoteCommand=none", "ClearAllForwardings=yes",
               "ForkAfterAuthentication=no", "ConnectTimeout=10")
PAYLOAD = b"seed-v1\n"

spec = importlib.util.spec_from_file_location("offline_faults", ROOT / "scripts/validate-offline-faults.py")
faults = importlib.util.module_from_spec(spec)
spec.loader.exec_module(faults)
Service, available_ports, require = faults.Service, faults.available_ports, faults.require


def save_json(path: Path, value) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n")


def build_go(run: Path, engine: Path) -> None:
    go = os.environ.get("HARBORLEAF_GO", "go")
    env = dict(os.environ, CGO_ENABLED="1")
    subprocess.run([go, "build", "-mod=readonly", "-o", str(run / "harborleaf-service"),
                    "./cmd/harborleaf-service"], cwd=engine, env=env, check=True)
    subprocess.run([go, "build", "-mod=readonly", "-o", str(run / "nfs-probe"),
                    str(ROOT / SUPPORT / "nfs.go")], cwd=engine, env=env, check=True)


def build_swift(run: Path, presentation: Path | None = None) -> Path:
    swiftc = os.environ.get("HARBORLEAF_SWIFTC", "swiftc")
    source = ROOT / "Sources/HarborleafCore"
    binary = run / "presentation-check"
    inputs = [str(presentation if name == "ConnectionPresentation.swift" and presentation else source / name)
              for name in CORE]
    subprocess.run([swiftc, "-swift-version", "5", "-package-name", "Harborleaf", "-O",
                    "-module-cache-path", str(run / "swift-cache"),
                    *inputs, str(ROOT / "Sources/HarborleafFinder/FinderSnapshot.swift"),
                    *map(str, sorted((ROOT / SUPPORT).glob("*.swift"))), "-o", str(binary)], check=True)
    return binary


def stop_fixture(process: subprocess.Popen) -> None:
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def start_fixture(root: Path, authorized: Path, stack: ExitStack) -> tuple[int, str, subprocess.Popen]:
    root.mkdir()
    remote = root / "remote"
    remote.mkdir()
    (remote / "cached.txt").write_bytes(PAYLOAD)
    host_key = root / "host-key"
    ready = root / "ready.json"
    output = stack.enter_context((root / "fixture.log").open("w"))
    process = subprocess.Popen(
        [sys.executable, str(ROOT / "scripts/protocol-fixture.py"), "sftp",
         "--root", str(remote), "--port", "0", "--ready", str(ready),
         "--key", str(host_key), "--authorized-key", str(authorized)],
        cwd=root, stdout=output, stderr=subprocess.STDOUT)
    stack.callback(stop_fixture, process)
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        require(process.poll() is None, f"SFTP fixture exited, see {root / 'fixture.log'}")
        try:
            state = json.loads(ready.read_bytes())
        except (FileNotFoundError, ValueError):
            time.sleep(0.05)
            continue
        require(state["pid"] == process.pid and state["kind"] == "sftp", "fixture PID/kind differs")
        port = state["port"]
        require(1024 <= port <= 65535, "fixture port is not an unprivileged loopback port")
        key = asyncssh.read_private_key(str(host_key)).export_public_key("openssh").decode().strip()
        return port, f"[127.0.0.1]:{port} {key}\n", process
    raise RuntimeError(f"SFTP fixture did not start, see {root / 'fixture.log'}")


def write_alias(path: Path, port: int) -> None:
    staging = path.with_suffix(".new")
    staging.write_text(f"""Host pause-fixture
    HostName 127.0.0.1
    Port {port}
    User harborleaf-test
    IdentityFile "{path.parent / 'client-key'}"
    UserKnownHostsFile "{path.parent / 'known-hosts'}"
    GlobalKnownHostsFile /dev/null
    IdentityAgent none
    IdentitiesOnly yes
    ForwardAgent no
    ControlMaster no
    ControlPath none
    ProxyCommand none
""")
    staging.chmod(0o600)
    staging.replace(path)


def ssh_arguments(config: Path) -> list[str]:
    return [SSH, "-T", *[part for value in SSH_OPTIONS for part in ("-o", value)],
            "-F", str(config), "pause-fixture"]


def ssh_identity(arguments: list[str]) -> dict:
    output = subprocess.check_output([arguments[0], "-G", *arguments[1:]],
                                     stderr=subprocess.DEVNULL, text=True, timeout=10)
    identity = {}
    for line in output.splitlines():
        name, _, value = line.partition(" ")
        if name in SSH_FIELDS:
            identity[name] = identity[name] + "\n" + value if name in identity else value
    return identity


def capture_status(service: Service, path: Path, volume: str) -> dict:
    query = request.Request(f"http://127.0.0.1:{service.port}/v1/status",
                            headers={"Authorization": f"Bearer {service.token}"})
    with request.build_opener(request.ProxyHandler({})).open(query, timeout=5) as response:
        data = response.read(16_777_217)
    require(len(data) <= 16_777_216, "oversized status response")
    status = json.loads(data)
    require(status["pid"] == service.process.pid and status["volumeID"] == volume
            and status["version"] == 2, "unexpected service identity")
    path.write_bytes(data)
    return status


def scenario(run: Path, name: str, service_binary: Path) -> None:
    work = run / name
    work.mkdir()
    mount = work / "mount"
    mount.mkdir()  # Placeholder in config. NFS RPC needs no kernel mount.
    key = asyncssh.generate_private_key("ssh-ed25519")
    key.write_private_key(str(work / "client-key"))
    (work / "client-key").chmod(0o600)
    key.write_public_key(str(work / "client-key.pub"))
    config = work / "ssh.conf"
    blocked = name == "identity-blocked"

    with ExitStack() as stack:
        first, first_key, original = start_fixture(work / "original", work / "client-key.pub", stack)
        if blocked:
            second, second_key, _ = start_fixture(work / "replacement", work / "client-key.pub", stack)
        else:
            second, second_key = None, ""
        (work / "known-hosts").write_text(first_key + second_key)
        write_alias(config, first)
        arguments = ssh_arguments(config)
        baseline = ssh_identity(arguments)
        require(baseline["hostname"] == "127.0.0.1" and int(baseline["port"]) == first, "unexpected SSH target")
        serialized = io.StringIO()
        csv.writer(serialized, delimiter=" ", quoting=csv.QUOTE_ALL, lineterminator="").writerow(arguments)
        volume = str(uuid.uuid4())
        settings = {
            "version": 2, "volumeID": volume, "identity": faults.digest(json.dumps(baseline, sort_keys=True).encode()),
            "storePath": str(work / "app-data"), "mountPath": str(mount),
            "token": secrets.token_urlsafe(48), "readOnly": False, "directoryTTLSeconds": 1,
            "remote": {"kind": "sftp", "name": "pause-contract", "root": "",
                       "options": {"ssh": serialized.getvalue()}, "sshIdentity": baseline},
        }
        ports = available_ports()
        service = Service(service_binary, settings, ports, work, name)
        stack.callback(service.stop)
        service.wait_status(lambda s: s["initialized"] and s["online"])
        service.action("pin", path="cached.txt")
        service.wait_status(lambda s: s["pinTotal"] == 1 and s["pinReady"] == 1 and s["cached"].get("cached.txt"))
        if blocked:
            write_alias(config, second)
            changed = ssh_identity(arguments)
            require(int(changed["port"]) == second and baseline != changed, "SSH alias did not change target")
            save_json(work / "ssh-target.json", {"originalPort": first, "replacementPort": second})
            # Drop the old fixture so the running service re-resolves the
            # isolated alias on reconnect. The host stays connected.
            stop_fixture(original)
            try:
                service.action("sync", path="")
            except (faults.URLError, TimeoutError):
                # A refresh of the stopped fixture may fail before reconnect.
                pass
            service.wait_status(lambda s: s["identityBlocked"] and s["paused"])
        else:
            service.action("pause")
            service.wait_status(lambda s: s["paused"] and not s["identityBlocked"])

        capture_status(service, work / "status-before.json", volume)
        operation = subprocess.run([str(service_binary.with_name("nfs-probe")), str(ports[0])], check=True,
                                   capture_output=True, timeout=20)
        (work / "nfs.json").write_bytes(operation.stdout)
        (work / "nfs.log").write_bytes(operation.stderr)
        capture_status(service, work / "status.json", volume)
        original_files = faults.remote_evidence(work / "original/remote")
        replacement_files = faults.remote_evidence(work / "replacement/remote") if blocked else None
        save_json(work / "remote.json", {"original": original_files, "replacement": replacement_files})
        seed = {"cached.txt": {"bytes": len(PAYLOAD), "sha256": faults.digest(PAYLOAD)}}
        require(original_files == seed and (not blocked or replacement_files == seed),
                f"remote content changed during {name}, see {work / 'remote.json'}")


def run_live(run: Path, service_binary: Path) -> None:
    for name in ("user-paused", "identity-blocked"):
        scenario(run, name, service_binary)


def check_mutations(run: Path) -> None:
    def expect_failure(binary: Path, mode: str, case: Path, message: str) -> None:
        result = subprocess.run([str(binary), mode, str(case)], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=180)
        log = case / f"{mode}.log"
        log.write_text(result.stdout)
        require(result.returncode == 1 and message in result.stdout, f"unexpected mutation result, see {log}")
        print(f"Mutation was detected: {log}", flush=True)

    swift_case = run / "mutation-paused-first"
    swift_case.mkdir()
    with tempfile.TemporaryDirectory(prefix="swift-source-", dir=swift_case) as source_root:
        source = Path(source_root) / "ConnectionPresentation.swift"
        original = (ROOT / "Sources/HarborleafCore" / source.name).read_text()
        identity = "        if snapshot.identityBlocked { return .paused }\n"
        require(original.count(identity) == 1, "unexpected Swift mutation anchor")
        # Give the manual pause precedence exactly where the two pause flags
        # overlap. Leave the other card priorities alone.
        source.write_text(original.replace(identity,
            "        if snapshot.paused && snapshot.identityBlocked && snapshot.engineVersion >= 2 { return .syncPaused }\n" + identity))
        swift = build_swift(Path(source_root), source)
        for name in ("user-paused", "identity-blocked"):
            evidence = swift_case / name
            evidence.mkdir()
            for filename in ("status-before.json", "status.json", "nfs.json"):
                shutil.copyfile(run / name / filename, evidence / filename)
        expect_failure(swift, "e2e", swift_case, "save promise=true, NFS WRITE=false, CREATE=false")
        expect_failure(swift, "matrix", swift_case, "Status title and card disagree")

    engine_case = run / "mutation-engine-allows-write"
    engine_case.mkdir()
    with tempfile.TemporaryDirectory(prefix="engine-source-", dir=engine_case) as source_root:
        engine = Path(source_root) / "Engine"
        shutil.copytree(ROOT / "Engine", engine, symlinks=True, ignore=shutil.ignore_patterns("bin", ".git"))
        store = engine / "internal/store/store.go"
        original = store.read_text()
        before, separator, editable = original.partition("func (s *Store) editable() error {")
        guard = "\tif s.blocked.Load() {\n\t\treturn ErrIdentity\n\t}\n"
        require(separator and editable.startswith("\n\tif s.opts.ReadOnly") and guard in editable,
                "unexpected engine mutation anchor in editable()")
        store.write_text(before + separator + editable.replace(guard, "", 1))
        build_go(Path(source_root), engine)
        run_live(engine_case, Path(source_root) / "harborleaf-service")
        expect_failure(run / "presentation-check", "e2e", engine_case, "save promise=false, NFS WRITE=true, CREATE=true")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--matrix-only", action="store_true")
    mode.add_argument("--e2e-only", action="store_true")
    mode.add_argument("--mutations", action="store_true", help="also verify both checks fail on disposable source mutations")
    parser.add_argument("--strict", action="store_true", help="require zero presentation findings (also enforced by default)")
    args = parser.parse_args()
    if args.strict and (args.e2e_only or args.mutations):
        parser.error("--strict requires a matrix run without mutations")
    WORK.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix="run-", dir=WORK))
    print(f"Evidence: {run}", flush=True)
    swift = build_swift(run)
    if not args.matrix_only:
        build_go(run, ROOT / "Engine")
        run_live(run, run / "harborleaf-service")
        subprocess.run([str(swift), "e2e", str(run)], check=True)
    if not args.e2e_only:
        subprocess.run([str(swift), "matrix-strict" if args.strict else "matrix", str(run)], check=True)
    if args.mutations:
        check_mutations(run)


if __name__ == "__main__":
    main()
