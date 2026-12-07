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
        return {"readOnly": False, "remote": {"kind": "sftp"}}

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
    window = widget.get_window()
    pixels = Gdk.pixbuf_get_from_window(window, 0, 0, window.get_width(), window.get_height())
    pixels.savev(str(target), "png", [], [])


def render(application, locale, temp):
    zh = locale == "zh"
    store = ProfileStore(temp / locale)
    connection = Connection("3946690f-e2fe-4a21-b822-ded65a7c8dd3",
                            "项目文件" if zh else "Project Files", Path("/data/Harborleaf/Project"))
    store.save([connection])
    save_json(store.settings, {"language": "zh-Hans" if zh else "en", "ai_enabled": True})
    window = app.MainWindow(application, store, ExampleService(), temp)
    GLib.source_remove(window.timer)
    settle()
    folder = HERE / "gtk" / locale
    folder.mkdir(parents=True, exist_ok=True)
    editor = dialogs.ConnectionDialog(window, window.t)
    editor.entries["name"].set_text(connection.name)
    editor.entries["endpoint"].set_text("team-server")
    editor.entries["root"].set_text("/shared/project")
    capture(editor, folder / "connection.png")
    editor.destroy()
    window.mounted.add(connection.id)
    window.pages.set_current_page(1)
    for online, state in [(False, "queued"), (True, "uploading")]:
        transfer = {"path": "notes/handoff.md", "state": state, "tries": 1}
        window.snapshots[connection.id] = {"online": online, "queued": int(not online), "uploading": int(online),
                                          "pinReady": 6, "pinTotal": 6, "transfers": [transfer]}
        window._redraw_status()
        capture(window, folder / ("uploading.png" if online else "offline.png"))

    item = {"path": "notes/handoff.md", "state": "conflict", "kind": "upload", "tries": 1,
            "conflictOriginal": {"path": "notes/handoff.md", "complete": True},
            "conflictCopy": {"path": "notes/handoff.local.md", "complete": True}}
    window.snapshots[connection.id].update(uploading=0, conflicts=1, transfers=[item])
    window._redraw_status()
    window.pages.set_current_page(2)
    capture(window, folder / "conflict.png")

    local = "## 交付文件\n将最终图片导出为 PNG。" if zh else "## Deliverables\nExport the final images as PNG."
    server = "## 后续安排\n请接手的同事确认可以打开文件。" if zh else "## Next steps\nAsk the next owner to confirm access."
    heading = "# 项目交接" if zh else "# Project handoff"
    source = conflicts.Evidence({}, (heading + "\n\n" + server).encode(), (heading + "\n\n" + local).encode())
    summary = "合并稿保留了交付说明和后续安排。" if zh else "The draft keeps the delivery details and next steps."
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
    app.install_theme()
    with tempfile.TemporaryDirectory(prefix="harborleaf-film-") as work:
        for language in ("en", "zh"):
            render(application, language, Path(work))
    application.quit()
