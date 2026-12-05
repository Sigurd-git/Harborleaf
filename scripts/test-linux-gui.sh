#!/usr/bin/env bash
# Use --control-only on a host without NFS mount privileges.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 0 || ( $# == 1 && "$1" == --control-only ) ]] || exit 2
export HARBORLEAF_GUI_PACKAGE="${HARBORLEAF_GUI_PACKAGE:-$PWD/dist/linux}"
export HARBORLEAF_GUI_REPO="$PWD"
export HARBORLEAF_GUI_FIXTURE_PYTHON="${HARBORLEAF_GUI_FIXTURE_PYTHON:-$PWD/.venv/bin/python}"
export HARBORLEAF_CONTROL_ONLY="${1:-}"
export PYTHONPATH="$HARBORLEAF_GUI_PACKAGE"
export NO_AT_BRIDGE=1 PYTHONDONTWRITEBYTECODE=1
/usr/bin/python3 -m unittest discover -s Tests/LinuxGUI -v
