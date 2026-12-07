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
@define-color harbor_fg #233932;
@define-color harbor_surface #fbf8ef;
@define-color harbor_bg #f1eee2;
@define-color harbor_muted #53655c;
@define-color harbor_accent #236c58;
@define-color harbor_border #b8bdb0;
@define-color harbor_copper #974221;
"""
DARK = b"""
@define-color harbor_fg #e6e9e1;
@define-color harbor_surface #1d302c;
@define-color harbor_bg #172724;
@define-color harbor_muted #a9b6ad;
@define-color harbor_accent #65bba5;
@define-color harbor_border #52615b;
@define-color harbor_copper #f09a7a;
"""
RULES = b"""
.harbor-window, dialog.background { background: @harbor_bg; color: @harbor_fg; }
headerbar.harbor { background: #142220; color: #e6e9e1; border: 0; border-bottom: 1px solid #52615b;
    box-shadow: none; padding: 2px 12px; min-height: 38px; }
headerbar.harbor label.title { color: #e6e9e1; }
headerbar.harbor button { background: transparent; border-color: transparent; color: #e6e9e1; box-shadow: none; }
.harbor-window button, dialog button { border-radius: 8px; }
.harbor-window button:disabled, dialog button:disabled { opacity: 0.6; }
.sidebar { background: #142220; border-right: 1px solid #52615b; }
.sidebar list, .sidebar viewport { background: transparent; }
.coast-banner { background-color: #223733; background-size: cover; background-position: 78% 35%;
    border-bottom: 1px solid #52615b; }
.brand-name { font-family: "Instrument Serif", "Noto Serif", Georgia, serif; font-style: italic; font-size: 22pt;
    color: #fff4d9; margin: 0 14px 8px; }
.sidebar-heading { color: #abb9b0; font-size: 9pt; font-weight: 600; }
.sidebar row { padding: 8px; margin: 1px 7px; border-radius: 9px; border: 1px solid transparent; color: #e6e9e1; }
.sidebar row:selected { background: #1d302c; border-color: #52615b; }
.sidebar row:hover { background: #263d38; }
.sidebar .caption { color: #acbab2; }
button.sidebar-add { color: #d7e0d8; background: transparent; box-shadow: none; border: 1px solid transparent; padding: 6px 9px; }
button.sidebar-add:hover, button.sidebar-add:focus { background: #263d38; }
button.new-connection { border: 1px dashed #75867b; }
.connection-dot { color: #65bba5; font-size: 9pt; margin-top: 2px; }
.connection-dot.idle { color: #a9b6ad; }
.connection-dot.warning { color: #f09a7a; }
.count-badge { background: #48332a; color: #ffb090; border: 1px solid #97644e; border-radius: 12px; padding: 0 5px; font-size: 9pt; }
.workspace, .workspace viewport { background: @harbor_bg; }
.headline, .section-title { font-family: "Noto Serif CJK SC", "Noto Serif", Georgia, serif; font-weight: normal; color: @harbor_fg; }
.headline { font-size: 22pt; }
.compact .headline { font-size: 18pt; }
.section-title { font-size: 13pt; }
.muted, .caption, .path { color: @harbor_muted; }
.path { font-family: monospace; font-size: 9pt; }
.caption { font-size: 9pt; }
.row-title { font-weight: 600; }
.proto-tile, .disc, .pill { background: alpha(@harbor_accent, 0.13); color: @harbor_accent; border-radius: 9px; }
.proto-tile.idle, .disc.idle, .pill.idle { color: @harbor_muted; background: alpha(@harbor_fg, 0.08); }
.proto-tile.warning, .disc.warning, .pill.warning { color: @harbor_copper; background: alpha(@harbor_copper, 0.15); }
.link-label { color: @harbor_accent; font-weight: 600; }
.pill { border-radius: 20px; padding: 4px 8px; font-size: 9pt; }
.card, .choice, .status-card, .metric-group, notebook.harbor-pages > stack {
    background: @harbor_surface; color: @harbor_fg; border: 1px solid @harbor_border; border-radius: 12px; }
.harbor-window button.choice { padding: 14px; box-shadow: none; }
button.choice:hover, button.choice:focus { border-color: @harbor_accent; }
.status-card { padding: 11px 14px; }
.status-card.warning, .notice { background: mix(@harbor_bg, #d96b43, 0.12); border: 1px solid mix(@harbor_bg, #d96b43, 0.66); }
.notice { border-radius: 9px; padding: 8px; }
.metric-group { padding: 10px 12px; }
.compact .metric-group { padding: 8px; }
.group-title { color: @harbor_muted; font-size: 9pt; font-weight: 600; }
.metric { padding: 2px 2px 0 0; }
.metric-number { color: @harbor_fg; font-weight: bold; font-size: 15pt; font-feature-settings: "tnum"; }
.compact .metric-number { font-size: 12pt; }
.state-badge { font-size: 9pt; border-radius: 12px; padding: 3px 8px; color: @harbor_accent; background: alpha(@harbor_accent, 0.13); }
.state-badge.warning { color: @harbor_copper; background: alpha(@harbor_copper, 0.14); }
.workspace button, dialog button { background: @harbor_surface; border: 1px solid @harbor_border; color: @harbor_fg; box-shadow: none; }
.workspace button:hover, dialog button:hover { background: mix(@harbor_surface, @harbor_fg, 0.07); }
.workspace button.suggested-action, dialog button.suggested-action {
    background: linear-gradient(135deg, #6bc1aa, #44a88d); color: #10241d; border-color: #438c77; font-weight: 600; }
.workspace button.suggested-action:hover, dialog button.suggested-action:hover { background: #7dceb6; }
notebook.harbor-pages { background: transparent; border: none; }
notebook.harbor-pages > header { background: transparent; padding: 0 0 5px; border: none; box-shadow: none; }
notebook.harbor-pages > header tab { padding: 4px 8px; margin-right: 6px; border: 0; border-bottom: 2px solid transparent;
    box-shadow: none; color: @harbor_muted; }
notebook.harbor-pages > header tab:checked { color: @harbor_fg; font-weight: 600; border-bottom-color: @harbor_accent; }
.harbor-pages treeview.view, .harbor-pages list, .harbor-pages viewport { background: @harbor_surface; color: @harbor_fg; }
.harbor-pages treeview.view:selected { color: @harbor_fg; background: mix(@harbor_surface, @harbor_accent, 0.22); }
.harbor-pages treeview.view header button { color: @harbor_muted; background: @harbor_surface; border: none; border-bottom: 1px solid @harbor_border; box-shadow: none; }
.harbor-pages progressbar trough { min-height: 4px; border-radius: 2px; background: alpha(@harbor_fg, 0.10); border: none; }
.harbor-pages progressbar progress { min-height: 4px; border-radius: 2px; background: @harbor_accent; border: none; }
dialog entry, dialog combobox button { border-radius: 6px; }
.dialog-card { padding: 14px; }
.offline-card { padding: 8px 12px; }
"""


def install_theme():
    settings = Gtk.Settings.get_default()
    screen = Gdk.Screen.get_default()
    provider = Gtk.CssProvider()
    probe = Gtk.Label()
    art = Path(__file__).with_name("harbor-coast.jpg")
    banner = b""
    if art.is_file():
        banner = ('.coast-banner { background-image: linear-gradient(to bottom, '
                  'rgba(16,31,28,0.03), rgba(16,31,28,0.66)), '
                  f'url("{art.resolve().as_uri()}"); }}').encode()


    def refresh():
        # Named dark themes do not necessarily set gtk-application-prefer-dark-theme.
        found, color = probe.get_style_context().lookup_color("theme_bg_color")
        dark = settings.get_property("gtk-application-prefer-dark-theme")
        if found:
            dark = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue < 0.5
        provider.load_from_data((DARK if dark else LIGHT) + RULES + banner)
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
