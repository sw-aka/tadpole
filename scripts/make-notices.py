#!/usr/bin/env python3
"""Write Notices.txt: the license texts of everything that is in the app.

  make-notices.py TARGET OUTPUT

It covers the Rust crates that Cargo builds into the speech helper for TARGET,
the C and C++ code inside those crates, and the Rust standard library. It stops
when a crate has no license text, when the texts do not cover what the crate
declares, or when compiled C code names a copyright holder no text mentions.

Texts that a crate lacks go to app/packaging/licenses/CRATE.PART.txt: one line
that says what it is, an empty line, then the full text.
"""
import html
import json
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXTRA = ROOT / "app/packaging/licenses"
LICENSE_NAME = re.compile(r"(^|[-_.])(licen[cs]es?|copying|copyright|notices?|unlicense)([-_.]|$)", re.IGNORECASE)
CODE = {".rs", ".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm", ".metal", ".s", ".py", ".sh", ".pl", ".go", ".toml",
        ".json", ".html", ".yml", ".yaml", ".js", ".cmake"}
# Words that only the text of that license has, in lower case with single spaces.
MARKS = {
    "0BSD": ["permission to use, copy, modify, and/or distribute this software for any purpose with or without fee"],
    "AGPL-3.0-only": ["gnu affero general public license version 3"],
    "Apache-2.0": ["apache license", "terms and conditions for use, reproduction, and distribution"],
    "BSD-2-Clause": ["redistribution and use in source and binary forms", "this software is provided by"],
    "BSD-3-Clause": ["redistribution and use in source and binary forms", "endorse or promote products"],
    "BSL-1.0": ["boost software license - version 1.0"],
    "CC0-1.0": ["cc0 1.0 universal"],
    "CDLA-Permissive-2.0": ["community data license agreement - permissive - version 2.0"],
    "ISC": ["permission to use, copy, modify, and", "the software is provided \"as is\" and"],
    "MIT": ["permission is hereby granted, free of charge, to any person obtaining a copy",
            "the software is provided \"as is\", without warranty of any kind"],
    "MIT-0": ["permission is hereby granted, free of charge, to any person obtaining a copy"],
    "MPL-2.0": ["mozilla public license version 2.0"],
    "OpenSSL": ["openssl license"],
    "Unicode-3.0": ["unicode license v3"],
    "Unlicense": ["this is free and unencumbered software released into the public domain"],
    "Zlib": ["this software is provided 'as-is', without any express or implied warranty"],
}
# Folders of C code that no build of this app compiles.
NOT_COMPILED = re.compile(r"^(bindings/|ggml/scripts/|ggml/src/ggml-(?!cpu/|metal/)[a-z]+/|ggml/include/ggml-sycl"
                          r"|ggml/src/ggml-cpu/(kleidiai|amx|spacemit|arch/(?!arm))/)")
COPYRIGHT = re.compile(r"copyright\s*(?:\(c\)|©)?\s*\d{4}(?:\s*[-,]\s*(?:\d{4}|present))*,?\s+(.+)", re.IGNORECASE)


def flat(text):
    return " ".join(text.split())


def read(path):
    return path.read_bytes().decode("utf-8", "replace").replace("\r\n", "\n").strip("\n")


def metadata(target):
    # The same toolchain and crates folder as scripts/package-app.sh.
    return json.loads(subprocess.run(
        ["cargo", "+stable", "metadata", "--locked", "--format-version", "1", "--filter-platform", target,
         "--manifest-path", str(ROOT / "server/Cargo.toml")], check=True, stdout=subprocess.PIPE, text=True).stdout)


def compiled(target):
    """(name, version) of the crates Cargo really compiles. `metadata` also lists optional ones that no feature turns on."""
    output = subprocess.run(
        ["cargo", "+stable", "tree", "--locked", "--edges", "normal", "--target", target, "--prefix", "none", "--format", "{p}",
         "--manifest-path", str(ROOT / "server/Cargo.toml")], check=True, stdout=subprocess.PIPE, text=True).stdout
    return {(name, version.removeprefix("v")) for name, version, *_ in map(str.split, filter(str.strip, output.splitlines()))}


def linked_crates(data):
    """The packages the helper is made of, without itself: all it depends on, except
    what only its tests or build scripts use."""
    packages = {package["id"]: package for package in data["packages"]}
    nodes = {node["id"]: node for node in data["resolve"]["nodes"]}
    root = data["resolve"]["root"]
    seen, waiting = set(), [root]
    while waiting:
        identifier = waiting.pop()
        if identifier in seen:
            continue
        seen.add(identifier)
        waiting += [dependency["pkg"] for dependency in nodes[identifier]["deps"]
                    if any(kind["kind"] is None for kind in dependency["dep_kinds"])]
    return sorted((packages[identifier] for identifier in seen - {root}),
                  key=lambda package: (package["name"], package["version"]))


def license_files(folder):
    """Every license text in a crate, also those of code it carries in subfolders."""
    found = []
    for parent, folders, names in os.walk(folder):
        folders.sort()
        found += [pathlib.Path(parent) / name for name in sorted(names)
                  if LICENSE_NAME.search(name) and pathlib.PurePath(name).suffix.lower() not in CODE]
    return found


def covered(expression, text):
    """True when `text` holds the licenses an SPDX expression asks for: all of
    those joined by AND, one of those joined by OR."""
    text = flat(text).lower().replace("“", '"').replace("”", '"')
    tokens = re.findall(r"[()/]|[^\s()/]+", expression)

    def either():
        value = both()
        while tokens and tokens[0] in ("OR", "/"):
            tokens.pop(0)
            value = both() or value
        return value

    def both():
        value = one()
        while tokens and tokens[0] == "AND":
            tokens.pop(0)
            value = one() and value
        return value

    def one():
        if not tokens:
            raise ValueError(expression)
        token = tokens.pop(0)
        if token == "(":
            value = either()
            if not tokens or tokens.pop(0) != ")":
                raise ValueError(expression)
            return value
        if tokens and tokens[0] == "WITH":
            del tokens[:2]  # An exception only adds permissions to its license.
        return token in MARKS and all(mark in text for mark in MARKS[token])

    result = either()
    if tokens:
        raise ValueError(expression)
    return result


def unnamed_holders(folder, text):
    """Copyright lines in the compiled C code of a crate whose holder `text` does not name."""
    known = flat(text).lower()
    missing = []
    for path in sorted(folder.rglob("*")):
        name = path.relative_to(folder).as_posix()
        if path.suffix not in (".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm", ".metal") or NOT_COMPILED.match(name):
            continue
        for match in COPYRIGHT.finditer(read(path)):
            holder = flat(match.group(1).split("*/")[0]).rstrip(". ")
            if holder.lower() not in known:
                missing.append(f"{name}: {holder}")
    return missing


def crate_texts(package, extra=EXTRA):
    """[(title, text)] for one crate, or SystemExit when something is missing."""
    name = package["name"]
    title = f"{name} {package['version']}"
    folder = pathlib.Path(package["manifest_path"]).parent
    texts = [(f"{title}, {path.relative_to(folder).as_posix()}", read(path)) for path in license_files(folder)]
    for path in sorted(extra.glob(f"{name}.*.txt")):
        about, _, text = read(path).partition("\n\n")
        if not text.strip():
            raise SystemExit(f"{path}: one line about it, an empty line, then the license text.")
        texts.append((f"{title}: {about}", text))
    texts = [(about, text) for about, text in texts if text.strip()]
    expression = package.get("license") or ""
    whole = "\n".join(text for _, text in texts)
    help_text = f"Add the text as {extra}/{name}.PART.txt, or its license to MARKS in this script."
    if not texts:
        raise SystemExit(f"{title} ({expression or 'no license named'}) has no license text. {help_text}")
    if expression:
        try:
            enough = covered(expression, whole)
        except ValueError:
            raise SystemExit(f"{title}: cannot read its license expression: {expression}")
        if not enough:
            raise SystemExit(f"{title}: its texts do not cover {expression}. {help_text}")
    if (folder / "ggml").is_dir():
        missing = unnamed_holders(folder, whole)
        if missing:
            raise SystemExit(f"{title}: code without its license text. {help_text}\n  " + "\n  ".join(missing))
    return texts


def standard_library():
    """The notices that come with the Rust compiler, as plain text."""
    sysroot = subprocess.run(["rustc", "+stable", "--print", "sysroot"], check=True, stdout=subprocess.PIPE,
                             text=True).stdout.strip()
    path = pathlib.Path(sysroot) / "share/doc/rust/COPYRIGHT-library.html"
    if not path.is_file():
        raise SystemExit(f"The notices of the Rust standard library are missing: {path}")
    text = re.sub(r"<(style|script|head)\b.*?</\1>", "", read(path), flags=re.DOTALL)
    text = html.unescape(re.sub(r"<[^>]+>", "", text))
    text = re.sub(r"\n{3,}", "\n\n", "\n".join(line.rstrip() for line in text.splitlines())).strip()
    if not covered("MIT AND Apache-2.0", text):
        raise SystemExit(f"{path} does not hold the expected licenses.")
    return text


def compose(packages, extra=EXTRA, library=standard_library):
    """The whole notices file. A text that several crates share appears once."""
    groups = {}
    for package in packages:
        for about, text in crate_texts(package, extra):
            groups.setdefault(flat(text), ([], text))[0].append(about)
    line = "=" * 78
    parts = ["Tadpole contains the software below. Each part keeps its own license, printed here in full.\n"
             "Tadpole itself is under the GNU Affero General Public License, version 3 only: see LICENSE.\n\n"
             "In the speech helper (Contents/Helpers/tadpole-server):\n"
             + "\n".join(f"  {package['name']} {package['version']}  {package.get('license') or ''}  "
                         f"{package.get('repository') or ''}".rstrip() for package in packages)
             + "\n  The Rust standard library  MIT OR Apache-2.0  https://github.com/rust-lang/rust"]
    parts += ["\n".join(titles) + "\n\n" + text for titles, text in groups.values()]
    parts.append("The Rust standard library\n\n" + library())
    return f"\n\n{line}\n".join(parts) + "\n"


def main(arguments):
    if len(arguments) != 2:
        raise SystemExit(__doc__)
    used = compiled(arguments[0])
    packages = [package for package in linked_crates(metadata(arguments[0])) if (package["name"], package["version"]) in used]
    # The helper itself is in one list only.
    if len(packages) != len(used) - 1:
        raise SystemExit("The two lists of crates from Cargo do not fit together.")
    pathlib.Path(arguments[1]).write_text(compose(packages))
    print(f"Notices for {len(packages)} crates and the Rust standard library")


if __name__ == "__main__":
    main(sys.argv[1:])
