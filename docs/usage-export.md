# Optional gateway export

Mock Usage 0.13.0 can report usage for a single source to a compatible, privately operated gateway. Export starts off for every source. Leaving it off preserves local polling, notifications, the menu bar and widgets. Pairing grants no model access, starts no inference and makes no changes to a subscription.

## Connect a source

1. In **Sources**, enable the container and refresh it. Pairing requires a successful, verified protocol 1 reading with an account fingerprint from the last 15 minutes. A cached reading cannot be paired.
2. Open **Telemetry** in the gateway as the owner of the matching personal plan. Create a device with a distinct name. Keep the signed-in tab open. The single-use code lasts five minutes.
3. Choose **Pair gateway…** on that individual source. Enter your trusted telemetry HTTPS origin, such as `https://telemetry.example.org`, and the 16-character code. Choose **Check device**. A port is allowed. Paths, credentials, query strings and fragments are rejected.
4. Verify the origin, provider and device. Enter the eight digits shown on the Mac in the original gateway tab to approve the device. Cancel on either side if the details differ. Never send these numbers to another person.
5. On the Mac, confirm the approval and choose **Enable export**. The first export occurs on the next successful check. Use **Refresh source** for a manual source. Look for the send time on the source card and check the matching plan in the gateway.

During each pairing request the app pauses refreshes only for that source. Any scheduled check that falls due during the request stays due for the next timer tick. Checks continue normally while you review the device.

Use one paired source per account where possible. Grouped quota cards can contain several sources. Pairing two containers for the same account produces two independent measurement streams for shared capacity.

## Shared data

The gateway receives a stable SHA-256 fingerprint derived by the collector from the provider and account or workspace identifiers. This pseudonym links readings across devices. The server also sees ordinary network metadata, including the client IP address. Only pair a server whose access controls, retention and deletion policy you trust.

Each new event contains a random UUID, UTC measurement time, account fingerprint, adapter name and app version. Its only measurement fields are as follows.

| Fields | Meaning |
| --- | --- |
| Windows | Up to 64 distinct bucket and scope pairs, percentage used, optional duration in seconds and reset time. Five-hour and weekly limits map to `session` and `weekly`. Other supported primary and secondary windows keep their category. |
| Scopes | `all` and known model or feature names use fixed labels. Other labels become `model-` followed by 12 hex characters of a SHA-256 digest. These short aliases can still be recognizable. |
| Offers | Up to 16 numeric credit balances, extra USD balances, cloud USD offers, weekly allowance percentages or reset counts. Resets combine current grants from a complete inventory using the earliest expiry. If a grant has an unreadable expiry, valid grants remain visible locally and the export omits the combined count. A count does not guarantee immediate eligibility. |
| Missing values | Unavailable optional times are omitted. Unknown text-only offers and malformed measurements are skipped. A reading with no supported measurements is withheld. |

The export excludes provider credentials, raw account IDs, source and container names, Docker settings, grant IDs, confirmation bindings, free text, diagnostics, prompts and responses. Percentages describe observed usage. They cannot establish token counts or billing.

## Transport and storage

All three calls use JSON POST under `/gateway/v1/telemetry/` on the same origin. The client uses system TLS validation, refuses redirects, disables cookies, credential storage and response caching, and limits successful replies to 16 KiB.

1. `pairing/claim` submits the single-use code in the body. The client checks the provider, challenge and expiration.
2. `pairing/exchange` submits the short-lived proof in the authorization header only after local confirmation. The server must also approve the device. The resulting device token, origin and bound identity stay in a non-synchronizing macOS Keychain item. Configuration stores only the item's random identifier for this pairing.
3. `plan-snapshots` submits one event in `snapshots` using the device token. A receipt must acknowledge one import or duplicate. Each source allows one upload at a time. There is no queue, background catch-up or automatic replay.

## Stop sharing and troubleshoot

- Choose **Disconnect export** to stop future transfers and remove the local credential. Revoke the device under **Telemetry** as well. A request already delivered and readings retained by the server are outside local control.
- Pausing the source suspends sharing. Removing it, changing provider or container, changing the Docker connection or detecting another verified account disconnects export. Pair again for the intended account.
- If pairing is pending, approve the device in the original tab and confirm again. Check for duplicate device names. If a code expires, start over. If the server issued a token and the Mac could not save it, revoke the new device under **Telemetry** and start a fresh pairing. If the exchange was interrupted, first check whether the device was created and revoke it if present. The old proof cannot be reused after a successful exchange.
- A locked Keychain, stale reading or unverified runtime prevents export. Resolve the cause and refresh. Invalid or revoked credentials and upload conflicts disconnect the source. Rate limits delay subsequent sends in this app session using `Retry-After` or five minutes by default.
- On a network, TLS or server failure, the local app continues working. The next fresh check can send a new event. For a rollback, disconnect and revoke each device before installing an earlier release.

## Offline verification

Run `swift test` and `python3 -m unittest discover -s Tests -v`. The export tests use synthetic readings, an in-memory credential store and a simulated gateway. Check a signed installation with a disposable plan before a rollout, including Keychain access after restarting, provider mismatch, manual refresh, pause and revocation.
