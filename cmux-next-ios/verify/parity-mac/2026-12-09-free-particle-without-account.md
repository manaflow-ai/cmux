# Free Particle-1 without a cmux account (this Mac's hardware-attested lease)

- Section: Agents
- Mac sends: `auth.token {purpose: "inference"}` signed out (the built-in cmux models harness runs `cmux auth token --inference`); the app enrolls this Mac once and signs short leases against `/v1/inference/anon/*`
- Phone: none; a phone chat runs on the paired Mac's agents, which use the Mac's lease, and the phone has no local agent harness of its own
- State: missing
- Notes: stacked on cmux#77392; a signed-out phone that drives a paired Mac's Particle-1 chat uses that Mac's lease, but the phone itself has no anonymous enrollment yet
