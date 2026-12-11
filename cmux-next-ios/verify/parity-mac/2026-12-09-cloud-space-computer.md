# Cloud Space: a space's computer is cmux Cloud with an environment; each new workspace boots its own new machine

- Section: Spaces
- Mac sends: daemon `update-profile {defaults: {cwd?, env?, computer: {kind: "cloud", environment, label}}}`; reads `cloud.environment.list` through the cmux Cloud app. New Workspace runs `cloud.environment.boot`, then `cloud.machine.connect` per daemon connection, `cloud.machine.idle_policy.set`, `cloud.machine.pause` / `cloud.machine.start` / `cloud.machine.delete`, and records the owning workspace with daemon `set-workspace-machine {workspace_key, step: claim|running|pause|resume|delete}` (`personal-workspace-machine-v1`, in `list-personal.workspace_machines`).
- Phone: none
- State: missing
- Notes: Only the person's own New Workspace on the Mac boots a machine; a script, the CLI or an agent is refused. The owner record is in the home daemon's personal state, so the phone can read which workspace owns which machine. Follow-up: the phone shows the space's computer and the row's machine state (Starting…, paused), opens a paused owned workspace to resume it, and refuses New Workspace with the Mac's reason until it can boot one.
