import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

from harborleaf_gui import app, conflicts
from harborleaf_gui.backend import Connection, ProfileStore, Service, ServiceError, mount_entry, private_json
from gi.repository import Gio, GLib, Gtk

REPO = Path(os.environ["HARBORLEAF_GUI_REPO"])
PACKAGE = Path(os.environ["HARBORLEAF_GUI_PACKAGE"])
FIXTURE_PYTHON = os.environ["HARBORLEAF_GUI_FIXTURE_PYTHON"]
CONTROL_ONLY = os.environ.get("HARBORLEAF_CONTROL_ONLY") == "--control-only"


def wait_for(callback, description, *, timeout=35, tick=None):
    limit = time.monotonic() + timeout
    while time.monotonic() < limit:
        if tick:
            tick()
        if result := callback():
            return result
        time.sleep(.05)
    raise AssertionError("Timed out: " + description)


def events():
    while Gtk.events_pending():
        Gtk.main_iteration_do(False)


def contents(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return b""


class IsolatedDesktop(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Headless widget tests share one local GTK application. The packaged
        # launch test separately starts the production application ID.
        cls.application = Gtk.Application(flags=Gio.ApplicationFlags.NON_UNIQUE)
        if not cls.application.register(None):
            raise RuntimeError("Unable to initialize GTK on the test display")

    @classmethod
    def tearDownClass(cls):
        cls.application.quit()

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="harborleaf-gui-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.store = ProfileStore(self.root / "config")
        self.data = self.root / "data"
        variables = patch.dict(os.environ, {"XDG_DATA_HOME": str(self.data), "XDG_CONFIG_HOME": str(self.root / "xdg config")})
        variables.start()
        self.addCleanup(variables.stop)
        self.service = Service(PACKAGE / "harborleaf", self.store, authorize=self.authorize)
        self.remote = self.root / "remote"
        self.remote.mkdir()

    @staticmethod
    def authorize(arguments):
        result = subprocess.run(["sudo", "-n", *arguments], capture_output=True, text=True, timeout=45)
        if result.returncode:
            raise AssertionError(f"{arguments[0]} failed: {result.stderr}")

    def fixture(self, *, port=0, key, authorized):
        kind = "sftp"
        ready = self.root / f"{kind}.json"
        ready.unlink(missing_ok=True)
        command = [FIXTURE_PYTHON, str(REPO / "scripts/protocol-fixture.py"), kind, "--root", str(self.remote),
                   "--port", str(port), "--ready", str(ready), "--key", str(key),
                   "--authorized-key", str(authorized)]
        with (self.root / f"{kind}.log").open("ab") as log:
            process = subprocess.Popen(command, stdout=log, stderr=log)
        self.addCleanup(self.stop, process)

        def listening():
            if process.poll() is not None:
                raise AssertionError((self.root / f"{kind}.log").read_text())
            return ready.is_file()

        wait_for(listening, f"start isolated {kind} fixture")
        return process, json.loads(ready.read_text())["port"]

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=8)

    def new_connection(self, options):
        connection = Connection(str(uuid.uuid4()), "Fixture share", self.root / "Mount folder")
        self.service.create_profile(self.store.profile(connection), options)
        self.addCleanup(self.disconnect, connection)
        return connection

    def disconnect(self, connection):
        try:
            self.service.disconnect(connection)
        finally:
            if not self.service.is_mounted(connection):
                self.service._stop_child(connection.id)

    def window(self, service=None):
        window = app.MainWindow(self.application, self.store, service or self.service, PACKAGE)

        def close():
            window.closed = True
            GLib.source_remove(window.timer)
            window.executor.shutdown(wait=True, cancel_futures=True)
            events()
            window.destroy()

        self.addCleanup(close)
        return window

    def test_settings_and_ssh_connection_dialog(self):
        window = self.window()
        window.add_connection()
        dialog = window.open_connection_dialog
        dialog.protocol.set_active_id("sftp")
        self.assertTrue(dialog.values()["openssh"])
        self.assertFalse(dialog.entries["password"].get_visible())
        self.assertEqual(dialog.endpoint_caption.get_text(), "SSH Alias or Host")
        dialog.openssh.set_active(False)
        self.assertTrue(dialog.entries["password"].get_visible())
        dialog.response(Gtk.ResponseType.CANCEL)
        def languages(widget):
            if isinstance(widget, Gtk.ComboBoxText) and widget.get_active_id() == "system":
                return widget
            if isinstance(widget, Gtk.Container):
                for child in widget.get_children():
                    if chooser := languages(child):
                        return chooser
            return None

        def select_language():
            settings = next(dialog for dialog in Gtk.Window.list_toplevels()
                            if isinstance(dialog, Gtk.Dialog) and dialog.get_transient_for() == window)
            chooser = languages(settings)
            if chooser:
                chooser.set_active_id("zh-Hans")
            settings.response(Gtk.ResponseType.OK if chooser else Gtk.ResponseType.CANCEL)
            return GLib.SOURCE_REMOVE

        GLib.idle_add(select_language)
        window.settings()
        self.assertEqual(window.settings_button.get_tooltip_text(), "设置")
        self.assertEqual(self.store.preferences()["language"], "zh-Hans")
        self.assertEqual(self.store.settings.stat().st_mode & 0o777, 0o600)

    def test_mount_ownership_and_private_profiles(self):
        connection = self.new_connection({"type": "webdav", "endpoint": "http://127.0.0.1:24681/"})
        profile = self.service.credentials(connection)
        path = self.store.profile(connection)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        path.chmod(0o644)
        with self.assertRaisesRegex(ServiceError, "private_file"):
            private_json(path)
        path.chmod(0o600)
        mountinfo = self.root / "mountinfo"
        mounted = str(connection.mount).replace(" ", r"\040")
        prefix = f"123 1 0:32 / {mounted} rw - "
        mountinfo.write_text(prefix + "tmpfs tmpfs rw\n")
        service = Service(PACKAGE / "harborleaf", self.store, mountinfo=mountinfo)
        self.assertEqual(mount_entry(connection.mount, mountinfo)[0], "tmpfs")
        with self.assertRaisesRegex(ServiceError, "wrong_mount"):
            service.is_mounted(connection)
        mountinfo.write_text(prefix + f"nfs 127.0.0.1:/ rw,port={profile['nfsPort']}\n")
        self.assertTrue(service.is_mounted(connection))

    def openssh_fixture(self):
        key, host_key = self.root / "fixture key", self.root / "fixture host"
        for destination in (key, host_key):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(destination)], check=True)
        fixture, port = self.fixture(key=host_key, authorized=key.with_suffix(".pub"))
        known_hosts = self.root / "known hosts"
        known_hosts.write_text(f"[127.0.0.1]:{port} " + " ".join(host_key.with_suffix(".pub").read_text().split()[:2]) + "\n")
        ssh_config = self.root / "OpenSSH config"
        ssh_config.write_text(
            f'Host harborleaf-fixture\n  HostName 127.0.0.1\n  Port {port}\n  User harborleaf-test\n'
            f'  IdentityFile "{key}"\n  UserKnownHostsFile "{known_hosts}"\n  IdentitiesOnly yes\n'
        )
        ssh_config.chmod(0o600)
        options = {"type": "sftp", "endpoint": "harborleaf-fixture", "openssh": True,
                   "ssh_config": str(ssh_config), "root": "/"}
        return fixture, port, host_key, key.with_suffix(".pub"), known_hosts, options

    def test_openssh_alias_reuses_existing_config_and_key(self):
        *_, known_hosts, options = self.openssh_fixture()
        connection = self.new_connection(options)
        self.service.test_profile(self.store.profile(connection))
        self.assertFalse(self.data.exists(), "Testing a connection must leave the cache and pending uploads untouched")
        known_hosts.write_text("")
        with self.assertRaises(ServiceError):
            self.service.test_profile(self.store.profile(connection))

    def test_offline_upload_conflict_and_merge(self):
        original = b"Shared heading\nFirst draft\n"
        local = b"Shared heading\nEdited while offline\n"
        server = b"Shared heading\nIndependent server edit\n"
        (self.remote / "project.txt").write_bytes(original)
        fixture, port, host_key, client_key, _, options = self.openssh_fixture()
        connection = self.new_connection(options)
        profile = self.store.profile(connection)
        self.service.test_profile(profile)
        self.assertFalse(self.data.exists())
        if CONTROL_ONLY:
            descriptor = self.service.credentials(connection)
            process = subprocess.Popen([str(PACKAGE / "harborleaf"), "serve", str(profile)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.service.processes[connection.id] = process
            self.addCleanup(self.stop, process)
            self.service._wait_for_service(descriptor, process)
        else:
            self.store.save([connection])
            window = self.window()

            def error(error):
                self.failure = error

            self.failure = None
            window.error = error
            window.connect_button.clicked()

            def visible():
                if self.failure:
                    raise self.failure
                return any(row[1] == "project.txt" for row in window.file_store)

            wait_for(visible, "connect from GTK and list mounted files", tick=events)
            self.assertEqual((connection.mount / "project.txt").read_bytes(), original)
            self.assertTrue(self.service.is_mounted(connection))

        self.service.action(connection, "pin", path="project.txt")
        wait_for(lambda: self.service.status(connection)["pinReady"] == 1, "pin the complete file")
        self.service.action(connection, "pause")
        self.assertTrue(self.service.status(connection)["paused"])
        self.stop(fixture)  # This loopback fixture is the only endpoint taken offline.
        if CONTROL_ONLY:
            source = self.root / "project.txt"
            source.write_bytes(local)
            self.service.action(connection, "import", path="", source=str(source))
        else:
            (connection.mount / "project.txt").write_bytes(local)
        self.service.action(connection, "resume")
        wait_for(lambda: not self.service.status(connection)["online"], "detect the unavailable fixture endpoint")
        self.assertEqual((self.remote / "project.txt").read_bytes(), original)
        destination = self.root / "recovery"
        destination.mkdir()
        receipt = self.service.action(connection, "export", path=str(destination))
        saved = Path(receipt["directory"])
        self.assertEqual(saved.parent, destination)
        manifest = json.loads((saved / "manifest.json").read_text())
        record = next(file for file in manifest["files"] if file["path"] == "project.txt" and file["complete"])
        self.assertEqual((saved / record["output"]).read_bytes(), local)
        if not CONTROL_ONLY:
            self.assertEqual((connection.mount / "project.txt").read_bytes(), local)

        (self.remote / "project.txt").write_bytes(server)
        self.fixture(port=port, key=host_key, authorized=client_key)

        def find_conflict():
            return next((entry for entry in self.service.status(connection)["transfers"] if entry["state"] == "conflict"), None)

        item = wait_for(find_conflict, "retain both concurrent edits after reconnect", timeout=60)
        self.assertEqual((self.remote / "project.txt").read_bytes(), server)
        if CONTROL_ONLY:
            self.service.action(connection, "pin", path=item["conflictOriginal"]["path"])

            def original_ready():
                current = find_conflict()
                if current and current["conflictOriginal"]["complete"]:
                    return current
                return None

            item = wait_for(original_ready, "cache the current server version")
            source = conflicts.Evidence(item, server, local)
        else:
            source = conflicts.evidence(self.service, connection, item["id"])
        self.assertEqual((source.server, source.local), (server, local))
        draft = self.local_ai_reply(source)
        self.assertEqual((draft.missing_server, draft.missing_local), (0, 0))
        with self.assertRaisesRegex(ServiceError, "conflict_changed"):
            self.service.action(connection, "mergeText", operationID=item["id"], merge={
                "serverSHA256": "0" * 64,
                "localSHA256": hashlib.sha256(local).hexdigest(),
                "text": draft.text,
            })
        self.assertEqual((self.remote / "project.txt").read_bytes(), server)
        self.assertEqual(find_conflict()["id"], item["id"])
        if CONTROL_ONLY:
            with patch.object(conflicts, "evidence", return_value=source):
                conflicts.save_merge(self.service, connection, source, draft)
        else:
            conflicts.save_merge(self.service, connection, source, draft)
        try:
            wait_for(lambda: contents(self.remote / "project.txt") == draft.text.encode(), "sync approved merge")
        except AssertionError as error:
            snapshot = self.service.status(connection)
            raise AssertionError(f"{error}. Fixture file: {contents(self.remote / 'project.txt')!r}; "
                                 f"service status: {snapshot}") from error
        if not CONTROL_ONLY:
            self.assertEqual((connection.mount / item["conflictCopy"]["path"]).read_bytes(), local)
        wait_for(lambda: self.service.status(connection)["conflicts"] == 0, "clear resolved conflict")
        self.disconnect(connection)
        self.assertFalse(self.service.is_mounted(connection))

    def local_ai_reply(self, source, provider="codex"):
        expected = source.server.decode() + source.local.decode().split("\n", 1)[1]
        executable = self.root / provider
        executable.write_text(
            "#!/usr/bin/python3\n"
            "import json, pathlib, sys\n"
            "payload = sys.stdin.read()\n"
            "assert 'Independent server edit' in payload and 'Edited while offline' in payload\n"
            f"answer = {dict(summary='Kept both changes', notes=[], merged=expected)!r}\n"
            "if '--output-schema' in sys.argv:\n"
            "    assert 'read-only' in sys.argv and '--ignore-user-config' in sys.argv\n"
            "    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text(json.dumps(answer))\n"
            "    print(json.dumps({'item': {'type': 'agent_message'}}))\n"
            "else:\n"
            "    assert '--tools' in sys.argv and '--strict-mcp-config' in sys.argv\n"
            "    print(json.dumps({'structured_output': answer}))\n"
        )
        executable.chmod(0o700)
        with patch.object(conflicts, "tool_path", return_value=str(executable)):
            return conflicts.ask(provider, source, "en", merge=True)

    def test_ai_review_validates_both_provider_replies_and_detects_stale_text(self):
        connection = Connection(str(uuid.uuid4()), "Fixture share", self.root / "stale")
        connection.mount.mkdir()
        (connection.mount / "project.txt").write_bytes(b"Shared heading\nIndependent server edit\n")
        (connection.mount / "local.txt").write_bytes(b"Shared heading\nEdited while offline\n")
        item = {"id": "conflict-1", "path": "project.txt", "state": "conflict",
                "conflictOriginal": {"path": "project.txt", "complete": True}, "conflictCopy": {"path": "local.txt", "complete": True}}
        with patch.object(self.service, "status", return_value={"transfers": [item]}), \
             patch.object(self.service, "is_mounted", return_value=True), \
             patch.object(self.service, "credentials", return_value={}):
            source = conflicts.evidence(self.service, connection, item["id"])
            for provider in ("claude", "codex"):
                output = self.local_ai_reply(source, provider)
                self.assertIn("Independent server edit", output.text)
                self.assertIn("Edited while offline", output.text)
                self.assertEqual((output.missing_server, output.missing_local), (0, 0))
            (connection.mount / "local.txt").write_text("Changed again")
            with self.assertRaisesRegex(ServiceError, "conflict_changed"):
                conflicts.save_merge(self.service, connection, source, output)
            self.assertEqual((connection.mount / "project.txt").read_bytes(), source.server)

    def test_release_launcher_and_desktop_registration(self):
        layout = self.root / "Harborleaf 100%"
        shutil.copytree(PACKAGE, layout)
        subprocess.run([str(layout / "install-desktop.sh")], check=True, capture_output=True)
        entry = self.data / "applications/com.sigurd.harborleaf.linux.desktop"
        self.assertTrue(entry.is_file())
        desktop = Gio.DesktopAppInfo.new_from_filename(str(entry))
        self.assertEqual(desktop.get_name(), "Harborleaf")
        launcher = [str(layout / "harborleaf-gui")]
        with subprocess.Popen(launcher, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) as process:
            self.addCleanup(self.stop, process)
            time.sleep(.6)
            self.assertIsNone(process.poll(), process.stderr.read().decode() if process.poll() is not None else "")
            self.stop(process)


if __name__ == "__main__":
    unittest.main()
