#!/usr/bin/env python3
"""Build a separate Sheru 0.1.17 copy with the CloudMount native bridge."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
import tempfile


BRIDGE_VERSION = "0.2.13"
SHERU_VERSION = "0.1.17"
BUNDLE_IDENTIFIER = "tech.typesafe.sheru"
OFFICIAL_EXECUTABLE_SHA256 = "59f8cba6239f1aa59dac3892d922516d30ceefdfa6e7df7d06a79f61cf6666db"
BRIDGE_NAME = "CloudMountSheruBridge.dylib"
DYLIB_PATH = f"@executable_path/../Resources/{BRIDGE_NAME}"
LOAD_COMMAND_END = 8176
FIRST_SECTION_OFFSET = 8304
EXPECTED_ENTITLEMENTS = {
    "com.apple.security.cs.allow-jit": True,
    "com.apple.security.cs.allow-unsigned-executable-memory": True,
    "com.apple.security.cs.disable-library-validation": True,
}
METADATA_KEYS = ("CloudMountNativeBridgeVersion", "CloudMountOriginalExecutableSHA256", "CloudMountNativeBridgeSHA256")


class PatchError(Exception):
    """An unsupported input or failed preservation check."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PatchError(message)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def patch_executable(original: bytes) -> bytes:
    """Only change ncmds/sizeofcmds and verified unused header padding."""
    require(len(original) >= FIRST_SECTION_OFFSET, "Executable is truncated.")
    magic, cpu_type, _, file_type, count, command_bytes, _, _ = struct.unpack_from("<8I", original)
    require(magic == 0xFEEDFACF and cpu_type == 0x0100000C and file_type == 2,
            "Expected a thin arm64 MH_MAGIC_64 executable.")
    command_end = 32 + command_bytes
    require(32 <= command_end <= len(original), "Invalid load-command bounds.")
    require(count <= command_bytes // 8, "Invalid load-command count.")
    section_offsets = []
    cursor = 32
    for _ in range(count):
        require(cursor + 8 <= command_end, "Truncated load command.")
        command, size = struct.unpack_from("<2I", original, cursor)
        require(size >= 8 and size % 8 == 0 and cursor + size <= command_end,
                "Invalid load-command size.")
        require(BRIDGE_NAME.encode() not in original[cursor:cursor + size],
                "Executable already contains the CloudMount bridge; refusing a second patch.")
        if command == 0x19:  # LC_SEGMENT_64 followed by section_64 entries.
            require(size >= 72, "Truncated segment command.")
            section_count = struct.unpack_from("<I", original, cursor + 64)[0]
            require(size == 72 + section_count * 80, "Invalid segment section table.")
            for section_index in range(section_count):
                section = cursor + 72 + section_index * 80
                offset = struct.unpack_from("<I", original, section + 48)[0]
                flags = struct.unpack_from("<I", original, section + 64)[0]
                # Zero-fill sections do not occupy bytes in this file.
                if offset and (flags & 0xFF) not in (0x1, 0xC, 0x12):
                    section_offsets.append(offset)
        cursor += size
    require(cursor == command_end, "Load-command count and size disagree.")
    require(sha256(original) == OFFICIAL_EXECUTABLE_SHA256,
            "Unknown executable SHA256; only the verified official Sheru 0.1.17 is supported.")
    require(command_end == LOAD_COMMAND_END, "Unexpected load-command end.")
    require(section_offsets and min(section_offsets) == FIRST_SECTION_OFFSET,
            "Unexpected first file-backed section offset.")
    padding = original[LOAD_COMMAND_END:FIRST_SECTION_OFFSET]
    require(padding == bytes(128), "Expected exactly 128 zero bytes of header padding.")

    name = DYLIB_PATH.encode("utf-8") + b"\0"
    command_size = (24 + len(name) + 7) & ~7
    require(command_size <= len(padding), "Bridge load command does not fit in header padding.")
    command = struct.pack("<6I", 0xC, command_size, 24, 0, 0, 0) + name
    command = command.ljust(command_size, b"\0")
    patched = bytearray(original)
    struct.pack_into("<2I", patched, 16, count + 1, command_bytes + command_size)
    patched[LOAD_COMMAND_END:LOAD_COMMAND_END + command_size] = command
    return bytes(patched)


def run(arguments: list[str]) -> subprocess.CompletedProcess[bytes]:
    result = subprocess.run(arguments, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if result.returncode:
        details = (result.stderr or result.stdout).decode("utf-8", errors="replace").strip()
        raise PatchError(f"{arguments[0]} failed ({result.returncode}): {details}")
    return result


def entitlements(path: Path) -> tuple[dict, bytes]:
    data = run(["/usr/bin/codesign", "--display", "--entitlements", ":-", str(path)]).stdout
    parsed = plistlib.loads(data)
    require(isinstance(parsed, dict), f"Invalid entitlements for {path}.")
    return parsed, data


def signature(path: Path) -> str:
    result = run(["/usr/bin/codesign", "--display", "--verbose=4", str(path)])
    details = (result.stdout + result.stderr).decode("utf-8", errors="replace")
    # The display-only executable path changes when an otherwise identical runner is copied.
    return "\n".join(line for line in details.splitlines() if not line.startswith("Executable=")).strip()


def verify(path: Path, *, deep: bool = False) -> None:
    arguments = ["/usr/bin/codesign", "--verify", "--strict", "--verbose=2"]
    if deep:
        arguments.append("--deep")
    run([*arguments, str(path)])


def validate_destinations(source: Path, output: Path, report: Path) -> None:
    require(source.is_dir() and source.suffix == ".app", "Source must be an existing .app bundle.")
    require(output.suffix == ".app", "Output must be a new .app path.")
    require(not output.exists() and not output.is_symlink(), "Output already exists; refusing to overwrite it.")
    require(output.parent.is_dir(), "Output parent directory must already exist.")
    require(not source.is_relative_to(output) and not output.is_relative_to(source),
            "Source and output must not contain one another.")
    require(not any(parent.suffix == ".app" for parent in output.parents),
            "Output must not be inside another app bundle.")
    for applications in (Path("/Applications"), Path.home() / "Applications", Path("/System/Applications")):
        require(not output.is_relative_to(applications.resolve()),
                "Output must be a staging copy outside application installation directories.")
    require(not report.exists() and not report.is_symlink(), "Report already exists; choose a new report path.")
    require(report.parent.is_dir(), "Report parent directory must already exist.")
    require(not report.is_relative_to(source) and not report.is_relative_to(output),
            "Report must be outside both app bundles.")
    require(not any(parent.suffix == ".app" for parent in report.parents),
            "Report must not be written into an app bundle.")


def build_copy(source: Path, output: Path, report: Path) -> None:
    validate_destinations(source, output, report)
    for relative in ("Contents", "Contents/MacOS", "Contents/Resources"):
        directory = source / relative
        require(directory.is_dir() and not directory.is_symlink(),
                f"Expected a real bundle directory, not a symbolic link: {directory}")
    source_info_path = source / "Contents/Info.plist"
    require(source_info_path.is_file() and not source_info_path.is_symlink(),
            "Info.plist must be a regular file, not a symbolic link.")
    source_info_bytes = source_info_path.read_bytes()
    info = plistlib.loads(source_info_bytes)
    require(isinstance(info, dict), "Info.plist must contain a dictionary.")
    require(info.get("CFBundleIdentifier") == BUNDLE_IDENTIFIER, "Unexpected bundle identifier.")
    require(info.get("CFBundleShortVersionString") == SHERU_VERSION, "Only Sheru 0.1.17 is supported.")
    require(not any(key in info for key in METADATA_KEYS), "Bundle already has native bridge metadata.")
    executable_name = info.get("CFBundleExecutable")
    require(isinstance(executable_name, str) and executable_name not in ("", ".", "..")
            and Path(executable_name).name == executable_name, "Invalid CFBundleExecutable.")
    executable_relative = Path("Contents/MacOS") / executable_name
    source_executable = source / executable_relative
    source_runner = source / "Contents/Resources/sheru-extension-runner"
    for path in (source_executable, source_runner):
        require(path.is_file() and not path.is_symlink() and path.resolve().is_relative_to(source),
                f"Expected a regular bundled executable: {path}")
    source_library = source / "Contents/Resources" / BRIDGE_NAME
    require(not source_library.exists() and not source_library.is_symlink(), "Source already contains a bridge.")
    print("Checking official executable, source signature and unchanged entitlements.", flush=True)
    original = source_executable.read_bytes()
    patched = patch_executable(original)
    verify(source)
    verify(source_runner)
    original_entitlements, entitlements_bytes = entitlements(source)
    require(original_entitlements == EXPECTED_ENTITLEMENTS
            and all(value is True for value in original_entitlements.values()),
            "Source must have exactly the three verified original code-signing entitlements.")
    source_signature = signature(source)
    runner_bytes = source_runner.read_bytes()
    runner_signature = signature(source_runner)

    integration = Path(__file__).resolve().parent
    bridge_source = integration / "native-bridge.swift"
    badge_source = integration / "native-badges.swift"
    watch_source = integration / "native-watch.swift"
    runtime_source = integration / "native-runtime.swift"
    actions_source = integration / "native-actions.swift"
    open_source = integration / "native-open.swift"
    thumbnail_source = integration / "native-thumbnails.swift"
    renderer_source = integration / "native-thumbnail-render.swift"
    preview_source = integration / "native-preview.swift"
    open_with_source = integration / "native-open-with.swift"
    favorites_drag_source = integration / "native-favorites-drag.swift"
    path_actions_source = integration / "native-path-actions.swift"
    navigation_source = integration / "native-navigation.swift"
    file_drag_source = integration / "native-file-drag.swift"
    grid_drag_source = integration / "native-grid-drag.swift"
    create_source = integration / "native-create.swift"
    bootstrap_source = integration / "native-bootstrap.m"
    require(bridge_source.is_file(), f"Bridge source is not ready: {bridge_source}")
    require(badge_source.is_file(), f"Badge source is missing: {badge_source}")
    require(watch_source.is_file() and runtime_source.is_file(), "Watch/runtime source is missing.")
    require(actions_source.is_file(), "Native action source is missing.")
    require(open_source.is_file(), "Native open source is missing.")
    require(thumbnail_source.is_file() and renderer_source.is_file(), "Thumbnail sources are missing.")
    require(favorites_drag_source.is_file(), "Favorites drag source is missing.")
    require(preview_source.is_file() and open_with_source.is_file(), "Preview/open-with sources are missing.")
    require(file_drag_source.is_file() and path_actions_source.is_file() and navigation_source.is_file(), "File operation sources are missing.")
    require(grid_drag_source.is_file() and create_source.is_file(), "Grid drag/create sources are missing.")
    require(bootstrap_source.is_file(), f"Bootstrap source is missing: {bootstrap_source}")
    with tempfile.TemporaryDirectory(prefix="cloudmount-sheru-native-") as temporary:
        work = Path(temporary)
        bootstrap_object = work / "native-bootstrap.o"
        library = work / BRIDGE_NAME
        original_entitlements_file = work / "original-entitlements.plist"
        original_entitlements_file.write_bytes(entitlements_bytes)
        print("Compiling the bootstrap and Swift 5 bridge.", flush=True)
        run(["/usr/bin/clang", "-arch", "arm64", "-fobjc-arc", "-fblocks", "-c",
             str(bootstrap_source), "-o", str(bootstrap_object)])
        run(["/usr/bin/swiftc", "-swift-version", "5", "-emit-library", "-O",
             "-module-name", "CloudMountSheruBridge", "-framework", "AppKit",
             str(bridge_source), str(badge_source), str(watch_source), str(runtime_source), str(actions_source), str(open_source), str(thumbnail_source), str(renderer_source), str(preview_source), str(open_with_source), str(favorites_drag_source), str(navigation_source), str(path_actions_source), str(file_drag_source), str(grid_drag_source), str(create_source), str(bootstrap_object), "-Xlinker", "-install_name",
             "-Xlinker", DYLIB_PATH, "-o", str(library)])
        library_header = library.read_bytes()[:16]
        require(len(library_header) == 16, "Compiled bridge has no Mach-O header.")
        library_magic, library_cpu, _, library_type = struct.unpack("<4I", library_header)
        require(library_magic == 0xFEEDFACF and library_cpu == 0x0100000C and library_type == 6,
                "Compiled bridge must be a thin arm64 dylib.")
        # mkdir is exclusive: ditto must never merge into a pre-existing output.
        output.mkdir()
        print(f"Copying source into new staging bundle: {output}", flush=True)
        run(["/usr/bin/ditto", "--rsrc", "--extattr", "--acl", str(source), str(output)])
        output_executable = output / executable_relative
        output_info = output / "Contents/Info.plist"
        output_runner = output / "Contents/Resources/sheru-extension-runner"
        output_library = output / "Contents/Resources" / BRIDGE_NAME
        require(output_executable.read_bytes() == original and output_info.read_bytes() == source_info_bytes
                and output_runner.read_bytes() == runner_bytes, "Source changed while preparing its copy.")
        output_executable.write_bytes(patched)
        with output_library.open("xb") as destination:
            destination.write(library.read_bytes())
        output_library.chmod(0o755)
        # Sign before recording the digest: codesign changes the dylib bytes.
        run(["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime", str(output_library)])
        updated_info = dict(info)
        updated_info[METADATA_KEYS[0]] = BRIDGE_VERSION
        updated_info[METADATA_KEYS[1]] = OFFICIAL_EXECUTABLE_SHA256
        updated_info[METADATA_KEYS[2]] = sha256(output_library.read_bytes())
        info_format = plistlib.FMT_BINARY if source_info_bytes.startswith(b"bplist00") else plistlib.FMT_XML
        output_info.write_bytes(plistlib.dumps(updated_info, fmt=info_format, sort_keys=False))
        print("Signing only the new dylib and main app with original entitlements and hardened runtime.", flush=True)
        run(["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime",
             "--entitlements", str(original_entitlements_file), str(output)])
        verify(output, deep=True)
        verify(output_library)
        verify(output_runner)
        app_entitlements, _ = entitlements(output)
        require(app_entitlements == original_entitlements,
                "Output app entitlements differ from the original.")
        # macOS dylibs inherit the hosting process's entitlements; codesign
        # deliberately emits no entitlement plist for an ordinary dylib.
        library_entitlements = run(["/usr/bin/codesign", "--display", "--entitlements", ":-", str(output_library)]).stdout
        require(not library_entitlements.strip(), "Unexpected dylib entitlements.")
        require(output_runner.read_bytes() == runner_bytes and signature(output_runner) == runner_signature,
                "Nested extension runner or its original signature changed.")
        require(plistlib.loads(output_info.read_bytes()) == updated_info, "Unexpected Info.plist change.")
        output_signature = signature(output)
        library_signature = signature(output_library)
        for details in (output_signature, library_signature):
            signature_flags = re.search(r"\bflags=0x([0-9a-fA-F]+)\b", details)
            require("Signature=adhoc" in details and signature_flags is not None
                    and int(signature_flags.group(1), 16) & 0x10000 != 0,
                    "Expected ad hoc signatures with hardened runtime enabled.")
        require(source_executable.read_bytes() == original and source_info_path.read_bytes() == source_info_bytes
                and source_runner.read_bytes() == runner_bytes, "Source changed during the build.")
        manifest = {
            "source": str(source),
            "output": str(output),
            "bridgeVersion": BRIDGE_VERSION,
            "bundleIdentifier": BUNDLE_IDENTIFIER,
            "appVersion": info["CFBundleShortVersionString"],
            "appBuildVersion": info.get("CFBundleVersion"),
            "originalExecutableSHA256": sha256(original),
            "patchedExecutableSHA256": sha256(output_executable.read_bytes()),
            "entitlementsUnchanged": True,
            "dylibHasNoIndependentEntitlements": True,
            "entitlements": original_entitlements,
            "nestedRunnerUnchanged": True,
            "deepStrictSignatureVerified": True,
            "signatures": {"source": source_signature, "output": output_signature,
                           "bridge": library_signature, "nestedRunner": runner_signature},
        }
        with report.open("x", encoding="utf-8") as destination:
            json.dump(manifest, destination, ensure_ascii=False, indent=2)
            destination.write("\n")
    print(f"Verified staging copy: {output}\nManifest: {report}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path("/Applications/Sheru.app"),
                        help="Official Sheru 0.1.17 app (read only; default: /Applications/Sheru.app).")
    parser.add_argument("--output", type=Path, required=True,
                        help="New staging .app path outside installation directories; must not exist.")
    parser.add_argument("--report", type=Path,
                        help="New JSON report outside app bundles (default: native-bridge-manifest.json beside output).")
    arguments = parser.parse_args()
    try:
        source = arguments.source.expanduser().resolve()
        requested_output = arguments.output.expanduser().absolute()
        require(not requested_output.exists() and not requested_output.is_symlink(),
                "Output already exists; refusing to overwrite it.")
        output = requested_output.resolve()
        requested_report = (arguments.report.expanduser().absolute() if arguments.report
                            else output.parent / "native-bridge-manifest.json")
        require(not requested_report.exists() and not requested_report.is_symlink(),
                "Report already exists; choose a new report path.")
        report = requested_report.resolve()
        build_copy(source, output, report)
    except (PatchError, OSError, ValueError, struct.error, plistlib.InvalidFileException) as error:
        print(f"Error: {error}", file=sys.stderr)
        print("No application was installed or launched. Any incomplete output is left for inspection.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
