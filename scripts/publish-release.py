#!/usr/bin/env python3
"""Publish the validated main artifact once per stable marketing version."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import zipfile


VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"


def version_info(project):
    versions = re.findall(r'^\s*MARKETING_VERSION:\s*"(' + VERSION + r')"\s*$', project, re.M)
    builds = re.findall(r"^\s*CURRENT_PROJECT_VERSION:\s*([1-9][0-9]*)\s*$", project, re.M)
    if len(versions) != 1 or len(builds) != 1:
        raise ValueError("Expected one stable version and one build number in project.yml")
    return versions[0], builds[0]


def is_new_version(version, published):
    def parts(value):
        return tuple(map(int, value.split(".")))

    return all(parts(version) > parts(tag[1:]) for tag in published if re.fullmatch("v" + VERSION, tag))


def verify_artifact(directory, version, build):
    archive = directory / f"MockUsage-{version}-macos-universal.zip"
    checksum = archive.with_suffix(".zip.sha256")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if checksum.read_text().strip() != f"{digest}  {archive.name}":
        raise ValueError("The SHA-256 file does not match the release archive")
    with zipfile.ZipFile(archive) as package:
        root = "MockUsage.app/Contents/"
        for folder, identifier in [(root, "local.mockusage.app"),
                                   (root + "PlugIns/MockUsageWidget.appex/Contents/", "local.mockusage.app.widget")]:
            info = plistlib.loads(package.read(folder + "Info.plist"))
            if (info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (
                    identifier, version, build):
                raise ValueError("Unexpected bundle identity, version or build number")
    return archive, checksum


def release_notes(repo, sha, version, build, archive):
    url = f"https://github.com/{repo}"
    download = f"{url}/releases/download/v{version}/{archive.name}"
    changelog = Path("CHANGELOG.md").read_text()
    section = re.search(rf"^## {re.escape(version)} \(build {build}\)\n(.*?)(?=^## |\Z)", changelog, re.M | re.S)
    changes = section.group(1).strip() if section else f"[Changelog]({url}/blob/{sha}/CHANGELOG.md)"
    readme = Path("README.md").read_text()
    gallery = readme.partition("## UI previews\n")[2].partition("\n## ")[0].strip()
    gallery = gallery.replace("(docs/images/README.md)", f"({url}/blob/{sha}/docs/images/README.md)")
    gallery = gallery.replace('"docs/images/', f'"https://raw.githubusercontent.com/{repo}/{sha}/docs/images/')
    gallery = gallery.replace("?raw=true", "")
    return f"""**Mock Usage {version} (build {build})** supports macOS 14 and later on Intel and Apple silicon.

[**Download the universal ZIP**]({download}) · [SHA-256 checksum]({download}.sha256) · [Update signature]({download}.sig)

### What's new

{changes}

### Installation

In Mock Usage 0.12.0 or later, open **Settings → Software updates**. The app verifies the update signature automatically.
For manual installation, download the ZIP and checksum to the same folder and run `shasum -a 256 -c {archive.name}.sha256` there.
Extract the ZIP, quit any running copy of Mock Usage and move the app to Applications.
The app and widget are ad-hoc signed and are not notarized. [Setup guide]({url}/blob/{sha}/README.md#install)

{gallery}
"""


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def publish(repo, sha):
    version, build = version_info(Path("project.yml").read_text())
    tag = "v" + version
    api = f"repos/{repo}"
    releases = gh("api", f"{api}/releases", "--paginate", "--jq",
                  ".[] | select(.draft == false and .prerelease == false) | .tag_name").splitlines()
    if not is_new_version(version, releases):
        print(f"Skipping {tag}. This version or a newer version is already published.")
        return
    archive, checksum = verify_artifact(Path("dist"), version, build)
    signature = archive.with_suffix(".zip.sig")
    if signature.stat().st_size != 64:
        raise ValueError("Expected a detached Ed25519 update signature")
    notes = release_notes(repo, sha, version, build, archive)
    refs = json.loads(gh("api", f"{api}/git/matching-refs/tags/{tag}"))
    ref = f"refs/tags/{tag}"
    existing = next((item for item in refs if item["ref"] == ref), None)
    if existing and existing["object"]["sha"] != sha:
        raise ValueError(f"{tag} already points to a different object. No tag was moved.")
    if gh("api", f"{api}/branches/main", "--jq", ".commit.sha") != sha:
        print("A newer main commit is available. Skipping this older run.")
        return
    if not existing:
        gh("api", "--method", "POST", f"{api}/git/refs", "-f", f"ref={ref}", "-f", f"sha={sha}")
    with tempfile.TemporaryDirectory() as directory:
        body = Path(directory) / "notes.md"
        body.write_text(notes)
        print(gh("release", "create", tag, "--repo", repo, "--verify-tag", "--title",
                 f"Mock Usage {tag}", "--notes-file", str(body), str(archive), str(checksum), str(signature)))


if __name__ == "__main__":
    if os.environ.get("GITHUB_REF") != "refs/heads/main" or os.environ.get("GITHUB_EVENT_NAME") not in (
            "push", "workflow_dispatch"):
        raise SystemExit("Releases require a main push or main dispatch")
    publish(os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"])
