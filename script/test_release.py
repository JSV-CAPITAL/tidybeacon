"""Exercise rejection paths without touching volumes, settings or real binaries."""
import os
import plistlib
from pathlib import Path
import unittest
from unittest.mock import patch

import release


class ReleaseChecks(unittest.TestCase):
    swift = "".join(f"Test Case '-[Fixture {name}]' passed (0.01 seconds).\n" for name in (
        "testSignedArchiveBindsIdentitySizeDigestAndExpiry", "testRejectsUntrustedKeysModifiedPayloadAndOversizedEnvelopes",
        "testApprovedLaunchConfirmsActualBuildAndExcludesSecondProcess", "testFailedStartupVerifiesAndLaunchesPreviousCopy",
        "testInstallPersistsOneRollbackAndRejectsReplayAcrossRestart", "testRollbackCannotOverwriteAnotherCopyAtSamePath",
        "testSignedDiskImageExchangeAndRecovery",
    )) + "Test Suite 'All tests' passed\n Executed 7 tests, with 0 failures\n"
    node = "# tests 12\n# pass 12\n# fail 0\n# cancelled 0\n# skipped 0\n# todo 0\n"

    def test_summary_formats(self):
        with patch("builtins.print"):
            release.verify_suites(self.swift, self.node)
            release.verify_suites(self.swift, self.node.replace("#", "ℹ"))

    def test_incomplete_verification(self):
        for log in (self.swift.replace("All tests", "Selected tests"), self.swift.replace("Executed 7", "Executed 8"),
                    self.swift.replace("testRollbackCannotOverwrite", "unrelated"), self.swift.replace("passed", "skipped")):
            with self.assertRaises(SystemExit):
                release.verify_suites(log, self.node)
        with self.assertRaises(SystemExit):
            release.verify_suites(self.swift, self.node.replace("skipped 0", "skipped 1"))

    def test_image_ownership(self):
        root = Path("/fixture")
        entry = {"image-path": "/fixture/a.dmg", "owner-uid": os.getuid(), "writeable": False,
                 "system-entities": [{"mount-point": "/fixture/Mount"}]}

        def inventory(**changes):
            data = plistlib.dumps({"images": [{**entry, **changes}]})
            with patch("subprocess.check_output", return_value=data):
                return release.mounts(root)

        self.assertEqual(inventory(), [("/fixture/a.dmg", "/fixture/Mount")])
        self.assertEqual(inventory(**{"image-path": "/fixture2/a.dmg", "system-entities": []}), [])
        for change in ({"owner-uid": os.getuid() + 1}, {"writeable": True}, {"system-entities": []}):
            with self.assertRaises(SystemExit):
                inventory(**change)


if __name__ == "__main__":
    unittest.main()
