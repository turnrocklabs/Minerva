#!/usr/bin/env python3
"""Check the JSONL structure of tracked Docket files without opening a database."""
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import NoReturn


def reject_constant(value: str) -> NoReturn:
    raise ValueError(f"invalid JSON number {value}")


def record_type(line: bytes) -> str:
    record = json.loads(line.decode("utf-8"), parse_constant=reject_constant)
    if not isinstance(record, dict):
        raise TypeError("expected a JSON object")
    kind = record.get("_type")
    if not isinstance(kind, str) or not kind.strip():
        raise ValueError("expected a nonempty _type")
    return kind


def check_file(path: Path) -> bool:
    # Binary iteration splits only on LF. str.splitlines() also splits valid
    # JSON string content such as the U+2028 in Minerva comment 2839.
    has_meta = False
    try:
        with path.open("rb") as stream:
            for number, line in enumerate(stream, 1):
                try:
                    kind = record_type(line)
                except (TypeError, ValueError, RecursionError) as exc:
                    print(f"{path}:{number}: {exc}", file=sys.stderr)
                    return False
                if kind == "meta":
                    has_meta = True
    except OSError as exc:
        print(f"{path}: {exc.strerror}", file=sys.stderr)
        return False
    if not has_meta:
        print(f"{path}: missing Docket meta record", file=sys.stderr)
    return has_meta


def main() -> int:
    result = subprocess.run(
        ["git", "ls-files", "--error-unmatch", "-z", "--", "*.dct"],
        stdout=subprocess.PIPE, check=False,
    )
    if result.returncode:
        return 1
    paths = os.fsdecode(result.stdout).rstrip("\0").split("\0")
    failures = sum(not check_file(Path(path)) for path in paths)
    print(f"Checked {len(paths)} Docket files, {failures} failed")
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
