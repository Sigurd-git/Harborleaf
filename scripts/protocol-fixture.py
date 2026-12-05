"""Local test-only server, one protocol per process. Never uses user credentials.

--delay-ms defaults to zero: one delay per HTTP request, FTP command, or SFTP
filesystem hook (including read/write chunks). --rate-kib defaults to unlimited:
both directions, per HTTP request/FTP data connection/SFTP file handle. FTP uses
pyftpdlib's burst-tolerant limiter. Its normal 100 ms polling interval is shortened
when a command delay is requested, so small delays aren't rounded up to 100 ms.

--stats requires a dedicated path per fixture process. requests/operations count
HTTP requests, FTP commands, or SFTP filesystem hooks, respectively; they aren't
SFTP packet counts. HTTP bytes include XML/error bodies; FTP data bytes include
directory listings. Neither includes protocol headers, encryption, or TCP bytes.
Counters are exact in memory; ordinary snapshots refresh at most once per 150 ms
while operations arrive. Connections/authentication/SFTP sessions, server errors,
auth failures and unexpected exceptions flush immediately. Expected HTTP 4xx,
FTP 550 and SFTP NOENT use ordinary snapshots. SIGTERM/SIGINT flush final counters
before exit. An idle snapshot can lag until the next operation or final flush.
Counters reset at startup; pid and
started_at distinguish runs for per-phase aggregation. Never include credentials.
"""
from __future__ import annotations

import argparse
import asyncio
from collections import deque
from contextvars import ContextVar
from datetime import datetime, timezone
import inspect
import json
import logging
import math
import os
from pathlib import Path
import signal
import tempfile
import threading
import time

USERNAME = "harborleaf-test"
PASSWORD = "local-fixture-only"


class Stats:
    """Process-local counters, atomically saved as private JSON snapshots.

    Bytes are application payload, excluding TCP/SSH framing. Counters reset at
    startup. FTP bytes update when a data connection closes; WebDAV/SFTP update
    on each body chunk/file read or write. Active counts describe live processes.
    """

    SNAPSHOT_INTERVAL = 0.15

    def __init__(self, args: argparse.Namespace) -> None:
        self.path = args.stats
        self.lock = threading.Lock()
        self.dirty = False
        self.last_saved = 0.0
        self.data = dict.fromkeys((
            "requests", "operations", "commands", "bytes_uploaded",
            "bytes_downloaded", "connections", "active_connections",
            "data_connections", "active_data_connections", "authenticated",
            "sftp_sessions", "errors",
        ), 0)
        self.data.update(kind=args.kind, pid=os.getpid(),
                         started_at=datetime.now(timezone.utc).isoformat(),
                         operations_by_name={}, responses_by_status={})
        if self.path:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self._save()

    def update(self, *, force: bool = False, operation: str | None = None,
               status: str | None = None, **counts: int) -> None:
        if not self.path:
            return
        with self.lock:
            for name, count in counts.items():
                self.data[name] += count
            if operation is not None:
                self.data["requests"] += 1
                self.data["operations"] += 1
                names = self.data["operations_by_name"]
                names[operation] = names.get(operation, 0) + 1
            if status is not None:
                statuses = self.data["responses_by_status"]
                statuses[status] = statuses.get(status, 0) + 1
            self.dirty = True
            critical = any(counts.get(name, 0) > 0 for name in
                           ("connections", "authenticated", "sftp_sessions"))
            if force or critical or time.monotonic() - self.last_saved >= self.SNAPSHOT_INTERVAL:
                self._save()

    def record_error(self, error: Exception, *, force: bool = True) -> None:
        if not self.path:
            return
        with self.lock:
            self.data["errors"] += 1
            # Exception messages may contain command arguments or credentials.
            self.data["last_error_type"] = type(error).__name__
            self.dirty = True
            if force or time.monotonic() - self.last_saved >= self.SNAPSHOT_INTERVAL:
                self._save()

    def flush(self) -> None:
        if self.path:
            with self.lock:
                if self.dirty:
                    self._save()

    def _save(self) -> None:
        self.data["updated_at"] = datetime.now(timezone.utc).isoformat()
        self.data["updated_at_unix_ms"] = time.time_ns() // 1_000_000
        descriptor, name = tempfile.mkstemp(prefix=f".{self.path.name}.",
                                            suffix=".tmp", dir=self.path.parent)
        try:
            with os.fdopen(descriptor, "w") as output:
                json.dump(self.data, output, sort_keys=True)
                output.write("\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(name, self.path)
            if os.name == "posix":
                directory = os.open(self.path.parent, os.O_RDONLY)
                try:
                    os.fsync(directory)
                finally:
                    os.close(directory)
            self.dirty = False
            self.last_saved = time.monotonic()
        finally:
            Path(name).unlink(missing_ok=True)


class Rate:
    """Independent average payload rate for one direction of one transfer.

    Wait before handing over each chunk; idle time doesn't accumulate credit.
    Concurrent transfers each get a limit, rather than sharing a global cap.
    """

    def __init__(self, kib: float) -> None:
        self.bytes_per_second = kib * 1024
        self.deadline = 0.0

    def wait_seconds(self, count: int) -> float:
        if not self.bytes_per_second or not count:
            return 0.0
        now = time.monotonic()
        self.deadline = max(now, self.deadline) + count / self.bytes_per_second
        return self.deadline - now

    def wait(self, count: int) -> None:
        delay = self.wait_seconds(count)
        if delay:
            time.sleep(delay)


class InputBody:
    """WSGI input proxy: count only bytes actually read by the application."""

    def __init__(self, stream, stats: Stats, rate: float) -> None:
        self.stream = stream
        self.stats = stats
        self.rate = Rate(rate)

    def _account(self, data: bytes) -> bytes:
        self.rate.wait(len(data))
        if data:
            self.stats.update(bytes_uploaded=len(data))
        return data

    def read(self, size: int = -1) -> bytes:
        return self._account(self.stream.read(size))

    def readline(self, size: int = -1) -> bytes:
        return self._account(self.stream.readline(size))

    def readlines(self, hint: int = -1) -> list[bytes]:
        lines, count = [], 0
        for line in self:
            lines.append(line)
            count += len(line)
            if hint > 0 and count >= hint:
                break
        return lines

    def readinto(self, buffer) -> int:
        data = self.read(len(buffer))
        buffer[:len(data)] = data
        return len(data)

    def __iter__(self):
        return self

    def __next__(self) -> bytes:
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def __getattr__(self, name):
        return getattr(self.stream, name)


def ready(args: argparse.Namespace) -> None:
    args.ready.write_text(json.dumps({"pid": os.getpid(), "port": args.port, "kind": args.kind}))
    print(f"READY {args.kind} 127.0.0.1:{args.port}", flush=True)


def webdav(args: argparse.Namespace) -> None:
    from cheroot.server import HTTPConnection
    from cheroot.wsgi import Server
    from wsgidav.wsgidav_app import WsgiDAVApp

    app = WsgiDAVApp({
        "provider_mapping": {"/": str(args.root)},
        "simple_dc": {"user_mapping": {"*": True if args.anonymous else {USERNAME: {"password": PASSWORD}}}},
        "http_authenticator": {"accept_basic": True, "accept_digest": False},
        "logging": {"enable": False},
        "verbose": 0,
    })
    stats = args.metrics

    class Connection(HTTPConnection):
        def __init__(self, *positional, **keywords):
            super().__init__(*positional, **keywords)
            self.counted_closed = False
            stats.update(connections=1, active_connections=1)

        def close(self):
            try:
                super().close()
            finally:
                if not self.counted_closed:
                    self.counted_closed = True
                    stats.update(active_connections=-1)

    def measured_app(environ, start_response):
        stats.update(operation=environ["REQUEST_METHOD"])
        if args.delay_ms:
            time.sleep(args.delay_ms / 1000)
        if args.ignore_conditions:
            for header in ("IF_MATCH", "IF_NONE_MATCH", "IF_MODIFIED_SINCE",
                           "IF_UNMODIFIED_SINCE", "IF_RANGE", "IF"):
                environ.pop("HTTP_" + header, None)
        environ["wsgi.input"] = InputBody(environ["wsgi.input"], stats, args.rate_kib)
        rate = Rate(args.rate_kib)

        def account_output(data):
            rate.wait(len(data))
            if data:
                stats.update(bytes_downloaded=len(data))

        def measured_start(status, headers, exc_info=None):
            code = status.split(" ", 1)[0]
            number = int(code)
            stats.update(status=code, errors=int(number >= 400),
                         force=number >= 500 or number in (401, 403))
            write = start_response(status, headers, exc_info)

            def measured_write(data):
                account_output(data)
                write(data)

            return measured_write

        result = None
        try:
            result = app(environ, measured_start)
            for data in result:
                chunks = range(0, len(data), 16384) if args.rate_kib else (0,)
                for offset in chunks:
                    chunk = data[offset:offset + 16384] if args.rate_kib else data
                    account_output(chunk)
                    yield chunk
        except Exception as error:
            stats.record_error(error)
            raise
        finally:
            if hasattr(result, "close"):
                result.close()

    server = Server(("127.0.0.1", args.port), measured_app, numthreads=32)
    server.ConnectionClass = Connection
    # Connection counters persist on accept; leave room for parallel clients.
    server.request_queue_size = 128
    server.prepare()
    args.port = server.socket.getsockname()[1]
    ready(args)
    try:
        server.serve()
    finally:
        server.stop()


def ftp(args: argparse.Namespace) -> None:
    from pyftpdlib.authorizers import DummyAuthorizer
    from pyftpdlib.handlers import DTPHandler, FTPHandler, ThrottledDTPHandler
    from pyftpdlib.servers import FTPServer

    auth = DummyAuthorizer()
    auth.add_user(USERNAME, PASSWORD, str(args.root), perm="elradfmwMT")
    stats = args.metrics

    class DataHandler(ThrottledDTPHandler if args.rate_kib else DTPHandler):
        # pyftpdlib limits are per data connection and allow an initial burst.
        read_limit = write_limit = max(1, int(args.rate_kib * 1024)) if args.rate_kib else 0

        def __init__(self, *positional, **keywords):
            super().__init__(*positional, **keywords)
            self.counted_closed = False
            stats.update(data_connections=1, active_data_connections=1)

        def close(self):
            if not self.counted_closed:
                self.counted_closed = True
                stats.update(bytes_uploaded=self.tot_bytes_received,
                             bytes_downloaded=self.tot_bytes_sent,
                             active_data_connections=-1)
            super().close()

    class Handler(FTPHandler):
        authorizer = auth
        banner = "Harborleaf local test fixture"
        dtp_handler = DataHandler

        def on_connect(self):
            self.commands_waiting = deque()
            self.command_pending = False
            stats.update(connections=1, active_connections=1)

        def on_disconnect(self):
            self.commands_waiting.clear()
            stats.update(active_connections=-1)

        def handle_auth_success(self, home, password, message):
            # Persist authentication before pyftpdlib sends its success reply.
            stats.update(authenticated=1)
            return super().handle_auth_success(home, password, message)

        def respond(self, response, *positional, **keywords):
            code = response[:3]
            number = int(code)
            # 550 is normal for absent files in preflight/probe operations.
            stats.update(status=code, errors=int(number >= 400),
                         force=(number >= 500 and number != 550))
            return super().respond(response, *positional, **keywords)

        def log(self, *positional, **keywords):
            # FTP's normal login/command log contains usernames and arguments.
            pass

        def logline(self, *positional, **keywords):
            pass

        def pre_process_command(self, line, cmd, arg):
            # Store command names only, never PASS/USER arguments.
            stats.update(operation=cmd, commands=1)
            if not args.delay_ms:
                return super().pre_process_command(line, cmd, arg)
            self.commands_waiting.append((line, cmd, arg))
            if not self.command_pending:
                self.command_pending = True
                self.call_later(args.delay_ms / 1000, self.run_command)

        def run_command(self):
            if self._closed:
                return
            command = self.commands_waiting.popleft()
            super().pre_process_command(*command)
            if self.commands_waiting and not self._closed:
                self.call_later(args.delay_ms / 1000, self.run_command)
            else:
                self.command_pending = False

    server = FTPServer(("127.0.0.1", args.port), Handler)
    args.port = server.socket.getsockname()[1]
    server.max_cons = 100
    server.max_cons_per_ip = 100
    ready(args)
    poll_interval = min(0.001, args.delay_ms / 1000) if args.delay_ms else 0.1
    server.serve_forever(timeout=poll_interval, handle_exit=True)


async def sftp_async(args: argparse.Namespace) -> None:
    import asyncssh

    stats = args.metrics
    args.stop_loop = asyncio.get_running_loop()
    args.stop_requested = asyncio.Event()
    connections: set[asyncssh.SSHServerConnection] = set()
    authorized_keys = asyncssh.read_authorized_keys(str(args.authorized_key)) if args.authorized_key else None

    if not args.key.exists():
        asyncssh.generate_private_key("ssh-ed25519").write_private_key(str(args.key))
        args.key.chmod(0o600)

    class AuthServer(asyncssh.SSHServer):
        def connection_made(self, conn: asyncssh.SSHServerConnection) -> None:
            self.connection = conn
            connections.add(conn)
            stats.update(connections=1, active_connections=1)
            if args.stop_requested.is_set():
                conn.close()

        def connection_lost(self, exc) -> None:
            if self.connection in connections:
                connections.remove(self.connection)
                stats.update(active_connections=-1)

        def auth_completed(self) -> None:
            stats.update(authenticated=1)

        def begin_auth(self, username: str) -> bool:
            return True

        def password_auth_supported(self) -> bool:
            return authorized_keys is None

        def validate_password(self, username: str, password: str) -> bool:
            accepted = username == USERNAME and password == PASSWORD
            if not accepted:
                stats.update(errors=1, force=True)
            return accepted

        def public_key_auth_supported(self) -> bool:
            return authorized_keys is not None

        def validate_public_key(self, username: str, key: asyncssh.SSHKey) -> bool:
            accepted = username == USERNAME and authorized_keys is not None and authorized_keys.validate(key, "127.0.0.1", "127.0.0.1") is not None
            if not accepted:
                stats.update(errors=1, force=True)
            return accepted

        def connection_requested(self, dest_host: str, dest_port: int, orig_host: str, orig_port: int) -> bool:
            return dest_host == "127.0.0.1" and dest_port == args.port

    nested = ContextVar("fixture_sftp_operation", default=False)

    def record_file_error(error):
        expected = isinstance(error, (FileNotFoundError, asyncssh.SFTPNoSuchFile))
        stats.record_error(error, force=not expected)

    class FileServer(asyncssh.SFTPServer):
        def __init__(self, channel):
            super().__init__(channel, chroot=str(args.root))
            self.rates = {}

        async def begin(self, operation):
            stats.update(operation=operation)
            if args.delay_ms:
                await asyncio.sleep(args.delay_ms / 1000)

        async def throttle(self, file_obj, direction, count):
            rate, lock = self.rates.setdefault((file_obj, direction),
                                              (Rate(args.rate_kib), asyncio.Lock()))
            async with lock:
                delay = rate.wait_seconds(count)
                if delay:
                    await asyncio.sleep(delay)

        async def scandir(self, path):
            await self.begin("scandir")
            entries = super().scandir(path)
            try:
                while True:
                    # Directory iterators span READDIR packets. Restore the
                    # context before yielding, so an unfinished listing cannot
                    # suppress accounting/delay of subsequent file operations.
                    token = nested.set(True)
                    try:
                        try:
                            entry = await anext(entries)
                        except StopAsyncIteration:
                            return
                    finally:
                        nested.reset(token)
                    yield entry
            except Exception as error:
                record_file_error(error)
                raise
            finally:
                await entries.aclose()

    def measured_operation(name):
        original = getattr(asyncssh.SFTPServer, name)

        async def measured(self, *positional, **keywords):
            if nested.get():
                result = original(self, *positional, **keywords)
                return await result if inspect.isawaitable(result) else result
            await self.begin(name)
            token = nested.set(True)
            try:
                if name == "write":
                    await self.throttle(positional[0], "upload", len(positional[2]))
                result = original(self, *positional, **keywords)
                if inspect.isawaitable(result):
                    result = await result
                if name == "read":
                    await self.throttle(positional[0], "download", len(result))
                    stats.update(bytes_downloaded=len(result))
                elif name == "write":
                    stats.update(bytes_uploaded=result)
                elif name == "close":
                    for direction in ("upload", "download"):
                        self.rates.pop((positional[0], direction), None)
                return result
            except Exception as error:
                record_file_error(error)
                raise
            finally:
                nested.reset(token)

        return measured

    # These are filesystem hooks, not packet counts/READDIR pages. Nested hooks
    # count once, e.g. realpath calling lstat. Internal helpers aren't wrapped.
    for name in ("open", "open56", "close", "read", "write", "stat", "lstat",
                 "fstat", "setstat", "lsetstat", "fsetstat", "remove", "mkdir",
                 "rmdir", "rename", "posix_rename", "readlink", "symlink",
                 "link", "realpath", "statvfs", "fstatvfs", "fsync", "lock", "unlock"):
        setattr(FileServer, name, measured_operation(name))

    def sftp_server(channel: asyncssh.SSHServerChannel) -> asyncssh.SFTPServer:
        stats.update(sftp_sessions=1)
        return FileServer(channel)

    server = await asyncssh.create_server(
        AuthServer, "127.0.0.1", args.port,
        server_host_keys=[str(args.key)],
        sftp_factory=sftp_server,
    )
    args.port = server.get_port()
    try:
        ready(args)
        await args.stop_requested.wait()
    finally:
        # SSHAcceptor.close() closes only the listener. Close live transports
        # before asyncio.run() cancels idle SFTP tasks, whose cleanup otherwise
        # waits forever for their still-open SSH channels to close.
        server.close()
        await asyncio.sleep(0)  # Register any connection already accepted.
        for connection in tuple(connections):
            connection.close()

        async def wait_connections():
            while connections:
                await asyncio.gather(*(connection.wait_closed()
                                       for connection in tuple(connections)))

        try:
            await asyncio.wait_for(wait_connections(), timeout=2)
        except asyncio.TimeoutError:
            for connection in tuple(connections):
                connection.abort()
            await asyncio.wait_for(wait_connections(), timeout=1)
        # Python 3.13's asyncio.Server.wait_closed() also waits for accepted
        # transports, so awaiting the listener before closing them deadlocks.
        await asyncio.wait_for(server.wait_closed(), timeout=1)
        stats.flush()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("kind", choices=["webdav", "ftp", "sftp"])
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--ready", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--anonymous", action="store_true", help="Anonymous loopback WebDAV for UI checks only")
    parser.add_argument("--authorized-key", type=Path, help="Public-key-only SSH fixture")
    parser.add_argument("--stats", type=Path, help="Atomic counters: ordinary/expected-error snapshots at most every 150 ms; auth/connections/unexpected errors and signal exit flush immediately; reset per process")
    parser.add_argument("--delay-ms", type=nonnegative, default=0,
                        help="Delay each WebDAV request, FTP command, or SFTP filesystem hook (default: 0)")
    parser.add_argument("--rate-kib", type=nonnegative, default=0,
                        help="Upload/download KiB/s per transfer, all protocols; FTP permits an initial burst (default: unlimited)")
    parser.add_argument("--ignore-conditions", action="store_true",
                        help="WebDAV only: ignore If-Match and other HTTP/DAV conditional headers")
    args = parser.parse_args()
    if args.ignore_conditions and args.kind != "webdav":
        parser.error("--ignore-conditions is only supported by WebDAV")
    args.root.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(level=logging.WARNING)
    args.metrics = Stats(args)

    def stop(signum, frame):
        if args.kind == "sftp" and getattr(args, "stop_requested", None) is not None:
            # Let the event loop close its listener and every SSH transport.
            # Wake an idle selector too; Event.set() alone can leave select()
            # retrying its interrupted syscall with no network traffic.
            args.stop_loop.call_soon_threadsafe(args.stop_requested.set)
            return
        # Raising first unwinds any interrupted stats lock/write. Protocol
        # cleanup runs before the final flush, including FTP data close counts.
        raise SystemExit(0)

    previous_handlers = {number: signal.signal(number, stop)
                         for number in (signal.SIGTERM, signal.SIGINT)}
    try:
        if args.kind == "webdav":
            webdav(args)
        elif args.kind == "ftp":
            ftp(args)
        else:
            asyncio.run(sftp_async(args))
    except Exception as error:
        args.metrics.record_error(error)
        raise
    finally:
        # Don't interrupt the final atomic replace with a repeated stop signal.
        for number in previous_handlers:
            signal.signal(number, signal.SIG_IGN)
        try:
            args.metrics.flush()
        finally:
            for number, previous in previous_handlers.items():
                signal.signal(number, previous)


def nonnegative(value: str) -> float:
    try:
        number = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("must be a finite nonnegative number") from None
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError("must be a finite nonnegative number")
    return number


if __name__ == "__main__":
    main()
