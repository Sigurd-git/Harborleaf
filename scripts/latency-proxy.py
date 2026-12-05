#!/usr/bin/env python3
"""Loopback TCP proxy that adds propagation delay for local performance tests."""
from __future__ import annotations

import argparse
import asyncio
from collections import deque
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import signal
import tempfile
import time

CHUNK_SIZE = 64 * 1024
# Each relay owns two queues, so this bound applies per connection and direction.
QUEUE_LIMIT_BYTES = 4 * 1024 * 1024


class ProxyStats:
    def __init__(self, path: Path | None, args: argparse.Namespace) -> None:
        self.path = path
        self.data = {
            "pid": os.getpid(), "port": None, "target_port": args.target_port,
            "rtt_ms": args.rtt_ms, "rate_kib": args.rate_kib,
            "connections": 0, "active_connections": 0,
            "bytes_client_to_target": 0, "bytes_target_to_client": 0,
            "queue_peak_client_to_target": 0, "queue_peak_target_to_client": 0,
            "queue_limit_bytes_per_connection_direction": QUEUE_LIMIT_BYTES,
            # Retain the old key for consumers; scope clarifies its exact meaning.
            "queue_limit_bytes_per_direction": QUEUE_LIMIT_BYTES,
            "queue_limit_scope": "per_connection_per_direction",
            "queue_peak_scope": "maximum_per_connection_per_direction",
            "errors": 0, "started_at": datetime.now(timezone.utc).isoformat(),
        }

    def save(self) -> None:
        if self.path is None:
            return
        self.data["updated_at"] = datetime.now(timezone.utc).isoformat()
        self.data["active_connections"] = len(CONNECTIONS)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        fd, temp_name = tempfile.mkstemp(prefix=f".{self.path.name}.", suffix=".tmp", dir=self.path.parent)
        try:
            with os.fdopen(fd, "w") as output:
                json.dump(self.data, output, sort_keys=True)
                output.write("\n")
                output.flush()
                os.fsync(output.fileno())
            os.replace(temp_name, self.path)
        finally:
            Path(temp_name).unlink(missing_ok=True)


CONNECTIONS: set[asyncio.Task] = set()
WRITERS: set[asyncio.StreamWriter] = set()


class ByteQueue:
    """A byte-bounded queue; each item carries its absolute propagation deadline."""
    def __init__(self) -> None:
        self.items: deque[tuple[float, bytes]] = deque()
        self.size = 0
        self.changed = asyncio.Condition()
        self.closed = False
        self.peak = 0

    async def put(self, due: float, data: bytes) -> None:
        async with self.changed:
            await self.changed.wait_for(lambda: self.closed or self.size + len(data) <= QUEUE_LIMIT_BYTES)
            if self.closed:
                raise asyncio.CancelledError
            self.items.append((due, data))
            self.size += len(data)
            self.peak = max(self.peak, self.size)
            self.changed.notify_all()

    async def get(self) -> tuple[float, bytes] | None:
        async with self.changed:
            await self.changed.wait_for(lambda: self.items or self.closed)
            if not self.items:
                return None
            item = self.items.popleft()
            self.size -= len(item[1])
            self.changed.notify_all()
            return item

    async def finish(self) -> None:
        async with self.changed:
            self.closed = True
            self.changed.notify_all()


class RateScheduler:
    """Share one serialization schedule across all connections in a direction."""
    def __init__(self, bytes_per_second: float) -> None:
        self.bytes_per_second = bytes_per_second
        self.deadline = 0.0
        self.lock = asyncio.Lock()

    async def due_time(self, size: int, propagation_delay: float) -> float:
        now = time.monotonic()
        if not self.bytes_per_second:
            return now + propagation_delay
        async with self.lock:
            due = max(now + propagation_delay, self.deadline) + size / self.bytes_per_second
            self.deadline = due
            return due


async def pump(reader: asyncio.StreamReader, writer: asyncio.StreamWriter,
               queue: ByteQueue, scheduler: RateScheduler, counter: str,
               stats: ProxyStats, peak_counter: str, delay: float) -> None:
    """Read continuously and enqueue absolute send deadlines while a writer drains."""
    try:
        while data := await reader.read(CHUNK_SIZE):
            due = await scheduler.due_time(len(data), delay)
            await queue.put(due, data)
            stats.data[counter] += len(data)
            stats.data[peak_counter] = max(stats.data[peak_counter], queue.peak)
    finally:
        await queue.finish()


async def drain(queue: ByteQueue, writer: asyncio.StreamWriter) -> None:
    while (item := await queue.get()) is not None:
        due, data = item
        remaining = due - time.monotonic()
        if remaining > 0:
            await asyncio.sleep(remaining)
        writer.write(data)
        await writer.drain()
    try:
        writer.write_eof()
        await writer.drain()
    except (AttributeError, OSError, RuntimeError):
        pass


async def relay(client_reader: asyncio.StreamReader, client_writer: asyncio.StreamWriter,
                target_reader: asyncio.StreamReader, target_writer: asyncio.StreamWriter,
                args: argparse.Namespace, stats: ProxyStats,
                schedulers: tuple[RateScheduler, RateScheduler]) -> None:
    half_rtt = args.rtt_ms / 2000
    queues = (ByteQueue(), ByteQueue())
    tasks = [
        asyncio.create_task(pump(client_reader, target_writer, queues[0], schedulers[0],
                                 "bytes_client_to_target", stats,
                                 "queue_peak_client_to_target", half_rtt)),
        asyncio.create_task(drain(queues[0], target_writer)),
        asyncio.create_task(pump(target_reader, client_writer, queues[1], schedulers[1],
                                 "bytes_target_to_client", stats,
                                 "queue_peak_target_to_client", half_rtt)),
        asyncio.create_task(drain(queues[1], client_writer)),
    ]
    try:
        # Pumps and drains must run together: forwarding FIN lets a half-closed
        # request receive its response while the reverse pump remains active.
        await asyncio.gather(*tasks)
    finally:
        for queue in queues:
            await queue.finish()
        for task in tasks:
            if not task.done():
                task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def handle(client_reader: asyncio.StreamReader, client_writer: asyncio.StreamWriter,
                 args: argparse.Namespace, stats: ProxyStats,
                 schedulers: tuple[RateScheduler, RateScheduler]) -> None:
    task = asyncio.current_task()
    if task:
        CONNECTIONS.add(task)
    WRITERS.add(client_writer)
    upstream_writer = None
    stats.data["connections"] += 1
    try:
        upstream_reader, upstream_writer = await asyncio.open_connection("127.0.0.1", args.target_port)
        WRITERS.add(upstream_writer)
        await relay(client_reader, client_writer, upstream_reader, upstream_writer,
                    args, stats, schedulers)
    except asyncio.CancelledError:
        raise
    except (ConnectionError, OSError, asyncio.IncompleteReadError):
        stats.data["errors"] += 1
    finally:
        writers = [client_writer, upstream_writer]
        for writer in writers:
            if writer is not None:
                writer.close()
        await asyncio.gather(*(
            asyncio.wait_for(w.wait_closed(), timeout=0.5)
            for w in writers if w is not None
        ), return_exceptions=True)
        for writer in writers:
            if writer is not None:
                WRITERS.discard(writer)
        if task:
            CONNECTIONS.discard(task)


async def run(args: argparse.Namespace) -> None:
    stats = ProxyStats(args.stats, args)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop.set)
        except NotImplementedError:
            pass

    rate_bytes = args.rate_kib * 1024 if args.rate_kib else 0
    schedulers = (RateScheduler(rate_bytes), RateScheduler(rate_bytes))
    server = await asyncio.start_server(
        lambda r, w: handle(r, w, args, stats, schedulers), "127.0.0.1", args.port)
    args.port = server.sockets[0].getsockname()[1]
    stats.data["port"] = args.port
    stats.save()
    if args.ready:
        args.ready.parent.mkdir(parents=True, exist_ok=True)
        args.ready.write_text(json.dumps({"pid": os.getpid(), "port": args.port,
                                          "target_port": args.target_port, "rtt_ms": args.rtt_ms}) + "\n")
    print(f"READY 127.0.0.1:{args.port} -> 127.0.0.1:{args.target_port}", flush=True)

    async def snapshots() -> None:
        while not stop.is_set():
            try:
                await asyncio.wait_for(stop.wait(), 1)
            except asyncio.TimeoutError:
                stats.save()

    snapshot_task = asyncio.create_task(snapshots())
    try:
        await stop.wait()
    finally:
        server.close()
        # Stop accepted relays and close their transports before waiting for
        # Server.wait_closed(), which can include live transports on newer Python.
        active_tasks = tuple(CONNECTIONS)
        for writer in tuple(WRITERS):
            writer.close()
        for task in active_tasks:
            task.cancel()
        if active_tasks:
            await asyncio.wait(active_tasks, timeout=1.0)
            remaining = tuple(task for task in active_tasks if not task.done())
            for task in remaining:
                task.cancel()
            if remaining:
                await asyncio.wait(remaining, timeout=0.5)
        CONNECTIONS.difference_update(active_tasks)
        try:
            await asyncio.wait_for(server.wait_closed(), timeout=1.0)
        except asyncio.TimeoutError:
            pass
        snapshot_task.cancel()
        await asyncio.gather(snapshot_task, return_exceptions=True)
        stats.save()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=0, help="loopback listen port (0 selects a free port)")
    parser.add_argument("--target-port", type=int, required=True, help="loopback target port")
    parser.add_argument("--rtt-ms", type=float, choices=(0, 20, 80), default=0)
    parser.add_argument("--rate-kib", type=float, default=0, help="aggregate KiB/s per direction across proxy connections; 0 means unlimited")
    parser.add_argument("--ready", type=Path, help="write startup JSON to this path")
    parser.add_argument("--stats", type=Path, help="write periodic and final statistics JSON to this path")
    args = parser.parse_args()
    if not 0 <= args.port <= 65535 or not 1 <= args.target_port <= 65535 or args.rate_kib < 0:
        parser.error("ports must be valid TCP ports and --rate-kib must be nonnegative")
    return args


if __name__ == "__main__":
    try:
        asyncio.run(run(parse_args()))
    except KeyboardInterrupt:
        pass
