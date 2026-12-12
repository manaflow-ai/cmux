# launchd's Mach port count in the host budget (an over reason at 50,000, critical at 150,000; macOS panics at 305,834)

- Section: Host pressure
- Mac sends: none: the daemon's `host_pressure` verdict carries `launchd_ports` and `launchd_ports_critical`
- Phone: —
- State: not from a phone
- Notes: Mac-only: it reads launchd on the Mac, and the Mac's titlebar host-pressure indicator shows it. The phone has no host-pressure indicator, and an iPhone has no launchd count to read. Agents on any device see the over reason in the Mac daemon's turn warnings. cmux#75100.
