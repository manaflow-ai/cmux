# cmux helper store (DEV prototype)

This document defines the package boundary for a future helper store. The current implementation is deliberately
DEV-only. `RemoteLayerHelperStore.swift` is compiled under `#if DEBUG`, has no menu item, settings row, control-socket
method, CLI verb, MCP tool or other release entry point, and is not reachable from a release build.

## Package

A package is a signed macOS `.app` bundle. Its `Info.plist` carries these required keys:

| Key | Type | Meaning |
| --- | --- | --- |
| `CMUXHelperAccess` | string | `none`, `see` or `control`. This is the access the helper requests from cmux. The person's existing helper approval still grants access. |
| `CMUXHelperBackground` | boolean | Whether the helper is designed to run without a visible pane. This is metadata for future scheduling policy. |
| `CMUXHelperStoreID` | string | Stable store id. It must equal the manifest `id`. |
| `CMUXHelperVersion` | string | Package version. It must equal the manifest `version`. |
| `CMUXHelperMinimumCmuxVersion` | string | The lowest cmux version that may launch the helper. Versions are dot-separated integers. |

The signature must be valid for the complete app bundle, including nested code. The signing team id must be the
manifest's `developer_team_id`. The prototype requires `notarized: true` in the manifest. That flag is a publisher
attestation in this first format. A future store service must sign manifests or obtain them over an authenticated,
trusted channel before this is exposed to people.

## Manifest

The manifest is JSON with the following shape:

```json
{
  "id": "com.example.palette-helper",
  "name": "Palette Helper",
  "developer_team_id": "ABCDE12345",
  "version": "1.2.0",
  "download_url": "https://downloads.example.invalid/palette-helper-1.2.0.app",
  "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "notarized": true
}
```

The `sha256` is the lowercase SHA-256 of a canonical app tree. Walk regular files below the `.app`, sort by their
relative POSIX path, and hash `relative path`, a NUL byte, file bytes, and another NUL byte for each file in that order.
Symlinks are rejected. This makes the digest independent of the download transport while covering the whole bundle.
The DEV implementation accepts HTTPS download URLs and receives an already downloaded `.app`; fetching and quarantine
handling stay outside this storage primitive.

## Managed copy and checks

The managed root is `<Application Support>/cmux-next/<cmux bundle id>/helpers`. Each version is staged privately and
then moved into `<id>/<version>/helper.app` with its `manifest.json`. Installation does this in order:

1. Validate manifest fields and the canonical app-tree digest.
2. Check the complete code signature and read the developer team id.
3. Match the team id and all five Info.plist keys to the manifest/current cmux version.
4. Require `notarized: true`.
5. Check the revocation list.
6. Copy the verified app and manifest through a staging directory and replace that version atomically.

`verify(id:)` re-reads the managed manifest and app on every call. A revoked entry therefore disables a helper before a
future launch, while leaving the files available for diagnostics. Revocations live in `revocations.json` under the
managed root. An entry with only an id revokes every version. Supplying `version` and/or `sha256` narrows the match.

The prototype has no launch integration. The future launcher must call `verify(id:)` immediately before starting a
helper and refuse every failure, including a malformed revocation list.
