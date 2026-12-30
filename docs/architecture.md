# Architecture

## Data path

`SwiftUI / menu bar → UsageStore → DockerBridge → docker exec → bundled Python collector → provider API`

The host receives normalized usage, account fingerprints, reset eligibility and runtime metadata. Credentials remain in the container. DockerBridge uses argument arrays rather than interpolated shell commands, validates source names, bounds process output and applies timeouts. Collector protocol 1 is checked before decoding.

UsageStore runs on the main actor, owns independent source states and a timer in common run-loop modes, groups verified account identities, persists settings/cache, and updates the widget snapshot. AppDelegate starts monitoring independently of dashboard visibility. MenuBarController observes store changes; the same selected accounts feed its bar image and percentage labels.

## Optional gateway export

A successful refresh can start one asynchronous export per paired source. UsageStore verifies account and Docker continuity against the Keychain binding. ExportReading creates a new allowlisted document. GatewayClient uses an ephemeral, redirect-denying URLSession and limits successful reply bodies to 16 KiB. Cancellation and an opaque item identifier guard completion after disconnection. Provider polling, menu rendering and widget updates run independently. See the [wire contract and failure behavior](usage-export.md).

## Adapters

`RUNTIME_ADAPTERS` maps exact versions to stable adapter IDs. `ADAPTERS` supplies `collect()`, `models(client_version)` and `redeem(intent)`. Existing bindings must not be silently repointed when introducing a new API implementation. `READ_ONLY_FALLBACKS` handles unknown versions. `UNSUPPORTED_RUNTIMES` records proven incompatibilities with reasons.

CodexWhamV1Adapter and ClaudeOAuthV1Adapter retain the original protocol. ClaudeOAuthV2Adapter adds precise percentages and a fallback for session and weekly entries in the consolidated limits array. It shares the authentication, catalog and guarded reset protocol with v1. Common transport and reset safeguards are shared; modifications require the full regression suite. OAuth usage endpoints are private provider interfaces and may evolve independently of runtime releases.

An adapter can opt into `renew_session()` for verified usage reads. Only a local expiry detected before a provider read triggers this path. The collector rechecks credentials under a nonblocking file lock and allows one attempt per five minutes. ClaudeOAuthV2Adapter sends a single stream-JSON initialization request to Claude Code, waits up to ten seconds for rotation and allows two seconds for shutdown. A successful renewal permits one fresh read. HTTP errors, model checks and grant operations never enter this path.

## Widget path

The host writes owner-only normalized snapshots to the widget extension's sandbox at `~/Library/Containers/local.mockusage.app.widget/Data/Library/Application Support/MockUsage/widget-usage.json`. Widget code reads relative to its own sandbox home. No App Group is required for this tested local unsandboxed-host setup.

WidgetKit uses AppIntentConfiguration, a WidgetConfigurationIntent and a DynamicOptionsProvider with scalar IDs backed only by that snapshot. Family-dependent parameter summaries expose 1/2/3 selection slots. WidgetAccount.resolve preserves chosen order, removes duplicates, respects capacity and never replaces a missing explicit selection with another account. Old all-empty configurations use automatic selection. The renderer limits rows and provides a dense three-account layout.

The host checks local registration at launch and at most once per 15 minutes while running. If the embedded extension is absent from the registration list, the host registers its own bundle with PlugInKit. Changed snapshots trigger a debounced timeline reload. WidgetKit schedules delivery. Future entries mark stale data at the earlier of window expiry and the freshness deadline. A minimal widget-read receipt records read time and account count for local diagnosis.

The host combines workspace wake and session activation with the macOS distributed `com.apple.screenIsUnlocked` notification. The latter is a best-effort refresh hint. No notification payload is trusted. The host coalesces events and requests a new timeline even for an identical snapshot, because macOS may have deferred the previous request while locked. Optional provider polling uses the existing per-source cooldown and retry rules.

## Storage

Host files under `~/Library/Application Support/MockUsage` include configuration.json, usage-cache.json, model-catalogs.json and optional last-reset-diagnostic.json. They are private runtime data, not release assets. Live reset inventory is stripped from host usage caches and widget snapshots.

Each container may contain a reset journal and a short-lived Claude preflight cache in its provider home. The preflight record contains a credential fingerprint, not a token, and expires after 15 seconds. A fresh profile, runtime and confirmation binding must match before reuse. The record is removed after submission.

## In-app updates

`AppUpdater` schedules checks independently of usage collection. A manual check works when automatic checks are disabled. `UpdateRelease` accepts numeric stable versions from the upstream GitHub latest-release API and constructs the download URLs from the version. An offer never starts a download without confirmation. The checksum binds the expected filename to the ZIP and the Ed25519 signature authenticates the complete archive.

`UpdateInstaller` stages the verified app next to its installed location. It checks both bundles, then uses a same-volume atomic exchange. The old process waits for a new instance to launch before terminating. If launch fails, a second exchange restores the previous app. The new instance registers its embedded widget and requests a timeline reload. Source settings, provider homes, widget data and system-managed widget configuration are outside the exchange. Update installation and limit resets exclude one another.

## Reset lifecycle

Explicit UI confirmation → host freshness/runtime/grant checks → container runtime check → fresh profile and usage validation → durable reservation → one POST → normalized outcome → usage reconciliation.

The reservation is written and synced before POST. Unknown outcomes block duplicates across restarts. Repeated read throttling never triggers a POST retry. Confirmation expiry is evaluated after any preflight wait. Diagnostic output uses an allowlist of stage, outcome, HTTP status, bounded delay and known reason codes; no arbitrary server messages or credentials are exported.

## Reference

The configurable widget follows Apple's [Making a configurable widget](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget) and [family-dependent parameter summaries](https://developer.apple.com/documentation/appintents/parametersummaryswitchcondition/init(_:_:)-4vxvs). These are implementation references, not claims that the local snapshot transport is suitable for App Store distribution.
