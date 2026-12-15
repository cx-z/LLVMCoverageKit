"""Repository-relative build inputs survive source relocation and unrelated cwd."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class ToolPathTests(unittest.TestCase):
    """Exercise actual tool path code without compiling or downloading LLVM."""

    def test_renamed_checkout_owns_relative_inputs(self):
        """Keep external absolute overrides while resolving local files from SDK."""
        source = Path(__file__).resolve().parents[1] / "paths.py"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve() / "renamed SDK"
            module = root / "Tools/ProfileMerge/paths.py"
            module.parent.mkdir(parents=True)
            shutil.copyfile(source, module)
            script = (
                "import json,runpy,sys;m=runpy.run_path(sys.argv[1]);"
                "print(json.dumps([str(m['repository_path']('Vendor/example')),"
                "str(m['repository_path']('/external/tool'))]))"
            )
            result = subprocess.run([sys.executable, "-I", "-c", script, str(module)],
                cwd="/", capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(result.stdout),
                             [str(root / "Vendor/example"), "/external/tool"])
