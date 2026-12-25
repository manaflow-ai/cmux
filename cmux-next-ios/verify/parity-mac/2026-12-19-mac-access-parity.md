# The Mac app's access from the phone, with no click on the Mac (folders macOS guards, Screen Sharing, prompts)

- Section: Access
- Mac sends: the app's own Files & Folders grants (Desktop, Documents, Downloads, removable and network volumes; iCloud Drive and other cloud storage with Full Disk Access) reach the folder browser, previews and uploads hostd serves; Screen Sharing allows an approved phone with Full access at once; every Mac prompt a phone action can raise is listed in `verify/mac-prompts.json` with how the phone gets past it
- Phone: Folders opens a guarded folder whenever the Mac app may open it (that folder's own grant or Full Disk Access), and names the grant and the Mac when it may not; an upload into a guarded workspace without the grant lands in the Mac's private upload folder instead of waiting on a macOS prompt; an agent's denied read names the macOS permission; Screen Sharing starts without the Mac's Allow
- State: partial
- Notes: gaps still open, each named in `verify/mac-prompts.json` with its follow-up: page permissions, file choosers and downloads in streamed browser tabs, OSC 52 clipboard reads, Chief's take-over request, a guest share-link consent, a folder's own harness. Guard: `tests/test_phone_answers_mac_prompts.py`
