"""Review service-generated image previews and request optional AI advice."""
from __future__ import annotations

import base64
import json
import subprocess
from datetime import datetime, timezone
from pathlib import PurePosixPath

import gi

gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf, GLib, Gtk

from .backend import ServiceError
from .conflicts import OUTPUT_LIMIT, tool_environment, tool_path
from .appearance import style
from .dialogs import wrap

VERSIONS = (("server", "Server Version"), ("local", "Version on This Computer"))
IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png"}


def available(item):
    if item.get("kind") not in ("upload", "move"):
        return False
    sides = (item.get("conflictOriginal"), item.get("conflictCopy"))
    return all(side and not side.get("isDirectory") and PurePosixPath(side["path"]).suffix.lower() in IMAGE_SUFFIXES
               for side in sides)


def resolve(service, connection, operation_id, review, choice):
    service.action(connection, "resolveImages", operationID=operation_id, resolution=choice,
                   serverSHA256=review["server"]["sha256"], localSHA256=review["local"]["sha256"])


def ask(binary, provider, review, language, *, model=""):
    executable = tool_path(provider)
    if not executable:
        raise ServiceError("ai_unavailable")
    payload = json.dumps(review).encode()
    command = [binary, "image-advice", "--provider", provider, "--tool", executable,
               "--language", "zh" if language == "zh-Hans" else "en"]
    if model:
        command.extend(("--model", model))
    try:
        result = subprocess.run(command, input=payload, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env=tool_environment(), timeout=210)
        if result.returncode or len(result.stdout) > OUTPUT_LIMIT:
            raise ServiceError("ai_failed")
        answer = json.loads(result.stdout)
    except subprocess.TimeoutExpired as cause:
        raise ServiceError("ai_timeout") from cause
    except (OSError, ValueError) as cause:
        raise ServiceError("ai_failed") from cause
    if (not isinstance(answer, dict) or answer.get("recommendation") not in ("keepLocal", "keepRemote", "undecided")
            or not isinstance(answer.get("summary"), str) or not isinstance(answer.get("reasons"), list)
            or not all(isinstance(reason, str) for reason in answer["reasons"])):
        raise ServiceError("ai_failed")
    return answer


def pixbuf(preview):
    loader = GdkPixbuf.PixbufLoader.new_with_type("png")
    loader.write(base64.b64decode(preview, validate=True))
    loader.close()
    return loader.get_pixbuf()


def preview_widget():
    image = Gtk.Image()
    scroll = Gtk.ScrolledWindow(shadow_type=Gtk.ShadowType.IN)
    scroll.add(image)
    return scroll, image


def file_modified(translate, timestamp):
    date = translate("Unavailable")
    if timestamp and timestamp > 0:
        try:
            date = datetime.fromtimestamp(timestamp, timezone.utc).isoformat(sep=" ", timespec="seconds")
        except (OverflowError, OSError, ValueError):
            pass
    return translate("File modified: {time}", time=date)


def fallback_evidence(translate, item):
    details = []
    for field, (_, title) in zip(("conflictOriginal", "conflictCopy"), VERSIONS):
        side = item[field]
        size = side.get("size")
        display_size = (GLib.format_size_full(size, GLib.FormatSizeFlags.IEC_UNITS)
                        if size is not None and size >= 0 else translate("Unavailable"))
        details.append("\n".join((
            translate(title),
            side["path"],
            translate("File size: {size}", size=display_size),
            file_modified(translate, side.get("modifiedAt")),
        )))
    return "\n\n".join(details)


def scaled(original, edge, *, nearest=False):
    width, height = original.get_width(), original.get_height()
    scale = edge / max(width, height)
    target_width, target_height = max(1, round(width * scale)), max(1, round(height * scale))
    interpolation = GdkPixbuf.InterpType.NEAREST if nearest else GdkPixbuf.InterpType.BILINEAR
    if original.get_has_alpha():
        return original.composite_color_simple(target_width, target_height, interpolation, 255, 12,
                                               0xEEEEEE, 0xCCCCCC)
    return original.scale_simple(target_width, target_height, interpolation)


def evidence_text(translate, info):
    format_name = info["format"].upper()
    dimensions = translate("{width} × {height} px · {format}", width=info["width"], height=info["height"],
                           format=format_name)
    transparency = translate("Has transparency" if info["hasTransparency"] else "Opaque")
    return "\n".join((
        f"{dimensions} · {transparency}",
        file_modified(translate, info.get("modifiedAt")),
        translate("Captured: {time}", time=info.get("capturedAt") or translate("Unavailable")),
        translate("Generated: {time}", time=info.get("generatedAt") or translate("Unavailable")),
    ))


class ImageDialog(Gtk.Dialog):
    choices = {101: "keepBoth", 102: "keepRemote", 103: "keepLocal"}
    local_response = 103
    advice_response = 104

    def __init__(self, window, translate, name, review, *, allow_resolve, allow_ai):
        originals = {key: pixbuf(review[key]["previewPNG"]) for key, _ in VERSIONS}
        difference = pixbuf(review["differencePNG"]) if review["compared"] and review.get("differencePNG") else None
        super().__init__(title=translate("Compare Image Versions"), transient_for=window, modal=True,
                         destroy_with_parent=True)
        self.views = []
        self.zoom = 100
        self.overlay_sources = None
        self.difference_view = None
        self.add_button(translate("Decide Later" if allow_resolve else "Close"), Gtk.ResponseType.CLOSE)
        if allow_ai:
            self.add_button(translate("Ask AI About Images…"), self.advice_response)
        if allow_resolve:
            for response, label in zip(self.choices, ("Keep Both", "Keep Server Version", "Keep Local Version…")):
                self.add_button(translate(label), response)
        self.set_default_size(1000, 690)
        self.set_default_response(Gtk.ResponseType.CLOSE)
        content = self.get_content_area()
        content.set_border_width(14)
        content.set_spacing(8)
        content.pack_start(wrap(name), False, False, 0)

        evidence = Gtk.Box(spacing=12, homogeneous=True)
        for key, title in VERSIONS:
            column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            style(style(column, "card"), "dialog-card")
            column.pack_start(style(wrap(translate(title)), "section-title"), False, False, 0)
            column.pack_start(wrap(evidence_text(translate, review[key])), False, False, 0)
            evidence.pack_start(column, True, True, 0)
        content.pack_start(evidence, False, False, 0)

        controls = Gtk.Box(spacing=8)
        zoom = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 25, 300, 25)
        zoom.set_digits(0)
        zoom.set_value(100)
        zoom.set_size_request(220, -1)
        zoom.connect("format-value", lambda _, value: f"{value:.0f}%")
        zoom.connect("value-changed", lambda slider: self.set_zoom(slider.get_value()))
        zoom.get_accessible().set_name(translate("Preview Zoom"))
        controls.pack_start(wrap(translate("Preview Zoom")), False, False, 0)
        controls.pack_start(zoom, False, False, 0)
        controls.pack_start(wrap(translate("Previews are limited to 768 pixels on the longest edge.")), True, True, 0)
        content.pack_start(controls, False, False, 0)

        notebook = style(Gtk.Notebook(), "harbor-pages")
        pair = Gtk.Box(spacing=12, homogeneous=True)
        for key, title in VERSIONS:
            scroll, image = preview_widget()
            image.get_accessible().set_name(translate(title))
            self.views.append((image, originals[key]))
            pair.pack_start(scroll, True, True, 0)
        notebook.append_page(pair, Gtk.Label(label=translate("Side by Side")))
        dimensions = [(review[key]["width"], review[key]["height"]) for key, _ in VERSIONS]
        if dimensions[0] == dimensions[1]:
            self.overlay_sources = tuple(originals[key] for key, _ in VERSIONS)
            overlay = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
            overlay_controls = Gtk.Box(spacing=8)
            opacity = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 5)
            opacity.set_value(50)
            opacity.set_digits(0)
            opacity.set_size_request(220, -1)
            opacity.connect("format-value", lambda _, value: f"{value:.0f}%")
            opacity.connect("value-changed", lambda slider: self.set_overlay(slider.get_value()))
            opacity.get_accessible().set_name(translate("Local Opacity"))
            self.opacity = opacity
            overlay_controls.pack_start(wrap(translate("Local Opacity")), False, False, 0)
            overlay_controls.pack_start(opacity, False, False, 0)
            overlay.pack_start(overlay_controls, False, False, 0)
            scroll, self.overlay_view = preview_widget()
            self.overlay_view.get_accessible().set_name(translate("Overlay"))
            overlay.pack_start(scroll, True, True, 0)
            notebook.append_page(overlay, Gtk.Label(label=translate("Overlay")))
        if difference is not None:
            page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
            page.pack_start(wrap(translate("Amber highlights areas with changed pixels.")), False, False, 0)
            scroll, image = preview_widget()
            image.get_accessible().set_name(translate("Pixel Difference"))
            self.views.append((image, difference))
            self.difference_view = image
            page.pack_start(scroll, True, True, 0)
            notebook.append_page(page, Gtk.Label(label=translate("Pixel Difference")))
        content.pack_start(notebook, True, True, 0)

        if review["compared"] and review["totalPixels"]:
            changed, total = review["changedPixels"], review["totalPixels"]
            result = translate("Changed pixels: {changed} of {total} ({fraction:.1%})",
                               changed=changed, total=total, fraction=changed / total)
            if bounds := review.get("changedBounds"):
                result += "\n" + translate("Changed area: {width} × {height} px at ({x}, {y})", **bounds)
        else:
            result = translate("Overlay and pixel difference require images with the same dimensions.")
        content.pack_start(wrap(result), False, False, 0)
        self.advice = wrap("")
        self.advice.set_no_show_all(True)
        content.pack_start(self.advice, False, False, 0)
        self.set_zoom(100)

    def set_zoom(self, percent):
        self.zoom = percent
        edge = 320 * percent / 100
        for image, source in self.views:
            image.set_from_pixbuf(scaled(source, edge, nearest=image is self.difference_view))
        if self.overlay_sources is not None:
            self.set_overlay(self.opacity.get_value())

    def set_overlay(self, percent):
        edge = 320 * self.zoom / 100
        if percent in (0, 100):
            self.overlay_view.set_from_pixbuf(scaled(self.overlay_sources[int(percent == 100)], edge))
            return
        server, local = (scaled(source, edge) for source in self.overlay_sources)
        width, height = server.get_width(), server.get_height()
        local.composite(server, 0, 0, width, height, 0, 0,
                        width / local.get_width(), height / local.get_height(),
                        GdkPixbuf.InterpType.BILINEAR, round(255 * percent / 100))
        self.overlay_view.set_from_pixbuf(server)

    def show_advice(self, text):
        self.advice.set_text(text)
        self.advice.show()
