# Local widget validation

## 0.11.0

The local test started with two expired, renewable Claude Code 2.1.352 sessions. A CLI-only initialization restored the first session. The usage collector restored the second and returned current windows for both. After installing the universal build, the large widget recorded three live accounts and another timeline with a newer capture on the next automatic poll.

An isolated notification center delivered an unlock event to the host in an integration test. The test verified that an unchanged widget snapshot still triggers a timeline request with network refresh disabled. A second test used a simulated Docker executable and verified one eligible read across repeated resume events. Paused, manual and rate-limited sources were skipped. These tests do not lock the Mac or broadcast a system unlock event.

The local suites passed 69 Python and 18 Swift tests. The app and extension contain both Intel and Apple silicon slices. No real reset was submitted.

## 0.10.0 (18 December 2026)

With Docker stopped, the existing installation retained old readings and the extension was missing from PlugInKit. The updated build was installed after restoring Docker and signing back in. The large widget timeline received three live accounts, then received newer readings on the next automatic poll. All three family layouts were rendered separately with synthetic data. Tests cover missing selections, expiry, sign-out, offline retry, runtime upgrades and rollback. No live reset or model inference was used.

## 0.9.0

Validated on 18 November 2026 with the locally installed, ad-hoc signed 0.9.0 build.

The previous entity-backed parameters were retained by the editor but failed during timeline resolution with an App Intents entity-registration error. Labeled scalar account IDs now reach the timeline provider without depending on that entity registry.

| Size | Editor check | Timeline receipt |
| --- | --- | --- |
| Small | A specific Claude account was selected; the user confirmed it appeared on the desktop | Capacity 1, selected slots 1, rendered accounts 1 |
| Medium | Two different accounts were selected; reopening the editor retained their order | Capacity 2, selected slots 2, rendered accounts 2 |
| Large | Three accounts were selected; reopening the editor retained all three in the chosen order | Capacity 3, selected slots 3, rendered accounts 3 |

The automation surface sometimes selected a different desktop widget window after closing the editor. Therefore, medium and large desktop pixels were not independently captured as proof of the edited instance. Editor persistence and provider-side delivery were directly verified. The small widget's visible result was additionally confirmed by the user.

No real reset was submitted. All 59 Python tests and 13 Swift tests passed. Public assets use synthetic data. The app bundle and public Git history passed the privacy scanner, including a local-only list of private names.

## Restart and background-refresh verification (0.9.1)

On 18 November 2026, the app was restarted while preserving the existing desktop widgets. Five configuration fingerprints were compared before and after: one automatic small widget, one explicitly selected small widget, a two-account medium widget, an automatic large widget and a three-account large widget. All five retained their selection fingerprints, including account order. All five produced renewed timelines and newer source-capture timestamps.

The app window was closed for background operation. No refresh button or reset was used. All three source snapshots advanced during the observation interval. A temporary provider rate limit retried through the normal scheduler and subsequently returned fresh data. macOS still controls when a refreshed widget is painted; these measurements verify retained configuration, background collection and delivery to the widget timeline provider.

Local diagnostic history is bounded to 64 entries and contains selection hashes, counts and timestamps, never account names, raw account IDs, credentials or usage values. It is excluded from Git and release archives.
