# Settings > Devices > Pairing Tickets: make a one-time ticket for another computer and copy its join command; list and revoke tickets and paired computers

- Section: Settings
- Mac sends: page `cmux.settings.pairing.new` / `.revoke {id}` / `.refresh`; acpmux `_acpmux/pair_ticket_new`, `pair_list`, `pair_revoke`
- Phone: none
- State: missing
- Notes: acpmux takes a new ticket only from the person where the app runs, and the Mac's Settings is the only
  surface that makes one now. A phone could list and revoke first. No phone trust policy changes.
