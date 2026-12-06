#!/usr/bin/env python3
"""実際の配布バンドルで更新ポリシーと配布モードを検証する。

scripts/build-app.sh の後に実行。アプリは起動せず、機材にも接続しない。
mem_1CgGUt6c4wBCNzowECCFsR / mem_1ChjJcKJWi4fM4KsYKVJnf / design/13-app-updates.md
"""
import base64
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import unittest


APP = Path(__file__).resolve().parent.parent / "dist" / "Ladyland.app"
MAS = False


class AppBundleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.contents = APP / "Contents"
        with (cls.contents / "Info.plist").open("rb") as source:
            cls.info = plistlib.load(source)

    def test_scheduled_checks_never_install_automatically(self):
        if MAS:
            self.skipTest("Store updates are managed by Apple")
        self.assertIs(self.info.get("SUEnableAutomaticChecks"), True)
        self.assertIs(self.info.get("SUAllowsAutomaticUpdates"), False)
        self.assertIs(self.info.get("SUAutomaticallyUpdate"), False)
        self.assertEqual(self.info.get("SUScheduledCheckInterval"), 86400)

    def test_stable_feed_and_signing_key(self):
        if MAS:
            self.skipTest("Store updates are managed by Apple")
        self.assertEqual(self.info.get("SUFeedURL"),
                         "https://github.com/chronista-club/ladyland/releases/latest/download/appcast.xml")
        key = base64.b64decode(self.info.get("SUPublicEDKey", ""), validate=True)
        self.assertEqual(len(key), 32)

    def test_build_number_is_numeric_and_commit_is_separate(self):
        self.assertRegex(self.info["CFBundleVersion"], r"^[1-9][0-9]*$")
        self.assertRegex(self.info.get("LadylandCommit", ""), r"^[0-9a-f]{7,40}$")

    def test_bundle_identifier_matches_app_store_registration(self):
        self.assertEqual(self.info.get("CFBundleIdentifier"), "tech.anycreative.ladyland")

    def test_framework_and_nested_updater_are_bundled(self):
        if MAS:
            self.skipTest("Sparkle must not be bundled in Store builds")
        framework = self.contents / "Frameworks" / "Sparkle.framework"
        for relative in ("Sparkle", "Versions/B/Autoupdate", "Versions/B/Updater.app",
                         "Versions/B/XPCServices/Installer.xpc", "Versions/B/XPCServices/Downloader.xpc"):
            with self.subTest(relative=relative):
                self.assertTrue((framework / relative).exists(), relative)
        binary = str(self.contents / "MacOS" / "Ladyland")
        libraries = subprocess.check_output(["otool", "-L", binary], text=True)
        self.assertIn("@rpath/Sparkle.framework/", libraries)
        commands = subprocess.check_output(["otool", "-l", binary], text=True)
        self.assertIn("path @executable_path/../Frameworks", commands)

    def test_helper_is_nested_code(self):
        self.assertTrue(os.access(self.contents / "Helpers" / "fieldd", os.X_OK))
        self.assertFalse((self.contents / "Resources" / "fieldd").exists())

    def test_store_has_no_sparkle_framework_metadata_or_link(self):
        if not MAS:
            self.skipTest("MAS only")
        self.assertEqual(list(self.contents.rglob("Sparkle.framework")), [])
        self.assertEqual([key for key in self.info if key.startswith("SU")], [])
        libraries = subprocess.check_output(
            ["otool", "-L", str(self.contents / "MacOS" / "Ladyland")], text=True)
        self.assertNotIn("sparkle", libraries.lower())
        self.assertEqual(self.info.get("LSApplicationCategoryType"), "public.app-category.music")
        self.assertIs(self.info.get("ITSAppUsesNonExemptEncryption"), False)

    def test_store_resources_contain_no_mach_o_code(self):
        if not MAS:
            self.skipTest("MAS only")
        magic = {bytes.fromhex(h) for h in ("feedface", "cefaedfe", "feedfacf", "cffaedfe",
                                           "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}
        for path in (self.contents / "Resources").rglob("*"):
            if path.is_file():
                with path.open("rb") as source:
                    self.assertNotIn(source.read(4), magic, str(path))

    def test_store_signatures_and_sandbox_entitlements(self):
        if not MAS:
            self.skipTest("MAS only")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(APP)], check=True)
        def entitlements(path):
            return plistlib.loads(subprocess.check_output(
                ["codesign", "-d", "--entitlements", ":-", str(path)], stderr=subprocess.DEVNULL))
        app = entitlements(APP)
        helper = entitlements(self.contents / "Helpers" / "fieldd")
        for key in ("app-sandbox", "network.client", "network.server", "device.audio-input",
                    "device.usb", "device.serial", "files.user-selected.read-write"):
            self.assertIs(app.get("com.apple.security." + key), True, key)
        self.assertNotIn("com.apple.security.cs.disable-library-validation", app)
        self.assertEqual(helper, {"com.apple.security.app-sandbox": True, "com.apple.security.inherit": True})
        if self.info.get("LadylandAUOutOfProcess"):
            self.assertNotIn("com.apple.security.temporary-exception.audio-unit-host", app)
        else:
            self.assertIs(app.get("com.apple.security.temporary-exception.audio-unit-host"), True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mas", action="store_true", help="validate a Mac App Store bundle")
    parser.add_argument("--app", type=Path, default=APP)
    args, remaining = parser.parse_known_args()
    APP, MAS = args.app, args.mas
    unittest.main(argv=[__file__, *remaining])
