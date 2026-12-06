"""GTK equivalents of Harborleaf's SwiftUI surfaces, protocol tiles and status colours."""
from pathlib import Path

from gi.repository import Gdk, GLib, Gtk

APP_ICON = Path(__file__).with_name("harborleaf.png")
PROTOCOLS = {
    "webdav": ("WebDAV", "web-browser-symbolic"),
    "ftp": ("FTP", "network-transmit-receive-symbolic"),
    "ftps": ("FTPS", "network-transmit-receive-symbolic"),
    "sftp": ("SFTP", "changes-prevent-symbolic"),
}

LIGHT = b"""
@define-color harbor_fg #222428;
@define-color harbor_surface #ffffff;
@define-color harbor_bg #f1f1f3;
"""
DARK = b"""
@define-color harbor_fg #ededf0;
@define-color harbor_surface #303034;
@define-color harbor_bg #232326;
"""
RULES = b"""
@define-color harbor_accent #0a9ea6;
@define-color harbor_border alpha(@harbor_fg, 0.10);
@define-color harbor_muted mix(@harbor_fg, @harbor_surface, 0.31);
@define-color harbor_link mix(@harbor_accent, @harbor_fg, 0.32);

.harbor-window, dialog.background { background-color: @harbor_bg; color: @harbor_fg; }
headerbar.harbor { background: @harbor_bg; color: @harbor_fg; border: 0; border-bottom: 1px solid @harbor_border;
    box-shadow: none; padding: 2px 12px; min-height: 38px; }
headerbar.harbor label.title { color: @harbor_fg; font-weight: 600; }
.harbor-window button, dialog button { border-radius: 7px; }
headerbar.harbor button, button.tool, button.sidebar-add {
    background: transparent; box-shadow: none; border: 1px solid transparent; color: @harbor_fg; }
headerbar.harbor button:hover, button.tool:hover, button.sidebar-add:hover { background: alpha(@harbor_fg, 0.08); }
.harbor-window button:disabled, dialog button:disabled { opacity: 0.55; }
.sidebar { background: mix(@harbor_bg, @harbor_fg, 0.035); border-right: 1px solid @harbor_border; }
.sidebar list, .sidebar viewport { background: transparent; }
.sidebar row { padding: 8px; margin: 1px 7px; border-radius: 9px; color: @harbor_fg; }
.sidebar row:selected { background: alpha(@harbor_fg, 0.11); color: @harbor_fg; }
.sidebar row:hover { background: alpha(@harbor_fg, 0.07); }
.sidebar-add, .sidebar-add label, .sidebar-add image, .link-label { color: @harbor_link; font-weight: 600; }
.workspace, .workspace viewport { background-color: @harbor_bg; }
.headline { font-size: 21pt; font-weight: bold; color: @harbor_fg; }
.section-title { font-size: 12pt; font-weight: 600; color: @harbor_fg; }
.muted, .caption { color: @harbor_muted; }
.caption { font-size: 9pt; }
.row-title { font-weight: 600; }
.proto-tile { background-image: linear-gradient(150deg, #20bac0, #09858d); color: white; border-radius: 12px; }
.proto-tile.small { border-radius: 8px; }
.proto-tile.idle { background-image: linear-gradient(150deg, #929aa1, #64717a); }
.proto-tile.warning { background-image: linear-gradient(150deg, #dc9a39, #ad670d); }
.card, .choice, notebook.harbor-pages > stack {
    background: @harbor_surface; color: @harbor_fg; border: 1px solid @harbor_border; border-radius: 14px; }
.harbor-window button.choice { border-radius: 16px; padding: 16px; box-shadow: 0 1px 3px alpha(black, 0.06); }
button.choice:hover, button.choice:focus { border-color: @harbor_accent; background: mix(@harbor_surface, @harbor_accent, 0.04); }
.status-card { background: mix(@harbor_bg, @harbor_accent, 0.10); border: 1px solid alpha(@harbor_accent, 0.24); border-radius: 16px; padding: 14px; }
.status-card.idle { background: mix(@harbor_surface, @harbor_fg, 0.045); border-color: @harbor_border; }
.status-card.warning, .notice { background: mix(@harbor_bg, #d58922, 0.12); border: 1px solid alpha(#d58922, 0.32); }
.notice { border-radius: 10px; padding: 9px; }
.pill, .disc { color: @harbor_link; background: alpha(@harbor_accent, 0.15); border-radius: 24px; }
.pill { font-size: 9pt; font-weight: 600; padding: 4px 9px; }
.pill.idle, .disc.idle { color: @harbor_muted; background: alpha(@harbor_fg, 0.08); }
.pill.warning, .disc.warning { color: mix(#d58922, @harbor_fg, 0.43); background: alpha(#d58922, 0.15); }
.metric { padding: 10px 7px; }
.compact .metric { padding: 9px 4px; }
.compact .metric-number { font-size: 11pt; }
.metric + .metric { border-left: 1px solid @harbor_border; }
.metric-number { font-weight: 600; font-size: 13pt; font-feature-settings: "tnum"; }
button.suggested-action { background: #08777e; color: white; border-color: transparent; box-shadow: none; }
button.suggested-action:hover { background: #096970; }
notebook.harbor-pages { background: transparent; border: none; }
notebook.harbor-pages > header { background: transparent; padding: 0 2px 7px; border: none; box-shadow: none; }
notebook.harbor-pages > header tabs { background: transparent; }
notebook.harbor-pages > header tab { padding: 4px 11px; margin-right: 4px; border: none; border-radius: 7px; box-shadow: none; color: @harbor_muted; }
notebook.harbor-pages > header tab:checked { background: alpha(@harbor_fg, 0.085); color: @harbor_fg; font-weight: 600; }
.harbor-pages treeview.view, .harbor-pages list, .harbor-pages viewport { background-color: @harbor_surface; color: @harbor_fg; }
.harbor-pages treeview.view:selected { background-color: mix(@harbor_surface, @harbor_accent, 0.22); }
.harbor-pages treeview.view header button { color: @harbor_muted; background: @harbor_surface; border: none; border-bottom: 1px solid @harbor_border; box-shadow: none; }
.harbor-pages progressbar trough { min-height: 4px; border-radius: 2px; background: alpha(@harbor_fg, 0.10); border: none; }
.harbor-pages progressbar progress { min-height: 4px; border-radius: 2px; background: @harbor_accent; border: none; }
dialog entry, dialog combobox button { border-radius: 7px; }
.dialog-card { padding: 14px; }
.offline-card { padding: 10px 14px; }
"""


def install_theme():
    settings = Gtk.Settings.get_default()
    screen = Gdk.Screen.get_default()
    provider = Gtk.CssProvider()
    probe = Gtk.Label()

    def refresh():
        # Named dark themes do not necessarily set gtk-application-prefer-dark-theme.
        found, color = probe.get_style_context().lookup_color("theme_bg_color")
        dark = settings.get_property("gtk-application-prefer-dark-theme")
        if found:
            dark = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue < 0.5
        provider.load_from_data((DARK if dark else LIGHT) + RULES)
        return GLib.SOURCE_REMOVE

    refresh()
    Gtk.StyleContext.add_provider_for_screen(screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    for prop in ("gtk-theme-name", "gtk-application-prefer-dark-theme"):
        settings.connect("notify::" + prop, lambda *_: GLib.idle_add(refresh))


def style(widget, name):
    widget.get_style_context().add_class(name)
    return widget


def icon_tile(icon, size):
    image = Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.BUTTON)
    image.set_pixel_size(round(size * 0.48))
    image.set_size_request(size, size)
    image.set_halign(Gtk.Align.START)
    image.set_valign(Gtk.Align.CENTER)
    if size <= 30:
        style(image, "small")
    return style(image, "proto-tile")


def status_appearance(connection_id, mounted, snapshot, busy):
    if connection_id in busy:
        return "Working…", "idle", "content-loading-symbolic"
    if snapshot.get("identityBlocked"):
        return "Sync Paused", "warning", "dialog-warning-symbolic"
    if snapshot.get("paused"):
        return "Sync Paused", "idle", "media-playback-pause-symbolic"
    if snapshot.get("conflicts") or snapshot.get("needsAttention") or snapshot.get("outOfSpace"):
        return "Needs Attention", "warning", "dialog-warning-symbolic"
    if connection_id not in mounted:
        return "Disconnected", "idle", "network-offline-symbolic"
    if not snapshot:
        return "Service Unavailable", "warning", "dialog-warning-symbolic"
    if not snapshot.get("online"):
        return "Offline", "idle", "network-offline-symbolic"
    icon = "go-up-symbolic" if snapshot.get("queued") or snapshot.get("uploading") else "emblem-ok-symbolic"
    return "Connected", "active", icon


def set_tone(widget, tone):
    context = widget.get_style_context()
    for variant in ("idle", "warning"):
        if tone == variant:
            context.add_class(variant)
        else:
            context.remove_class(variant)
