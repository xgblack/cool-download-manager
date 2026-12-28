#!/usr/bin/env python3
"""Bump/check local release versions. Refresh origin tags before invoking."""

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
# Do not create untracked bytecode in a release worktree during --check.
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "scripts"))
from macos_version import build_number, check_history, git


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=ROOT,
                        help="Repository root (defaults to this skill's project)")
    parser.add_argument("--part", type=int, choices=(1, 2, 3), default=3,
                        help="Component to increment; reset following components to zero")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="Preview without writing")
    mode.add_argument("--check", action="store_true", help="Check VERSION without incrementing")
    args = parser.parse_args()
    repo = args.repo.resolve()
    if Path(git(repo, "rev-parse", "--show-toplevel")).resolve() != repo:
        raise ValueError("--repo must point to the repository root")

    version_file = repo / "VERSION"
    original_version = version_file.read_text(encoding="utf-8")
    version = original_version.rstrip("\n")
    build = build_number(version)
    new_version = version
    if not args.check:
        parts = [int(part) for part in version.split(".")]
        index = args.part - 1
        parts[index] += 1
        parts[index + 1:] = [0] * (2 - index)
        new_version = ".".join(str(part) for part in parts)
    new_build = build_number(new_version)
    maximum = check_history(repo, new_version)
    if args.check:
        print(f"PASS: VERSION={version}, BUILD_NUMBER={build}, tag=v{version} available")
    else:
        if not args.dry_run:
            if version_file.read_text(encoding="utf-8") != original_version:
                raise ValueError("VERSION changed during preflight; inspect and retry")
            version_file.write_text(new_version + "\n", encoding="utf-8")
        label = "PREVIEW" if args.dry_run else "UPDATED"
        print(f"{label}: VERSION {version} -> {new_version}; BUILD_NUMBER {build} -> {new_build}")
    print(f"Historical maximum BUILD_NUMBER: {maximum} (local v* tags; fetch origin tags first)")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)
