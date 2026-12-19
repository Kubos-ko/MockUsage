#!/usr/bin/env python3
"""Sign the final ZIP in the protected publishing job. No private key files."""
import base64
import os
from pathlib import Path
import plistlib
import subprocess
import zipfile


def sign(archive, private):
    with zipfile.ZipFile(archive) as package:
        info = plistlib.loads(package.read("MockUsage.app/Contents/Info.plist"))
    expected = base64.b64decode(info["MockUsageUpdatePublicKey"], validate=True)
    public = subprocess.check_output(["openssl", "pkey", "-pubout", "-outform", "DER"], input=private)
    # RFC 8410 SubjectPublicKeyInfo for an Ed25519 public key.
    if len(expected) != 32 or public != bytes.fromhex("302a300506032b6570032100") + expected:
        raise ValueError("The signing key does not match the key embedded in the application")
    signature = archive.with_suffix(".zip.sig")
    subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", "/dev/stdin",
                    "-in", str(archive), "-out", str(signature)], input=private, check=True)
    subprocess.run(["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER",
                    "-inkey", "/dev/stdin", "-in", str(archive), "-sigfile", str(signature)],
                   input=public, check=True)


if __name__ == "__main__":
    key = os.environ.pop("MOCKUSAGE_UPDATE_SIGNING_KEY").strip().encode()
    if not key:
        raise SystemExit("Missing update signing key")
    archive, = Path("dist").glob("MockUsage-*-macos-universal.zip")
    sign(archive, key + b"\n")
