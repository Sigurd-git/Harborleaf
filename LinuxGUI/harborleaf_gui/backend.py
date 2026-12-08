"""Private profile and mount lifecycle for the existing Harborleaf service."""
from __future__ import annotations

import json
import os
import re
import shutil
import socket
import stat
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from urllib.parse import urlencode

LIMIT = 16 * 1024 * 1024
MERGE_CHUNK = 64 * 1024
MODEL_IDS = ("claude_model", "codex_model")


class ServiceError(Exception):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def model_id(value):
    if not isinstance(value, str):
        return ""
    value = value.strip()
    return value if re.fullmatch(r"(?!-)[^\s\x00-\x1f\x7f-\x9f]+", value) else ""


def utf8_body(text):
    for start in range(0, len(text), MERGE_CHUNK):
        yield text[start:start + MERGE_CHUNK].encode("utf-8")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def private_json(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ServiceError("private_file")
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ServiceError("invalid")
    return json.loads(data)


def save_json(path, content):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=".harborleaf-", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(content, file, ensure_ascii=False, indent=2)
            file.flush()
            os.fsync(file.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def filesystem_path(root, relative):
    if not isinstance(relative, str) or "\x00" in relative:
        raise ServiceError("invalid")
    path = PurePosixPath(relative)
    if path.is_absolute() or ".." in path.parts:
        raise ServiceError("invalid")
    return root.joinpath(*path.parts)


@dataclass(frozen=True)
class Connection:
    id: str
    name: str
    mount: Path
    auto_connect: bool = False


class ProfileStore:
    def __init__(self, root):
        self.root = Path(root)
        self.profiles = self.root / "profiles"
        self.profiles.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.index = self.root / "connections.json"
        self.settings = self.root / "settings.json"

    def load(self):
        if not self.index.exists():
            return []
        result = []
        for entry in private_json(self.index):
            identity = str(uuid.UUID(entry["id"]))
            mount = Path(entry["mount"])
            if not mount.is_absolute() or any(item.id == identity or item.mount == mount for item in result):
                raise ServiceError("invalid_profile")
            result.append(Connection(identity, entry["name"], mount, entry.get("auto_connect", False)))
        return result

    def save(self, connections):
        save_json(self.index, [
            {"id": item.id, "name": item.name, "mount": str(item.mount), "auto_connect": item.auto_connect}
            for item in connections
        ])

    def profile(self, connection):
        return self.profiles / f"{connection.id}.json"

    def preferences(self):
        stored = private_json(self.settings) if self.settings.exists() else {}
        result = {"language": "system", "provider": "claude", "ai_enabled": False} | stored
        if result["language"] not in ("system", "en", "zh-Hans"):
            result["language"] = "system"
        if result["provider"] not in ("claude", "codex"):
            result["provider"] = "claude"
        for key in MODEL_IDS:
            result[key] = model_id(result.get(key))
        return result


def free_ports():
    with socket.socket() as nfs, socket.socket() as control:
        for sock in (nfs, control):
            sock.bind(("127.0.0.1", 0))
        return nfs.getsockname()[1], control.getsockname()[1]


def mount_entry(path, mountinfo=Path("/proc/self/mountinfo")):
    """Only exact mountpoints, decoded without resolving a mounted directory."""
    def unescape(value):
        return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), value)

    result = None
    for line in mountinfo.read_text().splitlines():
        left, separator, right = line.partition(" - ")
        fields, source = left.split(), right.split()
        if separator and len(fields) >= 6 and len(source) >= 3 and unescape(fields[4]) == str(path):
            result = source[0], unescape(source[1]), set(source[2].split(","))
    return result


class Service:
    def __init__(self, binary, store, *, authorize=None, mountinfo=Path("/proc/self/mountinfo")):
        self.binary = str(binary)
        self.store = store
        self.mountinfo = mountinfo
        self.authorize = authorize if authorize is not None else self._pkexec
        self.processes = {}
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def create_profile(self, destination, options):
        kind, endpoint = options["type"], options["endpoint"].strip()
        if not endpoint or endpoint.startswith("-") or any(c in endpoint for c in "\x00\r\n"):
            raise ServiceError("invalid_endpoint")
        nfs, control = free_ports()
        args = [self.binary, "init", "--type", kind, "--nfs-port", str(nfs), "--control-port", str(control)]
        if options.get("read_only"):
            args.append("--read-only")
        if options.get("openssh"):
            args.append("--openssh")
        for key, flag in (("user", "--user"), ("port", "--port"), ("root", "--root"),
                          ("ssh_config", "--ssh-config"), ("key_file", "--key-file"), ("known_hosts", "--known-hosts")):
            if value := options.get(key, "").strip():
                args.extend((flag, value))
        password = options.get("password", "")
        if password:
            args.append("--password-stdin")
        args.extend(("--", str(destination), endpoint))
        result = subprocess.run(args, input=password.encode(), capture_output=True, timeout=15)
        if result.returncode:
            raise ServiceError("invalid_profile")

    def test_profile(self, profile):
        try:
            result = subprocess.run([self.binary, "test", str(profile)], capture_output=True, timeout=30)
            output = self._result(result.stdout, "connection_failed")
        except (OSError, subprocess.TimeoutExpired) as cause:
            raise ServiceError("connection_failed") from cause
        if result.returncode or not output.get("ok"):
            raise ServiceError(output.get("code", "connection_failed"))

    @staticmethod
    def _result(payload, fallback):
        try:
            if len(payload) <= LIMIT:
                result = json.loads(payload)
                if isinstance(result, dict):
                    return result
        except (UnicodeError, ValueError):
            pass
        return {"code": fallback}

    def credentials(self, connection):
        profile = private_json(self.store.profile(connection))
        if not re.fullmatch(r"[a-f0-9]{32}", profile.get("volumeID", "")) or not re.fullmatch(r"[a-f0-9]{64}", profile.get("token", "")):
            raise ServiceError("invalid_profile")
        for key in ("nfsPort", "controlPort"):
            if type(profile.get(key)) is not int or not 1 <= profile[key] <= 65535:
                raise ServiceError("invalid_profile")
        if profile["nfsPort"] == profile["controlPort"]:
            raise ServiceError("invalid_profile")
        return profile

    def _request(self, profile, endpoint, body=None, timeout=5, *, content_type="application/json"):
        data = json.dumps(body).encode() if body is not None and content_type == "application/json" else body
        request = urllib.request.Request(
            f"http://127.0.0.1:{profile['controlPort']}/v1/{endpoint}", data=data,
            headers={"Authorization": "Bearer " + profile["token"], "Content-Type": content_type},
        )
        try:
            with self.opener.open(request, timeout=timeout) as response:
                result = self._result(response.read(LIMIT + 1), "invalid_response")
        except urllib.error.HTTPError as error:
            with error:
                if error.code == 409:
                    raise ServiceError(self._result(error.read(4096), "action_failed").get("code", "action_failed")) from None
            raise ServiceError("control_unavailable") from None
        except (urllib.error.URLError, OSError, TimeoutError):
            raise ServiceError("control_unavailable") from None
        if result.get("code") == "invalid_response":
            raise ServiceError("invalid_response")
        return result

    def _status(self, profile, timeout=3, endpoint="status"):
        result = self._request(profile, endpoint, timeout=timeout)
        if result.get("version") != 2 or result.get("volumeID", "").replace("-", "").lower() != profile["volumeID"]:
            raise ServiceError("wrong_service")
        if result.get("transferPresentation"):
            # Keep aggregate attention indicators consistent with the macOS UI.
            presentation = result["transferPresentation"].copy()
            result["badges"] = (result.get("badges") or {}) | (presentation.pop("badgeOverrides", None) or {})
            result.update(presentation)
        return result

    def status(self, connection):
        return self._status(self.credentials(connection))

    def desktop_status(self, connection, folder=None, transfers=False):
        # An engine from before the update ignores these query parameters.
        query = {"desktop": 1, "transfers": int(transfers)}
        if folder is not None:
            query["folder"] = folder
        return self._status(self.credentials(connection), endpoint="status?" + urlencode(query))

    def archive(self, connection, action, **fields):
        profile = self.credentials(connection)
        request = {"remote": profile["remote"], "readOnly": profile.get("readOnly", False),
                   "root": str(self.store.root / "attachment-archive" / connection.id),
                   "query": {"action": action, **fields}}
        try:
            completed = subprocess.run([self.binary, "attachment-archive"], input=json.dumps(request).encode(),
                                       capture_output=True, timeout=6 * 3600 + 30)
        except (OSError, subprocess.TimeoutExpired):
            raise ServiceError("archive_failed") from None
        result = self._result(completed.stdout, "archive_failed")
        if completed.returncode or result.get("code") != "ok":
            raise ServiceError(result.get("code", "archive_failed"))
        return result

    def action(self, connection, action, **fields):
        profile = self.credentials(connection)
        self._status(profile, endpoint="status?desktop=1")
        timeout = 180 if action in {"import", "export", "evict", "mergeText", "reviewImages", "resolveImages"} else 30
        merge = fields["merge"] if action == "mergeText" else None
        if merge and (len(merge["text"]) >= MERGE_CHUNK or len(merge["text"].encode("utf-8")) >= MERGE_CHUNK):
            query = urlencode({"action": action, "operationID": fields["operationID"],
                               "serverSHA256": merge["serverSHA256"], "localSHA256": merge["localSHA256"]})
            result = self._request(profile, "action?" + query, utf8_body(merge["text"]), timeout=timeout,
                                   content_type="text/plain; charset=utf-8")
        else:
            result = self._request(profile, "action", {"action": action, **fields}, timeout=timeout)
        if not result.get("ok"):
            raise ServiceError("action_failed")
        return result

    def _mounted(self, connection, profile):
        entry = mount_entry(connection.mount, self.mountinfo)
        if entry is None:
            return False
        kind, source, options = entry
        if kind != "nfs" or source != "127.0.0.1:/" or f"port={profile['nfsPort']}" not in options:
            raise ServiceError("wrong_mount")
        return True

    def is_mounted(self, connection):
        return self._mounted(connection, self.credentials(connection))

    @staticmethod
    def _pkexec(arguments):
        executable = shutil.which("pkexec", path="/usr/bin:/bin")
        if not executable:
            raise ServiceError("polkit_missing")
        result = subprocess.run([executable, *arguments], capture_output=True, timeout=120)
        if result.returncode:
            raise ServiceError("mount_authorization")

    @staticmethod
    def _prepare_mount(path):
        if not path.is_absolute() or path != path.resolve() or path == Path.home() or path == Path("/"):
            raise ServiceError("invalid_mount")
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = path.stat()
        if not path.is_dir() or info.st_uid != os.getuid() or any(path.iterdir()):
            raise ServiceError("invalid_mount")

    def connect(self, connection):
        profile = self.credentials(connection)
        mounted = self._mounted(connection, profile)
        if not mounted:
            self._prepare_mount(connection.mount)
        process = None
        try:
            try:
                status = self._status(profile)
            except ServiceError as error:
                if error.code != "control_unavailable":
                    raise
                log_path = self.store.profiles / f"{connection.id}.log"
                descriptor = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
                with os.fdopen(descriptor, "wb") as log:
                    process = subprocess.Popen([self.binary, "serve", str(self.store.profile(connection))],
                                               stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
                self.processes[connection.id] = process
                status = self._wait_for_service(profile, process, log_path)
            if not status.get("initialized"):
                status = self._wait_for_service(profile, process)
            if not mounted:
                options = (f"vers=3,mountvers=3,proto=tcp,mountproto=tcp,port={profile['nfsPort']},"
                           f"mountport={profile['nfsPort']},nolock,nosuid,nodev,actimeo=1,lookupcache=none")
                if profile.get("readOnly"):
                    options += ",ro"
                self.authorize(["/usr/bin/mount", "-t", "nfs", "-o", options, "127.0.0.1:/", str(connection.mount)])
                if not self._mounted(connection, profile):
                    raise ServiceError("mount_failed")
            return status
        except Exception:
            # Preserve a mount or a service already running before this request.
            if process is not None and mount_entry(connection.mount, self.mountinfo) is None:
                self._stop_child(connection.id)
            raise

    def _wait_for_service(self, profile, process, log_path=None):
        deadline = time.monotonic() + 22
        while time.monotonic() < deadline:
            if process is not None and process.poll() is not None:
                diagnostic = "connection_failed"
                if log_path:
                    with log_path.open("rb") as log:
                        data = log.read(64 * 1024)
                    match = re.search(rb"connection startup failed: ([a-z_]+)", data)
                    if match:
                        diagnostic = match[1].decode("ascii")
                raise ServiceError(diagnostic)
            try:
                status = self._status(profile, timeout=1)
                if status.get("initialized"):
                    return status
            except ServiceError as error:
                if error.code != "control_unavailable":
                    raise
            time.sleep(.15)
        raise ServiceError("connection_timeout")

    def _stop_child(self, identity):
        process = self.processes.get(identity)
        if process is not None and process.poll() is None:
            process.terminate()
            # Keep the handle if shutdown takes longer. Pending data stays on disk.
            process.wait(timeout=15)
        self.processes.pop(identity, None)

    def disconnect(self, connection):
        profile = self.credentials(connection)
        mounted = self._mounted(connection, profile)
        try:
            self._status(profile)
        except ServiceError as error:
            if error.code != "control_unavailable":
                raise
            if mounted:
                self._unmount(connection)
            self._stop_child(connection.id)
            return
        self.action(connection, "flush")
        if mounted:
            self._unmount(connection)
        self.action(connection, "shutdown")
        if process := self.processes.get(connection.id):
            process.wait(timeout=15)
            self.processes.pop(connection.id, None)

    def _unmount(self, connection):
        self.authorize(["/usr/bin/umount", "--", str(connection.mount)])
        if mount_entry(connection.mount, self.mountinfo) is not None:
            raise ServiceError("mount_busy")

    def verify_directory(self, connection):
        # The engine opens the same store exclusively and verifies cached bytes.
        self.disconnect(connection)
        result = subprocess.run([self.binary, "verify", str(self.store.profile(connection))],
                                capture_output=True, timeout=1810)
        output = self._result(result.stdout, "verification_failed")
        if result.returncode or not output.get("ok"):
            raise ServiceError(output.get("code", "verification_failed"))
        return output

    def files(self, connection, relative):
        profile = self.credentials(connection)
        if not self._mounted(connection, profile):
            return []
        base = filesystem_path(connection.mount, relative)
        if base.resolve() != base:
            raise ServiceError("invalid")
        with os.scandir(base) as iterator:
            items = [(entry.name, entry.is_dir(follow_symlinks=False)) for entry in iterator]
        return sorted(items, key=lambda item: (not item[1], item[0].casefold()))
