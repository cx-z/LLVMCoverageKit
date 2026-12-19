#!/usr/bin/env python3
"""Verify bundled artifacts, historical build sources, and current maintenance tools without building LLVM."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath

from paths import REPOSITORY_ROOT, repository_path


def sha256_file(path):
    """Hash one file with a bounded buffer, including large static library slices."""
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def owned_file(root, relative):
    """Resolve manifest-owned relative files without accepting traversal or links outside their declared root."""
    if not isinstance(relative, str) or not relative:
        raise ValueError("Missing relative file path")
    path = PurePosixPath(relative)
    if path.is_absolute() or ".." in path.parts or "\\" in relative:
        raise ValueError("Invalid relative file path: " + relative)
    resolved = (root / relative).resolve(strict=True)
    resolved.relative_to(root.resolve(strict=True))
    if not resolved.is_file():
        raise ValueError("Expected a regular file: " + relative)
    return resolved


def check_digest(root, relative, expected):
    """Reject missing/malformed hashes and byte drift instead of refreshing the manifest to match the input."""
    if not isinstance(expected, str) or len(expected) != 64 or any(c not in "0123456789abcdef" for c in expected):
        raise ValueError("Invalid SHA-256 for " + relative)
    if sha256_file(owned_file(root, relative)) != expected:
        raise ValueError("SHA-256 mismatch: " + relative)


def verify(repository_root, vendor_root):
    """Check actual artifact provenance separately from current tools; the historical snapshot needs no Git checkout."""
    repository_root = Path(repository_root).resolve(strict=True)
    vendor_root = Path(vendor_root).resolve(strict=True)
    manifest = json.loads(owned_file(vendor_root, "checksums.json").read_text(encoding="utf-8"))
    if not isinstance(manifest, dict) or manifest.get("schema_version") != 1:
        raise ValueError("Unsupported or missing vendor checksum schema")
    files = manifest.get("files")
    if not isinstance(files, dict) or not files:
        raise ValueError("Missing vendor artifact hashes")
    for relative, expected in files.items():
        check_digest(vendor_root, relative, expected)
    revision = manifest.get("build_script_source_revision")
    if not isinstance(revision, str) or len(revision) != 40 or any(c not in "0123456789abcdef" for c in revision):
        raise ValueError("Missing full historical build-script source revision")
    check_digest(vendor_root, manifest.get("build_script_source"), manifest.get("build_script_sha256"))
    check_digest(repository_root, "Tools/ProfileMerge/CCKProfileMerge.cpp", manifest.get("bridge_sha256"))
    tools = manifest.get("maintenance_tools")
    required = {"Tools/ProfileMerge/build.py", "Tools/ProfileMerge/paths.py"}
    if not isinstance(tools, dict) or set(tools) != required:
        raise ValueError("Expected current build.py and paths.py maintenance hashes")
    for relative, expected in tools.items():
        check_digest(repository_root, relative, expected)
    return {"status": "ok", "artifact_files": len(files), "maintenance_tools": len(tools),
            "build_script_source_revision": revision}


def main():
    """Run a read-only check from any cwd; failures exit nonzero and never rebuild or install dependencies."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vendor", type=repository_path, default=REPOSITORY_ROOT / "Vendor/LLVMProfileMerge")
    args = parser.parse_args()
    try:
        result = verify(REPOSITORY_ROOT, args.vendor)
    except (OSError, ValueError, TypeError) as error:
        parser.exit(1, "Vendor verification failed: " + str(error) + "\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
