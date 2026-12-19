"""Exercise the release gate without network access or Git mutations."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import zipfile


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("publish", ROOT / "scripts/publish-release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTests(unittest.TestCase):
    repo = "example/project"
    sha = "a" * 40
    tag = "v1.10.0"

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(scratch.name)
        Path("project.yml").write_text('MARKETING_VERSION: "1.10.0"\nCURRENT_PROJECT_VERSION: 21\n')
        Path("CHANGELOG.md").write_text("## 1.10.0 (build 21)\n\n- New feature\n\n## 1.9.9 (build 20)\n\n- Earlier feature")
        Path("README.md").write_text('## UI previews\n\n<img src="docs/images/demo.png">\n\n## Install\n')
        Path("dist").mkdir()
        self.archive = Path("dist/MockUsage-1.10.0-macos-universal.zip")
        self.checksum = self.archive.with_suffix(".zip.sha256")
        self.signature = self.archive.with_suffix(".zip.sig")
        self.signature.write_bytes(bytes(64))
        self.package()
        self.releases = "v1.9.9\nv1.8.0"
        self.main = self.sha
        self.refs = []
        self.writes = []

    def package(self, widget_version="1.10.0"):
        root = "MockUsage.app/Contents/"
        with zipfile.ZipFile(self.archive, "w") as archive:
            for path, suffix, version in [(root, "", "1.10.0"),
                                          (root + "PlugIns/MockUsageWidget.appex/Contents/", ".widget", widget_version)]:
                archive.writestr(path + "Info.plist", plistlib.dumps({
                    "CFBundleIdentifier": "local.mockusage.app" + suffix,
                    "CFBundleShortVersionString": version, "CFBundleVersion": "21"}))
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.checksum.write_text(f"{digest}  {self.archive.name}\n")

    def fake_gh(self, *args):
        if args[:2] == ("release", "create"):
            self.notes = Path(args[args.index("--notes-file") + 1]).read_text()
            self.writes.append(args)
            return "Published"
        if args[:3] == ("api", "--method", "POST"):
            self.writes.append(args)
            return ""
        if args[1].endswith("/releases"):
            return self.releases
        if "/git/matching-refs/" in args[1]:
            return json.dumps(self.refs)
        if args[1].endswith("/branches/main"):
            return self.main
        self.fail(f"Unexpected operation {args}")

    def publish(self):
        with patch.object(release, "gh", self.fake_gh), contextlib.redirect_stdout(io.StringIO()):
            release.publish(self.repo, self.sha)

    def test_numeric_version_bump_publishes_only_verified_assets_on_the_checked_commit(self):
        Path("dist/unrelated.txt").write_text("fixture")
        self.publish()
        tag, publication = self.writes
        self.assertIn("ref=refs/tags/" + self.tag, tag)
        self.assertIn("sha=" + self.sha, tag)
        self.assertEqual(publication[:3], ("release", "create", self.tag))
        self.assertIn("--verify-tag", publication)
        self.assertEqual(publication[-3:], (str(self.archive), str(self.checksum), str(self.signature)))
        self.assertIn("New feature", self.notes)
        self.assertNotIn("Earlier feature", self.notes)
        self.assertIn(f"/{self.sha}/docs/images/demo.png", self.notes)
        self.assertIn(f"/download/{self.tag}/{self.archive.name}.sha256", self.notes)

    def test_invalid_signature_size_stops_before_creating_a_tag(self):
        self.signature.write_bytes(b"invalid")
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.writes)

    def test_same_version_rollback_and_stale_main_do_nothing(self):
        for self.releases in [self.tag, "v2.0.0", "v1.10.1"]:
            self.publish()
        self.releases = "v1.9.9"
        self.main = "b" * 40
        self.publish()
        self.assertFalse(self.writes)

    def test_never_moves_tag_and_can_recover_after_tag_creation(self):
        self.refs = [{"ref": "refs/tags/" + self.tag, "object": {"sha": "b" * 40}}]
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.writes)
        self.refs[0]["object"]["sha"] = self.sha
        self.publish()
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.writes[0][:2], ("release", "create"))

    def test_archive_tampering_widget_mismatch_and_invalid_version_fail_before_writes(self):
        self.archive.write_bytes(self.archive.read_bytes() + b"changed")
        with self.assertRaises(ValueError):
            self.publish()
        self.package(widget_version="1.9.9")
        with self.assertRaises(ValueError):
            self.publish()
        Path("project.yml").write_text('MARKETING_VERSION: "1.10.0-preview"\nCURRENT_PROJECT_VERSION: 21')
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.writes)
