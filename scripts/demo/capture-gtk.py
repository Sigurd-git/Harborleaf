"""Render the shipping GTK views in both languages with isolated example data."""
from pathlib import Path
import sys
import tempfile
import time

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "LinuxGUI"))
from harborleaf_gui import app, conflicts, dialogs
from harborleaf_gui.backend import Connection, ProfileStore, save_json


class ExampleService:
    """The fixture never opens a connection or mounts a filesystem."""
    def credentials(self, connection):
        return {"readOnly": False}

    def is_mounted(self, connection):
        return False


def settle():
    until = time.monotonic() + .16
    while time.monotonic() < until:
        while Gtk.events_pending():
            Gtk.main_iteration_do(False)
        time.sleep(.008)


def capture(widget, target):
    widget.set_focus(None)
    settle()
    width, height = widget.get_size()
    pixels = Gdk.pixbuf_get_from_window(widget.get_window(), 0, 0, width, height)
    pixels.savev(str(target), "png", [], [])


def render(application, locale, temp):
    zh = locale == "zh"
    store = ProfileStore(temp / locale)
    connection = Connection("3946690f-e2fe-4a21-b822-ded65a7c8dd3",
                            "实验室文件" if zh else "Lab files", Path("/data/Harborleaf/Lab"))
    store.save([connection])
    save_json(store.settings, {"language": "zh-Hans" if zh else "en", "ai_enabled": True})
    window = app.MainWindow(application, store, ExampleService(), temp)
    GLib.source_remove(window.timer)
    settle()
    folder = HERE / "gtk" / locale
    folder.mkdir(parents=True, exist_ok=True)
    editor = dialogs.ConnectionDialog(window, window.t)
    editor.entries["name"].set_text(connection.name)
    editor.entries["endpoint"].set_text("lab-server")
    editor.entries["root"].set_text("/shared/papers")
    capture(editor, folder / "connection.png")
    editor.destroy()
    window.mounted.add(connection.id)
    window.pages.set_current_page(1)
    for online, state in [(False, "queued"), (True, "uploading")]:
        transfer = {"path": "notes/methods.md", "state": state, "tries": 1}
        window.snapshots[connection.id] = {"online": online, "queued": int(not online), "uploading": int(online),
                                          "pinReady": 6, "pinTotal": 6, "transfers": [transfer]}
        window._refresh_sidebar()
        window._display_snapshot(connection)
        capture(window, folder / ("uploading.png" if online else "offline.png"))

    item = {"path": "notes/methods.md", "state": "conflict", "kind": "upload", "tries": 1,
            "conflictOriginal": {"path": "notes/methods.md", "complete": True},
            "conflictCopy": {"path": "notes/methods.local.md", "complete": True}}
    window.snapshots[connection.id].update(uploading=0, conflicts=1, transfers=[item])
    window._display_snapshot(connection)
    window.pages.set_current_page(2)
    capture(window, folder / "conflict.png")

    local = "## 数据采集\n采样率为 2000 Hz。" if zh else "## Recording\nSample rate: 2000 Hz."
    server = "## 统计方法\n采用 1000 次置换检验。" if zh else "## Statistics\nUse 1,000 permutations."
    heading = "# 方法" if zh else "# Methods"
    source = conflicts.Evidence({}, (heading + "\n\n" + server).encode(), (heading + "\n\n" + local).encode())
    summary = "合并稿保留采样率与统计方法。" if zh else "The draft keeps the sample rate and the statistical method."
    draft = conflicts.Draft("\n\n".join((heading, local, server)), summary, (), 0, 0)

    def capture_draft():
        dialog = next(w for w in Gtk.Window.list_toplevels() if isinstance(w, Gtk.Dialog) and w.get_transient_for() == window)
        try:
            capture(dialog, folder / "merge.png")
        finally:
            dialog.response(Gtk.ResponseType.CANCEL)
        return GLib.SOURCE_REMOVE

    GLib.timeout_add(270, capture_draft)
    dialogs.show_draft(window, window.t, draft, source)
    window.closed = True
    window.executor.shutdown(wait=True)
    window.destroy()


if __name__ == "__main__":
    application = Gtk.Application(flags=Gio.ApplicationFlags.NON_UNIQUE)
    application.register(None)
    provider = Gtk.CssProvider()
    provider.load_from_data(app.CSS)
    Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    with tempfile.TemporaryDirectory(prefix="harborleaf-film-") as work:
        for language in ("en", "zh"):
            render(application, language, Path(work))
    application.quit()
