#!/usr/bin/env python3
"""VP Chains (app:swap / app:build / app:dist) と build-app.sh --phase の契約。mem_1CiCTKsn3xvhesAaPQTa6Q

⚠️ 実機の /Applications/Ladyland.app と稼働中の Ladyland には一切触れない。
pgrep / ps / osascript / open / xcrun は PATH 先頭のモックに差し替え、配置先は
LADYLAND_INSTALL_APP_PATH で一時ディレクトリへ向ける。swift ビルドは走らせない。
"""
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
BUILD_APP = ROOT / "scripts" / "build-app.sh"
CHAINS = ("app:swap", "app:build", "app:dist")

# pgrep は「quit を受けるまで」稼働中の pid を返す（STUBBORN=1 なら永遠に返す）
MOCKS = {
    "pgrep": """#!/bin/bash
echo "pgrep $*" >> "$MOCK_LOG"
if [ -n "${MOCK_RUNNING:-}" ] && { [ "${MOCK_STUBBORN:-0}" = 1 ] || [ ! -e "$MOCK_DIR/quit" ]; }; then
  echo 4242; exit 0
fi
exit 1
""",
    "ps": """#!/bin/bash
echo "ps $*" >> "$MOCK_LOG"
echo "$MOCK_RUNNING/Contents/MacOS/Ladyland"
""",
    "osascript": """#!/bin/bash
echo "osascript $*" >> "$MOCK_LOG"
touch "$MOCK_DIR/quit"
""",
    "open": """#!/bin/bash
echo "open $*" >> "$MOCK_LOG"
""",
    "xcrun": """#!/bin/bash
echo "xcrun $*" >> "$MOCK_LOG"
""",
}


def make_app(path: Path, marker: str, sign: bool = True, binary: bool = True) -> Path:
    contents = path / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    with (contents / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleExecutable": "Ladyland", "CFBundleIdentifier": "test.ladyland.dummy",
                       "CFBundlePackageType": "APPL", "CFBundleName": "Ladyland"}, f)
    (contents / "Resources").mkdir()
    (contents / "Resources" / "marker.txt").write_text(marker)
    if binary:
        shutil.copy("/usr/bin/true", contents / "MacOS" / "Ladyland")
    if sign:
        subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True, capture_output=True)
    return path


class Sandbox:
    def __init__(self, tmp: str):
        self.tmp = Path(tmp)
        self.dist = self.tmp / "dist"
        self.dist.mkdir()
        self.install = self.tmp / "Applications" / "Ladyland.app"
        self.mock_dir = self.tmp / "mock"
        self.mock_dir.mkdir()
        self.log = self.tmp / "calls.log"
        self.log.write_text("")
        for name, body in MOCKS.items():
            script = self.mock_dir / name
            script.write_text(body)
            script.chmod(0o755)

    def run(self, *args, **extra_env):
        env = {**os.environ,
               "PATH": f"{self.mock_dir}:{os.environ['PATH']}",
               "MOCK_LOG": str(self.log), "MOCK_DIR": str(self.mock_dir),
               "LADYLAND_DIST_DIR": str(self.dist),
               "LADYLAND_INSTALL_APP_PATH": str(self.install)}
        env.pop("MOCK_RUNNING", None)
        env.update(extra_env)
        return subprocess.run(["bash", str(BUILD_APP), *args], cwd=ROOT, env=env,
                              text=True, capture_output=True, timeout=60)

    def calls(self, prefix: str):
        return [line for line in self.log.read_text().splitlines() if line.startswith(prefix + " ")]


class ChainDefinitionTests(unittest.TestCase):
    def test_chains_compile_and_share_app_build_slot(self):
        if shutil.which("vp") is None:
            self.skipTest("vp CLI not in PATH")
        check = subprocess.run(["vp", "chain", "check"], cwd=ROOT, text=True, capture_output=True)
        self.assertEqual(check.returncode, 0, check.stderr or check.stdout)
        listing = subprocess.run(["vp", "chain", "list"], cwd=ROOT, text=True, capture_output=True)
        self.assertEqual(listing.returncode, 0, listing.stderr)
        for chain_id in CHAINS:
            with self.subTest(chain=chain_id):
                self.assertRegex(listing.stdout, rf"(?m)^{re.escape(chain_id)}\s.*slot=app-build\b")

    def test_long_running_chains_detach_and_call_phases_in_order(self):
        expected = {
            "app-swap.luau": (True, ["build", "verify", "swap", "launch"]),
            "app-build.luau": (False, ["build", "verify"]),
            "app-dist.luau": (True, ["preflight-dist", "build", "verify", "dist"]),
        }
        kdl = (ROOT / ".vp.kdl").read_text()
        for name, (detached, phases) in expected.items():
            with self.subTest(chain=name):
                source = (ROOT / "scripts" / "chains" / name).read_text()
                self.assertIn(f'chain "scripts/chains/{name}"', kdl)
                self.assertEqual("detached = true" in source, detached)
                self.assertEqual(re.findall(r'"--phase", "([a-z-]+)"', source), phases)


class PhaseArgumentTests(unittest.TestCase):
    def test_phase_rejects_mode_flags_and_unknown_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            for option in ("--reinstall", "--install", "--run", "--dist", "--publish", "--mas", "--mas-pkg"):
                for args in (("--phase", "build", option), (option, "--phase", "swap")):
                    with self.subTest(args=args):
                        res = box.run(*args)
                        self.assertEqual(res.returncode, 2, res.stderr)
                        self.assertIn("--phase", res.stderr)
            for args in (("--phase", "nope"), ("--phase",), ("--phase", "")):
                with self.subTest(args=args):
                    self.assertEqual(box.run(*args).returncode, 2)
            self.assertEqual(box.calls("osascript") + box.calls("open"), [])


class FailSafeTests(unittest.TestCase):
    """壊れた / 未ビルドの dist で、稼働中のアプリと配置先を道連れにしない。"""

    def assert_untouched(self, box, res):
        self.assertNotEqual(res.returncode, 0, res.stdout)
        self.assertEqual((box.install / "Contents/Resources/marker.txt").read_text(), "installed")
        self.assertEqual(box.calls("osascript"), [])
        self.assertEqual(box.calls("open"), [])

    def test_empty_dist_fails_before_quit_or_delete(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            make_app(box.install, "installed")
            for phase in ("verify", "swap"):
                with self.subTest(phase=phase):
                    self.assert_untouched(box, box.run("--phase", phase, MOCK_RUNNING=str(box.install)))

    def test_broken_dist_bundle_fails_before_quit_or_delete(self):
        for kwargs in ({"binary": False, "sign": False}, {"sign": False}):
            with self.subTest(**kwargs), tempfile.TemporaryDirectory() as tmp:
                box = Sandbox(tmp)
                make_app(box.install, "installed")
                make_app(box.dist / "Ladyland.app", "fresh", **kwargs)
                self.assert_untouched(box, box.run("--phase", "swap", MOCK_RUNNING=str(box.install)))

    def test_swap_aborts_when_running_app_refuses_to_quit(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            make_app(box.install, "installed")
            make_app(box.dist / "Ladyland.app", "fresh")
            res = box.run("--phase", "swap", MOCK_RUNNING=str(box.install), MOCK_STUBBORN="1")
            self.assertEqual(res.returncode, 1, res.stdout)
            self.assertEqual((box.install / "Contents/Resources/marker.txt").read_text(), "installed")
            self.assertEqual(box.calls("open"), [])
            self.assertEqual(sorted(p.name for p in box.install.parent.iterdir()), ["Ladyland.app"])

    def test_launch_requires_installed_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            res = box.run("--phase", "launch")
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(box.calls("open"), [])


class SwapAndLaunchTests(unittest.TestCase):
    def test_swap_quits_by_bundle_path_then_copies_and_launch_opens_install_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            make_app(box.install, "installed")
            make_app(box.dist / "Ladyland.app", "fresh")

            swap = box.run("--phase", "swap", MOCK_RUNNING=str(box.install))
            self.assertEqual(swap.returncode, 0, swap.stderr)
            self.assertEqual(box.calls("osascript"),
                             [f'osascript -e tell application "{box.install}" to quit'])
            self.assertEqual((box.install / "Contents/Resources/marker.txt").read_text(), "fresh")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(box.install)], check=True)
            self.assertEqual(sorted(p.name for p in box.install.parent.iterdir()), ["Ladyland.app"])
            self.assertEqual(box.calls("open"), [])

            launch = box.run("--phase", "launch")
            self.assertEqual(launch.returncode, 0, launch.stderr)
            self.assertEqual(box.calls("open"), [f"open {box.install}"])

    def test_swap_without_running_app_skips_quit(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            make_app(box.dist / "Ladyland.app", "fresh")
            res = box.run("--phase", "swap")
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(box.calls("osascript"), [])
            self.assertEqual((box.install / "Contents/Resources/marker.txt").read_text(), "fresh")


class DistPreflightTests(unittest.TestCase):
    def test_preflight_dist_stops_ad_hoc_before_notary(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            res = box.run("--phase", "preflight-dist", LADYLAND_SIGN_IDENTITY="-")
            self.assertEqual(res.returncode, 1, res.stdout)
            self.assertIn("Developer ID", res.stderr)
            self.assertEqual(box.calls("xcrun"), [])

    def test_dist_phase_refuses_ad_hoc_signed_bundle_before_notary(self):
        with tempfile.TemporaryDirectory() as tmp:
            box = Sandbox(tmp)
            make_app(box.dist / "Ladyland.app", "fresh")
            res = box.run("--phase", "dist", LADYLAND_SIGN_IDENTITY="Developer ID Application: Test (TEAM)")
            self.assertEqual(res.returncode, 1, res.stdout)
            self.assertIn("Developer ID", res.stderr)
            self.assertEqual(box.calls("xcrun"), [])


if __name__ == "__main__":
    unittest.main()
