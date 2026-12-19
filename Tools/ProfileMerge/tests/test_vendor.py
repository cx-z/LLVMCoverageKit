"""Exercise vendor provenance and maintenance checks without rebuilding or downloading dependencies."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOL_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOL_ROOT))
from verify_vendor import sha256_file, verify


class VendorVerificationTests(unittest.TestCase):
    """Keep each test's manifests, byte mutations, and subprocesses inside its own temporary SDK."""

    def setUp(self):
        """Create distinct historical/current sources and tiny artifact stand-ins under a renamed checkout without Git."""
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "renamed SDK"
        self.tools = self.root / "Tools/ProfileMerge"
        self.tools.mkdir(parents=True)
        self.vendor = self.root / "Vendor/LLVMProfileMerge"
        (self.vendor / "BuildSources").mkdir(parents=True)
        for name in ["verify_vendor.py", "paths.py"]:
            shutil.copyfile(TOOL_ROOT / name, self.tools / name)
        (self.tools / "build.py").write_text("# current maintenance script\n")
        (self.tools / "CCKProfileMerge.cpp").write_text("// fixture bridge\n")
        (self.vendor / "artifact.bin").write_bytes(b"fixture artifact")
        source = self.vendor / "BuildSources/build.py.txt"
        source.write_text("# historical build script\n")
        self.manifest = {
            "schema_version": 1,
            "llvm_version": "fixture",
            "files": {"artifact.bin": sha256_file(self.vendor / "artifact.bin")},
            "bridge_sha256": sha256_file(self.tools / "CCKProfileMerge.cpp"),
            "build_script_source": "BuildSources/build.py.txt",
            "build_script_source_revision": "1" * 40,
            "build_script_sha256": sha256_file(source),
            "maintenance_tools": {"Tools/ProfileMerge/" + name: sha256_file(self.tools / name)
                                  for name in ["build.py", "paths.py"]},
        }
        self.write_manifest()

    def write_manifest(self):
        """Publish only this fixture's declared expectations; the verifier itself is strictly read-only."""
        (self.vendor / "checksums.json").write_text(json.dumps(self.manifest))

    def test_repository_vendor_bindings(self):
        """Detect forgotten source/manifest synchronization against the actual checked-in artifact inventory."""
        root = TOOL_ROOT.parents[1]
        result = verify(root, root / "Vendor/LLVMProfileMerge")
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["artifact_files"], 13)

    def test_historical_script_is_not_compared_with_current_tool(self):
        """Accept truthful historical provenance while independently validating the different current maintenance script."""
        self.assertNotEqual(self.manifest["build_script_sha256"], self.manifest["maintenance_tools"]["Tools/ProfileMerge/build.py"])
        self.assertEqual(verify(self.root, self.vendor)["status"], "ok")

    def test_invalid_manifest_shapes_and_missing_tool_binding_fail(self):
        """Reject malformed/schema-incomplete declarations rather than treating omitted inputs as verified."""
        cases = [[], dict(self.manifest, schema_version=2), dict(self.manifest, files={}),
                 dict(self.manifest, build_script_source_revision="invalid"),
                 dict(self.manifest, maintenance_tools={}),
                 dict(self.manifest, files={"artifact.bin": "not-a-sha256"})]
        for manifest in cases:
            with self.subTest(manifest=manifest):
                (self.vendor / "checksums.json").write_text(json.dumps(manifest))
                with self.assertRaises(ValueError):
                    verify(self.root, self.vendor)

    def test_current_maintenance_source_drift_fails(self):
        """Fail if either current script or its path helper changes without updating its separate maintenance binding."""
        for name in ["build.py", "paths.py"]:
            with self.subTest(name=name):
                path = self.tools / name
                original = path.read_bytes()
                path.write_bytes(original + b"\n# changed\n")
                with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                    verify(self.root, self.vendor)
                path.write_bytes(original)

    def test_historical_source_drift_or_current_hash_substitution_fails(self):
        """Do not let a current-tool digest silently replace the original build-source digest for an unchanged artifact."""
        source = self.vendor / "BuildSources/build.py.txt"
        original = source.read_bytes()
        source.write_bytes(original + b"changed")
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            verify(self.root, self.vendor)
        source.write_bytes(original)
        self.manifest["build_script_sha256"] = self.manifest["maintenance_tools"]["Tools/ProfileMerge/build.py"]
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            verify(self.root, self.vendor)

    def test_artifact_or_bridge_drift_fails(self):
        """Reject both artifact and production-bridge changes while leaving the previous expected digests intact."""
        for path in [self.vendor / "artifact.bin", self.tools / "CCKProfileMerge.cpp"]:
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.write_bytes(original + b"changed")
                with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                    verify(self.root, self.vendor)
                path.write_bytes(original)

    def test_missing_artifact_or_provenance_fails(self):
        """A missing source snapshot, source revision, maintenance binding, or artifact cannot count as verified."""
        artifact = self.vendor / "artifact.bin"
        original = artifact.read_bytes()
        artifact.unlink()
        with self.assertRaises(OSError):
            verify(self.root, self.vendor)
        artifact.write_bytes(original)
        for name in ["build_script_source", "build_script_source_revision", "maintenance_tools"]:
            with self.subTest(field=name):
                value = self.manifest.pop(name)
                self.write_manifest()
                with self.assertRaises((ValueError, OSError)):
                    verify(self.root, self.vendor)
                self.manifest[name] = value
        self.write_manifest()

    def test_absolute_traversal_and_external_symlink_are_rejected(self):
        """Manifest references cannot escape their declared roots even when the external bytes have a matching digest."""
        external = self.root / "external.bin"
        external.write_bytes(b"fixture artifact")
        for relative in [str(external), "../../external.bin"]:
            self.manifest["files"] = {relative: sha256_file(external)}
            self.write_manifest()
            with self.assertRaises(ValueError):
                verify(self.root, self.vendor)
        (self.vendor / "linked.bin").symlink_to(external)
        self.manifest["files"] = {"linked.bin": sha256_file(external)}
        self.write_manifest()
        with self.assertRaises(ValueError):
            verify(self.root, self.vendor)

    def test_copied_checkout_cli_works_without_git_from_unrelated_cwd(self):
        """Run the real copied CLI and path helper from /; stale bindings must also produce a nonzero CLI exit."""
        command = [sys.executable, "-B", str(self.tools / "verify_vendor.py")]
        for arguments in [[], ["--vendor", "Vendor/LLVMProfileMerge"], ["--vendor", str(self.vendor)]]:
            result = subprocess.run(command + arguments, cwd="/", capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["status"], "ok")
        (self.tools / "build.py").write_text("# changed\n")
        result = subprocess.run(command, cwd="/", capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256 mismatch", result.stderr)


if __name__ == "__main__":
    unittest.main()
