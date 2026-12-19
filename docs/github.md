# GitHub publishing and security

## Repository and installation

The public repository is `Kubos-ko/MockUsage`. Download a release ZIP for the universal macOS app, or clone/download the source and follow README. Releases contain no account settings. Add your authenticated Docker containers in Sources after installation.

The published code and PNG previews use synthetic data. Private runtime files and local audit deny-lists are excluded. New maintainer commits use the public Kubos-ko handle and its ID-based [GitHub noreply address](https://docs.github.com/en/account-and-profile/reference/email-addresses-reference). Earlier commits retain their generic contributor identity. No personal certificate or signing key is needed by CI.

## Automatic merging

The **Enable auto-merge** workflow requests native GitHub auto-merge for non-draft pull requests to `main` opened or updated by the repository owner from a branch in this repository. The owner must also be the PR author. Forks, Dependabot and other authors are excluded. Keep work in draft until it is ready to merge. Use **Disable auto-merge** to stop a pending merge. A new owner push, reopening the PR or marking it ready can enable it again.

The job uses the temporary GitHub Actions token and checks out no code. It targets the event's head SHA and uses a merge commit to retain original authors and commit IDs. It has no branch protection bypass.

The repository must have **Allow auto-merge** enabled. The active `main` ruleset requires a pull request, a current branch, successful `tests`, `Analyze (python)`, `Analyze (swift)` and the aggregate `CodeQL` result from GitHub Code Security. A successful analysis job alone does not ensure the scan passed. No approving review is required. Force pushes and branch deletion remain blocked.

## Workflows

- **Validate:** audits tracked content and history, runs offline Python/Swift tests, builds the host and widget, scans the signed bundle, and uploads an installable ZIP plus SHA-256 checksum for seven days.
- **CodeQL:** scans Python on Linux and Swift on Apple silicon on pushes and pull requests to main, and weekly. The Swift job traces a native Debug build of the app and widget.
- **Dependabot:** checks pinned GitHub Actions weekly. CodeQL initialization and analysis are grouped so both steps stay on the same commit.
- **Main checks and release** runs Validate and CodeQL on the merged commit, then publishes a new stable version when eligible.

Validate and Swift CodeQL use the standard [macOS 26 Apple silicon runner](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md) with Xcode 26.6. The JavaScript actions use Node.js 24. When updating a pin, check the action's runtime and keep the two CodeQL pins identical.

Swift tests run natively on Apple silicon. Validate runs `scripts/build.sh`, which cross-compiles the release for Intel (`x86_64`) and Apple silicon (`arm64`). After signing, the script checks both the app and the embedded widget with `lipo` and fails before packaging if either slice is missing. A native Intel runtime test still requires an Intel Mac. The minimum deployment target remains macOS 14.

Actions are pinned to commit hashes, use minimal permissions and do not receive provider credentials. Untrusted pull requests do not publish releases. Local reset tests are synthetic. CI has no Docker sessions or real reset credentials.

On a pull request, Validate checks out the submitted head SHA with full history. This keeps the temporary GitHub test merge and its generated author out of the audit without allowing personal addresses in real commits. The branch must be current with main before merging. CodeQL still analyzes the proposed merge. After merging, Validate checks the resulting main history again.

## Main checks and releases

1. Increase `MARKETING_VERSION` in `project.yml` to a stable `major.minor.patch` version and increment `CURRENT_PROJECT_VERSION`. Regenerate the project with `xcodegen generate`. Update README and add a matching version and build heading in CHANGELOG.
2. Merge through the protected branch. A normal push starts **Main checks and release**. [GitHub suppresses push triggers for its workflow token](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow), so a separate job watches owner PRs for up to 58 minutes. If GitHub Actions merged the expected head, it dispatches the same workflow on `main` with the merge SHA. The dispatch job checks out no code and has no repository contents write permission.
3. Validate and CodeQL run in parallel on `main`. Only after both succeed can a separate publishing job download the artifact from that same run. It verifies the SHA-256 checksum and both bundle identifiers, versions and builds. It checks that the tested SHA is still the tip of `main`.
4. A version newer than all published stable versions produces a lightweight `vX.Y.Z` tag and a public GitHub Release with the universal ZIP, its checksum, detached signature, changelog and demo gallery. The first run also picks up an unreleased version already on `main`. Unchanged versions, build-only updates and rollbacks do not publish again. Existing tags are never moved. The app asks before installing a release.

For recovery after a delayed merge or a failed run, choose **Actions → Main checks and release → Run workflow** on `main` and leave the SHA field empty. This repeats all checks. If tag creation succeeded before publication failed, the workflow can reuse that tag only on the same commit. Check for an incomplete draft before retrying. No personal access token or provider credentials are needed.

## Free public-repository protections

GitHub's standard hosted Actions runners are free for public repositories. Public repositories support free CodeQL code scanning and automatic secret scanning. Enable secret-scanning push protection and Dependabot vulnerability alerts in repository settings as available. Do not select paid larger runners or purchase a security plan for these public-repository checks.

Secret scanning and custom privacy checks complement each other: GitHub does not recognize arbitrary company/account names as secrets. Run the local audit with a private term list before publication. No scanner proves that arbitrary sensitive text can never exist; review source, metadata and images as well.

Official references (checked 18 November 2026):

- [Actions billing](https://docs.github.com/en/actions/concepts/billing-and-usage)
- [GitHub security features](https://docs.github.com/en/code-security/getting-started/github-security-features)
- [Secret scanning](https://docs.github.com/en/code-security/concepts/secret-security/secret-scanning)
- [CodeQL action release notes](https://github.com/github/codeql-action/releases)

## Signing

Beginning with 0.12.0, the release job uses the `mockusage-releases` GitHub environment, restricted to the `main` branch. Its `MOCKUSAGE_UPDATE_SIGNING_KEY` secret holds the Ed25519 signing key in PEM format. Only the signing step gets that value. It passes the key to OpenSSL on standard input, checks the matching public key in the packaged app, signs the exact archive and verifies the detached signature before publication. Test jobs and fork PRs do not need a signing secret.

The embedded `MockUsageUpdatePublicKey` in `Config/App-Info.plist` is the base64-encoded 32-byte public key. An independent distribution needs its own key pair, release repository and environment. Never put the private key in source control or an archive. Keep the signing secret available for the lifetime of the update channel. Losing or replacing it requires a manual installation to establish trust in a different key.

Local and CI archives are ad-hoc signed. They do not contain an Apple Development or Developer ID certificate, Apple account, Team ID, provider account data or a machine identifier in the signature. They are not notarized. Build debug maps are stripped before signing so developer home paths are not shipped. A future notarized release needs separately managed Developer ID credentials; never commit those keys or certificates.
