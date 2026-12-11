# One Cloud create for every Mac entry point (the composer, New Cloud Chat, `cmux chat --on vm:new`, `cmux cloud …`, `cmux vm new`, MCP, an agent's start)

- Section: Creation
- Mac sends: `cloud.machine.create {size, name?}` straight to the Cloud API as the signed-in person whenever the start asks the person nothing, from every entry point (Rust `cmux-cloud-start-core` `create_start`); `cmux action palette-new-cloud-chat --prompt TEXT` is `cmux chat --on vm:new --prompt TEXT`
- Phone: New Cloud Machine sends `cloud.machine.create {name, size}` as the signed-in person already (`CloudMachines.create`), at the same default size
- State: works
- Notes: The phone never used the Mac's relay and its approval hold, so it had the fast route before this. The Mac's CLI spelling is Mac-only (the phone has no CLI).
