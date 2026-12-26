# Quota monitoring improvements

Implemented on iOS and macOS:

1. **CLIProxyAPI discovery:** list active supported runtime accounts, select a sign-in, and reconnect an existing account.
2. **Proxy-hosted Codex quota:** fetch the selected credential's `wham` usage, preserving its ChatGPT workspace header when available.
3. **Proxy-hosted Claude quota:** show session, weekly, and model-specific quota windows.
4. **Proxy-hosted Antigravity quota:** show distinct quota groups and buckets with provider-reported percentages and reset times.
5. **Secure proxy setup:** normalize server, `/v1`, management UI, and management API URLs; preserve reverse-proxy prefixes; validate the connection; reject redirects, insecure remote HTTP, embedded credentials, and oversized responses; show actionable management/provider errors.
6. **Searchable provider chooser:** match provider names, descriptions, and quota types.
7. **Account search:** match all search words across account names, providers, and plans.
8. **Provider filter:** narrow the account list/sidebar to a linked provider.
9. **Quota-status filters:** show low quota (20% or less), exhausted quota, or accounts needing attention.
10. **Persistent sorting:** order by account order, least remaining quota, nearest upcoming reset, name, or provider, with deterministic ties.
11. **Quota overview:** show account count, low-quota count, attention count, and nearest upcoming reset without averaging unrelated provider quotas.
12. **Freshness and reset confirmation:** label snapshots older than an hour and reset times that have passed. Expired windows do not count as current available/exhausted quota; refresh must confirm the new allowance. Health follows visible quota settings and advances with time without sending network requests.
13. **Shared in-flight refreshes:** coalesce refreshes of one account. Credential replacement waits for older refreshes, then validates the new sign-in separately. Removing an account cancels its refresh.
14. **Bounded bulk refreshes:** run at most four account operations concurrently, continue other accounts after a failure, and stop scheduling after cancellation.
15. **Compatible API quota identity:** keep separate anonymous/nested windows and repeated IDs, preserve distinct named array entries when reordered, and reject boolean, nonfinite, or overflowing numeric input.

## Connect CLIProxyAPI

1. Choose **Add account → CLIProxyAPI**.
2. Enter your HTTPS server URL and **management password**, rather than an inference API key. Server-root, `/v1`, `/management.html`, and `/v0/management` addresses are accepted, including reverse-proxy prefixes. HTTP works only for `localhost`, `127.0.0.1`, and `[::1]`; localhost on an iPhone refers to that iPhone.
3. Select **Discover accounts**, choose an active Codex, Claude, or Antigravity sign-in, and supply the Antigravity project ID if it is absent from discovery metadata.
4. Select **Connect selected account**. A successful quota check precedes saving the connection. Add another connection to monitor another proxy account.

Configure remote management on CLIProxyAPI when connecting from another device. Missing runtime `auth_index` values, disabled accounts, and unsupported providers are omitted from discovery. A proxy account that is temporarily quota-exhausted remains discoverable.

The app sends only `GET auth-files` and `POST api-call` management operations. Forwarded destinations are fixed quota endpoints; Antigravity's forwarded POST reads a quota summary. It never fetches `auth-files/download`, changes configuration or cooldown state, consumes reset credits, reads request telemetry queues, or generates model traffic. It does not treat request/token telemetry as remaining subscription quota or estimate dollar/token capacity from percentages.

The management key and minimal routing metadata are stored in the existing synchronizable Keychain. Provider tokens remain on CLIProxyAPI. This provider does not support Worker polling or device snapshot publishing in this version. Private provider protocols can change; the local simulation establishes client behavior, not access to any particular live deployment.

## Contract sources

- [CLIProxyAPI management request/response implementation](https://github.com/router-for-me/CLIProxyAPI/blob/HEAD/internal/api/handlers/management/api_tools.go)
- [Official Codex quota client](https://github.com/router-for-me/Cli-Proxy-API-Management-Center/blob/HEAD/src/features/quota/providers/codex/data.ts)
- [Official Claude quota client](https://github.com/router-for-me/Cli-Proxy-API-Management-Center/blob/HEAD/src/features/quota/providers/claude/data.ts)
- [Official Antigravity quota client](https://github.com/router-for-me/Cli-Proxy-API-Management-Center/blob/HEAD/src/features/quota/providers/antigravity/data.ts)

## Verification

The existing XCTest suite includes parser, history, consent, notification, and account tests. `QuotaImprovementsTests` adds proxy contract parsing, secure URL handling, stable compatible metric identities, account search/filtering, bottleneck/freshness rules, coalescing, relink serialization, and bounded concurrency tests.

Local verification on 2026-10-27: 223 tests passed, two existing live Worker tests skipped because their fixtures were not configured, and no tests failed. All 14 new improvement tests ran, including the real HTTP simulation test. Unsigned iOS Release and universal arm64/x86_64 macOS Release builds passed, as did the tracked-secret policy and diff whitespace checks. No live CLIProxyAPI deployment was contacted and no release was deployed.

For real HTTP client checks without real provider credentials, start the local simulation:

```sh
postman simulation run postman/simulations/cliproxyapi.sim.yaml --port 48317 --no-history --output ndjson
```

Set `WHENRESET_PROXY_SIMULATION_URL=http://127.0.0.1:48317/cliproxy` in the test runner's environment. `testProxyOverRealHTTPAgainstLocalSimulation` exercises discovery, all three provider requests, 401/403/404 errors, HTML errors, redirects, and the response-size limit. It skips when that environment variable is absent. The simulation's synthetic fixtures validate the outgoing token placeholder, account/workspace routing, provider destination, HTTP method, and Antigravity project body. Nothing is published to Postman.
