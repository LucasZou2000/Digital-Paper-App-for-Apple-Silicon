"""Exercise local install guards without loading any personal credentials."""
from datetime import datetime, timedelta
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Scripts"))
import ios


class ProfileTests(unittest.TestCase):
    def setUp(self):
        self.team = "T123456789"
        self.bundle = "example.paperdesk"
        self.now = datetime(2026, 4, 1)
        self.profile = {
            "TeamIdentifier": [self.team],
            "ExpirationDate": self.now + timedelta(days=7),
            "ProvisionedDevices": ["test-device"],
            "Entitlements": {"get-task-allow": True, "application-identifier": self.team + ".*"},
        }
        self.signed = {"com.apple.developer.team-identifier": self.team,
                       "application-identifier": self.team + "." + self.bundle}

    def verify(self):
        return ios.verify_profile(self.profile, self.signed, self.bundle, self.team, "test-device", self.now)

    def test_valid_development(self):
        self.assertEqual(self.verify(), self.profile["ExpirationDate"])

    def test_wrong_device(self):
        self.profile["ProvisionedDevices"] = ["different-device"]
        self.assertRaises(SystemExit, self.verify)

    def test_wrong_team(self):
        self.signed["com.apple.developer.team-identifier"] = "X123456789"
        self.assertRaises(SystemExit, self.verify)

    def test_expired(self):
        self.profile["ExpirationDate"] = self.now
        self.assertRaises(SystemExit, self.verify)

    def test_wrong_bundle(self):
        self.signed["application-identifier"] += ".other"
        self.assertRaises(SystemExit, self.verify)

    def test_distribution_profile(self):
        self.profile["Entitlements"]["get-task-allow"] = False
        self.assertRaises(SystemExit, self.verify)

    def test_ambiguous_device_in_noninteractive_shell(self):
        with patch.object(ios.sys.stdin, "isatty", return_value=False):
            self.assertRaises(SystemExit, ios.choose, [("a", "A"), ("b", "B")], "设备")


if __name__ == "__main__":
    unittest.main()
