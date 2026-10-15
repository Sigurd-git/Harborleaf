"""Record reproducible local build inputs without credentials or test data."""
from __future__ import annotations

import argparse
import hashlib
import json
import platform
import plistlib
import subprocess
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def source_inputs() -> dict:
    paths = [ROOT / "Package.swift", ROOT / "Engine/go.mod", ROOT / "Engine/go.sum",
             ROOT / "Vendor/rclone/manifest.json", ROOT / "scripts/make-icon.swift",
             Path(__file__).resolve(), ROOT / "pyproject.toml", ROOT / "uv.lock"]
    for directory, suffix in (("Sources", "*.swift"), ("Engine/internal", "*.go"),
                              ("Engine/cmd", "*.go"), ("entitlements", "*.entitlements")):
        paths.extend(sorted((ROOT / directory).rglob(suffix)))
    paths.extend(sorted((ROOT / "scripts").glob("*.sh")))
    paths.extend(sorted((ROOT / "scripts").glob("*.py")))
    paths.extend(path for path in sorted((ROOT / "integrations/sheru").glob("*"))
                 if path.is_file())
    paths.extend(path for path in sorted((ROOT / "integrations/marta").glob("*"))
                 if path.is_file())
    # Include the exact pinned dependency fork, including non-Go build inputs.
    paths.extend(path for path in sorted((ROOT / "Engine/third_party").rglob("*"))
                 if path.is_file())
    files = {str(path.relative_to(ROOT)): digest(path) for path in sorted(set(paths))}
    source_hash = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    return {"source_sha256": source_hash, "source_files": files}


def app_manifest(app: Path) -> dict:
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    executables = {}
    for relative in ("MacOS/CloudMount", "MacOS/cloudmountctl", "Resources/cloudmount-service", "Resources/rclone",
                     "PlugIns/CloudMountFinder.appex/Contents/MacOS/CloudMountFinder"):
        path = app / "Contents" / relative
        architecture = subprocess.run(["/usr/bin/lipo", "-archs", str(path)],
                                      stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
        executables[relative] = {"sha256": digest(path), "bytes": path.stat().st_size,
                                 "architecture": architecture}
    architectures = {entry["architecture"] for entry in executables.values()}
    if len(architectures) != 1:
        raise ValueError("App executable architectures do not match")
    signature = subprocess.run(["/usr/bin/codesign", "-dvv", str(app)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, check=True).stdout
    result = {"version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
              "created_utc": datetime.now(timezone.utc).isoformat(), "architecture": architectures.pop(),
              "macos": platform.mac_ver()[0], **source_inputs(),
              "unsigned_service_sha256": digest(ROOT / "Engine/bin/cloudmount-service"),
              "executables": executables,
              "signature": [line for line in signature.splitlines()
                            if line.startswith(("Identifier=", "Signature=", "Authority=", "TeamIdentifier="))]}
    return result


def write_json(output: Path, value: dict) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_name(output.name + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    temporary.replace(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, nargs="?")
    parser.add_argument("output", type=Path, nargs="?")
    parser.add_argument("--capture-inputs", type=Path)
    parser.add_argument("--inputs", type=Path)
    parser.add_argument("--verify", action="store_true")
    args = parser.parse_args()
    if args.capture_inputs:
        if args.app or args.output or args.verify or args.inputs:
            parser.error("--capture-inputs must be used by itself")
        write_json(args.capture_inputs, {"captured_utc": datetime.now(timezone.utc).isoformat(),
                                        **source_inputs()})
        return
    if not args.app or not args.output:
        parser.error("app and output are required")
    current = app_manifest(args.app)
    if args.verify:
        recorded = json.loads(args.output.read_text())
        for field in ("version", "build", "architecture", "source_sha256", "source_files",
                      "executables", "signature", "unsigned_service_sha256"):
            if recorded.get(field) != current[field]:
                raise SystemExit(f"Release no longer matches its build manifest ({field}); rebuild before packaging")
        print("Verified build inputs and all packaged executable hashes")
        return
    if not args.inputs:
        parser.error("--inputs captured before the build is required")
    inputs = json.loads(args.inputs.read_text())
    if any(inputs.get(field) != current[field] for field in ("source_sha256", "source_files")):
        raise SystemExit("Build inputs changed during compilation; rebuild from stable sources")
    current["inputs_captured_utc"] = inputs["captured_utc"]
    write_json(args.output, current)


if __name__ == "__main__":
    main()
