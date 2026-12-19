"""Use disposable signing material only. Never read a release secret."""
import base64
import pathlib
import plistlib
import runpy
import shutil
import subprocess
import tempfile
import unittest
import zipfile


sign = runpy.run_path(str(pathlib.Path(__file__).parents[1] / "scripts/sign-update.py"))["sign"]


class UpdateSigningTests(unittest.TestCase):
    def test_signed_zip_and_rejection_of_an_unrelated_key(self):
        if not shutil.which("openssl") or not subprocess.check_output(["openssl", "version"]).startswith(b"OpenSSL "):
            self.skipTest("Requires OpenSSL with Ed25519 support")

        def temporary_key():
            return subprocess.check_output(["openssl", "genpkey", "-algorithm", "ED25519"])

        key = temporary_key()
        public = subprocess.check_output(["openssl", "pkey", "-pubout", "-outform", "DER"], input=key)
        with tempfile.TemporaryDirectory() as folder:
            archive = pathlib.Path(folder) / "fixture.zip"
            signature = archive.with_suffix(".zip.sig")
            with zipfile.ZipFile(archive, "w") as package:
                package.writestr("MockUsage.app/Contents/Info.plist", plistlib.dumps({
                    "MockUsageUpdatePublicKey": base64.b64encode(public[-32:]).decode()}))
            with self.assertRaises(ValueError):
                sign(archive, temporary_key())
            self.assertFalse(signature.exists())
            sign(archive, key)
            self.assertEqual(signature.stat().st_size, 64)
