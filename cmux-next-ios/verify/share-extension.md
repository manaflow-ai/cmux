# Share extension: photos, videos and files to Chief, an agent chat or a terminal

Aziz, 2026-12-20: "when I tap Share on images/videos, cmux shows in the share sheet; I can share images
and media to Chief or to an agent or terminal session, paste and send it there, optionally with text.
Must work with multi-select."

## How it works

1. **The sheet** (`ShareExtension/`, `CmuxMobileShareUI`). The extension (`<app>.share`) takes up to
   20 images, movies or files (or one link or text, which becomes the message). It copies each item
   into the App Group inbox as it loads (a clone on APFS, so a large video costs no space or time) and
   shows the destination list (Chief first and picked by default, then Recents, Agents, Terminals, with
   search; Chief drawn as its monogram, the avatar the app last had) above the Workspaces list's inline
   composer card, open: the items as 100 pt tiles and file chips, the message, the destination and the
   round send button in the app's accent, and the composer's **+** attach menu (Photos & Videos,
   Files, Paste Image while the clipboard has one) adding items after the shared ones, up to 20 in
   all (`ShareAttachMenu`; no Camera: an app extension cannot use it) (`ShareComposerCard`; its measures are pinned to
   `InlineTaskComposer`'s by `ShareComposerParityTests`). Send writes the job (`job.json` last, so a half-written job is never read) and opens the
   app with `<app>://share?job=<uuid>`.
2. **The list** comes from `ShareSnapshots.save`, which the app writes when it goes to the background:
   Chief, each workspace's agent chats and terminals, with each Mac's name and whether it is online.
   The extension never talks to a Mac.
3. **Sending** (`ShareDeliveries`, in the app). On open (and at each activation), the app claims every
   waiting job into its own `Application Support/ShareJobs` and sends them one at a time, with a
   banner (waiting, preparing, uploading N of M, sending, sent, failed + Retry):
   - Chief: one message with the images inline and each video made 720p (`ConversationVideoPreparation`,
     the composer's own 100 MB limit).
   - Agent chat: files uploaded to the Mac with the chat's uploader, then one prompt with the text and
     images inline.
   - Terminal: files uploaded with the terminal uploader, then the text and their Mac paths
     (shell-quoted) pasted as one bracketed paste, always followed by Return: an agent CLI running
     there takes it as its prompt, a shell runs it as a command (`cat '/…/Crash report.pdf'`).
   A job for an offline Mac waits for it ("Sends when it's back"); nothing sends while the app is
   locked or in the background. Jobs older than 7 days are dropped.
4. **States in the sheet**: signed out, no Mac paired, app never opened, build without the App Group,
   a Mac offline, a stale list, an unreadable item, a failed save.

## Builds and signing

- Dev builds (Debug, Demo): the extension is built and embedded. The App Group is
  `group.$(CMUX_MOBILE_APP_BUNDLE_ID)`. Simulator builds are not signed with groups, so they work.
  A device build gets the group only when its profile grants it (`scripts/sign_device_app.py`
  `with_share_group`); without it the sheet says "Sharing isn't available in this build".
- Distribution (TestFlight, TestFlightStaging, AppStore, Beta): `CMUX_MOBILE_SHARE_EXTENSION = NO`,
  so the extension is built unsigned and never embedded (`project.yml`, the app target's
  `EXCLUDED_SOURCE_FILE_NAMES`). `testflight-build.sh` checks exactly the two notification
  extensions, so these builds are unchanged. Deleting the embedded appex in a build script instead
  breaks `xcodebuild archive`; `tests/test_ios_embedded_extensions.py` refuses it.

### To ship it in cmux (com.cmux.app) and cmux INTERNAL

These steps need a person signed in to the Apple Developer account with 2FA:

1. Register the App Groups `group.com.cmux.app`, `group.dev.cmux.app.internal` (INTERNAL) and
   `group.com.cmux.app.beta`, and the App IDs `<app>.share` for each, with the App Groups capability
   on both the app and its `.share` extension.
2. Create the profiles named in `project.yml` `CMUX_MOBILE_SHARE_EXTENSION_PROFILE`
   ("cmux App Store CI Share", "cmux Internal Distribution Share", "cmux Beta CI Share"), and
   regenerate the app's profiles so they carry the group.
3. Set `CMUX_MOBILE_SHARE_EXTENSION: "YES"` for those configurations, and add a check for
   `CmuxMobileShareExtension.appex` and its entitlements to `testflight-build.sh` beside the two
   notification extension checks.

## Verify

- Unit tests: `swift test --filter CmuxMobileShareTests` in `CmuxMobileKit` (inbox, claim, file names,
  directory, recents, snapshot, share URL, attach and the filled buttons' contrast);
  `CmuxMobileShellTests/ShareTerminalSendTests` (a terminal share is always submitted).
- Signer: `python3 ios/tests/test_cnx_review.py SignerTests` (the group only where the profile grants it).
- The sheet's states without the share sheet (DEBUG): `cmux-dev://share-preview?state=STATE`
  (`single`, `multi`, `text`, `video`, `file`, `chief`, `loading`, `failed-item`, `offline`, `stale`,
  `signed-out`, `no-mac`, `not-opened`, `unsupported`, `handed-off`, `save-failed`; `&scheme=dark`,
  `&query=TEXT`), and the banner: `cmux-dev://share-delivery?phase=PHASE` (`queued`, `waiting`,
  `preparing`, `uploading`, `sending`, `sent`, `failed`, `too-large`).
- End to end: in Photos select several photos and videos, Share, cmux, pick a destination, add text,
  Send; the app opens, the banner shows progress, and the chat, Chief or terminal on the Mac has them.
