import base64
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

from harborleaf_gui import app, conflicts, dialogs, image_review
from harborleaf_gui.backend import Connection, ProfileStore, Service, ServiceError, mount_entry, private_json
from gi.repository import GdkPixbuf, Gio, GLib, Gtk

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
            try:
                return json.loads(ready.read_text())["port"]
            except (FileNotFoundError, json.JSONDecodeError):
                return None

        return process, wait_for(listening, f"start isolated {kind} fixture")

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
        def controls(widget):
            yield widget
            if isinstance(widget, Gtk.Container):
                for child in widget.get_children():
                    yield from controls(child)

        def select_language():
            settings = next(dialog for dialog in Gtk.Window.list_toplevels()
                            if isinstance(dialog, Gtk.Dialog) and dialog.get_transient_for() == window)
            inputs = list(controls(settings))
            chooser = next(widget for widget in inputs if isinstance(widget, Gtk.ComboBoxText)
                           and widget.get_active_id() == "system")
            chooser.set_active_id("zh-Hans")
            ids = {"Claude model": "claude-sonnet-4-6", "Codex model": "gpt-5.4-mini"}
            entries = {widget.get_accessible().get_name(): widget for widget in inputs if isinstance(widget, Gtk.Entry)}
            for name, model in ids.items():
                entries[name].set_text(model)
            settings.response(Gtk.ResponseType.OK)
            return GLib.SOURCE_REMOVE

        GLib.idle_add(select_language)
        window.settings()
        self.assertEqual(window.settings_button.get_tooltip_text(), "设置")
        self.assertEqual(self.store.preferences()["language"], "zh-Hans")
        self.assertEqual(self.store.preferences()["claude_model"], "claude-sonnet-4-6")
        self.assertEqual(self.store.preferences()["codex_model"], "gpt-5.4-mini")
        self.assertEqual(self.store.settings.stat().st_mode & 0o777, 0o600)

    def test_model_catalog_refresh_and_provider_switch_preserve_model_ids(self):
        tools = self.root / "provider tools"
        tools.mkdir()
        for provider in ("claude", "codex"):
            executable = tools / provider
            executable.write_text("#!/bin/sh\nexit 0\n")
            executable.chmod(0o700)
        allow_claude = self.root / "allow-claude"
        fail_codex = self.root / "fail-codex"
        helper = self.root / "model-catalog-helper"
        helper.write_text(
            "#!/usr/bin/python3\n"
            "import json, pathlib, sys, time\n"
            "assert sys.argv[1:3] == ['model-catalog', '--provider']\n"
            "provider = sys.argv[3]\n"
            "assert sys.argv[4] == '--tool'\n"
            f"assert pathlib.Path(sys.argv[5]) == pathlib.Path({str(tools)!r}) / provider\n"
            "if provider == 'claude':\n"
            f"    signal = pathlib.Path({str(allow_claude)!r})\n"
            "    for _ in range(100):\n"
            "        if signal.exists(): break\n"
            "        time.sleep(.05)\n"
            f"elif pathlib.Path({str(fail_codex)!r}).exists():\n"
            "    raise SystemExit(1)\n"
            "model = {'id': 'vendor/' + provider + '-specific', 'name': provider + ' model display',\n"
            "         'description': 'Provider description', 'isDefault': True}\n"
            "print(json.dumps({'source': 'cli', 'models': [model]}))\n"
        )
        helper.chmod(0o700)

        window = self.window()
        problems = []

        def interact():
            dialog = next(dialog for dialog in Gtk.Window.list_toplevels()
                          if isinstance(dialog, Gtk.Dialog) and dialog.get_transient_for() == window)
            try:
                notebook = next(widget for widget in dialog.get_content_area().get_children()
                                if isinstance(widget, Gtk.Notebook))
                notebook.set_current_page(1)
                models = next(widget for widget in notebook.get_nth_page(1).get_children()
                              if isinstance(widget, dialogs.ModelSettings))
                claude_entry = models.models["claude"].get_child()
                claude_entry.set_text("custom-claude")
                self.assertFalse(models.refresh.get_sensitive())
                models.provider.set_active_id("codex")
                wait_for(lambda: models.status.get_text() == "Models reported by the CLI.",
                         "load Codex while Claude is still waiting", tick=events)
                self.assertEqual(models.cli_path.get_text(), str(tools / "codex"))
                codex = models.models["codex"]
                self.assertTrue(codex.set_active_id("vendor/codex-specific"))
                self.assertEqual(codex.get_child().get_text(), "vendor/codex-specific")

                fail_codex.touch()
                models.refresh.clicked()
                wait_for(lambda: models.status.get_text() == "Could not load models. You can still enter a model ID.",
                         "show explicit catalog failure", tick=events)
                self.assertEqual(models.cli_path.get_text(), str(tools / "codex"))
                self.assertEqual(codex.get_child().get_text(), "vendor/codex-specific")

                allow_claude.touch()
                wait_for(lambda: "claude" in models.catalogs, "receive late Claude catalog", tick=events)
                self.assertEqual(models.cli_path.get_text(), str(tools / "codex"))
                models.provider.set_active_id("claude")
                self.assertEqual(models.cli_path.get_text(), str(tools / "claude"))
                self.assertEqual(claude_entry.get_text(), "custom-claude")
                models.provider.set_active_id("codex")
                dialog.response(Gtk.ResponseType.OK)
            except Exception as error:
                problems.append(error)
                dialog.response(Gtk.ResponseType.CANCEL)
            return GLib.SOURCE_REMOVE

        search = str(tools) + os.pathsep + os.environ.get("PATH", "")
        with patch.dict(os.environ, {"PATH": search}), patch.object(self.service, "binary", str(helper)):
            GLib.idle_add(interact)
            window.settings()
            if problems:
                raise problems[0]
        prefs = self.store.preferences()
        self.assertEqual(prefs["provider"], "codex")
        self.assertEqual(prefs["claude_model"], "custom-claude")
        self.assertEqual(prefs["codex_model"], "vendor/codex-specific")

    def test_protocol_cards_and_connection_state(self):
        window = self.window()

        def buttons(widget):
            if isinstance(widget, Gtk.Button):
                yield widget
            elif isinstance(widget, Gtk.Container):
                for child in widget.get_children():
                    yield from buttons(child)

        cards = {button.get_accessible().get_name(): button for button in buttons(window)}
        for title, protocol in (("WebDAV", "webdav"), ("FTP / FTPS", "ftp"), ("SFTP", "sftp")):
            cards["New Connection · " + title].clicked()
            dialog = window.open_connection_dialog
            self.assertEqual(dialog.values()["type"], protocol)
            dialog.response(Gtk.ResponseType.CANCEL)

        connection = self.new_connection({"type": "webdav", "endpoint": "http://127.0.0.1:24681/"})
        window._save_list([connection])
        self.assertFalse(window.metric_bar.get_visible())
        self.assertTrue(window.connect_button.get_visible())
        row = window.connection_list.get_selected_row()
        window.mounted.add(connection.id)
        window.snapshots[connection.id] = {"online": True, "queued": 2, "uploading": 1}
        window._redraw_status()
        self.assertTrue(window.metric_bar.get_visible())
        self.assertTrue(window.disconnect_button.get_visible())
        self.assertIs(window.connection_list.get_selected_row(), row)
        _, status, count = window.sidebar_items[connection.id]
        self.assertEqual((status.get_text(), count.get_text()), ("Connected", "3"))
        window.snapshots[connection.id]["online"] = False
        window._redraw_status()
        self.assertEqual(status.get_text(), "Offline")
        self.assertIn("Offline", window.connection_status.get_text())

    def test_attachment_archive_before_mounting(self):
        ready = self.root / "webdav-ready.json"
        fixture = subprocess.Popen([FIXTURE_PYTHON, str(REPO / "scripts/protocol-fixture.py"), "webdav",
                                    "--root", str(self.remote), "--port", "0", "--ready", str(ready),
                                    "--key", str(self.root / "unused-key"), "--anonymous"])
        self.addCleanup(self.stop, fixture)
        wait_for(ready.is_file, "start WebDAV archive fixture")
        port = json.loads(ready.read_text())["port"]
        connection = self.new_connection({"type": "webdav", "endpoint": f"http://127.0.0.1:{port}/"})
        self.store.save([connection])
        source = self.root / "Media"
        document = source / "chat" / "2" / "8" / "field notes.txt"
        document.parent.mkdir(parents=True)
        data = b"Notes from the Linux archive fixture"
        document.write_bytes(data)
        window = self.window()
        window.show()
        page = window.archive_page
        window.pages.set_current_page(window.pages.page_num(page))
        wait_for(lambda: page.destination == "Harborleaf-Archive", "load the empty archive gallery", tick=events)
        self.assertNotIn(connection.id, window.mounted)
        page.source.set_active_id("whatsapp")
        page.folder = str(source)
        page.update_actions()
        page.backup.clicked()
        wait_for(lambda: len(page.rows) == 1, "show the completed archive in GTK", tick=events)
        self.assertEqual(page.summary.get_text(), window.t("{count} archive records · {size} total file size",
                                                            count=1, size=GLib.format_size(len(data))))
        self.assertGreaterEqual(page.view.get_column(1).get_width(), 104)
        self.assertGreaterEqual(page.view.get_column(2).get_width(), 86)
        self.assertFalse(page.next.get_visible())
        with patch.object(Gio.AppInfo, "launch_default_for_uri") as launch:
            page.view.get_selection().select_path(Gtk.TreePath.new_from_indices([0]))
            page.preview.clicked()
            wait_for(lambda: launch.called, "open a verified copy through the desktop viewer", tick=events)
            verified = Gio.File.new_for_uri(launch.call_args.args[0]).get_path()
        self.assertEqual(Path(verified).read_bytes(), data)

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
        beginning = ("Shared heading 数据\n" * 3600).encode()
        ending = "\nFinal section 必须保留。\n".encode()
        original = beginning + b"First draft\n" + ending
        local = beginning + "".join(f"Local edit {line} 本机内容\n" for line in range(650)).encode() + ending
        server = beginning + "".join(f"Remote edit {line} 服务器资料\n" for line in range(650)).encode() + ending
        self.assertGreater(min(len(server), len(local)), 48 * 1024)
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
            with patch.object(self.service, "files", wraps=self.service.files) as list_files:
                window.connect_button.clicked()
                wait_for(lambda: connection.id in window.mounted or self.failure, "connect from GTK", tick=events)
                if self.failure:
                    raise self.failure
                list_files.assert_not_called()
                window.pages.set_current_page(0)

            def visible():
                if self.failure:
                    raise self.failure
                return any(row[1] == "project.txt" for row in window.file_store)

            wait_for(visible, "list mounted files after opening the Files tab", tick=events)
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
        draft = self.large_local_ai_reply(source)
        self.assertTrue(draft.text.encode().startswith(beginning))
        self.assertTrue(draft.text.encode().endswith(ending))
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
            received = contents(self.remote / "project.txt")
            raise AssertionError(f"{error}. Fixture received {len(received)} bytes; "
                                 f"service status: {snapshot}") from error
        if not CONTROL_ONLY:
            self.assertEqual((connection.mount / item["conflictCopy"]["path"]).read_bytes(), local)
        wait_for(lambda: self.service.status(connection)["conflicts"] == 0, "clear resolved conflict")
        self.disconnect(connection)
        self.assertFalse(self.service.is_mounted(connection))

    def large_local_ai_reply(self, source):
        executable = self.root / "codex"
        calls = self.root / "model-pages"
        executable.write_text(
            "#!/usr/bin/python3\n"
            "import json, pathlib, sys\n"
            "flag = '-m' if '-m' in sys.argv else '--model'\n"
            "assert sys.argv[sys.argv.index(flag) + 1] == 'gpt-5.4-mini'\n"
            "payload = json.loads(sys.stdin.read().rsplit('\\n\\n', 1)[-1])\n"
            f"with pathlib.Path({str(calls)!r}).open('a') as output:\n"
            "    output.write('page\\n')\n"
            "server = payload['server']\n"
            "if server and payload['local'] and not server.endswith('\\n'):\n"
            "    server += '\\n'\n"
            "answer = dict(summary='Kept both changes', reasons=['Merged section'], merged=server + payload['local'])\n"
            "pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text(json.dumps(answer))\n"
            "print(json.dumps({'type': 'turn.completed'}))\n"
        )
        executable.chmod(0o700)
        with patch.object(conflicts, "tool_path", return_value=str(executable)):
            result = conflicts.ask("codex", source, "en", merge=True, model="gpt-5.4-mini", binary=self.service.binary)
        self.assertGreater(len(calls.read_text().splitlines()), 1)
        return result

    def local_ai_reply(self, source, provider="codex"):
        expected = source.server.decode() + source.local.decode().split("\n", 1)[1]
        executable = self.root / provider
        model = "claude-sonnet-4-6" if provider == "claude" else "gpt-5.4-mini"
        executable.write_text(
            "#!/usr/bin/python3\n"
            "import json, pathlib, sys\n"
            "payload = sys.stdin.read()\n"
            f"assert sys.argv[sys.argv.index('--model') + 1] == {model!r}\n"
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
            return conflicts.ask(provider, source, "en", merge=True, model=model)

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

    def test_image_review_requires_consent_and_uses_reviewed_hashes(self):
        window = self.window()
        window.pref.update(ai_enabled=True, provider="codex", codex_model="gpt-5.4-mini")
        connection = Connection(str(uuid.uuid4()), "Fixture share", self.root / "images")
        item = {"id": "image-test", "kind": "move", "path": "old.png",
                "conflictOriginal": {"path": "figure.png", "complete": True, "size": 2048, "modifiedAt": 1700000000},
                "conflictCopy": {"path": "figure (conflict).png", "complete": True, "size": 0, "modifiedAt": 0}}
        self.assertTrue(image_review.available(item))
        self.assertFalse(image_review.available({**item, "kind": "delete"}))
        fallback = image_review.fallback_evidence(window.t, item)
        self.assertIn("2.0 KiB", " ".join(fallback.split()))
        self.assertIn("File modified: Unavailable", fallback)
        self.assertNotIn("1970", fallback)

        def preview(color):
            pixbuf = GdkPixbuf.Pixbuf.new(GdkPixbuf.Colorspace.RGB, True, 8, 20, 10)
            pixbuf.fill(color)
            _, data = pixbuf.save_to_bufferv("png", [], [])
            return base64.b64encode(data).decode()

        server = {"previewPNG": preview(0xFFFFFFFF), "width": 20, "height": 10, "format": "png",
                  "hasTransparency": False, "modifiedAt": 1700000000, "sha256": "a" * 64}
        local = {**server, "previewPNG": preview(0x226666FF), "capturedAt": "2024-01-01 12:00:00 (EXIF)",
                 "modifiedAt": 0, "sha256": "b" * 64}
        local_evidence = image_review.evidence_text(window.t, local)
        self.assertIn(local["capturedAt"], local_evidence)
        self.assertIn("File modified: Unavailable", local_evidence)
        review = {"server": server, "local": local, "differencePNG": preview(0xFF00FFFF),
                  "compared": True, "changedPixels": 200, "totalPixels": 200}
        recommendation = {"recommendation": "undecided", "summary": "Review both versions.", "reasons": []}
        with patch.object(self.service, "action", return_value={"review": review}) as action, \
             patch.object(window, "_read_only", return_value=False), \
             patch.object(window, "_message", side_effect=(False, True)) as consent, \
             patch.object(image_review, "ask", return_value=recommendation) as ask:
            window.compare_images(connection, item)
            dialog = wait_for(lambda: next((entry for entry in Gtk.Window.list_toplevels()
                                            if isinstance(entry, image_review.ImageDialog) and entry.is_visible()), None),
                              "open image review", tick=events)
            self.addCleanup(dialog.destroy)
            self.assertEqual([image.get_pixbuf().get_width() for image, _ in dialog.views], [320, 320, 320])
            dialog.set_zoom(200)
            self.assertEqual([image.get_pixbuf().get_width() for image, _ in dialog.views], [640, 640, 640])
            self.assertEqual(dialog.overlay_view.get_pixbuf().get_width(), 640)
            dialog.opacity.set_value(0)
            self.assertEqual(dialog.overlay_view.get_pixbuf().get_pixels(), dialog.views[0][0].get_pixbuf().get_pixels())
            dialog.opacity.set_value(100)
            self.assertEqual(dialog.overlay_view.get_pixbuf().get_pixels(), dialog.views[1][0].get_pixbuf().get_pixels())
            uneven = {**review, "local": {**local, "width": 10}, "compared": False}
            different_sizes = image_review.ImageDialog(window, window.t, item["conflictOriginal"]["path"], uneven,
                                                        allow_resolve=False, allow_ai=False)
            self.assertIsNone(different_sizes.overlay_sources)
            self.assertIsNone(different_sizes.difference_view)
            different_sizes.destroy()
            dialog.response(dialog.advice_response)
            self.assertIn("GPS data", consent.call_args.args[1])
            ask.assert_not_called()
            dialog.response(dialog.advice_response)
            wait_for(lambda: dialog.advice.get_text().startswith("Image advice:"), "show image advice", tick=events)
            self.assertIn("Unsure which version to keep", dialog.advice.get_text())
            ask.assert_called_once_with(self.service.binary, "codex", review, "en", model="gpt-5.4-mini")
            action.assert_called_once_with(connection, "reviewImages", operationID=item["id"])
            remote_response = next(response for response, choice in dialog.choices.items() if choice == "keepRemote")
            dialog.response(remote_response)
            wait_for(lambda: action.call_count == 2, "record reviewed image decision", tick=events)
            action.assert_called_with(connection, "resolveImages", operationID=item["id"], resolution="keepRemote",
                                      serverSHA256=server["sha256"], localSHA256=local["sha256"])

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
