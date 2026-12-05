#!/usr/bin/env python3
"""Loopback-only acceptance checks for scripts/latency-proxy.py."""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
PROXY = ROOT / "scripts" / "latency-proxy.py"
UV = os.environ.get("UV") or shutil.which("uv") or str(Path.home() / ".local" / "bin" / "uv")
PAYLOAD_SIZE = 64 * 1024 * 1024


class LatencyProxyAcceptance(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.fixture_connections: set[asyncio.Task] = set()
        self.fixture_connected = asyncio.Event()

        async def echo(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
            task = asyncio.current_task()
            if task:
                self.fixture_connections.add(task)
            self.fixture_connected.set()
            try:
                while chunk := await reader.read(64 * 1024):
                    writer.write(chunk)
                    await writer.drain()
                try:
                    writer.write_eof()
                except (AttributeError, OSError, RuntimeError):
                    pass
            except (ConnectionError, asyncio.CancelledError):
                pass
            finally:
                writer.close()
                try:
                    await writer.wait_closed()
                except ConnectionError:
                    pass
                if task:
                    self.fixture_connections.discard(task)

        self.fixture = await asyncio.start_server(echo, "127.0.0.1", 0)
        self.fixture_port = self.fixture.sockets[0].getsockname()[1]
        self.temp = tempfile.TemporaryDirectory(prefix="latency-proxy-test-")
        self.temp_path = Path(self.temp.name)
        self.proxy = None
        self.proxy_runs = 0

    async def asyncTearDown(self) -> None:
        if self.proxy and self.proxy.returncode is None:
            self.proxy.send_signal(signal.SIGTERM)
            try:
                await asyncio.wait_for(asyncio.to_thread(self.proxy.wait), 5)
            except asyncio.TimeoutError:
                self.proxy.kill()
                await asyncio.to_thread(self.proxy.wait)
        self.fixture.close()
        await self.fixture.wait_closed()
        for task in tuple(self.fixture_connections):
            task.cancel()
        await asyncio.gather(*tuple(self.fixture_connections), return_exceptions=True)
        self.temp.cleanup()

    async def start_proxy(self, rtt_ms: int, port: int = 0):
        self.proxy_runs += 1
        ready_path = self.temp_path / f"ready-{self.proxy_runs}.json"
        stats_path = self.temp_path / f"stats-{self.proxy_runs}.json"
        self.proxy = subprocess.Popen(
            [UV, "run", "python", str(PROXY), "--port", str(port),
             "--target-port", str(self.fixture_port), "--rtt-ms", str(rtt_ms),
             "--ready", str(ready_path), "--stats", str(stats_path)],
            cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if self.proxy.poll() is not None:
                self.fail(f"proxy exited before ready ({self.proxy.returncode})")
            if ready_path.exists():
                ready = json.loads(ready_path.read_text())
                self.assertEqual(ready["target_port"], self.fixture_port)
                self.assertEqual(ready["rtt_ms"], rtt_ms)
                return ready, stats_path
            await asyncio.sleep(0.02)
        self.fail("proxy did not publish --ready JSON within 20 seconds")

    async def exchange(self, port: int, payload: bytes) -> tuple[bytes, float]:
        reader, writer = await asyncio.open_connection("127.0.0.1", port)
        started = time.monotonic()

        async def send() -> None:
            # Send and receive concurrently, as a real streaming transfer does;
            # a write-only-then-read echo fills the local receive window itself.
            for offset in range(0, len(payload), 256 * 1024):
                writer.write(payload[offset:offset + 256 * 1024])
                await writer.drain()
            writer.write_eof()

        sender = asyncio.create_task(send())
        received = await reader.readexactly(len(payload))
        await sender
        elapsed = time.monotonic() - started
        self.assertEqual(await reader.read(), b"")
        writer.close()
        await writer.wait_closed()
        return received, elapsed

    async def test_payload_hash_throughput_and_rtt(self) -> None:
        ready, stats_path = await self.start_proxy(80)
        # Deterministic large payload keeps memory bounded and makes byte/hash
        # comparison reproducible without reading any project data.
        seed = bytes(range(256))
        payload = (seed * (PAYLOAD_SIZE // len(seed) + 1))[:PAYLOAD_SIZE]
        echoed, elapsed = await self.exchange(ready["port"], payload)
        self.assertEqual(len(echoed), PAYLOAD_SIZE)
        self.assertEqual(hashlib.sha256(echoed).digest(), hashlib.sha256(payload).digest())
        self.assertLess(elapsed, 12.0, f"64 MiB full-duplex echo took {elapsed:.2f}s")

        _, rtt = await self.exchange(ready["port"], b"rtt-probe")
        self.assertGreaterEqual(rtt, 0.065, f"80 ms RTT observed only {rtt * 1000:.1f} ms")
        self.assertLess(rtt, 0.8, f"80 ms RTT observed {rtt * 1000:.1f} ms")

        self.proxy.send_signal(signal.SIGTERM)
        await asyncio.to_thread(self.proxy.wait, 5)
        self.assertEqual(self.proxy.returncode, 0)
        stats = json.loads(stats_path.read_text())
        self.assertGreaterEqual(stats["bytes_client_to_target"], PAYLOAD_SIZE)
        self.assertGreaterEqual(stats["bytes_target_to_client"], PAYLOAD_SIZE)
        self.assertLessEqual(stats["queue_peak_client_to_target"], stats["queue_limit_bytes_per_connection_direction"])
        self.assertLessEqual(stats["queue_peak_target_to_client"], stats["queue_limit_bytes_per_connection_direction"])
        self.assertEqual(stats["queue_limit_scope"], "per_connection_per_direction")
        self.assertEqual(stats["queue_peak_scope"], "maximum_per_connection_per_direction")
        self.assertEqual(stats["queue_limit_bytes_per_direction"],
                         stats["queue_limit_bytes_per_connection_direction"])
        self.assertGreater(stats["queue_peak_client_to_target"], 0)
        self.assertGreater(stats["queue_peak_target_to_client"], 0)
        self.assertEqual(stats["active_connections"], 0)
        print(f"64 MiB echo: {elapsed:.3f}s, {PAYLOAD_SIZE / (1024 * 1024) / elapsed:.1f} MiB/s; "
              f"80 ms RTT probe: {rtt * 1000:.1f} ms; queue peaks: "
              f"{stats['queue_peak_client_to_target']} / {stats['queue_peak_target_to_client']} bytes")
        resumed, resumed_stats_path = await self.start_proxy(80, port=ready["port"])
        self.assertEqual(resumed["port"], ready["port"])
        self.proxy.send_signal(signal.SIGTERM)
        await asyncio.to_thread(self.proxy.wait, 5)
        self.assertEqual(self.proxy.returncode, 0)
        self.assertEqual(json.loads(resumed_stats_path.read_text())["active_connections"], 0)

    async def test_zero_delay_and_disconnect_cleanup(self) -> None:
        ready, stats_path = await self.start_proxy(0)
        echoed, elapsed = await self.exchange(ready["port"], b"byte-exact-zero-delay")
        self.assertEqual(echoed, b"byte-exact-zero-delay")
        self.assertLess(elapsed, 0.3)

        reader, writer = await asyncio.open_connection("127.0.0.1", ready["port"])
        writer.write(b"x" * (1024 * 1024))
        await writer.drain()
        writer.close()
        await writer.wait_closed()
        await asyncio.sleep(0.25)
        self.proxy.send_signal(signal.SIGTERM)
        await asyncio.to_thread(self.proxy.wait, 5)
        self.assertEqual(self.proxy.returncode, 0)
        stats = json.loads(stats_path.read_text())
        self.assertEqual(stats["active_connections"], 0)
        self.assertLessEqual(stats["queue_peak_client_to_target"], stats["queue_limit_bytes_per_connection_direction"])
        self.assertLessEqual(stats["queue_peak_target_to_client"], stats["queue_limit_bytes_per_connection_direction"])

    async def test_sigterm_closes_live_connection_promptly(self) -> None:
        ready, stats_path = await self.start_proxy(80)
        _reader, writer = await asyncio.open_connection("127.0.0.1", ready["port"])
        await asyncio.wait_for(self.fixture_connected.wait(), timeout=2)

        # Keep both TCP sides open without sending EOF while asking the proxy to stop.
        started = time.monotonic()
        self.proxy.send_signal(signal.SIGTERM)
        await asyncio.wait_for(asyncio.to_thread(self.proxy.wait, timeout=2.8), timeout=3)
        elapsed = time.monotonic() - started
        self.assertEqual(self.proxy.returncode, 0)
        self.assertLessEqual(elapsed, 3.0, f"live-connection shutdown took {elapsed:.2f}s")
        stats = json.loads(stats_path.read_text())
        self.assertEqual(stats["active_connections"], 0)
        print(f"SIGTERM with live connection: {elapsed:.3f}s; final active_connections=0")
        writer.close()
        await writer.wait_closed()


if __name__ == "__main__":
    unittest.main(verbosity=2)
