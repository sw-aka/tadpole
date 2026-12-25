#!/usr/bin/env python3
"""Build a signed local archive and record the exact source and binary hashes.

  package-release.py                  build, sign and archive
  package-release.py --sign-only      sign and archive the bundle that
                                      scripts/package-app.sh already built
  --expect-certificate FILE           refuse unless every program is signed with
                                      the certificate whose SHA-1 FILE holds

CI builds first and signs afterwards, so no build step runs while the signing
key is available.
"""
import argparse
import hashlib
import json
import pathlib
import plistlib
import subprocess
import tempfile
import importlib.util
import os
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("verify_binaries", ROOT / "scripts/verify-binaries.py")
verify_binaries = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify_binaries)


def run(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def signing_description(paths):
    """Describe the one signature every bundled executable must share."""
    leaves = set()
    for path in paths:
        details = subprocess.run(["codesign", "-d", "--verbose=2", str(path)], capture_output=True, text=True, check=True).stderr
        if "Signature=adhoc" in details:
            leaves.add("ad-hoc")
            continue
        # Hash the signing certificate itself; the designated requirement's
        # wording depends on the certificate's fields.
        with tempfile.TemporaryDirectory() as temporary:
            prefix = pathlib.Path(temporary) / "certificate"
            subprocess.run(["codesign", "-d", f"--extract-certificates={prefix}", str(path)],
                           capture_output=True, check=True)
            leaf = pathlib.Path(f"{prefix}0")
            if not leaf.is_file():
                raise SystemExit(f"{path.name} has no signing certificate.")
            leaves.add(hashlib.sha1(leaf.read_bytes()).hexdigest())
    if len(leaves) != 1:
        raise SystemExit(f"Bundled executables have different signatures: {sorted(leaves)}")
    leaf = leaves.pop()
    if leaf == "ad-hoc":
        return "local ad-hoc; not notarized", leaf
    return f"certificate SHA-1 {leaf}; not notarized", leaf


def expected_certificate(path):
    if not path.is_file():
        raise SystemExit(f"{path} is missing. Make the signing certificate first, then commit its SHA-1 in that file.")
    leaf = path.read_text().strip().lower()
    if not re.fullmatch(r"[0-9a-f]{40}", leaf):
        raise SystemExit(f"{path} must hold the signing certificate's SHA-1 (40 hexadecimal digits).")
    return leaf


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sign-only", action="store_true")
    parser.add_argument("--expect-certificate", type=pathlib.Path)
    arguments = parser.parse_args()
    expected = expected_certificate(arguments.expect_certificate) if arguments.expect_certificate else None
    if run("git", "status", "--porcelain"):
        raise SystemExit("Commit project changes before building a release archive.")
    source = run("git", "rev-parse", "HEAD")
    if arguments.sign_only:
        if not os.environ.get("TADPOLE_SIGN_IDENTITY"):
            raise SystemExit("--sign-only needs TADPOLE_SIGN_IDENTITY.")
        subprocess.run(["sh", "scripts/sign-app.sh", str(ROOT / "dist/Tadpole.app")], cwd=ROOT, check=True)
    else:
        subprocess.run(["sh", "scripts/package-app.sh"], cwd=ROOT, check=True)
    if run("git", "rev-parse", "HEAD") != source or run("git", "status", "--porcelain"):
        raise SystemExit("Source changed during the build; no release archive published.")
    app = ROOT / "dist/Tadpole.app"
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    version = info["CFBundleShortVersionString"]
    if not re.fullmatch(r"[0-9]+(\.[0-9]+){2}(-dev)?", version or ""):
        raise SystemExit("Invalid release version.")
    requested = os.environ.get("TADPOLE_VERSION")
    if requested and requested != version:
        raise SystemExit(f"The bundle is version {version}, not TADPOLE_VERSION {requested}.")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    paths = [path.removeprefix("Contents/") for path in verify_binaries.PROGRAMS]
    signing, leaf = signing_description([app] + [app / "Contents" / path for path in paths])
    if expected and leaf != expected:
        raise SystemExit(f"Signed with certificate {leaf}, not the expected {expected}.")
    binaries = {path: sha256(app / "Contents" / path) for path in paths}
    basename = f"Tadpole-{version}"
    (ROOT / ".build").mkdir(exist_ok=True)
    (ROOT / "dist").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="release-", dir=ROOT / ".build") as temporary:
        staging = pathlib.Path(temporary)
        archive = staging / f"{basename}.zip"
        subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent",
                        str(app), str(archive)], check=True)
        digest = sha256(archive)
        manifest = {
            "version": version, "source_commit": source, "source_clean": True,
            "architecture": "arm64", "signing": signing,
            "signature_verified": True, "binaries_sha256": binaries,
            "build_versions": {path: verify_binaries.build_version(app / "Contents" / path) for path in paths},
            "archive": archive.name, "archive_sha256": digest,
        }
        if run("git", "rev-parse", "HEAD") != source or run("git", "status", "--porcelain"):
            raise SystemExit("Source changed during packaging; no release archive published.")
        (staging / f"{basename}.build.json").write_text(json.dumps(manifest, indent=2) + "\n")
        (staging / f"{basename}.zip.sha256").write_text(f"{digest}  {archive.name}\n")
        for path in staging.iterdir():
            path.replace(ROOT / "dist" / path.name)
    print(f"Archive: {ROOT / 'dist' / (basename + '.zip')}")
    print(f"Source: {source}")
    print(f"SHA-256: {digest}")


if __name__ == "__main__":
    main()
