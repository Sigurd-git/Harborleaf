"""Verify Harborleaf package contents after opening each generated archive."""
from __future__ import annotations

import argparse
import hashlib
import json
import re
from shutil import copyfile
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent.parent
DOCUMENTS = ("README.md", "README.en.md", "README.zh-CN.md", "CHANGELOG.md", "LICENSE", "docs/guide.md", "docs/guide.en.md",
             "docs/troubleshooting.md", "docs/troubleshooting.en.md", "docs/linux.md", "docs/linux.en.md",
             "docs/linux-gui.md", "docs/linux-gui.en.md", "docs/windows.md", "docs/windows.en.md",
             "docs/attachment-archive.md", "scripts/demo/MUSIC.md")
DOC_ASSETS = ("docs/media/tide-canon.m4a", "docs/media/tide-canon.pdf",
              "docs/media/tide-canon.musicxml", "scripts/demo/MUSIC-LICENSE.txt", "scripts/demo/score.py")
DOC_FILES = (*DOCUMENTS, *DOC_ASSETS)
ENTRIES = ("安装与迁移.md", "Install and Upgrade.md")


def verify_docs(root: Path) -> None:
    allowed = (*(root / entry for entry in ENTRIES), *(root / "Documentation" / item for item in DOCUMENTS))
    for source in allowed:
        body = source.read_text(encoding="utf-8")
        if re.search(r"(?:/Users/|/Volumes/)[^\s/`]+/", body):
            raise ValueError(f"Local user or volume path in {source.name}")
        for link in re.findall(r"\[[^\]]+\]\(\s*(?:<([^>]+)>|([^\s)]+))", body):
            target = urlsplit(next(part for part in link if part))
            if target.scheme or not target.path:
                continue
            path = (source.parent / unquote(target.path)).resolve()
            if not path.is_relative_to(root) or not path.exists():
                raise ValueError(f"Broken local link in {source.name}: {target.path}")


def verify(root: Path, expected_manifest: Path) -> None:
    actual_manifest = root / "Documentation/build-manifest.json"
    if (not actual_manifest.is_file() or
            actual_manifest.read_bytes() != expected_manifest.read_bytes()):
        raise ValueError("Packaged build manifest differs from generated manifest")
    manifest = json.loads(actual_manifest.read_text())
    resources = root / "Harborleaf.app/Contents/Resources"
    for entry in ENTRIES:
        if f"Harborleaf {manifest['version']}" not in (root / entry).read_text():
            raise ValueError(f"Installation guide version differs from the app: {entry}")
    shortcut = root / "Applications"
    if not shortcut.is_symlink() or shortcut.readlink() != Path("/Applications"):
        raise ValueError("Expected Applications symlink")
    for name in DOC_FILES:
        path = root / "Documentation" / name
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest != manifest["source_files"][name]:
            raise ValueError(f"Packaged documentation differs from build sources: {name}")
    for name in ("troubleshooting.md", "troubleshooting.en.md"):
        if (resources / name).read_bytes() != (root / "Documentation/docs" / name).read_bytes():
            raise ValueError(f"In-app troubleshooting differs from packaged guide: {name}")
    if (resources / "LICENSE").read_bytes() != (root / "Documentation/LICENSE").read_bytes():
        raise ValueError("In-app license differs from packaged license")
    verify_docs(root)
    license_paths = [name for name in manifest["source_files"] if name.startswith("Vendor/licenses/")]
    if not license_paths:
        raise ValueError("No third-party license sources in build")
    for name in license_paths:
        packaged = resources / "ThirdPartyLicenses" / name.removeprefix("Vendor/licenses/")
        with packaged.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        expected = (manifest["licensing_sha256"] if name == "Vendor/licenses/manifest.json"
                    else manifest["source_files"][name])
        if digest != expected:
            raise ValueError(f"Changed third-party license: {name}")
    packaged_docs = sorted(path.relative_to(root / "Documentation").as_posix()
                           for path in (root / "Documentation").rglob("*") if path.is_file())
    if packaged_docs != sorted([*DOC_FILES, "build-manifest.json"]):
        raise ValueError("Unexpected documentation in distribution payload")
    print("Verified installation guide, package references, app resources and third-party licenses")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("build_manifest", type=Path)
    parser.add_argument("--stage-docs", action="store_true",
                        help="Copy the documented package files before assembling the release")
    args = parser.parse_args()
    try:
        if args.stage_docs:
            documentation = args.directory.resolve() / "Documentation"
            for name in DOC_FILES:
                path = documentation / name
                path.parent.mkdir(parents=True, exist_ok=True)
                copyfile(ROOT / name, path)
            copyfile(args.build_manifest, documentation / "build-manifest.json")
        else:
            verify(args.directory.resolve(), args.build_manifest)
    except (ValueError, OSError, KeyError) as error:
        raise SystemExit(str(error)) from None


if __name__ == "__main__":
    main()
