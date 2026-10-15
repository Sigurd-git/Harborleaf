"""Run the shared local fixture with one path-scoped post-mutation response loss.

This is a test-only launcher. It imports the shared fixture implementation but
patches protocol hooks in this process; scripts/protocol-fixture.py is untouched.
"""
from __future__ import annotations

import argparse
import asyncio
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import time
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[2]
FIXTURE_PATH = ROOT / "scripts" / "protocol-fixture.py"
spec = importlib.util.spec_from_file_location("cloudmount_protocol_fixture", FIXTURE_PATH)
fixture = importlib.util.module_from_spec(spec)
assert spec and spec.loader
sys.modules[spec.name] = fixture
spec.loader.exec_module(fixture)


def record(args, protocol: str, operation: str, path: str) -> None:
    events_path = args.events
    events_path.parent.mkdir(parents=True, exist_ok=True)
    events = json.loads(events_path.read_text()) if events_path.exists() else []
    events.append({"protocol": protocol, "operation": operation, "path": path,
                   "mutation_completed_before_drop": True, "time_ns": time.time_ns()})
    events_path.write_text(json.dumps(events, indent=2) + "\n")


def ftp_fault_path_matches(root: Path, candidate: str, target_name: str) -> bool:
    """Match only the requested basename, scoped to this fixture's FTP root."""
    normalized = candidate.replace("\\", "/").rstrip("/")
    if not normalized or Path(normalized).name != target_name:
        return False
    resolved = Path(os.path.abspath(normalized if Path(normalized).is_absolute()
                                    else root / normalized)).resolve()
    try:
        resolved.relative_to(root.resolve())
    except ValueError:
        return False
    return True


def conflict_upload_relative_path(root: Path, candidate: str,
                                 original_name: str, *,
                                 filesystem_path: bool = False) -> str | None:
    """Return a confined deterministic conflict-copy path, if candidate matches."""
    raw = candidate if filesystem_path else unquote(urlsplit(candidate).path)
    raw = raw.replace("\\", "/").rstrip("/")
    if not raw:
        return None
    path = Path(raw)
    resolved_candidate = path if filesystem_path and path.is_absolute() else root / raw.lstrip("/")
    resolved = Path(os.path.abspath(resolved_candidate)).resolve()
    try:
        relative = resolved.relative_to(root.resolve()).as_posix()
    except ValueError:
        return None
    source = Path(original_name)
    expected_parent = source.parent.as_posix()
    relative_path = Path(relative)
    if relative_path.parent.as_posix() != expected_parent:
        return None
    suffix = source.suffix
    pattern = (re.escape(source.stem) + r" \(CloudMount 冲突 [0-9a-f]{8}-[0-9a-f]{3}\)"
               + re.escape(suffix))
    if re.fullmatch(pattern, relative_path.name) is None:
        return None
    return relative


def run(args) -> None:
    # Build the same Namespace expected by the shared fixture entrypoints.
    common = argparse.Namespace(kind=args.kind, root=args.root, port=args.port,
                                ready=args.ready, key=args.key, anonymous=False,
                                authorized_key=None, stats=args.stats, delay_ms=0,
                                rate_kib=0, ignore_conditions=False)
    args.root.mkdir(parents=True, exist_ok=True)
    common.metrics = fixture.Stats(common)

    if args.kind == "webdav":
        from http.client import HTTPConnection as ClientHTTPConnection
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        import threading
        import socketserver
        from cheroot.server import HTTPConnection
        from cheroot.wsgi import Server
        from wsgidav.wsgidav_app import WsgiDAVApp

        app = WsgiDAVApp({
            "provider_mapping": {"/": str(args.root)},
            "simple_dc": {"user_mapping": {"*": {fixture.USERNAME: {"password": fixture.PASSWORD}}}},
            "http_authenticator": {"accept_basic": True, "accept_digest": False},
            "logging": {"enable": False}, "verbose": 0,
        })
        stats = common.metrics

        class Connection(HTTPConnection):
            def __init__(self, *positional, **keywords):
                super().__init__(*positional, **keywords)
                stats.update(connections=1, active_connections=1)
            def close(self):
                try:
                    super().close()
                finally:
                    stats.update(active_connections=-1)

        backend = Server(("127.0.0.1", 0), app, numthreads=32)
        backend.ConnectionClass = Connection
        backend.prepare()
        backend_port = backend.socket.getsockname()[1]
        backend_thread = threading.Thread(target=backend.serve, daemon=True)
        backend_thread.start()

        class ProxyHandler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, format, *values):
                pass
            def _forward(self):
                if self.headers.get("Expect", "").lower() == "100-continue":
                    self.send_response_only(100)
                    self.end_headers()
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                headers = {key: value for key, value in self.headers.items()
                           if key.lower() not in ("connection", "proxy-connection",
                                                  "transfer-encoding")}
                upstream = ClientHTTPConnection("127.0.0.1", backend_port, timeout=30)
                upstream.request(self.command, self.path, body=body or None, headers=headers)
                response = upstream.getresponse()
                payload = response.read()
                operation = {"MOVE": "rename", "DELETE": "delete"}.get(self.command)
                path = self.path.split("?", 1)[0].lstrip("/").rstrip("/")
                move_destination = next((value for key, value in headers.items()
                                         if key.lower() == "destination"), "")
                fault_operation = operation
                event_path = args.path
                matches = path == args.path
                if operation == "rename" and args.operation == "conflict-upload":
                    fault_operation = "conflict-upload"
                    event_path = conflict_upload_relative_path(args.root, move_destination,
                                                               args.path)
                    matches = event_path is not None
                if (not args.fault_used.exists() and fault_operation == args.operation
                        and matches and 200 <= response.status < 300):
                    # The upstream response is read only after WsgiDAV completed
                    # the mutation; close this client socket without HTTP bytes.
                    args.fault_used.write_text("used\n")
                    record(args, args.kind, fault_operation, event_path)
                    upstream.close()
                    self.close_connection = True
                    return
                self.send_response(response.status, response.reason)
                forwarded = [(key, value) for key, value in response.getheaders()
                             if key.lower() not in ("connection", "transfer-encoding", "content-length",
                                                    "date", "server")]
                for key, value in forwarded:
                    self.send_header(key, value)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(payload)
                self.close_connection = True
                upstream.close()
            do_GET = do_HEAD = do_PUT = do_DELETE = do_MKCOL = do_MOVE = do_COPY = do_OPTIONS = do_PROPFIND = _forward

        class LocalHTTPServer(ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                self.server_name = "localhost"
                self.server_port = self.server_address[1]

        proxy = LocalHTTPServer(("127.0.0.1", args.port), ProxyHandler)
        args.port = proxy.server_address[1]
        common.port = args.port
        fixture.ready(common)
        try:
            proxy.serve_forever(poll_interval=0.05)
        finally:
            proxy.server_close()
            backend.stop()
            backend_thread.join(timeout=5)
    elif args.kind == "ftp":
        from pyftpdlib.authorizers import DummyAuthorizer
        from pyftpdlib.handlers import DTPHandler, FTPHandler
        from pyftpdlib.servers import FTPServer
        auth = DummyAuthorizer()
        auth.add_user(fixture.USERNAME, fixture.PASSWORD, str(args.root), perm="elradfmwMT")
        original_respond = FTPHandler.respond
        original_rnto = FTPHandler.ftp_RNTO
        original_dele = FTPHandler.ftp_DELE

        class Handler(FTPHandler):
            authorizer = auth
            banner = "CloudMount isolated response-loss fixture"
            def respond(self, response, *positional, **keywords):
                command = getattr(self, "_fault_command", None)
                path = getattr(self, "_fault_path", "").replace("\\", "/")
                event_path = Path(path).name
                matches = ftp_fault_path_matches(args.root, path, args.path)
                if command == "conflict-upload":
                    event_path = conflict_upload_relative_path(args.root, path, args.path,
                                                               filesystem_path=True)
                    matches = event_path is not None
                expected_reply = response.startswith("250 ")
                if (not args.fault_used.exists() and expected_reply
                        and command == args.operation and matches):
                    args.fault_used.write_text("used\n")
                    record(args, args.kind, command, event_path)
                    self.close()  # mutation has already succeeded; omit 250 reply
                    return
                return original_respond(self, response, *positional, **keywords)
            def ftp_RNTO(self, path):
                self._fault_command = ("conflict-upload" if args.operation == "conflict-upload"
                                       else "rename")
                self._fault_path = path
                return original_rnto(self, path)
            def ftp_DELE(self, path):
                self._fault_command, self._fault_path = "delete", path
                return original_dele(self, path)
            def log(self, *positional, **keywords):
                pass
            def logline(self, *positional, **keywords):
                pass
        Handler.dtp_handler = DTPHandler
        server = FTPServer(("127.0.0.1", args.port), Handler)
        args.port = server.socket.getsockname()[1]
        common.port = args.port
        fixture.ready(common)
        server.serve_forever(timeout=0.05, handle_exit=True)
    else:
        import asyncssh
        originals = {"rename": asyncssh.SFTPServer.rename,
                     "posix_rename": asyncssh.SFTPServer.posix_rename,
                     "remove": asyncssh.SFTPServer.remove}
        async def wrap(name, operation):
            async def injected(self, *positional, **keywords):
                result = originals[name](self, *positional, **keywords)
                if asyncio.iscoroutine(result):
                    result = await result
                raw_path = positional[1] if operation == "rename" else positional[0]
                path = raw_path.decode(errors="replace").lstrip("/")
                fault_operation = ("conflict-upload" if operation == "rename"
                                   and args.operation == "conflict-upload" else operation)
                event_path = args.path
                matches = path.rstrip("/") == args.path
                if fault_operation == "conflict-upload":
                    event_path = conflict_upload_relative_path(args.root, path, args.path)
                    matches = event_path is not None
                if (not args.fault_used.exists() and fault_operation == args.operation and matches):
                    args.fault_used.write_text("used\n")
                    record(args, args.kind, fault_operation, event_path)
                    self.channel.get_connection().abort()
                    await asyncio.sleep(0.05)
                return result
            return injected
        for method, operation in (("rename", "rename"), ("posix_rename", "rename"),
                                  ("remove", "delete")):
            setattr(asyncssh.SFTPServer, method, asyncio.run(wrap(method, operation)))
        common.fault_events = args.events
        common.fault_used = args.fault_used
        asyncio.run(fixture.sftp_async(common))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("kind", choices=("webdav", "ftp", "sftp"))
    parser.add_argument("operation", choices=("rename", "delete", "conflict-upload"))
    parser.add_argument("--path", required=True)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--ready", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--stats", type=Path, required=True)
    parser.add_argument("--events", type=Path, required=True)
    parser.add_argument("--fault-used", type=Path, required=True)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
