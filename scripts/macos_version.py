#!/usr/bin/env python3
"""Resolve the macOS build number and check local release history."""

import argparse
from pathlib import Path
import re
import subprocess
import sys


VERSION_PATTERN = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def build_number(version):
    match = VERSION_PATTERN.fullmatch(version)
    if not match:
        raise ValueError("VERSION must contain three nonnegative integers without leading zeros")
    major, minor, patch = map(int, match.groups())
    if minor > 99 or patch > 99:
        raise ValueError(f"Minor and patch must each be in 0..99: {version}")
    number = major * 10000 + minor * 100 + patch
    # The macOS update router reads both the bundle and the appcast as Swift Int.
    if not 0 < number <= 2**63 - 1:
        raise ValueError(f"Build number must fit a positive 64-bit signed integer: {version}")
    return number


def git(repo, *args):
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True, text=True, encoding="utf-8", timeout=30,
    )
    if result.returncode:
        raise ValueError(result.stderr.strip() or "git command failed")
    return result.stdout.strip()


def check_history(repo, version, *, publishing=False):
    """Check a proposed version, excluding its own tag only during publication."""
    candidate = build_number(version)
    product = tuple(map(int, version.split(".")))
    target = f"v{version}"
    tags = git(repo, "for-each-ref", "--format=%(refname:strip=2)", "refs/tags/v*").splitlines()
    if publishing and target not in tags:
        raise ValueError(f"Missing release tag: {target}")
    if not publishing and target in tags:
        raise ValueError(f"Release tag already exists: {target}; do not move or reuse it")

    maximum, highest_tag = 0, ""
    for tag in tags:
        if tag == target:
            continue
        tagged_version = VERSION_PATTERN.fullmatch(tag[1:])
        ref = f"refs/tags/{tag}"
        files = git(repo, "ls-tree", "--name-only", ref, "--", "BUILD_NUMBER", "VERSION").splitlines()
        if "BUILD_NUMBER" in files:
            # Never retroactively renumber a release that shipped a separate build.
            value = git(repo, "show", f"{ref}:BUILD_NUMBER")
            if not re.fullmatch(r"[0-9]+", value):
                raise ValueError(f"Invalid historical BUILD_NUMBER in {tag}")
            previous = int(value)
        elif "VERSION" in files and tagged_version:
            source = git(repo, "show", f"{ref}:VERSION")
            if tag != f"v{source}":
                raise ValueError(f"Tag {tag} does not match its VERSION file: {source}")
            previous = build_number(source)
        else:
            # Upstream tags without macOS release metadata predate this fork.
            continue
        if previous > maximum:
            maximum, highest_tag = previous, tag
        # At the format transition even a product downgrade can have a larger build.
        if tagged_version and tuple(map(int, tagged_version.groups())) > product:
            raise ValueError(f"Product version {version} must be newer than {tag}")

    if candidate <= maximum:
        raise ValueError(f"Build number {candidate} must exceed {highest_tag} ({maximum})")
    return maximum


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--check-release", action="store_true",
                        help="Check this tagged release against all other macOS releases")
    args = parser.parse_args()
    if args.check_release:
        check_history(Path(__file__).resolve().parents[1], args.version, publishing=True)
    print(build_number(args.version))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"error: {exc}")
