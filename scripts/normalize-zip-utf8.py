"""Normalize ditto's UTF-8 filename bytes into portable ZIP UTF-8 entries."""
from __future__ import annotations

import argparse
import copy
from pathlib import Path
import shutil
import tempfile
import zipfile


def normalize(archive: Path) -> None:
    # ditto writes UTF-8 bytes without the language-encoding flag on this Mac.
    # Rebuild through ZipFile so standard readers see the original filenames.
    # ZipInfo retains Unix permissions, symlinks, timestamps and resource entries.
    temporary: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(dir=archive.parent, prefix=archive.name + ".utf8-", delete=False) as output:
            temporary = Path(output.name)
        with zipfile.ZipFile(archive) as source, zipfile.ZipFile(temporary, "w", allowZip64=True) as destination:
            destination.comment = source.comment
            seen: set[str] = set()
            for entry in source.infolist():
                name = entry.filename
                if not entry.flag_bits & 0x800:
                    name = name.encode("cp437").decode("utf-8")
                if name in seen:
                    raise ValueError(f"Duplicate normalized archive entry: {name}")
                seen.add(name)
                updated = copy.copy(entry)
                updated.filename = name
                updated.orig_filename = name
                with source.open(entry) as reader, destination.open(updated, "w") as writer:
                    shutil.copyfileobj(reader, writer, length=1024 * 1024)
        shutil.copymode(archive, temporary)
        temporary.replace(archive)
        temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    arguments = parser.parse_args()
    normalize(arguments.archive)
