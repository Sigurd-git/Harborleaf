"""Attachment archive controls for an individual GTK connection."""
from pathlib import Path

from gi.repository import Gio, GLib, Gtk, Pango

from .appearance import style
from .translations import ERRORS

SOURCES = {"wechat": "WeChat", "whatsapp": "WhatsApp", "codex": "Codex", "claudeCode": "Claude Code"}
SOURCE_FOLDERS = {"wechat": "xwechat_files", "whatsapp": "Media", "codex": ".codex", "claudeCode": ".claude"}
PAGE_SIZE = 200


class ArchivePage(Gtk.Box):
    def __init__(self, window, connection):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=8)
        self.window, self.connection = window, connection
        self.t = window.t
        self.destination = None
        self.folder = None
        self.offset = self.matches = 0
        self.entries = None
        self.revision = ""
        self.writing = None
        self.refresh_pending = False
        self.gallery_retry = False
        self.timer = None
        self.active = False
        self.write_key = (connection.id, "archive-write")
        self.preview_key = (connection.id, "archive-preview")
        self.gallery_key = (connection.id, "archive-gallery")

        destination_row = Gtk.Box(spacing=6)
        self.directory = Gtk.Entry(hexpand=True, placeholder_text=self.t("Archive folder on server"))
        self.directory.get_accessible().set_name(self.t("Archive folder on server"))
        self.directory.connect("changed", lambda _: self.update_actions())
        self.save = self.make_button("Save Folder", self.configure)
        self.recover = self.make_button("Recover Gallery Entries", lambda: self.mutate("rebuild"))
        for widget in (self.directory, self.save, self.recover):
            destination_row.pack_start(widget, widget is self.directory, True, 0)
        self.pack_start(destination_row, False, False, 0)
        self.pack_start(self.label("Each backup has a server manifest with its name, original path, size, and checksum. After switching computers or reinstalling, recover the local gallery entries from those manifests."),
                        False, False, 0)

        source_row = Gtk.Box(spacing=6)
        self.source = Gtk.ComboBoxText()
        self.source.get_accessible().set_name(self.t("Archive source"))
        for key, label in SOURCES.items():
            self.source.append(key, label)
        self.source.set_active(0)
        self.source.connect("changed", lambda _: self.set_source())
        self.choose = self.make_button("Choose Source Folder…", self.choose_folder)
        self.inspect = self.make_button("Preview Candidates", lambda: self.mutate("inspect"))
        self.backup = self.make_button("Back Up Now", lambda: self.mutate("backup"))
        style(self.backup, "suggested-action")
        for widget in (self.source, self.choose, self.inspect, self.backup):
            source_row.pack_start(widget, False, False, 0)
        self.pack_start(source_row, False, False, 0)
        self.source_path = style(Gtk.Label(xalign=0, ellipsize=Pango.EllipsizeMode.MIDDLE), "muted")
        self.pack_start(self.source_path, False, False, 0)

        self.summary = self.label("Loading archive gallery…")
        self.pack_start(self.summary, False, False, 0)
        self.message = self.label("")
        self.message.set_no_show_all(True)
        self.pack_start(self.message, False, False, 0)
        self.wechat_conflict = False
        self.switch_wechat = self.make_button("Switch WeChat Backup Here…", self.confirm_wechat_switch)
        self.switch_wechat.set_halign(Gtk.Align.START)
        self.switch_wechat.set_no_show_all(True)
        self.pack_start(self.switch_wechat, False, False, 0)

        toolbar = Gtk.Box(spacing=6)
        self.search = Gtk.SearchEntry(placeholder_text=self.t("Search archives"))
        self.search.connect("search-changed", lambda _: self.page(0))
        self.preview = self.make_button("Preview Selected File", self.open_preview)
        self.prev = self.make_button("Previous Page", lambda: self.page(self.offset - PAGE_SIZE))
        self.next = self.make_button("Next Page", lambda: self.page(self.offset + PAGE_SIZE))
        self.prev.set_no_show_all(True)
        self.next.set_no_show_all(True)
        for widget in (self.search, self.preview, self.prev, self.next):
            toolbar.pack_start(widget, widget is self.search, True, 0)
        self.pack_start(toolbar, False, False, 0)

        self.rows = Gtk.ListStore(str, str, str, str, bool, str)
        self.view = Gtk.TreeView(model=self.rows, enable_search=False, tooltip_column=5)
        for title, column in (("Name", 1), ("Archive source", 2), ("Size", 3)):
            cell = Gtk.CellRendererText(ellipsize=Pango.EllipsizeMode.END)
            field = Gtk.TreeViewColumn(self.t(title), cell, text=column)
            field.set_expand(column == 1)
            if column != 1:
                field.set_min_width(104 if column == 2 else 86)
            self.view.append_column(field)
        self.view.get_selection().connect("changed", lambda _: self.update_actions())
        self.view.connect("row-activated", lambda *_: self.open_preview())
        files = Gtk.ScrolledWindow(min_content_height=84, shadow_type=Gtk.ShadowType.IN)
        files.add(self.view)
        self.pack_start(files, True, True, 0)
        self.connect("map", self.mapped)
        self.connect("unmap", self.unmapped)
        self.set_source()

    def make_button(self, text, action):
        button = Gtk.Button(label=self.t(text))
        button.connect("clicked", lambda _: action())
        return button

    def label(self, text):
        return style(Gtk.Label(label=self.t(text), xalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR), "muted")

    def set_source(self):
        self.folder = None
        if self.wechat_conflict:
            self.wechat_conflict = False
            self.show_message("")
        self.source_path.set_text(self.t("Choose the {folder} folder on this computer.", folder=SOURCE_FOLDERS[self.source.get_active_id()]))
        self.source_path.set_tooltip_text(None)
        self.update_actions()

    def choose_folder(self):
        dialog = Gtk.FileChooserNative.new(self.t("Choose Source Folder…"), self.window, Gtk.FileChooserAction.SELECT_FOLDER,
                                          self.t("Choose"), self.t("Cancel"))
        if dialog.run() == Gtk.ResponseType.ACCEPT:
            self.folder = dialog.get_filename()
            self.source_path.set_text(self.folder)
            self.source_path.set_tooltip_text(self.folder)
        dialog.destroy()
        self.update_actions()

    def mapped(self, _):
        self.active = True
        self.refresh()
        if self.timer is None:
            self.timer = GLib.timeout_add_seconds(2, self.poll)

    def unmapped(self, _):
        self.active = False
        if self.timer is not None:
            GLib.source_remove(self.timer)
            self.timer = None

    def poll(self):
        self.update_actions()
        if self.writing in ("backup", "rebuild") or self.gallery_retry:
            self.refresh(conditional=True)
        return GLib.SOURCE_CONTINUE

    def page(self, offset):
        self.offset = max(0, offset)
        self.refresh()

    def refresh(self, conditional=False):
        if not self.active or self.writing == "configure":
            return
        if self.gallery_key in self.window.busy:
            self.refresh_pending |= not conditional
            return
        query, offset = self.search.get_text(), self.offset

        def refresh_pending():
            if self.refresh_pending:
                self.refresh_pending = False
                self.refresh()

        def done(result):
            self.gallery_retry = False
            if (self.active and self.writing != "configure" and not self.refresh_pending
                    and not result.get("notModified") and (query, offset) == (self.search.get_text(), self.offset)):
                self.render(result)
            refresh_pending()

        def failed():
            self.gallery_retry = True
            refresh_pending()

        fields = {"query": query, "offset": offset}
        if conditional and self.revision:
            fields["revision"] = self.revision
        self.run(self.gallery_key, "gallery", done, failed, **fields)

    def render(self, result):
        self.revision = result.get("revision", "")
        if self.destination is None or self.destination != result["directory"]:
            self.destination = result["directory"]
            self.directory.set_text(self.destination)
        self.summary.set_text(self.t("{count} archive records · {size} total file size", count=result["count"],
                                     size=GLib.format_size(result["bytes"])))
        self.offset, self.matches = result["offset"], result["matching"]
        entries = result.get("entries", [])
        if entries != self.entries:
            selected = self.selected()
            identity = selected[0] if selected is not None else None
            self.rows.clear()
            for row in entries:
                index = self.rows.append([row["id"], row["name"], SOURCES[row["source"]], GLib.format_size(row["bytes"]),
                                          row["previewable"], row["path"]])
                if row["id"] == identity:
                    self.view.get_selection().select_iter(index)
            self.entries = entries
        self.update_actions()

    def selected(self):
        model, index = self.view.get_selection().get_selected()
        return model[index] if index is not None else None

    def update_actions(self):
        if not hasattr(self, "view"):
            return
        idle = self.write_key not in self.window.busy
        ready = self.destination is not None and self.directory.get_text().strip() == self.destination
        self.directory.set_sensitive(idle)
        preview_idle = self.preview_key not in self.window.busy
        self.save.set_sensitive(idle and preview_idle and bool(self.directory.get_text().strip()) and not ready)
        self.recover.set_sensitive(idle and ready)
        self.choose.set_sensitive(idle)
        self.source.set_sensitive(idle)
        self.inspect.set_sensitive(idle and ready and self.folder is not None)
        self.backup.set_sensitive(idle and ready and self.folder is not None)
        self.switch_wechat.set_visible(self.wechat_conflict and self.source.get_active_id() == "wechat")
        self.switch_wechat.set_sensitive(idle and ready)
        self.prev.set_sensitive(self.offset > 0)
        self.next.set_sensitive(self.offset + PAGE_SIZE < self.matches)
        self.prev.set_visible(self.matches > PAGE_SIZE)
        self.next.set_visible(self.matches > PAGE_SIZE)
        selected = self.selected()
        self.preview.set_sensitive(ready and selected is not None and selected[4] and preview_idle)

    def show_message(self, text):
        self.message.set_text(text)
        self.message.set_visible(bool(text))

    def run(self, key, action, done, failure=None, **fields):
        def failed(error):
            if self.active:
                code = getattr(error, "code", "")
                if action in ("backup", "wechatSwitch"):
                    self.wechat_conflict = (code == "archive_wechat_bound" or
                                            action == "wechatSwitch" and code == "archive_wechat_busy")
                self.show_message(self.t(ERRORS.get(code, "Archive operation failed.")))
                self.update_actions()
            if failure:
                failure()
        self.window._job(key, lambda: self.window.service.archive(self.connection, action, **fields), done, failed)

    def configure(self):
        self.mutate("configure", directory=self.directory.get_text())

    def confirm_wechat_switch(self):
        directory = self.destination
        details = self.t("Future WeChat backups from this computer will use the server folder “{folder}” on this connection. Existing archived files stay where they are.",
                         folder=directory)
        if self.window._message("Switch WeChat backup here?", details, confirm=True):
            self.mutate("wechatSwitch", directory=directory)

    def mutate(self, action, **fields):
        if self.write_key in self.window.busy:
            return
        self.writing = action
        self.wechat_conflict = False
        progress = {"backup": "Backing up files… You can preview completed backups.",
                    "inspect": "Finding backup candidates…", "rebuild": "Reading archive manifests on the server…",
                    "configure": "Saving archive folder…", "wechatSwitch": "Switching WeChat backup destination…"}
        self.show_message(self.t(progress[action]))
        if action in ("backup", "inspect"):
            fields.update(source=self.source.get_active_id(), folder=self.folder)

        def done(result):
            self.writing = None
            if not self.active:
                return
            if action == "configure":
                self.render(result)
                self.show_message("")
            elif action == "wechatSwitch":
                self.show_message(self.t("Future WeChat backups from this computer will use this folder."))
            elif action == "inspect":
                self.show_message(self.t("{count} backup candidates · {size}", count=result["count"], size=GLib.format_size(result["bytes"])))
            else:
                label = ("{added} newly archived · {unchanged} unchanged · {skipped} skipped" if action == "backup" else
                         "Recovered {added} gallery entries from server manifests · {skipped} skipped")
                self.show_message(self.t(label, **result))
            self.refresh()
            self.update_actions()

        def failed():
            self.writing = None
            self.refresh()

        self.run(self.write_key, action, done, failed, **fields)
        self.update_actions()

    def open_preview(self):
        if not self.preview.get_sensitive():
            return

        def done(result):
            try:
                Gio.AppInfo.launch_default_for_uri(Path(result["preview"]).as_uri(), None)
            except GLib.Error:
                if self.active:
                    self.show_message(self.t("No desktop viewer could open this file."))
            self.update_actions()

        self.run(self.preview_key, "preview", done, id=self.selected()[0])
        self.update_actions()
