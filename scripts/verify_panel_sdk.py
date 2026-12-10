#!/usr/bin/env python3
"""Verify packages/panel-sdk/src/*.ts matches the committed packages/panel-sdk/src.sha256 lock."""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
LINE_RE = re.compile(r"^([0-9a-f]{64})  (src/[^/\s]+\.ts)$")


def verify_panel_sdk(root: pathlib.Path) -> list[str]:
    """Return a list of verified relative paths, or raise ValueError on mismatch."""
    pkg_dir = root / "packages" / "panel-sdk"
    manifest_path = pkg_dir / "src.sha256"
    src_dir = pkg_dir / "src"

    if not manifest_path.is_file():
        raise ValueError(f"missing panel-sdk manifest: {manifest_path}")
    if not src_dir.is_dir():
        raise ValueError(f"missing panel-sdk src directory: {src_dir}")

    raw_lines = manifest_path.read_text(encoding="utf-8").splitlines()
    if not raw_lines:
        raise ValueError(f"empty panel-sdk manifest: {manifest_path}")

    entries: list[tuple[str, str]] = []
    seen_paths: set[str] = set()
    for idx, line in enumerate(raw_lines, start=1):
        match = LINE_RE.match(line)
        if not match:
            raise ValueError(
                f"{manifest_path}:{idx}: invalid sha256sum line (expected '<64-hex>  src/<file>.ts'): {line!r}"
            )
        digest, rel_path = match.group(1), match.group(2)
        if rel_path in seen_paths:
            raise ValueError(f"{manifest_path}:{idx}: duplicate entry {rel_path!r}")
        seen_paths.add(rel_path)
        entries.append((rel_path, digest))

    manifest_paths = [p for p, _ in entries]
    if manifest_paths != sorted(manifest_paths):
        raise ValueError(f"{manifest_path}: entries must be sorted by relative path")

    disk_paths = sorted(f"src/{p.name}" for p in src_dir.glob("*.ts") if p.is_file())
    if manifest_paths != disk_paths:
        missing = sorted(set(disk_paths) - set(manifest_paths))
        extra = sorted(set(manifest_paths) - set(disk_paths))
        raise ValueError(
            f"{manifest_path}: file list mismatch (missing={missing}, extra={extra})"
        )

    for rel_path, expected_digest in entries:
        actual_digest = hashlib.sha256((pkg_dir / rel_path).read_bytes()).hexdigest()
        if actual_digest != expected_digest:
            raise ValueError(
                f"{manifest_path}: sha256 mismatch for {rel_path}: expected {expected_digest}, got {actual_digest}"
            )

    return manifest_paths


def run_self_test() -> None:
    """Exercise verify_panel_sdk pass and failure modes against isolated temp fixtures."""
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        src = root / "packages" / "panel-sdk" / "src"
        src.mkdir(parents=True)
        (src / "a.ts").write_text("export const a = 1;\n", encoding="utf-8")
        (src / "b.ts").write_text("export const b = 2;\n", encoding="utf-8")
        sha_a = hashlib.sha256((src / "a.ts").read_bytes()).hexdigest()
        sha_b = hashlib.sha256((src / "b.ts").read_bytes()).hexdigest()
        manifest = root / "packages" / "panel-sdk" / "src.sha256"
        manifest.write_text(
            f"{sha_a}  src/a.ts\n{sha_b}  src/b.ts\n", encoding="utf-8"
        )

        assert verify_panel_sdk(root) == ["src/a.ts", "src/b.ts"]

        # Tampered content fails
        (src / "b.ts").write_text("export const b = 3;\n", encoding="utf-8")
        try:
            verify_panel_sdk(root)
            raise AssertionError("expected sha256 mismatch failure")
        except ValueError as err:
            assert "sha256 mismatch" in str(err)
        (src / "b.ts").write_text("export const b = 2;\n", encoding="utf-8")

        # Extra unhashed .ts file fails
        (src / "c.ts").write_text("export const c = 3;\n", encoding="utf-8")
        try:
            verify_panel_sdk(root)
            raise AssertionError("expected file list mismatch failure")
        except ValueError as err:
            assert "file list mismatch" in str(err)
        (src / "c.ts").unlink()

        # Unsorted manifest fails
        manifest.write_text(
            f"{sha_b}  src/b.ts\n{sha_a}  src/a.ts\n", encoding="utf-8"
        )
        try:
            verify_panel_sdk(root)
            raise AssertionError("expected sort order failure")
        except ValueError as err:
            assert "sorted" in str(err)

        # Missing manifest fails
        manifest.unlink()
        try:
            verify_panel_sdk(root)
            raise AssertionError("expected missing manifest failure")
        except ValueError as err:
            assert "missing panel-sdk manifest" in str(err)

    print("verify_panel_sdk self-test passed")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=pathlib.Path,
        default=REPO_ROOT,
        help="Repository root containing packages/panel-sdk",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run internal unit tests and exit",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        run_self_test()
        return 0

    try:
        verified = verify_panel_sdk(args.root.resolve())
    except ValueError as err:
        print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print(
        f"panel-sdk: verified {len(verified)} file(s) against packages/panel-sdk/src.sha256"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
