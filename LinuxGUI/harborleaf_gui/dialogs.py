"""Connection, preferences, and review dialogs."""
from pathlib import Path

from gi.repository import GLib, Gtk, Pango

from . import model_catalog
from .appearance import PROTOCOLS, icon_tile, style
from .backend import model_id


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
    def __init__(self, window, translate, protocol="sftp"):
        super().__init__(title=translate("New Connection"), transient_for=window, modal=True)
        self.t = translate
        self.set_default_size(600, -1)
        self.add_button(translate("Cancel"), Gtk.ResponseType.CANCEL)
        self.test = self.add_button(translate("Test Connection"), Gtk.ResponseType.APPLY)
        self.save = self.add_button(translate("Save Connection"), Gtk.ResponseType.OK)
        self.save.get_style_context().add_class("suggested-action")
        self.set_default_response(Gtk.ResponseType.OK)

        content = self.get_content_area()
        content.set_border_width(18)
        content.set_spacing(12)
        heading = Gtk.Box(spacing=12)
        self.protocol_icon = icon_tile(PROTOCOLS[protocol][1], 44)
        heading.pack_start(self.protocol_icon, False, False, 0)
        self.form_heading = style(Gtk.Label(xalign=0), "headline")
        heading.pack_start(self.form_heading, True, True, 0)
        content.pack_start(heading, False, False, 0)
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.set_propagate_natural_height(True)
        scroll.set_min_content_height(285)
        scroll.set_max_content_height(430)
        content.pack_start(scroll, True, True, 0)
        grid = Gtk.Grid(column_spacing=14, row_spacing=9)
        style(style(grid, "card"), "dialog-card")
        scroll.add(grid)
        self.protocol = Gtk.ComboBoxText()
        for kind in ("webdav", "sftp", "ftp", "ftps"):
            self.protocol.append(kind, {"webdav": "WebDAV", "sftp": "SFTP", "ftp": "FTP", "ftps": "FTPS"}[kind])
        self.protocol.set_active_id(protocol)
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
        flags = style(style(Gtk.Box(spacing=12), "card"), "dialog-card")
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
        title, icon = PROTOCOLS[kind]
        self.protocol_icon.set_from_icon_name(icon, Gtk.IconSize.BUTTON)
        self.form_heading.set_text(self.t("{protocol} connection", protocol=title))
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


class ModelSettings(Gtk.Box):
    captions = {"claude": "Claude model", "codex": "Codex model"}

    def __init__(self, translate, current, binary, executor):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.t, self.binary, self.executor = translate, binary, executor
        self.catalogs, self.pending, self.models = {}, {}, {}
        self.closed = False
        self.connect("destroy", self._close)

        self.provider = Gtk.ComboBoxText()
        self.provider.append("claude", "Claude")
        self.provider.append("codex", "ChatGPT / Codex")
        self.provider.set_active_id(current["provider"])
        self.stack = Gtk.Stack()
        for provider, caption in self.captions.items():
            chooser = Gtk.ComboBoxText.new_with_entry()
            entry = chooser.get_child()
            entry.get_accessible().set_name(translate(caption))
            chooser.get_accessible().set_name(translate(caption))
            entry.set_placeholder_text(translate("Default: Sonnet" if provider == "claude" else "Use the Codex default"))
            entry.set_text(current.get(f"{provider}_model", ""))
            chooser.connect_after("changed", self._select_model)
            entry.connect("changed", self._describe_model, provider)
            self.models[provider] = chooser
            self.stack.add_named(chooser, provider)

        fields = Gtk.Grid(column_spacing=15, row_spacing=8)
        self.cli_path = wrap("")
        self.cli_path.set_selectable(True)
        self.cli_path.set_line_wrap_mode(Pango.WrapMode.CHAR)
        path_attributes = Pango.AttrList()
        path_attributes.insert(Pango.attr_insert_hyphens_new(False))
        self.cli_path.set_attributes(path_attributes)
        self.cli_path.set_max_width_chars(45)
        pairs = list(add_fields(fields, [("AI provider", self.provider), ("Model ID", self.stack),
                                         ("CLI executable", self.cli_path)], translate))
        self.model_caption = pairs[1][0]
        self.pack_start(fields, False, False, 0)

        controls = Gtk.Box(spacing=8)
        self.refresh = Gtk.Button(label=translate("Refresh Models"))
        self.refresh.connect("clicked", lambda _: self._load(self.provider.get_active_id()))
        controls.pack_start(self.refresh, False, False, 0)
        self.status = wrap("")
        self.status.get_style_context().add_class("muted")
        controls.pack_start(self.status, True, True, 0)
        self.pack_start(controls, False, False, 0)
        self.provider.connect("changed", lambda _: self.activate())

    def _close(self, *_):
        self.closed = True
        for future in self.pending.values():
            future.cancel()

    def activate(self):
        provider = self.provider.get_active_id()
        self.stack.set_visible_child_name(provider)
        self.model_caption.set_text(self.t(self.captions[provider]))
        self.model_caption.set_mnemonic_widget(self.models[provider].get_child())
        if provider not in self.catalogs and provider not in self.pending:
            self._load(provider)
        else:
            self._show_catalog(provider)

    def values(self):
        return {f"{provider}_model": chooser.get_child().get_text().strip()
                for provider, chooser in self.models.items()}

    def focus_model(self, key):
        provider = key.removesuffix("_model")
        self.provider.set_active_id(provider)
        self.models[provider].get_child().grab_focus()

    def _load(self, provider):
        if provider in self.pending:
            return
        future = self.executor.submit(model_catalog.fetch, self.binary, provider)
        self.pending[provider] = future
        self._show_catalog(provider)

        def finish():
            if self.closed:
                return GLib.SOURCE_REMOVE
            del self.pending[provider]
            self.catalogs[provider] = future.result()
            self._populate(provider)
            if self.provider.get_active_id() == provider:
                self._show_catalog(provider)
            return GLib.SOURCE_REMOVE

        future.add_done_callback(lambda _: GLib.idle_add(finish))

    def _show_catalog(self, provider):
        catalog = self.catalogs.get(provider)
        pending = provider in self.pending
        path = catalog.executable if catalog else None
        self.cli_path.set_text(path or self.t("Checking…" if pending else "CLI not found"))
        self.cli_path.set_tooltip_text(path)
        if pending:
            status = "Loading models…"
        elif not path:
            status = "Install the CLI to load its models, or enter a model ID."
        elif catalog.models is None:
            status = "Could not load models. You can still enter a model ID."
        elif not catalog.models:
            status = "The CLI reported no models. You can still enter a model ID."
        else:
            status = "Models reported by the CLI."
        self.status.set_text(self.t(status))
        self.refresh.set_sensitive(not pending)

    def _populate(self, provider):
        chooser = self.models[provider]
        entry = chooser.get_child()
        current = entry.get_text()
        chooser.remove_all()
        for model in self.catalogs[provider].models or ():
            label = model.id if model.name == model.id else f"{model.name} ({model.id})"
            if model.is_default:
                label = self.t("{model} · CLI default", model=label)
            chooser.append(model.id, label)
        entry.set_text(current)
        self._describe_model(entry, provider)

    @staticmethod
    def _select_model(chooser):
        if identity := chooser.get_active_id():
            chooser.get_child().set_text(identity)

    def _describe_model(self, entry, provider):
        catalog = self.catalogs.get(provider)
        models = catalog.models if catalog and catalog.models else ()
        description = next((model.description for model in models if model.id == entry.get_text()), "")
        entry.set_tooltip_text(description or None)


def preferences(window, translate, current, *, binary, executor):
    dialog = Gtk.Dialog(title=translate("Settings"), transient_for=window, modal=True)
    dialog.add_button(translate("Cancel"), Gtk.ResponseType.CANCEL)
    dialog.add_button(translate("Save"), Gtk.ResponseType.OK).get_style_context().add_class("suggested-action")
    dialog.set_default_size(470, -1)
    content = dialog.get_content_area()
    content.set_border_width(18)
    content.set_spacing(12)
    content.pack_start(style(Gtk.Label(label=translate("Settings"), xalign=0), "headline"), False, False, 0)
    notebook = style(Gtk.Notebook(), "harbor-pages")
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
    model_settings = ModelSettings(translate, current, binary, executor)
    ai.pack_start(model_settings, False, False, 0)
    notebook.connect("switch-page", lambda _, _page, index: model_settings.activate() if index == ai_page else None)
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
        ids = model_settings.values()
        invalid = next((key for key, value in ids.items() if value and not model_id(value)), None)
        if invalid is None:
            break
        notebook.set_current_page(ai_page)
        error.set_text(translate("Enter a model ID such as claude-sonnet-4-6, or leave the field empty."))
        error.show()
        model_settings.focus_model(invalid)
    values = {"language": language.get_active_id(), "ai_enabled": enabled.get_active(),
              "provider": model_settings.provider.get_active_id(), "notifications": notifications.get_active(), **ids}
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
    notebook = style(Gtk.Notebook(), "harbor-pages")
    for name, text in (("Draft Merge", draft.text), ("Server Version", source.server.decode()),
                       ("Version on This Computer", source.local.decode())):
        notebook.append_page(text_view(text), Gtk.Label(label=translate(name)))
    box.pack_start(notebook, True, True, 0)
    dialog.show_all()
    response = dialog.run()
    dialog.destroy()
    return response == Gtk.ResponseType.OK
