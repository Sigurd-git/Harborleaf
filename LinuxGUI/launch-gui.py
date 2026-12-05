import sys

try:
    from harborleaf_gui.app import main
except (ImportError, ValueError):
    print("Harborleaf requires system Python 3, PyGObject and GTK 3 (Ubuntu: python3-gi gir1.2-gtk-3.0).", file=sys.stderr)
    raise

raise SystemExit(main())
