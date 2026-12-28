import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
RESOLVER = ROOT / "scripts/macos_version.py"
BUMP = ROOT / ".agents/skills/cooldm-bump-version/scripts/bump_version.py"


class MacOSVersionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name)
        self.version = self.repo / "VERSION"
        self.run_tool("git", "init", "-q")

    def run_tool(self, *args, error=None):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "CDM_"))}
        result = subprocess.run(args, cwd=self.repo, env=env, text=True, capture_output=True, timeout=30)
        if error is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        return result.stdout.strip()

    def tag(self, version, legacy_build=None):
        self.version.write_text(version + "\n", encoding="utf-8")
        self.run_tool("git", "add", "VERSION")
        if legacy_build is not None:
            (self.repo / "BUILD_NUMBER").write_text(f"{legacy_build}\n", encoding="utf-8")
            self.run_tool("git", "add", "BUILD_NUMBER")
        tree = self.run_tool("git", "write-tree")
        self.run_tool("git", "update-ref", f"refs/tags/v{version}", tree)
        self.run_tool("git", "read-tree", "--empty")

    def test_fixed_width_minor_and_patch_allow_two_digit_major(self):
        for version, expected in [
            ("1.2.2", "10202"), ("1.2.10", "10210"), ("1.9.99", "10999"),
            ("1.10.0", "11000"), ("9.99.99", "99999"), ("10.0.0", "100000"),
        ]:
            with self.subTest(version=version):
                self.assertEqual(self.run_tool(sys.executable, RESOLVER, version), expected)

    def test_bump_only_changes_version_and_resets_lower_components(self):
        for version, part, target, number in [
            ("1.2.9", 3, "1.2.10", "10210"),
            ("1.9.99", 2, "1.10.0", "11000"),
            ("9.99.99", 1, "10.0.0", "100000"),
        ]:
            with self.subTest(version=version):
                self.version.write_text(version + "\n", encoding="utf-8")
                args = (sys.executable, BUMP, "--repo", self.repo, "--part", str(part))
                self.assertIn(number, self.run_tool(*args, "--dry-run"))
                self.assertEqual(self.version.read_text(), version + "\n")
                self.run_tool(*args)
                self.assertEqual(self.version.read_text(), target + "\n")
                self.assertFalse((self.repo / "BUILD_NUMBER").exists())
                self.assertIn(f"BUILD_NUMBER={number}", self.run_tool(*args, "--check"))

    def test_overflow_is_rejected_before_writing_or_packaging(self):
        for version, part in [("1.2.99", 3), ("1.99.0", 2)]:
            self.version.write_text(version + "\n", encoding="utf-8")
            self.run_tool(sys.executable, BUMP, "--repo", self.repo, "--part", str(part), error="0..99")
            self.assertEqual(self.version.read_text(), version + "\n")
        for script in ("package-macos.sh", "publish-macos.sh"):
            for version in ("1.100.0", "1.2.100"):
                self.run_tool(ROOT / "scripts" / script, "--version", version, "--skip-build",
                              "--output", self.repo / "dist", "--derived-data", self.repo / "build",
                              error="0..99")
        self.run_tool(sys.executable, RESOLVER, "1.02.3", error="leading zeros")
        self.run_tool(sys.executable, RESOLVER, "922337203685478.0.0", error="64-bit")

    def test_history_uses_real_legacy_build_and_derives_new_tag_build(self):
        self.tag("1.2.1", 1113)
        args = (sys.executable, BUMP, "--repo", self.repo, "--check")
        # 10104 exceeds the old build of 1113, but 1.1.4 would be a downgrade.
        self.version.write_text("1.1.4\n", encoding="utf-8")
        self.run_tool(*args, error="newer than")
        self.version.write_text("1.2.2\n", encoding="utf-8")
        self.assertIn("1113", self.run_tool(*args))
        self.tag("1.2.2")
        self.run_tool(*args, error="already exists")
        self.version.write_text("1.2.3\n", encoding="utf-8")
        self.assertIn("10202", self.run_tool(*args))
        script = self.repo / "scripts/macos_version.py"
        script.parent.mkdir()
        shutil.copyfile(RESOLVER, script)
        self.assertEqual(self.run_tool(sys.executable, script, "--check-release", "1.2.2"), "10202")
        self.run_tool(sys.executable, script, "--check-release", "1.2.1", error="newer than")

    def test_prevents_legacy_build_collision(self):
        self.tag("1.2.1", 10202)
        self.run_tool(sys.executable, BUMP, "--repo", self.repo, error="must exceed")
        self.assertEqual(self.version.read_text(), "1.2.1\n")

    def test_manual_build_number_cannot_override_version(self):
        for script in ("package-macos.sh", "publish-macos.sh"):
            self.run_tool(ROOT / "scripts" / script, "--version", "1.2.2", "--build-number", "1114",
                          "--skip-build", "--output", self.repo / "dist", "--derived-data", self.repo / "build",
                          error="Unknown option: --build-number")
