# Sign-in hand-off evals

Does a page the Mac is signed in to open signed in on the iPhone? Two passes, about a minute each, on a Mac.

| File | What it does |
| --- | --- |
| `harness.swift` | The phone's half: the shipped `SiteDataHandOff.swift`, a private data store and an iPhone-named web view. Never shows a window. |
| `export_model.py` | The Mac's half as a model (`MobileSiteDataExporter`, `site_data::package`), before and after 2026-12-27. |
| `classes.py` | Every cookie and storage class against a local HTTPS server with made-up values. Exits 1 when one fails. |
| `live.py` | The sites in `sites.json` with the sessions this Mac already has. It signs in nowhere. |

```sh
swiftc -swift-version 6 -parse-as-library ../../CmuxMobileKit/Sources/CmuxMobileWorkspaces/SiteDataHandOff.swift harness.swift -o /tmp/harness
python3 classes.py --harness after=/tmp/harness
python3 -I live.py --help
```

`live.py` reads cookies through `cmux browser` in background tabs it closes. Values stay in memory and the harness's
stdin, on the Mac they came from: the pass refuses to print or save text that contains one. Never run it on a fleet Mac.

## What cannot move

- **Device-bound sessions**: a private key the browser will not export (`CryptoKey` with `extractable: false`, Device
  Bound Session Credentials, passkeys). The cookies go; the server asks for a signature only the Mac can make.
- **Cloudflare's clearance** (`cf_clearance`): tied to the browser and address that earned it. The phone earns its own.
- **Sites that refuse phones**: Slack's web client sends every phone browser to its app, signed in or not.
- **Sign-ins kept only in IndexedDB**: not carried. None of the sites in `sites.json` with a session here needs it.
