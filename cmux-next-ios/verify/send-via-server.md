# Send while the Mac is away: the phone's chat prompts held by our server

Leo, 2026-11-30: "But typing, I feel like the typing act itself should not rely on anything, because you can
just type and you can just send, and that can eventually just be like caught and, you know, queued up by our
servers" and "peer-to-peer, we don't need to always have that, is my point". On App Review: "we simply
guarantee the encrypted thing and it's an opt-in or whatever."

Today a chat prompt typed on the phone needs the live link to the Mac. While the link is down (the screen
locked, a network change, the Mac asleep) the phone's outbox (`cmux-composer-send` `PromptOutbox`) keeps the
prompt for its 30 s quiet window and then gives the text back. With this change the prompt goes to our server
instead, end-to-end encrypted, and the Mac takes it when it is reachable again. The direct link stays the fast
path.

## Most of it exists

The store-and-forward mailbox is built and merged (PROTOCOL.md "Reply mailbox" and "Store and forward
(`mailbox-send-v1`)"; SECURITY.md "Notification replies"):

- Phone (Rust, `cmux-mobile-link` `mailbox_client`, exported by `cmux-mobile-link-ffi` `mailbox_client`):
  the route (link, mailbox or fail), sealing and signing one `send` item, and the post-and-poll tracker that
  trusts an outcome only with the Mac's signature.
- Server: the account's mailbox holds an item up to its `hold` (at most 24 hours), numbers each phone's items
  with `seq`, delivers them to the Mac's signaling socket in `seq` order, clears the item when the Mac acks it,
  and keeps the signed outcome 10 minutes.
- Mac (hostd): lists `mailbox-send-v1`, checks seal, pairing, signature, expiry and replay, applies a phone's
  items in `seq` order, records each id's outcome on disk before it acks, and signs every outcome.

What is missing is the phone app sending a chat prompt that way (the `TODO(P8 Swift)` in
`cmux-mobile-link-ffi/src/mailbox_client.rs`). This change starts it in the outbox, where the decision belongs.

## Design

1. **Where it is encrypted.** On the phone, before it leaves: the prompt is a `send` item (its `promptId` as
   the item id), signed with the phone's Secure Enclave identity key and sealed to the Mac's box key (ECIES:
   P-256 ECDH, HKDF-SHA256, AES-256-GCM). The phone seals only to a box key whose signature checks against the
   Mac identity key it pinned at pairing. The server holds no key that opens or forges an item.
2. **What the server stores.** The sealed item (at most 16,384 base64 characters), its id, the sending phone's and the Mac's
   device ids, its `seq`, and times. Never the text. At most 64 items and 524,288 sealed characters per Mac and phone.
3. **Exactly once.** One id for life: the prompt's `promptId`, the same over the link and the mailbox, sent
   with `resend: true`, which acpmux runs once. hostd claims the id in its spent file before applying, keeps
   the outcome, and answers a redelivery with the first outcome; its per-phone `seq` cursor never applies an
   item twice across a lost ack, a server retry or a hostd crash.
4. **In order.** The server delivers a phone's items by `seq` and hostd applies them in that order. On the
   phone, the outbox hands off only the first unwritten prompt, and while any earlier prompt is held, later
   prompts follow it through the mailbox, never past it over the link, also after the link comes back.
5. **What the phone shows.** The prompt shows at the tap, as now. Held by the server it reads as waiting for
   the Mac (`PromptLook::Held`), with Stop and Delete; it is never given back by the 30 s window. Once the Mac's
   signed outcome arrives it is sent (or refused, in the Mac's words). An outcome without a valid signature,
   or a server that lost the item, reads "Not confirmed by <Mac>" (it may have run). An item the server
   expired unsettled gives the text back.

Limits of the first version: text prompts only (a prompt with attachments waits for the link, and the prompts
behind it wait with it); a Stop on a held prompt takes it off the Mac's queue when the Mac has it, and the
server-held copy is still delivered until a delete route exists (below); terminal keystrokes stay link-only.

Terminal keystrokes, second: the terminal composer's Send (`cmux-composer-send` `Outbox`, one keyed `send` with
its Return) is the unit, never raw keystrokes. It goes as a `terminal` item bound to the tab, applied only while
the same program holds the terminal, and dropped with a visible notice past a short age bound (minutes, not
hours) rather than typed late into a shell.

## Pieces

1. This PR: the outbox's mailbox path in Rust (`PromptOutbox::set_mailbox`, `next_handoff`,
   `handoff_failed`, `held_settled`, `held`, `PromptLook::Held`), with tests: offline sends held and
   delivered once in order, a duplicate outcome or push, a Mac that never returns (held and shown, then the
   text back), a prompt written before the drop, a failed post, attachments, Stop while held, the hold. Off:
   nothing is handed off until the app calls `set_mailbox(true)`.
2. The app: the setting (off by default until tried on a real phone), the FFI for the four calls and the new
   look, the chat source driving `MailboxTracker` for each held prompt (HTTP and Secure Enclave signing stay
   in Swift, as the reply mailbox does), and polling held prompts at once when the link comes back. Test:
   offline send then the Mac returns, the same through a 200 kbps link (`upload_netem.rs`'s shaping).
3. The server: a delete of one held item by the phone that posted it (Stop and Delete reach the server), and
   the plan-keyed limit lookup ("Plans and limits"), in the private backend repository.
4. Terminal sends, as above.

## App Review and privacy

**The opt-in.** Settings > Composer > **Send While Mac Is Away** (`cmuxMobile.settings.sendWhileMacAway`, off by
default). It is the phone's own setting, stored with the phone's other settings: the Mac's `SettingDescriptor`
schema covers the Mac's `cmux-next.json`, its palette, CLI and MCP, none of which reach a phone-local choice. The text under it:
"When your Mac can't be reached, messages you send wait on cmux's server, encrypted so only your Mac can read
them, and are delivered when your Mac is back. They're deleted from the server once delivered, or after 24
hours." Nothing goes this way until the person turns it on.

**Privacy answers** (App Store privacy details and the review notes):

- What our server stores: the encrypted message, which it cannot read (it holds no key), the ids of the phone
  and Mac it goes between, a random message id, its size and times.
- How long: until the Mac takes it, then the encrypted message is deleted at once; the delivery outcome (no
  content) is kept 10 minutes so the phone can show it. Never more than 24 hours: an undelivered message is
  deleted when its hold ends.
- Deletion on request: removing the phone or the Mac from the account deletes its held messages. Deleting one
  held message from the phone is piece 3.
- Not used for tracking or advertising, not shared. The message content is not "collected" in App Store terms
  (end-to-end encrypted, unreadable by us); the device ids are already declared (device id, app
  functionality).

**Retention bound.** 24 hours per item (`hold` at most 86400 s, enforced by the server and again by the Mac,
which refuses an item past `expiresAt`), 64 items and 524,288 sealed characters per Mac and phone.

**Export compliance.** The seal uses standard published algorithms only (P-256 ECDH, HKDF-SHA256,
AES-256-GCM, ECDSA P-256), in Rust (RustCrypto) and the Secure Enclave, for data confidentiality and
authentication. It adds nothing to the app's existing reading in `verify/testflight-readiness.md`
("Encryption: why YES"): mass-market, standard algorithms, no proprietary ones. Note for whoever submits:
`project.yml` currently sets `ITSAppUsesNonExemptEncryption: false`, while that reading says `YES`; settle
which one App Store Connect gets before the next submission.

For Leo to settle (not changed here; not legal advice):

- **`false` (what `project.yml` says).** Holds only if every bit of encryption the app ships is Apple's OS
  encryption or HTTPS through it, or the app falls under the EAR's Note 4 exclusion (encryption not its primary
  function). The app's own WireGuard, TLS (`rustls`) and mailbox seals are not Apple's OS encryption.
- **`YES` (what `verify/testflight-readiness.md` argues).** The app implements standard published algorithms
  itself, so it "uses encryption"; as a mass-market app with standard algorithms only it needs no CCATS
  (EAR 740.17(b)(1)), and App Store Connect's answers are: exempt no, proprietary no, standard yes.
- **Apple's rule for standard algorithms.** Apple's export compliance guide: an app that uses encryption other
  than, or in addition to, the encryption in Apple's operating systems sets `ITSAppUsesNonExemptEncryption` to
  YES; if it uses only standard algorithms it chooses that option, and needs no documentation for the United
  States. Distribution in France may need a separate declaration (check Apple's current page).

## Plans and limits

Leo, 2026-11-30: "Ok and how's the 'we host server' thing going? Should that be behind premium sub?" Decided:
the queued send is free for every signed-in account, because sending is the core act and must not fail. The
paid plan carries the heavier hosted tier: long retention, large attachments, the hosted session cache and
history, and anything that keeps working with the Mac off for long.

| Limit | Free (the default) | Paid plan |
| --- | --- | --- |
| Hold per message | up to 24 hours | longer (set server-side) |
| Messages a day, per account | a modest daily count | higher |
| One message | text, at most 16,384 sealed characters | attachments too (later piece) |
| Queued per Mac and phone | 64 messages, 524,288 sealed characters | higher |

How it is checked: one server-side lookup keyed by the account's plan returns these limits, with the free
limits as the default for any plan it does not know. The server clamps each post's `hold` to the plan's
longest and answers its `expiresAt`, and refuses a post past a count or size with `429 rate_limited`. No
client code branches on plan: the phone already takes `expiresAt` from the server's answer and shows a refused
post as full, so a plan change needs no app release. The lookup is server code (the private backend
repository).

## Trust policy

The phone path adds no new kind of trust: it is the reply mailbox's (SECURITY.md "Notification replies": the
server can delay, drop or flood items, and sees ids, sizes and timing; it cannot read, change, forge or
replay one, or claim one was applied), with the `send` kind and its 24-hour hold that the Mac already accepts.
What is new is that the person's chat prompts, not only notification replies, can wait on the server for up
to 24 hours. Leo's call on App Review covers it ("we simply guarantee the encrypted thing and it's an
opt-in"); the setting stays off by default until he has tried it on his phone.
