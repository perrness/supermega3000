#!/usr/bin/env python3
"""Exercise release planning with temporary Git history and no network."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


PLAN = Path(__file__).with_name("plan-release.py").resolve()


class ReleasePlanningTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.environment = {key: value for key, value in os.environ.items()
                            if not key.startswith(("GIT_", "GH_", "GITHUB_"))}
        self.environment.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        self.git("init", "-q", "--template=")
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "test@example.com")
        self.git("commit", "--allow-empty", "-qm", "Initial commit")
        self.git("tag", "v0.9.10")
        self.git("commit", "--allow-empty", "-qm", "Direct commit after tag")
        cli = self.root / "gh"
        cli.write_text(f"""#!{sys.executable}
import json, os, sys
fixtures = json.loads(os.environ["MOCK_GITHUB"])
assert sys.argv[1:5] == ["api", "--hostname", "github.com", "--include"]
path = sys.argv[5].removeprefix("repos/perrness/supermega3000/")
status, body = fixtures.get(path, [404, {{}}])
print(f"HTTP/2 {{status}}")
print("Content-Type: application/json")
print()
print(json.dumps(body))
sys.exit(0 if status == 200 else 1)
""")
        cli.chmod(0o700)

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.root, env=self.environment, check=True, text=True, stdout=subprocess.PIPE
        ).stdout.strip()

    def plan(self, fixtures, bump="patch", branch="main", sha=None):
        return subprocess.run(
            [sys.executable, PLAN, "--bump", bump, "--sha", sha or self.git("rev-parse", "HEAD"), "--notes", "notes.md"],
            cwd=self.root, capture_output=True, text=True, check=False,
            env={**self.environment, "PATH": f"{self.root}:{os.environ['PATH']}", "MOCK_GITHUB": json.dumps(fixtures),
                 "GITHUB_REF": f"refs/heads/{branch}", "GITHUB_OUTPUT": str(self.root / "output")},
        )

    @staticmethod
    def latest(tag="v0.9.10"):
        return {"releases/latest": [200, {"tag_name": tag, "draft": False, "prerelease": False}]}

    def test_first_release_includes_direct_commits(self):
        result = self.plan({"releases?per_page=1": [200, []]}, bump="major")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "output").read_text(), "version=0.1.0\n")
        self.assertEqual((self.root / "notes.md").read_text(), "Other changes\n\n- Direct commit after tag\n- Initial commit\n")

    def test_increments_and_notes_range(self):
        for bump, version in [("patch", "0.9.11"), ("minor", "0.10.0"), ("major", "1.0.0")]:
            with self.subTest(bump=bump):
                result = self.plan(self.latest(), bump=bump)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((self.root / "output").read_text().splitlines()[-1], f"version={version}")
                self.assertEqual((self.root / "notes.md").read_text(), "Other changes\n\n- Direct commit after tag\n")

    def test_groups_features_fixes_and_other_changes(self):
        self.git("commit", "--allow-empty", "-qm", "feat(ui): Add update prompt")
        self.git("commit", "--allow-empty", "-qm", "fix!: Handle an expired login")
        self.git("commit", "--allow-empty", "-qm", "docs: Explain installation")
        result = self.plan(self.latest())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "notes.md").read_text(),
                         "New features\n\n- Add update prompt\n\nFixes\n\n- Handle an expired login\n\n"
                         "Other changes\n\n- docs: Explain installation\n- Direct commit after tag\n")

    def test_rejects_api_errors_and_nonempty_first_release(self):
        for fixtures in [
            {"releases/latest": [503, {}]},
            {"releases?per_page=1": [403, {}]},
            {"releases?per_page=1": [200, [{"prerelease": True}]]},
        ]:
            self.assertNotEqual(self.plan(fixtures).returncode, 0)

    def test_rejects_bad_missing_divergent_and_colliding_tags(self):
        self.git("branch", "main-fixture")
        self.git("checkout", "-q", "v0.9.10")
        self.git("commit", "--allow-empty", "-qm", "Divergent")
        self.git("tag", "v1.2.3")
        self.git("checkout", "-q", "main-fixture")
        for tag in ["v00.1.0", "v18446744073709551615.9.10", "v0.1.0-rc", "v4.5.6", "v1.2.3"]:
            self.assertNotEqual(self.plan(self.latest(tag), bump="major").returncode, 0)
        remote_collision = {**self.latest(), "git/ref/tags/v0.9.11": [200, {}]}
        self.assertNotEqual(self.plan(remote_collision).returncode, 0)
        self.git("tag", "v0.9.11")
        self.assertNotEqual(self.plan(self.latest()).returncode, 0)

    def test_rejects_branch_wrong_sha_and_unchanged_history(self):
        self.assertNotEqual(self.plan(self.latest(), branch="other").returncode, 0)
        self.assertNotEqual(self.plan(self.latest(), sha="0" * 40).returncode, 0)
        self.git("checkout", "-q", "v0.9.10")
        self.assertNotEqual(self.plan(self.latest()).returncode, 0)


if __name__ == "__main__":
    unittest.main()
