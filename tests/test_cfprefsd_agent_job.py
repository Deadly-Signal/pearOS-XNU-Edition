# SPDX-License-Identifier: MIT
"""Host checks for the CFPreferences agent required by root GUI jobs."""
from pathlib import Path
import plistlib
import unittest


ROOT = Path(__file__).resolve().parents[1]
JOB = ROOT / "scripts/lib/pearos-cfprefsd-agent.plist"
STAGER = ROOT / "scripts/stage-darwin-userland.sh"
DESKTOP_TEST = ROOT / "scripts/test-virtio-gpu-qemu.sh"


class CFPreferencesAgentJobTest(unittest.TestCase):
    def test_root_agent_matches_the_desktop_bootstrap_domain(self):
        with JOB.open("rb") as stream:
            job = plistlib.load(stream)

        self.assertEqual(job["Label"], "com.apple.cfprefsd.xpc.agent")
        self.assertEqual(
            job["ProgramArguments"],
            ["/usr/libexec/pearos/cfprefsd", "agent"],
        )
        self.assertEqual(job["UserName"], "root")
        self.assertIn("com.apple.cfprefsd.agent", job["MachServices"])

    def test_stager_and_desktop_regression_require_the_agent(self):
        stager = STAGER.read_text()
        desktop_test = DESKTOP_TEST.read_text()
        self.assertIn("pearos-cfprefsd-agent.plist", stager)
        self.assertIn("check_in2 com.apple.cfprefsd.agent", desktop_test)


if __name__ == "__main__":
    unittest.main()
