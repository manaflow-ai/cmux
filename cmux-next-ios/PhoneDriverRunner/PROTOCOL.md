# cmux iPhone driver runner protocol

The runner (`Runner/DriverRunnerTests.swift`, test `testServe`) listens on TCP port 47391 on the phone's
`127.0.0.1` and on each address in `CMUX_PHONE_DRIVER_BIND` (the Mac passes the phone's end of the CoreDevice
tunnel). The Mac reaches it through usbmuxd (`Connect` to the port over the cable) or the tunnel address.

## Frames

- Request: 4-byte big-endian length, then a UTF-8 JSON object with `cmd`.
- Reply: two frames. A JSON object (`ok`: bool; `error`, `code` when not ok), then a payload (length 0, or the
  screenshot's bytes).
- One request at a time per connection. Connections are independent.

## Authentication

When the runner was started with `CMUX_PHONE_DRIVER_TOKEN`, the first request on every connection must be
`{"cmd": "hello", "token": "<token>"}`. Anything else (or a wrong token) gets `code: "unauthorized"` and the
connection closes. The Mac makes a new random token for each runner start and passes it only in the session's
`.xctestrun` (mode 0600).

## Points

Every point is in the front app's interface orientation, in points, origin top left: the same space the `tree`
frames use and the `screenshot` shows once turned upright. The runner turns points into the display's native
portrait points itself before synthesizing.

## Commands

| cmd | fields | reply |
| --- | --- | --- |
| `hello` | `token` | `width`, `height`, `scale`, `orientation`, `synthesis`, `system`, `version` |
| `size` | | `width`, `height` (points, interface orientation), `scale`, `orientation` (1 portrait, 2 upside down, 3 landscape left, 4 landscape right) |
| `screenshot` | `format` png or jpeg, `quality`, `display` (id) | payload: the display's native (portrait) image; `orientation` |
| `tap`, `doubleTap` | `x`, `y` | |
| `longPress` | `x`, `y`, `seconds` (default 1) | |
| `swipe`, `drag` | `from_x`, `from_y`, `to_x`, `to_y`, `seconds`, `hold` (drag default 0.6 s before moving) | |
| `type` | `text`, `cps` (characters per second, default 120) | |
| `key` | `key` (return, delete, escape, tab, space, up, down, left, right, home, end, or one character), `modifiers` [shift, control, option, command], `repeat` | |
| `button` | `button`: home, lock, volume-up, volume-down, app-switch | `code: unsupported` for siri |
| `tree` | `bundleId` (default the front app), `maxDepth` (default 60) | `bundleId`, `root`: nodes `{type, label, identifier, value, title, frame: [x, y, w, h], enabled, selected, children}` |
| `frontApp` | | `bundleId` |
| `launch` | `bundleId` | |
| `openURL` | `url` | |
| `stop` | | the test returns and the runner exits |

An XCTest failure during a command (an inactive display, an app that went away) is answered as that command's
error (`code: "xctest_issue"`); the runner keeps serving.
