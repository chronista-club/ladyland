#!/usr/bin/env python3
"""MAS packaging contracts (no app launch). mem_1ChjJcKJWi4fM4KsYKVJnf"""
import json
import os
import plistlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta

ROOT = Path(__file__).resolve().parent.parent


class PackageModeTests(unittest.TestCase):
    def test_sparkle_and_compile_flags_follow_distribution_mode(self):
        for mode in ("0", "1"):
            with self.subTest(mode=mode):
                package = json.loads(subprocess.check_output(
                    ["swift", "package", "--package-path", str(ROOT / "ladyland"), "dump-package"],
                    env={**os.environ, "LADYLAND_APP_STORE": mode}, text=True))
                self.assertEqual("sparkle" in json.dumps(package["dependencies"]).lower(), mode == "0")
                for name in ("Ladyland", "LadylandTests"):
                    target = next(t for t in package["targets"] if t["name"] == name)
                    self.assertEqual("LADYLAND_APP_STORE" in json.dumps(target["settings"]), mode == "1")
                app = next(t for t in package["targets"] if t["name"] == "Ladyland")
                self.assertEqual("Sparkle" in json.dumps(app["dependencies"]), mode == "0")

    def test_mas_rejects_developer_id_and_local_install_modes_before_build(self):
        for option in ("--dist", "--publish", "--install", "--reinstall", "--run"):
            with self.subTest(option=option):
                result = subprocess.run([str(ROOT / "scripts/build-app.sh"), "--mas", option],
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("併用できません", result.stderr)

    def test_profile_identifiers_are_validated_before_signing(self):
        script = ROOT / "scripts/mas-profile.py"
        self.assertTrue(script.exists(), "profile validation is missing")
        for identifier, expired, development, success in (
            ("TEAM.tech.anycreative.ladyland", False, False, True),
            ("TEAM.other.app", False, False, False),
            ("TEAM.club.chronista.ladyland", False, False, False),
            ("TEAM.tech.anycreative.ladyland", True, False, False),
            ("TEAM.tech.anycreative.ladyland", False, True, False),
        ):
            with self.subTest(identifier=identifier, expired=expired, development=development), tempfile.TemporaryDirectory() as tmp:
                profile, entitlements = Path(tmp) / "profile.plist", Path(tmp) / "app.plist"
                profile.write_bytes(plistlib.dumps({
                    "ExpirationDate": datetime.now() + timedelta(days=-1 if expired else 1),
                    "Entitlements": {"com.apple.application-identifier": identifier,
                                     "com.apple.developer.team-identifier": "TEAM",
                                     "get-task-allow": development},
                }))
                entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
                result = subprocess.run(["python3", str(script), str(profile), str(entitlements)], capture_output=True)
                self.assertEqual(result.returncode == 0, success, result.stderr)
                actual = plistlib.loads(entitlements.read_bytes())
                if success:
                    self.assertEqual(actual["com.apple.application-identifier"], identifier)
                    self.assertEqual(actual["com.apple.developer.team-identifier"], "TEAM")
                    self.assertNotIn("get-task-allow", actual)
                else:
                    self.assertEqual(actual, {"com.apple.security.app-sandbox": True})

    def test_profile_application_groups_are_optional(self):
        group_key = "com.apple.security.application-groups"
        for groups in (None, [], ["3EQKG4B352.tech.anycreative.lnx"]):
            with self.subTest(groups=groups), tempfile.TemporaryDirectory() as tmp:
                profile, entitlements = Path(tmp) / "profile.plist", Path(tmp) / "app.plist"
                allowed = {
                    "com.apple.application-identifier": "3EQKG4B352.tech.anycreative.ladyland",
                    "com.apple.developer.team-identifier": "3EQKG4B352",
                }
                if groups is not None:
                    allowed[group_key] = groups
                profile.write_bytes(plistlib.dumps({
                    "ExpirationDate": datetime.now() + timedelta(days=1),
                    "Entitlements": allowed,
                }))
                entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
                result = subprocess.run(["python3", str(ROOT / "scripts/mas-profile.py"),
                                         str(profile), str(entitlements)], capture_output=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                actual = plistlib.loads(entitlements.read_bytes())
                if groups is None:
                    self.assertNotIn(group_key, actual)
                else:
                    self.assertEqual(actual.get(group_key), groups)


if __name__ == "__main__":
    unittest.main()
