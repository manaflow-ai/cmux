# Signed-out Mac (the Mac's session ended on its own: "cmux is signed out" with Sign In; phones show "Signed out — sign in on the Mac")

- Section: Account
- Mac sends: `signed_out` on the host's signaling socket; `signedOutAt` in every Mac listing (PROTOCOL.md "Signed-out Mac")
- Phone: the Mac's row and header read "Signed out — sign in on the Mac" instead of "Last seen"
- State: works on both
- Notes: Signing in happens on the Mac (its account, its Keychain); the phone only says where. I29.
