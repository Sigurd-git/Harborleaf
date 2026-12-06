"""Connection, preferences, and review dialogs."""
from pathlib import Path

from gi.repository import Gtk

from .backend import MODEL_IDS, model_id


def wrap(text, **properties):
    label = Gtk.Label(label=text, xalign=0, **properties)
    label.set_line_wrap(True)
    return label


def add_fields(grid, fields, translate):
    for row, (caption, widget) in enumerate(fields):
        label = Gtk.Label(label=translate(caption), xalign=0)
        label.set_mnemonic_widget(widget)
        widget.set_hexpand(True)
        grid.attach(label, 0, row, 1, 1)
        grid.attach(widget, 1, row, 1, 1)
        yield label, widget


class ConnectionDialog(Gtk.Dialog):
    def __init__(self, window, translate):
        super().__init__(title=translate("New Connection"), transient_for=window, modal=True)
        self.t = translate
        self.set_default_size(600, -1)
        self.add_button(translate("Cancel"), Gtk.ResponseType.CANCEL)
        self.test = self.add_button(translate("Test Connection"), Gtk.ResponseType.APPLY)
        self.save = self.add_button(translate("Save Connection"), Gtk.ResponseType.OK)
        self.save.get_style_context().add_class("suggested-action")
        self.set_default_response(Gtk.ResponseType.OK)

        content = self.get_content_area()
        content.set_border_width(20)
        content.set_spacing(12)
        grid = Gtk.Grid(column_spacing=14, row_spacing=9)
        content.pack_start(grid, False, False, 0)
        self.protocol = Gtk.ComboBoxText()
        for kind in ("webdav", "sftp", "ftp", "ftps"):
            self.protocol.append(kind, {"webdav": "WebDAV", "sftp": "SFTP", "ftp": "FTP", "ftps": "FTPS"}[kind])
        self.protocol.set_active_id("sftp")
        self.openssh = Gtk.CheckButton(label=translate("Use This Computer’s SSH Settings"), active=True)
        self.read_only = Gtk.CheckButton(label=translate("Read-Only"))
        self.auto = Gtk.CheckButton(label=translate("Connect Automatically"))
        self.entries = {key: Gtk.Entry() for key in
                        ("name", "endpoint", "root", "user", "password", "port", "mount", "ssh_config", "key_file", "known_hosts")}
        self.entries["name"].set_activates_default(True)
        self.entries["password"].set_visibility(False)
        self.entries["port"].set_input_purpose(Gtk.InputPurpose.DIGITS)
        captions = [
            ("Name", "name"), ("Server Address", "endpoint"),
            ("Username", "user"), ("Password", "password"), ("Server Port", "port"),
            ("Server Folder", "root"), ("SSH Config File (Optional)", "ssh_config"),
            ("SSH Private Key (Optional)", "key_file"), ("known_hosts File (Optional)", "known_hosts"),
            ("Local Mount Folder (Optional)", "mount"),
        ]
        fields = [("Name", self.entries["name"]), ("Server Type", self.protocol),
                  ("", self.openssh), *((label, self.entries[key]) for label, key in captions[1:])]
        pairs = list(add_fields(grid, fields, translate))
        self.endpoint_caption = pairs[3][0]
        self.rows = {key: pair for (_, key), pair in zip(captions[1:], pairs[3:])}
        flags = Gtk.Box(spacing=12)
        flags.pack_start(self.read_only, False, False, 0)
        flags.pack_start(self.auto, False, False, 0)
        content.pack_start(flags, False, False, 0)
        self.ssh_hint = wrap(translate("Enter the SSH alias you already use in Terminal. Keys, jump hosts and existing SSH master connections are reused."))
        self.ssh_hint.get_style_context().add_class("muted")
        content.pack_start(self.ssh_hint, False, False, 0)
        self.result = wrap("")
        content.pack_start(self.result, False, False, 0)

        expandable = [self.openssh, self.ssh_hint, *(widget for pair in self.rows.values() for widget in pair)]
        for widget in expandable:
            widget.set_no_show_all(True)
        self.protocol.connect("changed", self.update)
        self.openssh.connect("toggled", self.update)
        self.show_all()
        self.update()

    def update(self, *_):
        kind = self.protocol.get_active_id()
        use_ssh = kind == "sftp" and self.openssh.get_active()
        self.openssh.set_visible(kind == "sftp")
        self.ssh_hint.set_visible(use_ssh)
        self.endpoint_caption.set_text(self.t("SSH Alias or Host" if use_ssh else "Server Address"))
        self.entries["endpoint"].set_placeholder_text("lab-server" if use_ssh else ("https://example.org/dav/" if kind == "webdav" else "files.example.org"))
        relevant = {"endpoint", "root", "mount"}
        if use_ssh:
            relevant.add("ssh_config")
        else:
            relevant.update(("user", "password"))
            if kind != "webdav":
                relevant.add("port")
            if kind == "sftp":
                relevant.update(("key_file", "known_hosts"))
        for key, pair in self.rows.items():
            for widget in pair:
                widget.set_visible(key in relevant)

    def values(self):
        kind = self.protocol.get_active_id()
        result = {"type": kind, "openssh": kind == "sftp" and self.openssh.get_active(),
                  "read_only": self.read_only.get_active(), "auto_connect": self.auto.get_active()}
        for key, entry in self.entries.items():
            value = entry.get_text() if entry.get_visible() else ""
            if key in {"ssh_config", "key_file", "known_hosts", "mount"} and value.strip():
                value = str(Path(value.strip()).expanduser())
            result[key] = value
        return result


def preferences(window, translate, current):
    dialog = Gtk.Dialog(title=translate("Settings"), transient_for=window, modal=True)
    dialog.add_button(translate("Cancel"), Gtk.ResponseType.CANCEL)
    dialog.add_button(translate("Save"), Gtk.ResponseType.OK).get_style_context().add_class("suggested-action")
    dialog.set_default_size(470, -1)
    content = dialog.get_content_area()
    content.set_border_width(18)
    notebook = Gtk.Notebook()
    content.pack_start(notebook, True, True, 0)

    def settings_page(tab):
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, border_width=16)
        notebook.append_page(page, Gtk.Label(label=translate(tab)))
        return page

    general = settings_page("General")
    language = Gtk.ComboBoxText()
    for value, title in (("system", translate("System Language")), ("en", "English"), ("zh-Hans", "简体中文")):
        language.append(value, title)
    language.set_active_id(current["language"])
    grid = Gtk.Grid(column_spacing=15)
    list(add_fields(grid, [("Language", language)], translate))
    general.pack_start(grid, False, False, 0)
    notifications = Gtk.CheckButton(label=translate("Desktop notifications"), active=current.get("notifications", False))
    general.pack_start(notifications, False, False, 0)

    ai = settings_page("AI Conflict Suggestions")
    ai_page = notebook.get_n_pages() - 1
    enabled = Gtk.CheckButton(label=translate("Enable AI for text and image conflicts"), active=current["ai_enabled"])
    ai.pack_start(enabled, False, False, 0)
    provider = Gtk.ComboBoxText()
    provider.append("claude", "Claude")
    provider.append("codex", "ChatGPT / Codex")
    provider.set_active_id(current["provider"])
    grid = Gtk.Grid(column_spacing=15, row_spacing=8)
    models = {}
    for key, presets in zip(MODEL_IDS, (("sonnet", "opus", "haiku"), ("gpt-5.4", "gpt-5.4-mini"))):
        chooser = Gtk.ComboBoxText.new_with_entry()
        for preset in presets:
            chooser.append_text(preset)
        entry = chooser.get_child()
        caption = translate("Claude model" if key == "claude_model" else "Codex model")
        entry.get_accessible().set_name(caption)
        chooser.get_accessible().set_name(caption)
        entry.set_placeholder_text(translate("Default: Sonnet" if key == "claude_model" else "Use the Codex default"))
        entry.set_text(current.get(key, ""))
        models[key] = chooser
    fields = [("AI provider", provider), ("Claude model", models["claude_model"]), ("Codex model", models["codex_model"])]
    list(add_fields(grid, fields, translate))
    ai.pack_start(grid, False, False, 0)
    error = wrap("")
    error.set_no_show_all(True)
    ai.pack_start(error, False, False, 0)
    ai.pack_start(wrap(translate("Sign in using Claude Code or Codex in a terminal. Each request asks before sending conflict content.")),
                  False, False, 0)
    dialog.show_all()
    while True:
        response = dialog.run()
        if response != Gtk.ResponseType.OK:
            dialog.destroy()
            return None
        ids = {key: chooser.get_child().get_text().strip() for key, chooser in models.items()}
        invalid = next((key for key, value in ids.items() if value and not model_id(value)), None)
        if invalid is None:
            break
        notebook.set_current_page(ai_page)
        error.set_text(translate("Enter a model ID such as claude-sonnet-4-6, or leave the field empty."))
        error.show()
        models[invalid].get_child().grab_focus()
    values = {"language": language.get_active_id(), "ai_enabled": enabled.get_active(),
              "provider": provider.get_active_id(), "notifications": notifications.get_active(), **ids}
    dialog.destroy()
    return values


def text_view(text):
    view = Gtk.TextView(editable=False, monospace=True, wrap_mode=Gtk.WrapMode.WORD_CHAR,
                        left_margin=14, right_margin=14, top_margin=14, bottom_margin=14)
    view.get_buffer().set_text(text)
    scroll = Gtk.ScrolledWindow()
    scroll.add(view)
    return scroll


def show_draft(window, translate, draft, source):
    dialog = Gtk.Dialog(title=translate("Draft Merge"), transient_for=window, modal=True)
    dialog.set_default_size(815, 595)
    dialog.add_button(translate("Cancel"), Gtk.ResponseType.CANCEL)
    dialog.add_button(translate("Use Merged Content…"), Gtk.ResponseType.OK).get_style_context().add_class("suggested-action")
    box = dialog.get_content_area()
    box.set_border_width(18)
    box.set_spacing(8)
    box.pack_start(wrap(draft.summary), False, False, 0)
    for note in draft.notes:
        if note:
            box.pack_start(wrap(note), False, False, 0)
    if draft.missing_server or draft.missing_local:
        label = translate("Original lines missing from draft. Server: {server}. Local: {local}.",
                          server=draft.missing_server, local=draft.missing_local)
    else:
        label = translate("Every nonblank line from both versions appears in the draft.")
    box.pack_start(wrap(label), False, False, 0)
    notebook = Gtk.Notebook()
    for name, text in (("Draft Merge", draft.text), ("Server Version", source.server.decode()),
                       ("Version on This Computer", source.local.decode())):
        notebook.append_page(text_view(text), Gtk.Label(label=translate(name)))
    box.pack_start(notebook, True, True, 0)
    dialog.show_all()
    response = dialog.run()
    dialog.destroy()
    return response == Gtk.ResponseType.OK
