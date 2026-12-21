import importlib.util
import pathlib
import tempfile
import unittest
from unittest import mock


SPEC = importlib.util.spec_from_file_location(
    "app_framework_audit",
    pathlib.Path(__file__).resolve().parents[1] / "scripts/audit-app-frameworks.py",
)
audit = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(audit)


class FrameworkAuditTests(unittest.TestCase):
    def test_manifest_literals_and_dynamic_values(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = pathlib.Path(directory) / "bsd.manifest"
            manifest.write_text('NAME="Example"\nFRAMEWORKS="Cocoa CoreAudio"\n')
            self.assertEqual(audit.manifest_frameworks(manifest), ["Cocoa", "CoreAudio"])
            manifest.write_text('FRAMEWORKS="$CUSTOM"\n')
            self.assertIsNone(audit.manifest_frameworks(manifest))
            manifest.write_text('NAME="Example"\n')
            self.assertIsNone(audit.manifest_frameworks(manifest))

    def test_only_macho_provider_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            framework = root / "System/Library/Frameworks/Test.framework/Versions/A/Test"
            framework.parent.mkdir(parents=True)
            framework.write_text("a stub, not a Mach-O")
            self.assertIsNone(audit.provider("Test", [root]))
            with mock.patch.object(audit, "is_macho", return_value=True):
                self.assertEqual(audit.provider("Test", [root]), framework)
            self.assertIsNone(audit.provider("Missing", [root]))


if __name__ == "__main__":
    unittest.main()
