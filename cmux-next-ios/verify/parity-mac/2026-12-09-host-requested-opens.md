# A program on a remote computer opens a page: the host terminal's `BROWSER` asks the app, which opens it beside that terminal or holds it for a click

- Section: Browser
- Mac sends: daemon `url-open-subscribe {terminal_ids}`, then `url-open-claim {request_id}` and `url-open-result {request_id, opened}` for each `url-open` event of a remote computer's daemon (SSH host, paired server)
- Phone: none
- State: missing
- Notes: The decision is the Rust rule `browser_rules_linkroute_host_open` (cmux-browser-rules), which the phone can call too. The phone has no remote computer's daemon connection and no remote-localhost forward yet, so a host page has no route there. Follow-up: once the phone opens a Remote Space's workspaces on that host, it subscribes the same way and uses the same rule.
