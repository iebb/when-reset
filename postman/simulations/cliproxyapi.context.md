# CLIProxyAPI quota simulation

Created 2026-10-27 from upstream CLIProxyAPI management handlers and its official quota UI. The contract and commands are documented in `docs/quota-improvements.md`; the fixture source is `postman/mocks/cliproxyapi/default.js`.

## Purpose

Exercise the Swift provider's actual URLSession transport and parsing without live management keys or provider tokens.

## Execution

Start the simulation using the command in `docs/quota-improvements.md`. Supply its listening address plus `/cliproxy` as `WHENRESET_PROXY_SIMULATION_URL` in the XCTest runner environment, then run `QuotaImprovementsTests/testProxyOverRealHTTPAgainstLocalSimulation`. Stop the simulation with Ctrl-C after tests. The initial `listening` event and subsequent `request` events establish that the client reached the simulation; no verbose header/body logging is needed.

## Assumptions

- 2026-10-27: an iOS Simulator can reach the host's loopback simulation, including a reverse-proxy-style path prefix (observed in the local XCTest HTTP run).
- 2026-10-27: fixtures model the documented routing contract and quota shapes; they cannot establish live provider permissions, remote-management configuration, or protocol stability (source review).

## Observations

- 2026-10-27: the single CLIProxyAPI member served discovery, Codex, Claude, and Antigravity quota reads plus authentication, missing-route, HTML, redirect, and oversized-response fixtures. No member was idle; no redirect destination was requested (local XCTest run and simulation request log).

## What did not work

- 2026-10-27: Postman CLI 1.75.0 rejected a directory in a simulation member's `path` with “must point to a file”; pointing to `config.yaml` started the simulation successfully (local CLI run).
