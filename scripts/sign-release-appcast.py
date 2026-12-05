"""Sign a Sparkle appcast for an already built and verified macOS release archive."""

import argparse
import base64
import json
import subprocess
import tempfile
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path
from urllib.parse import urlsplit
from xml.etree import ElementTree as XML

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SIGNATURE_BLOCK = "<!-- sparkle-signatures:\nedSignature: {signature}\nlength: {length}\n-->\n"
ED25519_SPKI_HEADER = bytes.fromhex("302a300506032b6570032100")


def public_key(key: Path) -> str:
    encoded = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    if len(encoded) != len(ED25519_SPKI_HEADER) + 32 or not encoded.startswith(ED25519_SPKI_HEADER):
        raise ValueError("Expected an Ed25519 signing key")
    return base64.b64encode(encoded[len(ED25519_SPKI_HEADER):]).decode("ascii")


def sign(path: Path, key: Path) -> str:
    signature = subprocess.check_output(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", path])
    return base64.b64encode(signature).decode("ascii")


def make_appcast(archive: Path, download: str, manifest: dict, key: Path) -> bytes:
    if urlsplit(download).scheme != "https" or not urlsplit(download).hostname:
        raise ValueError("Expected an HTTPS download URL")
    if public_key(key) != manifest["sparkle"]["configuration"]["SUPublicEDKey"]:
        raise ValueError("The signing key must match the public key recorded in the macOS build manifest")
    if archive.suffix not in (".dmg", ".zip"):
        raise ValueError("Expected a macOS DMG or ZIP")

    XML.register_namespace("sparkle", SPARKLE)
    rss = XML.Element("rss", version="2.0")
    channel = XML.SubElement(rss, "channel")
    XML.SubElement(channel, "title").text = "Harborleaf"
    item = XML.SubElement(channel, "item")
    XML.SubElement(item, "title").text = f"Harborleaf {manifest['version']}"
    XML.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc), usegmt=True)
    XML.SubElement(item, f"{{{SPARKLE}}}version").text = manifest["build"]
    XML.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = manifest["version"]
    XML.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = manifest["minimum_macos"]
    if manifest["architecture"] == "arm64":
        XML.SubElement(item, f"{{{SPARKLE}}}hardwareRequirements").text = "arm64"
    XML.SubElement(item, "enclosure", {
        "url": download,
        "length": str(archive.stat().st_size),
        "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": sign(archive, key),
    })
    XML.indent(rss)
    content = XML.tostring(rss, encoding="UTF-8", xml_declaration=True) + b"\n"
    with tempfile.TemporaryDirectory(prefix="harborleaf-appcast-") as temporary:
        unsigned = Path(temporary) / "appcast.xml"
        unsigned.write_bytes(content)
        signature = sign(unsigned, key)
    return content + SIGNATURE_BLOCK.format(signature=signature, length=len(content)).encode("ascii")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key", type=Path, required=True, help="Ed25519 private key in PEM format")
    parser.add_argument("archive", type=Path)
    parser.add_argument("download", help="HTTPS URL that serves the archive bytes")
    parser.add_argument("manifest", type=Path)
    parser.add_argument("appcast", type=Path)
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    args.appcast.write_bytes(make_appcast(args.archive, args.download, manifest, args.key))


if __name__ == "__main__":
    main()
