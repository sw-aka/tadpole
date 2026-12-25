#!/usr/bin/env python3
"""Choose a release version that is higher than every earlier release.

Reads the repository's existing tag names, one per line, on standard input and
prints the version to build, without the leading "v".

  release-version.py test               next test build: the highest earlier build
                                        with PATCH one higher (1.0.0, 1.0.1, ...)
  release-version.py release VERSION    VERSION (MAJOR.MINOR.PATCH), only if it
                                        is higher than every earlier release
  release-version.py latest test|release
                                        the tag of the highest earlier build or
                                        release, or nothing if there is none

Test builds count up by themselves. A release version is always chosen by a
person and is refused unless it is new and higher.
"""
import re
import sys

VERSION = re.compile(r"v([0-9]+)\.([0-9]+)\.([0-9]+)")


def number(match):
    """(major, minor, patch)"""
    return tuple(int(part) for part in match.groups())


def numbers(tags):
    return [number(match) for match in (VERSION.fullmatch(tag.strip()) for tag in tags) if match]


def next_test(tags):
    earlier = numbers(tags)
    if not earlier:
        return "1.0.0"
    major, minor, patch = max(earlier)
    return f"{major}.{minor}.{patch + 1}"


def check_release(tags, requested):
    match = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", requested)
    if not match:
        raise SystemExit(f"A release version is MAJOR.MINOR.PATCH, for example 1.0.0, not {requested!r}.")
    wanted = tuple(int(part) for part in match.groups())
    if f"v{requested}" in (tag.strip() for tag in tags):
        raise SystemExit(f"v{requested} already exists.")
    earlier = numbers(tags)
    if earlier and wanted <= max(earlier):
        latest = ".".join(str(part) for part in max(earlier))
        raise SystemExit(f"{requested} is not higher than the last release, {latest}.")
    return requested


def latest(tags):
    best = None
    for tag in tags:
        match = VERSION.fullmatch(tag.strip())
        if match and (best is None or number(match) > best[0]):
            best = (number(match), tag.strip())
    return best[1] if best else ""


def main(arguments, tags):
    if len(arguments) == 2 and arguments[0] == "latest" and arguments[1] in ("test", "release"):
        return latest(tags)
    if arguments == ["test"]:
        return next_test(tags)
    if len(arguments) == 2 and arguments[0] == "release":
        return check_release(tags, arguments[1])
    raise SystemExit(__doc__)


if __name__ == "__main__":
    result = main(sys.argv[1:], sys.stdin.read().split())
    if result:
        print(result)
