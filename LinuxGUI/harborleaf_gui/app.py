"""Harborleaf's GTK desktop application."""
from __future__ import annotations

import locale
import os
import re
import tempfile
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path, PurePosixPath

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango

from . import conflicts, image_review
from .archive import ArchivePage
from .appearance import APP_ICON, PROTOCOLS, icon_tile, install_theme, set_tone, status_appearance, style
from .backend import Connection, ProfileStore, Service, ServiceError, filesystem_path, save_json
from .dialogs import ConnectionDialog, preferences, show_draft, text_view, wrap
from .translations import ERRORS, resolved, translate

APP_ID = "com.sigurd.harborleaf.linux"
BADGES = {
    "ready": "Downloaded", "downloading": "Downloading", "online": "Online Only",
    "pending": "Waiting to Upload", "conflict": "Both Versions Changed", "error": "Upload Failed",
}
BADGE_ICONS = {"ready": "emblem-default-symbolic", "pending": "emblem-synchronizing-symbolic",
               "downloading": "folder-download-symbolic", "conflict": "dialog-warning-symbolic", "error": "dialog-error-symbolic"}
TRANSFERS = {
    "queued": "Waiting to Upload", "uploading": "Uploading", "verify": "Verifying Server Result",
    "retry": "Waiting to Upload", "error": "Upload Failed", "conflict": "Both Versions Changed", "download": "Downloading",
}
FILE_ACTIONS = (
    ("Download for Offline Use", "pin"), ("Stop Keeping Offline", "unpin"),
    ("Free Up Space", "evict"), ("Sync Now", "sync"), ("Delete Permanently…", "delete"),
)
RESOLUTIONS = (
    ("Keep Both", "keepBoth"), ("Keep Server Version", "keepRemote"), ("Keep Local Version…", "keepLocal"),
)
def button(label, callback, primary=False):
    item = Gtk.Button(label=label)
    item.connect("clicked", lambda _: callback())
    return style(item, "suggested-action") if primary else item


def icon_button(icon, tooltip, callback):
    item = Gtk.Button.new_from_icon_name(icon, Gtk.IconSize.BUTTON)
    item.set_tooltip_text(tooltip)
    item.get_accessible().set_name(tooltip)
    item.connect("clicked", lambda _: callback())
    return item


def scrolled(child):
    container = Gtk.ScrolledWindow()
    container.add(child)
    return container


class MainWindow(Gtk.ApplicationWindow):
    def __init__(self, application, store, service, help_dir):
        super().__init__(application=application, title="Harborleaf")
        self.app, self.store, self.service, self.help_dir = application, store, service, Path(help_dir)
        self.set_default_size(1090, 720)
        self.set_size_request(860, 600)
        style(self, "harbor-window")
        self.set_icon_from_file(str(APP_ICON))
        self.connections = store.load()
        self.pref = store.preferences()
        self.selected = self.connections[0].id if self.connections else None
        self.relative = ""
        self.busy = set()
        self.snapshots = {}
        self.mounted = set()
        self.executor = ThreadPoolExecutor(max_workers=4)
        self.polling = False
        self.page_poll_requested = False
        self.closed = False
        self.open_connection_dialog = None
        header = Gtk.HeaderBar(title="Harborleaf", show_close_button=True)
        style(header, "harbor")
        header.set_decoration_layout("close,minimize,maximize:")
        self.help_button = icon_button("help-browser-symbolic", self.t("Help"), self.help)
        header.pack_end(self.help_button)
        self.set_titlebar(header)
        self.connect("delete-event", self._on_close)
        self.rebuild()
        self.timer = GLib.timeout_add_seconds(2, self.poll)
        self.poll()
        for connection in self.connections:
            if connection.auto_connect:
                GLib.idle_add(self._auto_connect, connection)

    def t(self, message, **values):
        return translate(self.pref["language"], message, **values)

    def _selected(self):
        return next((item for item in self.connections if item.id == self.selected), None)

    def _text(self, value, kind=None):
        item = wrap(self.t(value))
        return style(item, kind) if kind else item

    def rebuild(self):
        if child := self.get_child():
            self.remove(child)
        self.help_button.set_tooltip_text(self.t("Help"))
        self.help_button.get_accessible().set_name(self.t("Help"))

        shell = Gtk.Box()
        side = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6), "sidebar")
        side.set_size_request(212, -1)
        shell.pack_start(side, False, False, 0)
        banner = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL), "coast-banner")
        banner.set_size_request(-1, 110)
        brand = style(Gtk.Label(label="Harborleaf", xalign=0), "brand-name")
        banner.pack_end(brand, False, False, 0)
        side.pack_start(banner, False, False, 0)
        heading = self._text("Connections", "sidebar-heading")
        heading.set_margin_start(16)
        heading.set_margin_top(16)
        side.pack_start(heading, False, False, 0)
        self.connection_list = Gtk.ListBox()
        self.connection_list.connect("row-selected", self._select_connection)
        connections = scrolled(self.connection_list)
        connections.set_propagate_natural_height(True)
        connections.set_max_content_height(270)
        side.pack_start(connections, False, True, 0)

        def navigation(label, icon, callback):
            control = style(Gtk.Button(), "sidebar-add")
            content = Gtk.Box(spacing=10)
            content.pack_start(Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.MENU), False, False, 0)
            content.pack_start(Gtk.Label(label=self.t(label), xalign=0), True, True, 0)
            control.add(content)
            control.set_margin_start(8)
            control.set_margin_end(8)
            control.get_accessible().set_name(self.t(label))
            control.set_tooltip_text(self.t(label))
            control.connect("clicked", lambda _: callback())
            return control

        self.new_button = navigation("New Connection", "list-add-symbolic", self.add_connection)
        style(self.new_button, "new-connection")
        side.pack_start(self.new_button, False, False, 0)
        self.conflicts_button = navigation("Conflicts", "dialog-warning-symbolic",
                                           lambda: self.pages.set_current_page(2))
        side.pack_start(self.conflicts_button, False, False, 0)
        self.settings_button = navigation("Settings", "preferences-system-symbolic", self.settings)
        self.settings_button.set_margin_bottom(8)
        side.pack_end(self.settings_button, False, False, 0)
        side.pack_end(Gtk.Separator(), False, False, 0)

        region = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=22), "workspace")
        shell.pack_start(region, True, True, 0)
        self.body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        region.pack_start(self.body, True, True, 0)
        region.connect("size-allocate", self._size_detail)
        self.feedback = self._text("", "muted")
        self.feedback.set_no_show_all(True)
        self.feedback.connect("notify::label", lambda label, _: label.set_visible(bool(label.get_text())))
        region.pack_start(self.feedback, False, False, 0)
        self.add(shell)
        self._refresh_sidebar()
        self._show_connection()
        self.show_all()

    def _size_detail(self, region, allocation):
        width = allocation.width - 2 * region.get_border_width()
        margin = max(0, (width - 800) // 2)
        self.body.set_margin_start(margin)
        self.body.set_margin_end(margin)
        context = self.body.get_style_context()
        if width < 660:
            context.add_class("compact")
        else:
            context.remove_class("compact")

    def _refresh_sidebar(self):
        self.connection_list.handler_block_by_func(self._select_connection)
        for row in self.connection_list.get_children():
            self.connection_list.remove(row)
        self.sidebar_items = {}
        self.protocols = {}
        for connection in self.connections:
            try:
                remote = self.service.credentials(connection).get("remote") or {}
                kind = remote.get("kind")
                if kind == "ftp" and remote.get("options", {}).get("explicit_tls") == "true":
                    kind = "ftps"
            except (OSError, ValueError, TypeError, ServiceError):
                kind = None
            protocol, icon = PROTOCOLS.get(kind, ("", "folder-remote-symbolic"))
            self.protocols[connection.id] = (protocol, icon)
            row_box = Gtk.Box(spacing=10)
            tile = style(Gtk.Label(label="●", valign=Gtk.Align.START), "connection-dot")
            row_box.pack_start(tile, False, False, 0)
            names = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            label = style(Gtk.Label(label=connection.name, xalign=0, ellipsize=Pango.EllipsizeMode.END), "row-title")
            label.set_max_width_chars(17)
            label.set_tooltip_text(connection.name)
            names.pack_start(label, False, False, 0)
            status = style(Gtk.Label(xalign=0), "caption")
            meta = Gtk.Box(spacing=3)
            if protocol:
                meta.pack_start(style(Gtk.Label(label=protocol + " ·"), "caption"), False, False, 0)
            meta.pack_start(status, False, False, 0)
            names.pack_start(meta, False, False, 0)
            row_box.pack_start(names, True, True, 0)
            count = style(Gtk.Label(valign=Gtk.Align.CENTER), "count-badge")
            count.set_no_show_all(True)
            row_box.pack_end(count, False, False, 0)
            self.sidebar_items[connection.id] = (tile, status, count)
            row = Gtk.ListBoxRow()
            row.connection_id = connection.id
            row.add(row_box)
            self.connection_list.add(row)
            if row.connection_id == self.selected:
                self.connection_list.select_row(row)
        self._update_sidebar_status()
        self.connection_list.show_all()
        self.connection_list.handler_unblock_by_func(self._select_connection)

    def _update_sidebar_status(self):
        for identity, (tile, label, count) in self.sidebar_items.items():
            snapshot = self.snapshots.get(identity, {})
            status, tone, _ = status_appearance(identity, self.mounted, snapshot, self.busy)
            label.set_text(self.t(status))
            waiting = snapshot.get("queued", 0) + snapshot.get("uploading", 0)
            count.set_text(str(waiting) if waiting else "")
            count.set_visible(bool(waiting))
            set_tone(tile, tone)

    def _welcome(self):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14, valign=Gtk.Align.CENTER)
        mark = Gtk.Image.new_from_pixbuf(self.get_icon().scale_simple(76, 76, GdkPixbuf.InterpType.BILINEAR))
        page.pack_start(mark, False, False, 0)
        for text, kind in (("Open server files in your file manager", "headline"),
                           ("Add a connection, connect to the server, then open and edit files as usual.", "muted")):
            label = self._text(text, kind)
            label.set_justify(Gtk.Justification.CENTER)
            label.set_xalign(0.5)
            page.pack_start(label, False, False, 0)
        prompt = self._text("Which kind of server do you use?", "section-title")
        prompt.set_xalign(0.5)
        prompt.set_margin_top(18)
        page.pack_start(prompt, False, False, 0)
        cards = Gtk.Box(spacing=12, homogeneous=True)
        for kind, title, detail in (
            ("webdav", "WebDAV", "For cloud drives and NAS devices with a WebDAV address."),
            ("ftp", "FTP / FTPS", "For file servers using FTP or FTP over TLS."),
            ("sftp", "SFTP", "For SSH servers, including aliases you use in Terminal."),
        ):
            card = style(Gtk.Button(), "choice")
            card.get_accessible().set_name(self.t("New Connection") + " · " + title)
            card.connect("clicked", lambda _, protocol=kind: self.add_connection(protocol))
            column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
            column.pack_start(icon_tile(PROTOCOLS[kind][1], 38), False, False, 0)
            column.pack_start(self._text(title, "section-title"), False, False, 0)
            description = self._text(detail, "muted")
            description.set_max_width_chars(20)
            description.set_yalign(0)
            column.pack_start(description, True, True, 0)
            column.pack_end(self._text("Add connection →", "link-label"), False, False, 0)
            card.add(column)
            cards.pack_start(card, True, True, 0)
        page.pack_start(cards, False, False, 0)
        self.body.pack_start(page, True, True, 0)

    def _select_connection(self, _list, row):
        if row is None:
            return
        self.selected, self.relative = row.connection_id, ""
        self._show_connection()
        self.poll()

    def _show_connection(self):
        for child in self.body.get_children():
            self.body.remove(child)
        connection = self._selected()
        self.conflicts_button.set_sensitive(connection is not None)
        if connection is None:
            self._welcome()
            self.body.show_all()
            return
        bar = Gtk.Box(spacing=12)
        protocol, _ = self.protocols[connection.id]
        names = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3, valign=Gtk.Align.CENTER)
        title = style(Gtk.Label(label=connection.name, xalign=0, ellipsize=Pango.EllipsizeMode.END), "headline")
        title.set_tooltip_text(connection.name)
        names.pack_start(title, False, False, 0)
        subtitle = " · ".join(filter(None, (protocol, str(connection.mount))))
        path = style(Gtk.Label(label=subtitle, xalign=0, ellipsize=Pango.EllipsizeMode.MIDDLE), "path")
        path.set_tooltip_text(subtitle)
        names.pack_start(path, False, False, 0)
        bar.pack_start(names, True, True, 0)
        self.connection_status = style(Gtk.Label(valign=Gtk.Align.CENTER), "pill")
        self.pause_button = button("", lambda: self.toggle_pause(connection))
        self.pause_button.set_no_show_all(True)
        self.pause_button.set_valign(Gtk.Align.CENTER)
        bar.pack_start(self.pause_button, False, False, 0)
        more = Gtk.MenuButton(image=Gtk.Image.new_from_icon_name("view-more-symbolic", Gtk.IconSize.BUTTON))
        more.set_tooltip_text(self.t("Connection Settings"))
        more.set_popup(self._menu([
            ("Edit Connection", lambda: self.edit_connection(connection)),
            ("Show Service Log", lambda: self.log(connection)),
            ("Remove Connection", lambda: self.remove_connection(connection)),
        ]))
        self.disconnect_button = icon_button("media-eject-symbolic", self.t("Disconnect"), lambda: self.toggle_connection(connection))
        self.disconnect_button.set_no_show_all(True)
        self.disconnect_button.set_valign(Gtk.Align.CENTER)
        bar.pack_start(style(self.disconnect_button, "tool"), False, False, 0)
        more.set_valign(Gtk.Align.CENTER)
        more.get_accessible().set_name(self.t("Connection Settings"))
        bar.pack_end(style(more, "tool"), False, False, 0)
        self.connect_button = button("", lambda: self.toggle_connection(connection), primary=True)
        self.open_button = button(self.t("Open in File Manager"), lambda: self.open_file(connection, ""), primary=True)
        for control in (self.connect_button, self.open_button):
            control.set_no_show_all(True)
            control.set_valign(Gtk.Align.CENTER)
            bar.pack_start(control, False, False, 0)
        self.body.pack_start(bar, False, False, 0)

        self.status_card = style(Gtk.Box(spacing=12), "status-card")
        self.status_icon = style(Gtk.Image(valign=Gtk.Align.CENTER), "disc")
        self.status_icon.set_size_request(42, 42)
        self.status_card.pack_start(self.status_icon, False, False, 0)
        status_text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3, valign=Gtk.Align.CENTER)
        self.status_title = self._text("", "section-title")
        self.status_detail = self._text("", "muted")
        self.status_detail.set_no_show_all(True)
        status_text.pack_start(self.status_title, False, False, 0)
        status_text.pack_start(self.status_detail, False, False, 0)
        self.status_card.pack_start(status_text, True, True, 0)
        self.status_card.pack_end(self.connection_status, False, False, 0)
        self.body.pack_start(self.status_card, False, False, 0)

        self.metric_bar = Gtk.Box(spacing=10, homogeneous=True)
        self.metric_bar.set_no_show_all(True)
        self.metrics = {}
        for heading, descriptions in (
            ("Locally Pending Work", ("Pending", "Needs Attention", "Local Storage")),
            ("Transfer Progress", ("Uploading", "Transfer Speed", "Transferred")),
        ):
            group = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6), "metric-group")
            group.pack_start(self._text(heading, "group-title"), False, False, 0)
            tiles = Gtk.Box(homogeneous=True, spacing=5)
            for description in descriptions:
                tile = style(Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2), "metric")
                value = Gtk.Label(xalign=0, ellipsize=Pango.EllipsizeMode.END)
                self.metrics[description] = style(value, "metric-number")
                tile.pack_start(value, False, False, 0)
                tile.pack_start(self._text(description, "caption"), False, False, 0)
                tiles.pack_start(tile, True, True, 0)
            group.pack_start(tiles, False, False, 0)
            self.metric_bar.pack_start(group, True, True, 0)
            group.show_all()
        self.body.pack_start(self.metric_bar, False, False, 0)

        self.recovery_bar = style(Gtk.Box(spacing=8), "notice")
        self.recovery_bar.pack_start(self._text("Server identity changed. Downloads are available, but syncing is paused."),
                                     True, True, 0)
        self.recovery_bar.pack_end(button(self.t("Verify Shared Folder…"), lambda: self.verify(connection)), False, False, 0)
        self.recovery_bar.pack_end(button(self.t("Export Pending Changes…"), lambda: self.export(connection)), False, False, 0)
        self.recovery_bar.set_no_show_all(True)
        self.body.pack_start(self.recovery_bar, False, False, 0)

        self.pages = style(Gtk.Notebook(), "harbor-pages")
        self._files_tab(connection)
        self._transfer_tab(connection)
        self._conflict_tab(connection)
        self.archive_page = None
        if not self._read_only(connection):
            self.archive_page = ArchivePage(self, connection)
            self.pages.append_page(self.archive_page, Gtk.Label(label=self.t("Attachment Archive")))
        self.pages.connect("switch-page", self._connection_page_changed)
        self.body.pack_start(self.pages, True, True, 0)
        offline = style(style(Gtk.Box(spacing=10), "card"), "offline-card")
        offline.pack_start(Gtk.Image.new_from_icon_name("folder-download-symbolic", Gtk.IconSize.BUTTON), False, False, 0)
        self.offline_summary = self._text("")
        offline.pack_start(self.offline_summary, True, True, 0)
        offline.pack_end(button(self.t("Files"), lambda: self.pages.set_current_page(0)), False, False, 0)
        offline.show_all()
        offline.set_no_show_all(True)
        self.offline_card = offline
        self.body.pack_end(offline, False, False, 0)
        self.recovery_bar.foreach(lambda child: child.show_all())
        self.body.show_all()
        self.pages.set_current_page(1)
        self._display_snapshot(connection)

    def _menu(self, actions):
        menu = Gtk.Menu()
        for label, callback in actions:
            entry = Gtk.MenuItem(label=self.t(label))
            entry.connect("activate", lambda _item, function=callback: function())
            menu.append(entry)
        menu.show_all()
        return menu

    def _files_tab(self, connection):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=8)
        controls = Gtk.Box(spacing=6)
        self.up_button = icon_button("go-up-symbolic", self.t("Go Up"), self.go_up)
        controls.pack_start(self.up_button, False, False, 0)
        self.breadcrumb = Gtk.Label(xalign=0, ellipsize=Pango.EllipsizeMode.MIDDLE)
        controls.pack_start(self.breadcrumb, True, True, 0)
        self.file_buttons = [
            button(self.t("Keep This Folder Offline"), lambda: self.file_action(connection, "pin", self.relative)),
            button(self.t("Upload…"), lambda: self.upload(connection)),
            icon_button("view-refresh-symbolic", self.t("Refresh"), self.poll),
        ]
        for item in self.file_buttons:
            controls.pack_start(item, False, False, 0)
        page.pack_start(controls, False, False, 0)
        self.file_store = Gtk.ListStore(str, str, str, bool)
        self.file_snapshot = None
        self.file_iters = []
        self.file_view = Gtk.TreeView(model=self.file_store)
        self.file_view.set_headers_visible(True)
        self.file_view.set_grid_lines(Gtk.TreeViewGridLines.HORIZONTAL)
        name_column = Gtk.TreeViewColumn(self.t("Name"))
        icon_cell = Gtk.CellRendererPixbuf()
        name_column.pack_start(icon_cell, False)
        name_column.add_attribute(icon_cell, "icon-name", 0)
        text_cell = Gtk.CellRendererText(ellipsize=Pango.EllipsizeMode.END, ypad=7)
        name_column.pack_start(text_cell, True)
        name_column.add_attribute(text_cell, "text", 1)
        name_column.set_expand(True)
        self.file_view.append_column(name_column)
        self.file_view.append_column(Gtk.TreeViewColumn(self.t("Status"), Gtk.CellRendererText(), text=2))
        self.file_view.connect("row-activated", self._open_row, connection)
        self.file_view.connect("button-press-event", self._file_menu, connection)
        page.pack_start(scrolled(self.file_view), True, True, 0)
        self.pages.append_page(page, Gtk.Label(label=self.t("Files")))

    def _transfer_tab(self, connection):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=8)
        controls = Gtk.Box(spacing=6)
        controls.pack_start(self._text("Transfers", "section-title"), True, True, 0)
        self.retry_button = button(self.t("Retry Uploads"), lambda: self.file_action(connection, "retry"))
        controls.pack_start(self.retry_button, False, False, 0)
        self.export_button = button(self.t("Export Pending Changes…"), lambda: self.export(connection))
        controls.pack_end(self.export_button, False, False, 0)
        page.pack_start(controls, False, False, 0)
        self.transfer_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        self.transfer_list.set_header_func(
            lambda row, previous: row.set_header(Gtk.Separator() if previous else None))
        self.transfer_empty = self._text("No transfers in progress", "muted")
        self.transfer_empty.set_xalign(0.5)
        self.transfer_empty.set_margin_top(18)
        self.transfer_list.set_placeholder(self.transfer_empty)
        self.last_transfers = None
        self.transfer_layout = None
        self.transfer_widgets = []
        page.pack_start(scrolled(self.transfer_list), True, True, 0)
        self.pages.append_page(page, Gtk.Label(label=self.t("Transfers")))

    def _draw_transfers(self, items):
        rows = [(item["path"], item["state"], item.get("bytes", 0), item.get("total"), item.get("tries", 0))
                for item in items[:100]]
        if rows == self.last_transfers:
            return
        layout = [(path, state, bool(total and state in ("uploading", "downloading", "download")))
                  for path, state, _, total, _ in rows]
        if layout == self.transfer_layout:
            for before, after, widgets in zip(self.last_transfers, rows, self.transfer_widgets):
                if before != after:
                    self._update_transfer(widgets, *after[2:])
            self.last_transfers = rows
            return
        self.last_transfers = rows
        self.transfer_layout = layout
        self.transfer_widgets = []
        for row in self.transfer_list.get_children():
            self.transfer_list.remove(row)
        for (_, _, transferred, total, attempts), (path, state, has_progress) in zip(rows, layout):
            row = Gtk.Box(spacing=10, border_width=8)
            icon = "go-up-symbolic" if state == "uploading" else "text-x-generic-symbolic"
            row.pack_start(style(Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.BUTTON), "link-label"), False, False, 0)
            info = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
            name = style(Gtk.Label(label=path, xalign=0, ellipsize=Pango.EllipsizeMode.MIDDLE), "path")
            name.set_tooltip_text(path)
            info.pack_start(name, False, False, 0)
            progress = Gtk.ProgressBar() if has_progress else None
            if progress is not None:
                progress.get_accessible().set_name(path)
                info.pack_start(progress, False, False, 0)
            detail = style(Gtk.Label(xalign=0), "caption")
            info.pack_start(detail, False, False, 0)
            widgets = (detail, progress)
            self.transfer_widgets.append(widgets)
            self._update_transfer(widgets, transferred, total, attempts)
            row.pack_start(info, True, True, 0)
            badge = self._text(TRANSFERS.get(state, state.title()), "state-badge")
            if state in ("error", "conflict", "retry"):
                style(badge, "warning")
            badge.set_valign(Gtk.Align.CENTER)
            row.pack_end(badge, False, False, 0)
            self.transfer_list.add(row)
        self.transfer_list.show_all()

    def _update_transfer(self, widgets, transferred, total, attempts):
        label, progress = widgets
        detail = self.t("Attempts: {count}", count=attempts)
        if total is not None:
            size = GLib.format_size(total)
            if progress is not None:
                progress.set_fraction(max(0.0, min(1.0, transferred / total)))
                size = GLib.format_size(transferred) + " / " + size
            detail = size + " · " + detail
        label.set_text(detail)

    def _conflict_tab(self, _connection):
        self.conflict_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE, border_width=8)
        self.conflict_list.set_header_func(
            lambda row, previous: row.set_header(Gtk.Separator() if previous else None))
        self.pages.append_page(scrolled(self.conflict_list), Gtk.Label(label=self.t("Conflicts")))
        self.last_conflicts = None

    def _display_snapshot(self, connection):
        if not hasattr(self, "metrics"):
            return
        snapshot = self.snapshots.get(connection.id, {})
        mounted = connection.id in self.mounted
        active = mounted and bool(snapshot)
        busy = connection.id in self.busy
        read_only = self._read_only(connection)
        blocked = bool(snapshot.get("identityBlocked"))
        status, tone, icon = status_appearance(connection.id, self.mounted, snapshot, self.busy)
        for widget in (self.connection_status, self.status_icon, self.status_card):
            set_tone(widget, tone)
        self.connection_status.set_text("●  " + self.t(status))
        self.status_icon.set_from_icon_name(icon, Gtk.IconSize.LARGE_TOOLBAR)
        title = self.t(status)
        detail = ""
        if status == "Connected":
            title = self.t("Connected and up to date")
            if snapshot.get("uploading"):
                title = self.t("Uploading files: {count}", count=snapshot["uploading"])
            elif snapshot.get("queued") or snapshot.get("retrying") or snapshot.get("verifying"):
                title = self.t("Waiting to Upload")
            detail = self.t("Read-Only" if read_only else "Changes saved here upload automatically.")
        elif status == "Disconnected":
            title = self.t("Ready to connect")
            detail = self.t("Connect to open this server in your file manager.")
        elif status == "Offline":
            detail = self.t("Downloaded files are available while the server is offline.")
        elif status == "Needs Attention":
            detail = self.t("Local storage is full." if snapshot.get("outOfSpace") else
                            "Review the transfer queue and any conflicting versions.")
        elif status == "Service Unavailable":
            detail = self.t("Check the service log for this connection.")
        self.status_title.set_text(title)
        self.status_detail.set_text(detail)
        self.status_detail.set_visible(bool(detail))
        self.disconnect_button.set_visible(mounted)
        self.disconnect_button.set_sensitive(not busy)
        self.connect_button.set_label(self.t("Connect"))
        self.connect_button.set_visible(not mounted)
        self.connect_button.set_sensitive(not busy)
        self.open_button.set_visible(active)
        self.open_button.set_sensitive(active and not busy)
        self.recovery_bar.set_visible(blocked)
        self.recovery_bar.set_sensitive(not busy)
        self.pause_button.set_label(self.t("Resume Sync" if snapshot.get("paused") else "Pause Sync"))
        self.pause_button.set_visible(active)
        self.pause_button.set_sensitive(active and not busy and not blocked)
        self.retry_button.set_sensitive(active and not busy and not blocked)
        self.export_button.set_sensitive(active and not busy)
        for widget in self.file_buttons:
            widget.set_sensitive(active and not busy)
        self.file_buttons[1].set_sensitive(active and not busy and not read_only and not blocked)
        self.metric_bar.set_visible(active)
        self.offline_card.set_visible(active)
        for caption, key in (("Pending", "queued"), ("Uploading", "uploading")):
            self.metrics[caption].set_text(str(snapshot.get(key, 0)))
        self.metrics["Needs Attention"].set_text(str(snapshot.get("conflicts", 0) + snapshot.get("needsAttention", 0)))
        for caption, key in (("Local Storage", "bytesUsed"), ("Transferred", "bytesTransferred"), ("Transfer Speed", "speed")):
            amount = snapshot.get(key)
            value = "—" if amount is None else GLib.format_size(int(amount))
            if key == "speed" and amount is not None:
                value += "/s"
            self.metrics[caption].set_text(value)
            self.metrics[caption].set_tooltip_text(value)
        self.offline_summary.set_text(self.t("Available offline: {ready} of {total}",
                                            ready=snapshot.get("pinReady", 0), total=snapshot.get("pinTotal", 0)))
        self.breadcrumb.set_text("/" + self.relative)
        self.up_button.set_sensitive(bool(self.relative) and active)
        items = snapshot.get("transfers") or []
        page = self.pages.get_current_page()
        if page == 1:
            self._draw_transfers(items)
        elif page == 2:
            contested = [entry for entry in items if entry["state"] == "conflict"]
            identity = (connection.id, busy, read_only, blocked, self.pref["ai_enabled"], contested)
            if identity != self.last_conflicts:
                self.last_conflicts = identity
                self._draw_conflicts(connection, contested, read_only, blocked, busy)

    def _draw_conflicts(self, connection, items, read_only, blocked, busy):
        for row in self.conflict_list.get_children():
            self.conflict_list.remove(row)
        for item in items[:100]:
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, border_width=10)
            has_images = image_review.available(item)
            path = item["conflictOriginal"]["path"] if has_images else item["path"]
            box.pack_start(style(wrap(path), "section-title"), False, False, 0)
            for key, title in (("conflictOriginal", "Server Version"), ("conflictCopy", "Version on This Computer")):
                if side := item.get(key):
                    line = Gtk.Box(spacing=6)
                    line.pack_start(self._text(title, "muted"), False, False, 0)
                    line.pack_start(Gtk.Label(label=side["path"], xalign=0, ellipsize=Pango.EllipsizeMode.MIDDLE), True, True, 0)
                    line.pack_end(icon_button("document-open-symbolic", self.t(title),
                                              lambda path=side["path"]: self.open_file(connection, path)), False, False, 0)
                    box.pack_start(line, False, False, 0)
            actions = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, column_spacing=3, row_spacing=3)
            actions.set_min_children_per_line(1)
            actions.set_max_children_per_line(5)
            if not has_images or blocked:
                for title, resolution in RESOLUTIONS:
                    if resolution == "keepBoth" and item.get("kind") == "delete":
                        continue
                    if item.get("kind") == "delete" and resolution == "keepLocal":
                        title = "Delete Server File…"
                    action = button(self.t(title), lambda current=item, choice=resolution:
                                    self.resolve(connection, current, choice))
                    action.set_sensitive(not read_only and not busy and (
                        resolution != "keepLocal" or (self._can_use_local(item) and not blocked)
                    ))
                    actions.add(action)
            if has_images:
                compare = button(self.t("Compare Images…"), lambda current=item: self.compare_images(connection, current),
                                 primary=True)
                compare.set_sensitive(not busy)
                actions.add(compare)
            elif self.pref["ai_enabled"] and not blocked and item.get("conflictOriginal") and item.get("conflictCopy"):
                merge = button(self.t("Draft a Merge…"), lambda current=item: self.ask_ai(connection, current, merge=True),
                               primary=True)
                merge.set_sensitive(not busy and not read_only)
                suggestion = button(self.t("Ask AI"), lambda current=item: self.ask_ai(connection, current, merge=False))
                suggestion.set_sensitive(not busy)
                actions.add(merge)
                actions.add(suggestion)
            box.pack_start(actions, False, False, 0)
            self.conflict_list.add(box)
        if not items:
            self.conflict_list.add(self._text("No conflicts", "muted"))
        self.conflict_list.show_all()

    @staticmethod
    def _can_use_local(item):
        copy = item.get("conflictCopy")
        return item.get("kind") == "delete" or bool(copy and copy.get("complete") and not copy.get("isDirectory"))

    def _read_only(self, connection):
        try:
            return self.service.credentials(connection).get("readOnly", False)
        except (OSError, ValueError, TypeError, ServiceError):
            return True

    def _message(self, title, details="", *, confirm=False, parent=None):
        dialog = Gtk.MessageDialog(transient_for=parent or self, modal=True,
                                   message_type=Gtk.MessageType.QUESTION if confirm else Gtk.MessageType.INFO,
                                   buttons=Gtk.ButtonsType.NONE, text=self.t(title))
        if details:
            dialog.format_secondary_text(self.t(details))
        if confirm:
            dialog.add_button(self.t("Cancel"), Gtk.ResponseType.CANCEL)
        dialog.add_button(self.t("Continue" if confirm else "Close"), Gtk.ResponseType.OK)
        result = dialog.run()
        dialog.destroy()
        return result == Gtk.ResponseType.OK

    def error(self, error):
        code = getattr(error, "code", "")
        self._message("The operation could not be completed.", ERRORS.get(code, ""))

    def _job(self, identity, operation, done=None, failed=None):
        if identity in self.busy:
            return
        self.busy.add(identity)
        self._redraw_status()
        future = self.executor.submit(operation)

        def finish():
            self.busy.discard(identity)
            if self.closed:
                return GLib.SOURCE_REMOVE
            try:
                value = future.result()
            except Exception as error:
                (failed or self.error)(error)
            else:
                if done:
                    done(value)
            self._redraw_status()
            self.poll()
            return GLib.SOURCE_REMOVE

        future.add_done_callback(lambda _: GLib.idle_add(finish))

    def _redraw_status(self):
        self._update_sidebar_status()
        if connection := self._selected():
            self._display_snapshot(connection)

    def _connection_page_changed(self, _notebook, _page, number):
        if number < 3:
            self.page_poll_requested = True
            GLib.idle_add(self._poll_visible_page)

    def _poll_visible_page(self):
        if self.page_poll_requested:
            self.poll()
        return GLib.SOURCE_REMOVE

    def poll(self):
        if self.closed:
            return GLib.SOURCE_REMOVE
        if self.polling:
            return GLib.SOURCE_CONTINUE
        self.polling = True
        current = self._selected()
        relative = self.relative
        page = self.pages.get_current_page() if current is not None and hasattr(self, "pages") else -1
        browse = page == 0
        self.page_poll_requested = False
        previous = self.snapshots.copy()
        mounts = self.mounted.copy()
        pending = self.busy.copy()
        connections = self.connections.copy()

        def gather():
            for connection in connections:
                if connection.id in pending:
                    continue
                try:
                    if self.service.is_mounted(connection):
                        mounts.add(connection.id)
                        selected = current is not None and current.id == connection.id
                        previous[connection.id] = self.service.desktop_status(
                            connection, folder=relative if selected and browse else None, transfers=selected and page in (1, 2))
                    else:
                        mounts.discard(connection.id)
                        previous.pop(connection.id, None)
                except (ServiceError, OSError, ValueError, TypeError):
                    previous.pop(connection.id, None)
            files = []
            if browse and current.id in previous and current.id not in pending:
                try:
                    files = self.service.files(current, relative)
                except (ServiceError, OSError):
                    pass
            return previous, mounts, files

        future = self.executor.submit(gather)

        def finish():
            self.polling = False
            if self.closed:
                return GLib.SOURCE_REMOVE
            try:
                snapshots, mounted, rows = future.result()
            except Exception:
                return GLib.SOURCE_REMOVE
            active_ids = {item.id for item in self.connections}
            snapshots = {key: item for key, item in snapshots.items() if key in active_ids}
            for key in self.busy:
                snapshots.pop(key, None)
                if key in self.snapshots:
                    snapshots[key] = self.snapshots[key]
                mounted.discard(key)
                if key in self.mounted:
                    mounted.add(key)
            for key, value in snapshots.items():
                self._notify(self.snapshots.get(key), value)
            self.snapshots = snapshots
            self.mounted = mounted & active_ids
            if (browse and self.pages.get_current_page() == 0 and current.id == self.selected and relative == self.relative
                    and current.id not in pending and current.id not in self.busy):
                self._show_files(rows, snapshots.get(current.id, {}).get("badges") or {})
            self._redraw_status()
            if self.page_poll_requested:
                self.poll()
            return GLib.SOURCE_REMOVE

        future.add_done_callback(lambda _: GLib.idle_add(finish))
        return GLib.SOURCE_CONTINUE

    def _notify(self, previous, current):
        if not self.pref.get("notifications") or not previous:
            return
        title = ""
        if current.get("conflicts", 0) > previous.get("conflicts", 0):
            title = "Files need attention"
        elif previous.get("queued", 0) + previous.get("uploading", 0) > 0 and not (
            current.get("queued", 0) or current.get("uploading", 0) or current.get("needsAttention", 0)
        ):
            title = "Sync finished"
        if title:
            self.app.send_notification("sync", Gio.Notification.new(self.t(title)))

    def _show_files(self, rows, badges):
        names = tuple(rows)
        prefix = self.relative + "/" if self.relative else ""
        previous = self.file_snapshot
        self.file_snapshot = (prefix, names, badges)
        if previous is not None and previous[:2] == (prefix, names):
            old = previous[2]
            if old != badges:
                for (name, directory), cursor in zip(names, self.file_iters):
                    path = prefix + name
                    badge = badges.get(path, "online")
                    if badge != old.get(path, "online"):
                        icon, label = self._file_appearance(directory, badge)
                        self.file_store.set(cursor, [0, 2], [icon, label])
            return
        selection = self.file_view.get_selection()
        selected_model, selected_iter = selection.get_selected()
        selected = selected_model[selected_iter][1] if selected_iter else None
        # Populate a detached model so a large directory triggers one view update.
        self.file_store = Gtk.ListStore(str, str, str, bool)
        self.file_iters = []
        selected_row = None
        for name, directory in names:
            icon, label = self._file_appearance(directory, badges.get(prefix + name, "online"))
            cursor = self.file_store.append((icon, name, label, directory))
            self.file_iters.append(cursor)
            if name == selected:
                selected_row = cursor
        self.file_view.set_model(self.file_store)
        if selected_row is not None:
            selection.select_iter(selected_row)

    def _file_appearance(self, directory, badge):
        icon = BADGE_ICONS.get(badge) or ("folder-symbolic" if directory else "text-x-generic-symbolic")
        return icon, self.t(BADGES.get(badge, "Online Only"))

    def _auto_connect(self, connection):
        self._job(connection.id, lambda: self.service.connect(connection))
        return GLib.SOURCE_REMOVE

    def toggle_connection(self, connection):
        if connection.id in self.mounted:
            self._job(connection.id, lambda: self.service.disconnect(connection))
        else:
            self._job(connection.id, lambda: self.service.connect(connection))

    def go_up(self):
        path = PurePosixPath(self.relative).parent
        self.relative = "" if path == PurePosixPath(".") else str(path)
        self._show_files([], {})
        self._redraw_status()
        self.page_poll_requested = True
        self.poll()

    def _open_row(self, view, path, _column, connection):
        entry = view.get_model()[path]
        relative = str(PurePosixPath(self.relative, entry[1]))
        if entry[3]:
            self.relative = relative
            self._show_files([], {})
            self._redraw_status()
            self.page_poll_requested = True
            self.poll()
        else:
            self.open_file(connection, relative)

    def _file_menu(self, view, event, connection):
        if event.button != 3 or event.window != view.get_bin_window():
            return False
        point = view.get_path_at_pos(int(event.x), int(event.y))
        if not point:
            return False
        view.set_cursor(point[0])
        model, current = view.get_selection().get_selected()
        path = str(PurePosixPath(self.relative, model[current][1]))
        choices = [(label, lambda cmd=action: self.file_action(connection, cmd, path))
                   for label, action in FILE_ACTIONS if action != "delete" or not self._read_only(connection)]
        menu = self._menu(choices)
        menu.popup_at_pointer(event)
        return True

    def open_file(self, connection, relative):
        try:
            if not self.service.is_mounted(connection):
                self._message("Connect before using this action.")
                return
            path = filesystem_path(connection.mount, relative)
            if path.resolve() != path:
                raise ServiceError("invalid")
            Gio.AppInfo.launch_default_for_uri(path.as_uri(), None)
        except (GLib.Error, ServiceError, OSError) as error:
            self.error(error)

    def file_action(self, connection, action, relative=""):
        if connection.id not in self.snapshots:
            self._message("Connect before using this action.")
            return
        args = {"path": relative}
        if action == "delete":
            if not self._message("Delete this item from the server?",
                                 "Harborleaf will sync the deletion when the server is reachable. The item will not go to the trash.",
                                 confirm=True):
                return
            args["operationID"] = str(uuid.uuid4())
        self._job(connection.id, lambda: self.service.action(connection, action, **args),
                  lambda _: self.feedback.set_text(self.t("File operation completed.")))

    def toggle_pause(self, connection):
        self.file_action(connection, "resume" if self.snapshots.get(connection.id, {}).get("paused") else "pause")

    def chooser(self, title, action, multiple=False):
        dialog = Gtk.FileChooserDialog(title=self.t(title), transient_for=self, action=action)
        dialog.add_button(self.t("Cancel"), Gtk.ResponseType.CANCEL)
        dialog.add_button(self.t("Continue"), Gtk.ResponseType.OK)
        dialog.set_select_multiple(multiple)
        paths = dialog.get_filenames() if dialog.run() == Gtk.ResponseType.OK else []
        dialog.destroy()
        return paths

    def upload(self, connection):
        files = self.chooser("Upload…", Gtk.FileChooserAction.OPEN, multiple=True)
        if not files or not self._message("Upload selected files to this folder?",
                                         "Files of the same name may be replaced. The originals stay on this computer.", confirm=True):
            return
        path = self.relative

        def operation():
            for file in files:
                self.service.action(connection, "import", path=path, source=file)

        self._job(connection.id, operation, lambda _: self.feedback.set_text(self.t("File operation completed.")))

    def export(self, connection):
        selected = self.chooser("Export Pending Changes…", Gtk.FileChooserAction.SELECT_FOLDER)
        if selected:
            self._job(connection.id, lambda: self.service.action(connection, "export", path=selected[0]),
                      lambda receipt: self.feedback.set_text(self.t("Saved local copies to {path}.",
                                                                    path=receipt["directory"])))

    def verify(self, connection):
        if not self._message("Verify that this is the same shared folder?",
                             "Harborleaf disconnects temporarily, compares downloaded files with the server, and reconnects if the check passes.",
                             confirm=True):
            return

        def operation():
            self.service.verify_directory(connection)
            self.service.connect(connection)

        self._job(connection.id, operation)

    def resolve(self, connection, item, resolution):
        if resolution == "keepLocal":
            title = ("Delete this item from the server?" if item.get("kind") == "delete"
                     else "Replace the server version with the local version?")
            if not self._message(title, "If the server file changes again before upload, Harborleaf will report a new conflict.",
                                 confirm=True):
                return

        def operation():
            latest = self.service.status(connection).get("transfers") or []
            current = next((entry for entry in latest if entry["id"] == item["id"] and entry["state"] == "conflict"), None)
            if current is None or any(current.get(key) != item.get(key) for key in ("conflictOriginal", "conflictCopy")):
                raise ServiceError("conflict_changed")
            self.service.action(connection, "resolve", operationID=item["id"], resolution=resolution)

        self._job(connection.id, operation)

    def compare_images(self, connection, item):
        def fetch():
            return self.service.action(connection, "reviewImages", operationID=item["id"])["review"]

        def unavailable(error):
            code = getattr(error, "code", "")
            if code in ("conflict_changed", "identity_changed"):
                self.error(error)
                return
            self.image_preview_unavailable(connection, item, code)

        def present(review):
            blocked = self.snapshots.get(connection.id, {}).get("identityBlocked", False)
            try:
                dialog = image_review.ImageDialog(self, self.t, item["conflictOriginal"]["path"], review,
                                                  allow_resolve=not self._read_only(connection),
                                                  allow_ai=self.pref["ai_enabled"] and not blocked)
            except (GLib.Error, KeyError, OSError, OverflowError, ValueError, TypeError):
                unavailable(ServiceError("image_unavailable"))
                return
            dialog.set_response_sensitive(dialog.local_response, not blocked)

            def respond(dialog, response):
                if response == dialog.advice_response:
                    self.ask_image_advice(dialog, review)
                    return
                choice = dialog.choices.get(response)
                if choice == "keepLocal" and not self._message(
                    "Replace the server version with the local version?",
                    "If the server file changes again before upload, Harborleaf will report a new conflict.",
                    confirm=True, parent=dialog
                ):
                    return
                if choice and connection.id in self.busy:
                    return
                dialog.destroy()
                if choice:
                    self._job(connection.id,
                              lambda: image_review.resolve(self.service, connection, item["id"], review, choice))

            dialog.connect("response", respond)
            dialog.show_all()

        self._job(connection.id, fetch, present, unavailable)

    def image_preview_unavailable(self, connection, item, code):
        dialog = Gtk.MessageDialog(transient_for=self, modal=True, message_type=Gtk.MessageType.INFO,
                                   buttons=Gtk.ButtonsType.NONE, text=self.t("Image previews are unavailable."))
        reason = self.t(ERRORS.get(code, "The service could not prepare the image previews."))
        help_text = self.t("Open the two versions in your image viewer to compare them.")
        evidence = image_review.fallback_evidence(self.t, item)
        dialog.format_secondary_text("\n\n".join((reason, evidence, help_text)))
        dialog.add_button(self.t("Decide Later"), Gtk.ResponseType.CLOSE)
        choices = {}
        blocked = self.snapshots.get(connection.id, {}).get("identityBlocked", False)
        if not self._read_only(connection):
            for response, (label, choice) in enumerate(RESOLUTIONS, 101):
                choices[response] = choice
                action = dialog.add_button(self.t(label), response)
                action.set_sensitive(choice != "keepLocal" or (self._can_use_local(item) and not blocked))
        dialog.set_default_response(Gtk.ResponseType.CLOSE)
        response = dialog.run()
        dialog.destroy()
        if response in choices:
            self.resolve(connection, item, choices[response])

    def selected_ai(self):
        provider = self.pref["provider"]
        model = self.pref.get(f"{provider}_model", "")
        name = "Claude" if provider == "claude" else "ChatGPT / Codex"
        return provider, model, f"{name} · {model}" if model else name

    def ask_image_advice(self, dialog, review):
        provider, model, name = self.selected_ai()
        language = resolved(self.pref["language"])
        if not self._message(
            self.t("Send image previews to {provider}?", provider=name),
            "Harborleaf sends previews stripped of embedded metadata, dimensions and pixel differences, "
            "plus modification and available capture or generation times. The provider receives no "
            "filenames, GPS data, or original files. You decide which version to use.",
            confirm=True, parent=dialog
        ):
            return
        response = dialog.advice_response
        dialog.set_response_sensitive(response, False)
        dialog.show_advice(self.t("Waiting for image advice…"))
        future = self.executor.submit(image_review.ask, self.service.binary, provider, review, language, model=model)

        def finish():
            if self.closed or not dialog.get_visible():
                return GLib.SOURCE_REMOVE
            dialog.set_response_sensitive(response, True)
            try:
                answer = future.result()
            except Exception as error:
                text = self.t(ERRORS.get(getattr(error, "code", ""), ERRORS["ai_failed"]))
            else:
                labels = {"keepLocal": "Keep Local Version…", "keepRemote": "Keep Server Version",
                          "undecided": "Unsure which version to keep"}
                label = self.t(labels[answer["recommendation"]])
                text = "\n".join([self.t("Image advice: {recommendation}", recommendation=label),
                                  answer["summary"], *answer["reasons"]])
            dialog.show_advice(text)
            return GLib.SOURCE_REMOVE

        future.add_done_callback(lambda _: GLib.idle_add(finish))

    def ask_ai(self, connection, item, *, merge):
        if not self.pref["ai_enabled"]:
            return
        provider, model, name = self.selected_ai()
        language = resolved(self.pref["language"])
        if not self._message(self.t("Send text from both versions to {provider}?", provider=name),
                             "Harborleaf sends text from both versions and may include the filename. "
                             "It may compare longer files in several requests. You review the reply before saving.",
                             confirm=True):
            return

        def operation():
            source = conflicts.evidence(self.service, connection, item["id"])
            return source, conflicts.ask(provider, source, language, merge=merge, model=model, binary=self.service.binary)

        def review(result):
            source, reply = result
            if merge:
                if show_draft(self, self.t, reply, source) and self._message(
                    "Replace the server version with this merge?",
                    "The version from this computer stays as a separate copy. Harborleaf checks both versions again before saving.",
                    confirm=True
                ):
                    self._job(connection.id, lambda: conflicts.save_merge(self.service, connection, source, reply),
                              lambda _: self.feedback.set_text(self.t("Merged content saved.")))
            else:
                choice, summary, notes = reply
                recommendation = next(self.t(title) for title, action in RESOLUTIONS if action == choice)
                self._message("AI Suggestion", "\n".join([recommendation, summary, *notes]))

        self._job(connection.id, operation, review)

    def add_connection(self, protocol="sftp"):
        if self.open_connection_dialog:
            self.open_connection_dialog.present()
            return
        dialog = ConnectionDialog(self, self.t, protocol)
        self.open_connection_dialog = dialog
        identity = str(uuid.uuid4())

        def close():
            self.open_connection_dialog = None
            dialog.destroy()

        def response(_, selected):
            if selected not in (Gtk.ResponseType.OK, Gtk.ResponseType.APPLY):
                if identity not in self.busy:
                    close()
                return
            options = dialog.values()
            name = options["name"].strip()
            if not name:
                dialog.result.set_text(self.t("Enter a connection name."))
                return
            directory = re.sub(r"[^\w .-]", "_", name)[:65].strip(". ") or "Harborleaf"
            mount = Path(options["mount"]) if options["mount"] else Path.home() / "Harborleaf" / f"{directory}-{identity[:8]}"
            if not mount.is_absolute() or any(existing.mount == mount for existing in self.connections):
                dialog.result.set_text(self.t(ERRORS["invalid_mount"]))
                return
            connection = Connection(identity, name, mount, options["auto_connect"])
            dialog.test.set_sensitive(False)
            dialog.save.set_sensitive(False)
            dialog.result.set_text(self.t("Working…"))

            def operation():
                if selected == Gtk.ResponseType.APPLY:
                    with tempfile.TemporaryDirectory(dir=self.store.profiles) as temporary:
                        profile = Path(temporary) / "test.json"
                        self.service.create_profile(profile, options)
                        self.service.test_profile(profile)
                else:
                    self.service.create_profile(self.store.profile(connection), options)

            def finish(_value):
                if selected == Gtk.ResponseType.APPLY:
                    dialog.result.set_text(self.t("Connection test succeeded."))
                    dialog.test.set_sensitive(True)
                    dialog.save.set_sensitive(True)
                    return
                self.connections.append(connection)
                try:
                    self.store.save(self.connections)
                except (OSError, ValueError) as error:
                    self.connections.remove(connection)
                    self.store.profile(connection).unlink(missing_ok=True)
                    failure(error)
                    return
                self.selected, self.relative = connection.id, ""
                close()
                self._refresh_sidebar()
                self._show_connection()
                if connection.auto_connect:
                    self._auto_connect(connection)

            def failure(error):
                dialog.result.set_text(self.t(ERRORS.get(getattr(error, "code", ""), "The operation could not be completed.")))
                dialog.test.set_sensitive(True)
                dialog.save.set_sensitive(True)

            self._job(identity, operation, finish, failure)

        dialog.connect("response", response)

    def edit_connection(self, connection):
        dialog = Gtk.Dialog(title=self.t("Edit Connection"), transient_for=self, modal=True)
        dialog.add_button(self.t("Cancel"), Gtk.ResponseType.CANCEL)
        dialog.add_button(self.t("Save"), Gtk.ResponseType.OK)
        name = Gtk.Entry(text=connection.name)
        auto = Gtk.CheckButton(label=self.t("Connect Automatically"), active=connection.auto_connect)
        content = dialog.get_content_area()
        content.set_border_width(16)
        content.pack_start(self._text("Name"), False, False, 0)
        content.pack_start(name, False, False, 0)
        content.pack_start(auto, False, False, 0)
        dialog.show_all()
        response = dialog.run()
        new_name = name.get_text().strip()
        auto_connect = auto.get_active()
        dialog.destroy()
        if response == Gtk.ResponseType.OK and new_name:
            updated = [replace(item, name=new_name, auto_connect=auto_connect) if item.id == connection.id else item
                       for item in self.connections]
            self._save_list(updated)

    def remove_connection(self, connection):
        try:
            archive_busy = any((connection.id, action) in self.busy for action in ("archive-write", "archive-preview"))
            if archive_busy or connection.id in self.busy or connection.id in self.snapshots or self.service.is_mounted(connection):
                self._message("The connection or an operation is still active. Disconnect it before removing it.")
                return
        except (OSError, ServiceError) as error:
            self.error(error)
            return
        if self._message("Remove this connection from the list?", "The local profile and pending files will stay on this computer.",
                         confirm=True):
            self._save_list([item for item in self.connections if item.id != connection.id])
            self.feedback.set_text(self.t("The connection has been removed from the list. Its local profile and downloads were kept."))

    def _save_list(self, after):
        try:
            self.store.save(after)
        except (OSError, ValueError) as error:
            self.error(error)
            return
        self.connections = after
        if self._selected() is None:
            self.selected = after[0].id if after else None
            self.relative = ""
        self._refresh_sidebar()
        self._show_connection()

    def log(self, connection):
        path = self.store.profiles / f"{connection.id}.log"
        data = ""
        try:
            with path.open("rb") as stream:
                stream.seek(max(0, os.fstat(stream.fileno()).st_size - 65536))
                data = stream.read(65536).decode(errors="replace")
        except OSError:
            pass
        dialog = Gtk.Dialog(title=self.t("Service Log"), transient_for=self, modal=True)
        dialog.set_default_size(760, 490)
        dialog.add_button(self.t("Close"), Gtk.ResponseType.CLOSE)
        dialog.get_content_area().pack_start(text_view(data), True, True, 0)
        dialog.show_all()
        dialog.run()
        dialog.destroy()

    def help(self):
        path = self.help_dir / ("linux-gui.md" if resolved(self.pref["language"]) == "zh-Hans" else "linux-gui.en.md")
        try:
            Gio.AppInfo.launch_default_for_uri(path.as_uri(), None)
        except GLib.Error as error:
            self.error(error)

    def settings(self):
        updated = preferences(self, self.t, self.pref, binary=self.service.binary, executor=self.executor)
        if updated:
            try:
                save_json(self.store.settings, updated)
            except OSError as error:
                self.error(error)
                return
            self.pref = updated
            self.rebuild()
            self.poll()

    def _on_close(self, *_):
        if self.busy:
            return True
        if self.mounted and not self._message(
            "Close Harborleaf? Active connections keep syncing in the background. You can disconnect them after reopening the app.",
            confirm=True
        ):
            return True
        self.closed = True
        GLib.source_remove(self.timer)
        self.executor.shutdown(wait=False, cancel_futures=True)
        return False


class Harborleaf(Gtk.Application):
    def __init__(self, store, service, directory):
        super().__init__(application_id=APP_ID)
        self.store, self.service, self.directory = store, service, directory

    def do_activate(self):
        if window := self.get_active_window():
            window.present()
            return
        install_theme()
        try:
            MainWindow(self, self.store, self.service, self.directory)
        except (OSError, ValueError, TypeError, ServiceError):
            dialog = Gtk.MessageDialog(message_type=Gtk.MessageType.ERROR, buttons=Gtk.ButtonsType.CLOSE,
                                       text="Harborleaf could not load its private connection files.")
            dialog.run()
            dialog.destroy()
            self.quit()


def main():
    try:
        locale.setlocale(locale.LC_ALL, "")
    except locale.Error:
        pass
    directory = Path(__file__).resolve().parents[1]
    binary = Path(os.environ.get("HARBORLEAF_BINARY", directory / "harborleaf")).resolve()
    home = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    if not home.is_absolute():
        raise SystemExit("XDG_CONFIG_HOME must be absolute")
    store = ProfileStore(home / "harborleaf")
    return Harborleaf(store, Service(binary, store), directory).run(None)


if __name__ == "__main__":
    raise SystemExit(main())
