#!/usr/bin/env python3
"""VP Chains contract tests for local club-field (#studio) lifecycle. mem_1CiBSrEA7kCo1p6HrqM4G8"""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
CTL = ROOT / "scripts" / "chains" / "field-ctl.sh"


class FieldChainsContractTests(unittest.TestCase):
    def test_vp_chain_definitions_compile_in_luau_sandbox(self):
        if shutil.which("vp") is None:
            self.skipTest("vp CLI not in PATH")
        check = subprocess.run(["vp", "chain", "check"], cwd=ROOT, text=True, capture_output=True)
        self.assertEqual(check.returncode, 0, check.stderr or check.stdout)

        listing = subprocess.run(["vp", "chain", "list"], cwd=ROOT, text=True, capture_output=True)
        self.assertEqual(listing.returncode, 0, listing.stderr)
        for chain_id in ("field:up", "field:ps", "field:down", "field:remove"):
            self.assertIn(chain_id, listing.stdout)

    def test_field_ctl_delegates_to_staged_binary_when_present(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bin_dir = home / ".local" / "share" / "club-field" / "bin"
            bin_dir.mkdir(parents=True)
            fake_bin = bin_dir / "field"
            log_path = home / "calls.txt"
            fake_bin.write_text(
                f"#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> '{log_path}'\n"
            )
            fake_bin.chmod(fake_bin.stat().st_mode | stat.S_IXUSR)

            env = {**os.environ, "CLUB_FIELD_SERVICE_HOME": str(home)}
            for action, expected in (
                ("up", "up -d"),
                ("ps", "ps"),
                ("down", "down"),
                ("remove", "remove"),
            ):
                res = subprocess.run(["bash", str(CTL), action], cwd=ROOT, env=env, text=True, capture_output=True)
                self.assertEqual(res.returncode, 0, res.stderr)

            self.assertEqual(log_path.read_text().splitlines(), ["up -d", "ps", "down", "remove"])

    def test_field_ctl_respects_isolated_service_label_short_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bin_dir = home / ".local" / "share" / "club-field.test-e2e" / "bin"
            bin_dir.mkdir(parents=True)
            fake_bin = bin_dir / "field"
            log_path = home / "label_calls.txt"
            fake_bin.write_text(
                f"#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> '{log_path}'\n"
            )
            fake_bin.chmod(fake_bin.stat().st_mode | stat.S_IXUSR)

            env = {
                **os.environ,
                "CLUB_FIELD_SERVICE_HOME": str(home),
                "CLUB_FIELD_SERVICE_LABEL": "club.chronista.field.test-e2e",
            }
            res = subprocess.run(["bash", str(CTL), "ps"], cwd=ROOT, env=env, text=True, capture_output=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(log_path.read_text().splitlines(), ["ps"])

    def test_field_ctl_handles_unstaged_ps_and_invalid_usage(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {
                **os.environ,
                "CLUB_FIELD_SERVICE_HOME": tmp,
                "CLUB_FIELD_BIN": str(Path(tmp) / "missing-field"),
                "CLUB_FIELD_MANIFEST": str(Path(tmp) / "missing-Cargo.toml"),
            }
            ps_res = subprocess.run(["bash", str(CTL), "ps"], cwd=ROOT, env=env, text=True, capture_output=True)
            self.assertEqual(ps_res.returncode, 0)
            self.assertIn("stopped", ps_res.stdout)

            bad = subprocess.run(["bash", str(CTL), "unknown"], cwd=ROOT, env=env, text=True, capture_output=True)
            self.assertEqual(bad.returncode, 2)

    def test_field_ctl_ps_with_real_club_field_binary_if_present(self):
        manifest = ROOT.parent.parent.parent / "club-field" / "Cargo.toml"
        if not manifest.exists():
            manifest = Path.home() / "repos" / "club-field" / "Cargo.toml"
        rel_bin = manifest.parent / "target" / "release" / "field"
        if not rel_bin.is_file():
            self.skipTest("adjacent club-field release binary not built")
        with tempfile.TemporaryDirectory() as tmp:
            env = {
                **os.environ,
                "CLUB_FIELD_SERVICE_HOME": tmp,
                "CLUB_FIELD_SERVICE_LABEL": "club.chronista.field.ladyland-contract",
            }
            ps_res = subprocess.run(["bash", str(CTL), "ps"], cwd=ROOT, env=env, text=True, capture_output=True)
            self.assertEqual(ps_res.returncode, 0, ps_res.stderr or ps_res.stdout)


if __name__ == "__main__":
    unittest.main()
