# Add account: a Claude setup token for chats on this Mac (`claude setup-token`, pasted)

- Section: Agents
- Mac sends: page `account.add {kind: claude-token, family: claude, name, secret}`; the app strips the token's whitespace, checks it, stores it in the login Keychain and calls acpmux `_acpmux/connections/claude_token.add {secret: keychain:…, label}`; a local Claude spawn on that route gets `CLAUDE_CODE_OAUTH_TOKEN` (acpmux `routes::env_for_on`).
- Phone: none yet; the phone has no Add account
- State: missing
- Notes: cmux#59852. The token goes to the Mac's Keychain and the Mac's acpmux routes. Since T45 (2026-12-06) an approved phone may write them as the Mac app does ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"); a phone Add account that hands the token to the Mac's `account.add` is a follow-up. A Cloud chat on the phone already runs on the same connection once it is added on the Mac.
