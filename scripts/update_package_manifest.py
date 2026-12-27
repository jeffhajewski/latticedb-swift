#!/usr/bin/env python3
"""Update CLattice binaryTarget release URL and SHA-256 checksum in Package.swift."""

from __future__ import annotations

import argparse
import pathlib
import re
import sys


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--package-swift",
        default=str(pathlib.Path(__file__).resolve().parent.parent / "Package.swift"),
        help="Path to Package.swift",
    )
    parser.add_argument("--url", default="", help="HTTPS release asset URL for LatticeDBCore.xcframework.zip")
    parser.add_argument("--checksum", default="", help="64-character hex SHA-256 checksum from swift package compute-checksum")
    parser.add_argument("--local", action="store_true", help="Clear release URL/checksum to default to local Artifacts/")
    args = parser.parse_args()

    if args.local:
        url = ""
        checksum = ""
    else:
        url = args.url.strip()
        checksum = args.checksum.strip().lower()
        if not url.startswith("https://"):
            print(f"error: --url must start with https:// (got {url!r})", file=sys.stderr)
            return 1
        if not re.fullmatch(r"[0-9a-f]{64}", checksum):
            print(f"error: --checksum must be a 64-char hex SHA-256 digest (got {checksum!r})", file=sys.stderr)
            return 1

    manifest_path = pathlib.Path(args.package_swift)
    original = manifest_path.read_text(encoding="utf-8")

    updated, n_url = re.subn(
        r'^let releaseURL = ".*"$',
        f'let releaseURL = "{url}"',
        original,
        count=1,
        flags=re.MULTILINE,
    )
    updated, n_sum = re.subn(
        r'^let releaseChecksum = ".*"$',
        f'let releaseChecksum = "{checksum}"',
        updated,
        count=1,
        flags=re.MULTILINE,
    )

    if n_url != 1 or n_sum != 1:
        print("error: failed to locate releaseURL / releaseChecksum markers in Package.swift", file=sys.stderr)
        return 1

    manifest_path.write_text(updated, encoding="utf-8")
    mode = "local Artifacts/ fallback" if args.local else f"{url} (sha256={checksum})"
    print(f"Updated {manifest_path}: {mode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
