"""Record and verify the exact sources, build metadata and artifacts for a Harborleaf build."""
from __future__ import annotations

import argparse
import base64
import fnmatch
import hashlib
import json
import os
import platform
import plistlib
import re
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
METADATA = ROOT / "release.json"
EXECUTABLES = (
    "MacOS/Harborleaf",
    "MacOS/harborleafctl",
    "Resources/harborleaf-service",
    "Resources/rclone",
    "PlugIns/HarborleafFinder.appex/Contents/MacOS/HarborleafFinder",
)
SPARKLE = Path("Frameworks/Sparkle.framework")
SPARKLE_HELPERS = (
    ("Autoupdate", ""),
    ("Updater.app", "Contents/MacOS/Updater"),
    ("XPCServices/Downloader.xpc", "Contents/MacOS/Downloader"),
    ("XPCServices/Installer.xpc", "Contents/MacOS/Installer"),
)
FINDER_AUTHORIZATION = "HarborleafFinderIntegrationAuthorized"
APP_GROUP = "group.com.sigurd.harborleaf"
APP_GROUP_KEY = "com.apple.security.application-groups"


def run(*command: str, cwd: Path | None = None) -> str:
    return subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, check=True).stdout.strip()


def digest(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def version_tuple(version: str) -> tuple:
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version):
        raise ValueError(f"Invalid macOS version: {version}")
    parts = tuple(map(int, version.split(".")))
    return parts + (0,) * (3 - len(parts))


def source_inputs() -> dict:
    if (ROOT / ".git").exists():
        status = run("git", "status", "--porcelain=v1", "--untracked-files=normal", cwd=ROOT)
        revision = {"commit": run("git", "rev-parse", "HEAD", cwd=ROOT),
                    "tags": run("git", "tag", "--points-at", "HEAD", cwd=ROOT).splitlines(),
                    "clean": not status}
        names = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=ROOT
        ).decode().split("\0")
    else:
        # Source archives have no Git history. Use the project's ignore rules to
        # exclude build outputs while hashing inputs before and after compilation.
        revision = {"commit": None, "tags": [], "clean": False}
        with tempfile.TemporaryDirectory(prefix="harborleaf-index-") as git_dir:
            run("git", "init", "--bare", "--quiet", git_dir)
            names = subprocess.check_output(
                ["git", "--git-dir", git_dir, "--work-tree", str(ROOT),
                 "ls-files", "-z", "--others", "--exclude-per-directory=.gitignore"], cwd=ROOT
            ).decode().split("\0")
    paths = sorted({name for name in names if name})
    files = {}
    for name in paths:
        path = ROOT / name
        if path.is_symlink():
            files[name] = "symlink:" + str(path.readlink())
        elif path.is_file():
            files[name] = digest(path)
        elif path.exists():
            raise ValueError(f"Cannot record non-file source {name}")
        else:
            files[name] = "missing"
    source_hash = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    return {
        "git": revision,
        "source_sha256": source_hash,
        "source_files": files,
    }


def codesign_details(app: Path) -> dict:
    signature = subprocess.run(["/usr/bin/codesign", "--display", "--verbose=4", str(app)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, check=True).stdout.splitlines()
    return {
        "identifier": next((line.removeprefix("Identifier=") for line in signature
                            if line.startswith("Identifier=")), ""),
        "team": next((line.removeprefix("TeamIdentifier=") for line in signature
                      if line.startswith("TeamIdentifier=")), ""),
        "kind": "developer-id" if any(line.startswith("Authority=Developer ID Application:")
                                     for line in signature) else
                "adhoc" if "Signature=adhoc" in signature else "other",
        "hardened_runtime": any("(runtime)" in line for line in signature),
        "secure_timestamp": any(line.startswith("Timestamp=") for line in signature),
    }


def read_plist(path: Path) -> dict:
    return plistlib.loads(path.read_bytes())


def code_entitlements(bundle: Path) -> dict:
    content = subprocess.check_output(
        ["/usr/bin/codesign", "--display", "--entitlements", ":-", str(bundle)],
        stderr=subprocess.PIPE,
    )
    # A signature without entitlements prints nothing.
    return plistlib.loads(content) if content.strip() else {}


def updater_manifest(contents: Path, info: dict, architecture: str) -> dict:
    framework = contents / SPARKLE
    version_directory = framework / "Versions/Current"
    host = contents / EXECUTABLES[0]
    links = run("/usr/bin/otool", "-L", str(host))
    load_commands = run("/usr/bin/otool", "-l", str(host))
    if ("@rpath/Sparkle.framework/" not in links
            or "path @executable_path/../Frameworks (offset " not in load_commands):
        raise ValueError("Harborleaf must load Sparkle from its bundled Frameworks directory")

    binaries = (framework / "Sparkle", *(version_directory / bundle / executable
                                         for bundle, executable in SPARKLE_HELPERS))
    for executable in binaries:
        if architecture not in run("/usr/bin/lipo", "-archs", str(executable)).split():
            raise ValueError(f"{executable.name} has no {architecture} slice")

    settings = ("SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks", "SUAllowsAutomaticUpdates",
                "SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed", "SUSignedFeedFailureExpirationInterval")
    configuration = {key: info[key] for key in settings if key in info}
    if configuration:
        public_key = info.get("SUPublicEDKey", "")
        if (len(configuration) != len(settings)
                or not info["SUFeedURL"].startswith("https://")
                or len(base64.b64decode(public_key, validate=True)) != 32
                or info["SUEnableAutomaticChecks"] is not True
                or info["SUAllowsAutomaticUpdates"] is not False
                or info["SUVerifyUpdateBeforeExtraction"] is not True
                or info["SURequireSignedFeed"] is not True
                or info["SUSignedFeedFailureExpirationInterval"] != 0):
            raise ValueError("Invalid in-app update settings")
    return {
        "version": read_plist(framework / "Resources/Info.plist")["CFBundleShortVersionString"],
        "binaries": {str(path.relative_to(contents)): digest(path) for path in binaries},
        "license_sha256": digest(contents / "Resources/ThirdPartyLicenses/Sparkle-LICENSE.txt"),
        "configuration": configuration,
    }


def app_manifest(app: Path, release: dict) -> dict:
    info = read_plist(app / "Contents/Info.plist")
    extension = app / "Contents/PlugIns/HarborleafFinder.appex"
    finder = read_plist(extension / "Contents/Info.plist")
    for key, expected in (("CFBundleShortVersionString", release["version"]),
                          ("CFBundleVersion", release["build"]),
                          ("LSMinimumSystemVersion", release["minimum_macos"])):
        if info.get(key) != expected or finder.get(key) != expected:
            raise ValueError(f"Application and Finder {key} must match the build metadata ({expected})")
    finder_authorized = finder_integration(app, extension, info, finder)

    executables = {}
    for relative in EXECUTABLES:
        path = app / "Contents" / relative
        architecture = run("/usr/bin/lipo", "-archs", str(path))
        mach_info = run("/usr/bin/xcrun", "vtool", "-show-build", str(path))
        targets = re.findall(r"^\s*minos\s+(\S+)\s*$", mach_info, flags=re.MULTILINE)
        if len(targets) != 1 or not re.search(r"^\s*platform\s+MACOS\s*$", mach_info, re.MULTILINE):
            raise ValueError(f"Missing or ambiguous macOS deployment target in {relative}")
        if version_tuple(targets[0]) > version_tuple(release["minimum_macos"]):
            raise ValueError(f"{relative} requires macOS {targets[0]}, above {release['minimum_macos']}")
        executables[relative] = {
            "sha256": digest(path), "bytes": path.stat().st_size,
            "architecture": architecture, "minimum_macos": targets[0],
        }

    architectures = {entry["architecture"] for entry in executables.values()}
    if len(architectures) != 1 or not architectures <= {"arm64", "x86_64"}:
        raise ValueError("App executable architectures do not match")
    finder_symbols = run("/usr/bin/xcrun", "nm", "-m", str(app / "Contents" / EXECUTABLES[-1]))
    if "external _NSExtensionMain" not in finder_symbols:
        raise ValueError("Finder extension is missing the system extension entry point")
    architecture = architectures.pop()
    return {
        **release,
        "architecture": architecture,
        "executables": executables,
        "signature": codesign_details(app),
        "finder_integration_authorized": finder_authorized,
        "sparkle": updater_manifest(app / "Contents", info, architecture),
        "licensing_sha256": digest(app / "Contents/Resources/ThirdPartyLicenses/manifest.json"),
        "troubleshooting_sha256": digest(app / "Contents/Resources/troubleshooting.md"),
        "troubleshooting_en_sha256": digest(app / "Contents/Resources/troubleshooting.en.md"),
    }


def finder_integration(app: Path, extension: Path, info: dict, finder: dict) -> bool:
    """Return the Finder integration claim after checking that the signatures back it.

    The app and the extension use the App Group only when their Info.plist says
    so. A claim needs the Developer ID grant. Without it neither signature may
    name a group, because macOS would ask the user for access to another app's data.
    """
    claim = info.get(FINDER_AUTHORIZATION)
    if not isinstance(claim, bool) or finder.get(FINDER_AUTHORIZATION) is not claim:
        raise ValueError(f"Application and Finder must set the same boolean {FINDER_AUTHORIZATION}")
    if claim:
        require_app_group_grant(app, extension)
        return True
    for bundle in (app, extension):
        if APP_GROUP_KEY in code_entitlements(bundle):
            raise ValueError(f"App Group entitlement without Finder integration authorization: {bundle.name}")
    return False


def require_app_group_grant(app: Path, finder: Path) -> None:
    team = codesign_details(app)["team"]
    for bundle in (app, finder):
        details = codesign_details(bundle)
        if details["kind"] != "developer-id" or not team or details["team"] != team:
            raise ValueError(f"Finder integration needs the same Developer ID team: {bundle.name}")
        profile = bundle / "Contents/embedded.provisionprofile"
        if not profile.is_file():
            raise ValueError(f"Missing Developer ID App Group provisioning profile: {bundle.name}")
        decoded = plistlib.loads(
            subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", str(profile)])
        )
        grants = decoded.get("Entitlements", {})
        profile_groups = grants.get(APP_GROUP_KEY, [])
        bundle_id = read_plist(bundle / "Contents/Info.plist")["CFBundleIdentifier"]
        expected_identifier = f"{team}.{bundle_id}"
        identifier = grants.get("com.apple.application-identifier") or grants.get("application-identifier")
        if (team not in decoded.get("TeamIdentifier", [])
                or APP_GROUP not in profile_groups
                or identifier != expected_identifier):
            raise ValueError(f"Provisioning profile does not authorize this team and App Group: {bundle.name}")
        expires = decoded.get("ExpirationDate")
        if not isinstance(expires, datetime) or expires.replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc):
            raise ValueError(f"Provisioning profile has expired or has no expiration date: {bundle.name}")
        signed = code_entitlements(bundle)
        if APP_GROUP not in signed.get(APP_GROUP_KEY, []):
            raise ValueError(f"Missing App Group entitlement in {bundle.name}")
        if (signed.get("com.apple.application-identifier") != expected_identifier
                or signed.get("com.apple.developer.team-identifier") != team):
            raise ValueError(f"Signature lacks the team-scoped application identifier {expected_identifier}: {bundle.name}")
        for key, value in signed.items():
            if not restricted_entitlement(key):
                continue
            if key not in grants or not profile_grants(grants[key], value):
                raise ValueError(f"Provisioning profile does not grant signed entitlement {key}: {bundle.name}")


def require_distribution(app: Path, build: dict) -> None:
    if not build["git"]["clean"]:
        raise ValueError("Distribution requires a clean source commit")
    if f"v{build['version']}" not in build["git"]["tags"]:
        raise ValueError(f"Expected release tag v{build['version']} at the build commit")
    if build["architecture"] != build["release_architecture"]:
        raise ValueError(f"Distribution currently requires {build['release_architecture']}")
    contents = app / "Contents"
    nested = [contents / item for item in EXECUTABLES[1:-1]]
    framework = contents / SPARKLE
    nested.extend([framework, *(framework / "Versions/Current" / bundle for bundle, _ in SPARKLE_HELPERS)])
    finder = contents / "PlugIns/HarborleafFinder.appex"
    signature = build["signature"]
    for code in (app, finder, *nested):
        details = codesign_details(code)
        if (details["kind"] != "developer-id" or not details["hardened_runtime"]
                or not details["secure_timestamp"] or details["team"] != signature["team"]):
            raise ValueError(f"Expected the same Developer ID team, hardened runtime and timestamp in {code.name}")
    # Verification has already matched this recorded claim against the profiles
    # and signatures of the app under test.
    if build.get("finder_integration_authorized") is not True:
        raise ValueError("Distribution requires the Developer ID App Group grant for Finder integration")


RESTRICTED_ENTITLEMENTS = {
    "com.apple.application-identifier",
    APP_GROUP_KEY,
    "keychain-access-groups",
}


def restricted_entitlement(key: str) -> bool:
    return key in RESTRICTED_ENTITLEMENTS or key.startswith("com.apple.developer.")


def profile_grants(granted, signed) -> bool:
    """Profiles may grant wildcards such as TEAMID.* or a superset list."""
    def allows(value) -> bool:
        options = granted if isinstance(granted, list) else [granted]
        return any(option == value or (isinstance(option, str) and isinstance(value, str)
                                       and fnmatch.fnmatchcase(value, option)) for option in options)
    if isinstance(signed, list):
        return all(allows(item) for item in signed)
    return allows(signed)


def prepare_licenses(resources: Path, executables: tuple[str, ...], go_binary: str, toolchain: str) -> None:
    license_path = resources / "ThirdPartyLicenses/manifest.json"
    report = json.loads(license_path.read_text())
    modules = {(record["path"], record["version"]): record for record in report["modules"]}
    builds = {}
    for executable in executables:
        data = json.loads(run(go_binary, "version", "-m", "-json", str(resources / executable),
                              cwd=ROOT / "Engine"))
        if data["GoVersion"] != toolchain or not (resources / "ThirdPartyLicenses/go-runtime" / toolchain / "LICENSE").is_file():
            raise ValueError(f"Bundled Go license differs from {executable} build toolchain")
        for module in data["Deps"]:
            if (module["Path"] == "github.com/rclone/rclone" and executable in ("harborleaf-service", "harborleaf")
                    and module.get("Replace", {}).get("Path") == "./third_party/rclone"):
                continue
            current = modules.get((module["Path"], module["Version"]), {})
            embedded = (resources / "ThirdPartyLicenses/embedded-notices" /
                        f"{module['Path']}@{module['Version']}")
            if (current.get("module_h1") != module.get("Sum") or
                    not (current.get("license_files") or embedded.is_dir())):
                raise ValueError(f"Missing matching license audit for {executable}: {module['Path']} {module['Version']}")
        # Keep module identities without raw Go metadata containing user paths.
        builds[executable] = {"go_version": data["GoVersion"], "modules": data["Deps"]}
    report.pop("build_metadata", None)
    report["scope"] += ". See current_builds for the executables in this package."
    report["current_builds"] = builds
    write_json(license_path, report)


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
    parser.add_argument("--linux-licenses", type=Path, help="Verify the Linux binary and its license inventory")
    parser.add_argument("--prepare-licenses", type=Path)
    parser.add_argument("--inputs", type=Path)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("--verify-copy", action="store_true", help="Verify a copy inside a finished archive")
    parser.add_argument("--distribution", action="store_true")
    parser.add_argument("--go-binary", default="go")
    args = parser.parse_args()

    if args.capture_inputs:
        write_json(args.capture_inputs, {"captured_utc": datetime.now(timezone.utc).isoformat(),
                                        **source_inputs()})
        return
    release = json.loads(METADATA.read_text())
    if dev_build := os.environ.get("HARBORLEAF_DEV_BUILD"):
        if not re.fullmatch(r"[1-9][0-9]*", dev_build) or args.distribution:
            raise ValueError("Invalid development build number or distribution mode")
        release["build"] = dev_build
    if args.linux_licenses:
        prepare_licenses(args.linux_licenses.resolve(), ("harborleaf",), args.go_binary, release["go_toolchain"])
        return
    if args.prepare_licenses:
        prepare_licenses(args.prepare_licenses.resolve() / "Contents/Resources", ("harborleaf-service", "rclone"),
                         args.go_binary, release["go_toolchain"])
        return
    if not args.app or not args.output:
        parser.error("app and build manifest path are required")
    current = app_manifest(args.app, release)
    if args.verify or args.verify_copy:
        recorded = json.loads(args.output.read_text())
        if not args.verify_copy:
            current.update(source_inputs())
        for field, value in current.items():
            if recorded.get(field) != value:
                raise ValueError(f"Build manifest mismatch ({field}); rebuild before packaging")
        if args.distribution:
            require_distribution(args.app, recorded)
        print("Verified the application, component hashes and deployment targets")
        return
    if not args.inputs:
        parser.error("--inputs captured before the build is required")
    inputs = json.loads(args.inputs.read_text())
    source = source_inputs()
    if any(inputs.get(field) != value for field, value in source.items()):
        raise ValueError("Build inputs changed during compilation; rebuild from stable sources")
    go_version = run(args.go_binary, "version", cwd=ROOT / "Engine")
    if go_version.split()[2] != release["go_toolchain"]:
        raise ValueError(f"Expected Go toolchain {release['go_toolchain']}, got {go_version}")
    now = datetime.now(timezone.utc)
    current.update(source)
    current.update(
        created_utc=now.isoformat(),
        inputs_captured_utc=inputs["captured_utc"],
        toolchain={
            "host_macos": platform.mac_ver()[0],
            "go": go_version,
            "swift": run("/usr/bin/swift", "--version"),
            "xcode": run("/usr/bin/xcodebuild", "-version"),
            "sdk_macos": run("/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-version"),
        },
    )
    write_json(args.output, current)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from None
