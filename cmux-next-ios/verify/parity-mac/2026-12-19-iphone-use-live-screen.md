# iPhone Use live screen: a wired iPhone shows live in the phone pane, and screenshots are its newest frame

- Section: Agents
- Mac sends: nothing new over the link. With the iPhone plugged into the Mac, the phone pane shows its screen as live video (about 40 frames a second) over the still frame, and agents' iPhone Use screenshots (`ip_screenshot`, the Cable driver's stills) are the newest frame of that capture, falling back to the stills as before when there is none. Works with either connection (Cable or Bluetooth): only the cable is needed. The capture runs in the Computer Use helper under its existing Camera grant; nothing new is asked
- Phone: no row. Not shown on the iPhone app
- State: not from a phone
- Notes: Mac-side hardware: the phone being shown is the one plugged into the Mac, so the iPhone app has nothing to mirror (it is the device being captured, not a viewer of it).
