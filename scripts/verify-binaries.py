#!/usr/bin/env python3
"""Check the programs in a packaged Tadpole.app.

  verify-binaries.py APP MINIMUM_OS SDK_VERSION [PRIVATE_PATH ...]

Each program must be for Apple Silicon only, start at MINIMUM_OS, be linked
against SDK_VERSION, use only libraries of macOS, hold none of the paths, nor any
other path of a home folder, and start on this Mac.
"""
import pathlib
import re
import subprocess
import sys

PROGRAMS = ("Contents/MacOS/Tadpole", "Contents/Helpers/tadpole-server")
HOME = re.compile(rb"/Users/[A-Za-z0-9._-]+[ -~]{0,80}")


def tool(*arguments):
    return subprocess.run(arguments, check=True, capture_output=True, text=True).stdout


def build_version(path):
    """{"minimum_os": ..., "sdk": ...} from the program's load commands."""
    output = tool("vtool", "-show-build", str(path))
    found = {key: re.findall(rf"^\s*{key} (\S+)$", output, re.MULTILINE) for key in ("platform", "minos", "sdk")}
    if [len(values) for values in found.values()] != [1, 1, 1] or found["platform"] != ["MACOS"]:
        raise SystemExit(f"{path}: cannot read the build version.")
    return {"minimum_os": found["minos"][0], "sdk": found["sdk"][0]}


def version(text):
    parts = [int(part) for part in text.split(".")]
    return parts + [0] * (3 - len(parts))


def private_paths(data, paths):
    """Paths of the building Mac in a program, from all its bytes: `strings`
    leaves out the symbol table, which holds paths too."""
    found = [path for path in paths if path and path.encode() in data]
    return found + sorted({match.decode() for match in HOME.findall(data)})


def starts(path):
    """Whether macOS runs a signed program at all. Both programs refuse an option
    they do not know, before they open or change anything."""
    try:
        result = subprocess.run([str(path), "--no-such-option"], capture_output=True, text=True, errors="replace", timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode > 0 and "unknown" in result.stderr


def problems(path, minimum_os, sdk, paths):
    found = []
    architecture = tool("lipo", "-archs", str(path)).split()
    if architecture != ["arm64"]:
        found.append(f"architecture {architecture}, not arm64")
    build = build_version(path)
    if version(build["minimum_os"]) != version(minimum_os):
        found.append(f"starts at macOS {build['minimum_os']}, not {minimum_os}")
    if version(build["sdk"]) != version(sdk):
        found.append(f"linked against SDK {build['sdk']}, not {sdk}")
    for line in tool("otool", "-L", str(path)).splitlines()[1:]:
        library = line.split(" (")[0].strip()
        if not library.startswith(("/usr/lib/", "/System/Library/")):
            found.append(f"needs a library that macOS does not have: {library}")
    found += [f"holds a path of this Mac: {value}" for value in private_paths(path.read_bytes(), paths)[:10]]
    # Installed copies delete the old app when they update, so a release that does not start leaves nothing behind.
    if not found and not starts(path):
        found.append("does not start")
    return found


def main(arguments):
    if len(arguments) < 3:
        raise SystemExit(__doc__)
    app, minimum_os, sdk, *paths = arguments
    failed = False
    for name in PROGRAMS:
        for problem in problems(pathlib.Path(app) / name, minimum_os, sdk, paths):
            print(f"{name}: {problem}", file=sys.stderr)
            failed = True
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
