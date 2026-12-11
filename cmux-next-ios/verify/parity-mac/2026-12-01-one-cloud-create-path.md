# One Cloud create for every Mac entry point (the composer, New Cloud Chat, `cmux chat --on vm:new`, `cmux cloud …`, `cmux vm new`, MCP, an agent's start)

- Section: Creation
- Mac's surviving Rust/FFI create contract routes `cloud.machine.create {size, name?}` straight to the Cloud API as the signed-in person whenever the start asks the person nothing; a start that needs approval remains on the relay. `cmux action palette-new-cloud-chat --prompt TEXT` is normalized to `cmux chat --on vm:new --prompt TEXT`.
- Phone: New Cloud Machine sends `cloud.machine.create {name, size}` as the signed-in person already (`CloudMachines.create`), at the same default size
- State: contract covered; current `feat-cmux-next` has no Swift GUI create consumer for the Rust FFI route, so there is no live GUI create timing to claim here.
- Notes: The phone never used the Mac's relay and its approval hold, so it had the fast route before this. The Mac's CLI spelling is Mac-only (the phone has no CLI). The current Mac app's first-party Cloud operations still run through `apps-run`.
