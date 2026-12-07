"""Seed two distinct Code Tools SQLite stores for approved E2E #8."""

import sys
from pathlib import Path


def main() -> None:
    sys.path.insert(0, sys.argv[1])
    from vendored.code_visualizer.analyzer.store import CodeMagicStore

    root = Path(sys.argv[2])
    for label in ("env", "explicit"):
        store = CodeMagicStore(str(root / f"{label}.sqlite"))
        try:
            project = store.upsert_project(label, str(root), language="gdscript")
            file_id = store.upsert_file(project, f"{label}.gd", line_count=3)
            store.upsert_symbol(file_id, f"{label}_marker", "function", line_start=1, line_end=2)
        finally:
            store.close()


if __name__ == "__main__":
    main()
