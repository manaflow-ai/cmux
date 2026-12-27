//! `acpmux machine …` help examples, old spelling `acpmux host …` (see `help_examples/mod.rs`).

use super::Example;

pub(super) const EXAMPLES: &[(&str, &[Example])] = &[
    (
        "mac",
        &[
            ("List the folders other machines may read here", "acpmux mac grants"),
            ("Stop one read grant at once", "acpmux mac revoke g-3f9a2c1d"),
        ],
    ),
    (
        "mac grants",
        &[
            ("List read grants and the asks waiting in the app", "acpmux mac grants"),
            ("List them as JSON for a script", "acpmux mac grants --json"),
        ],
    ),
    (
        "mac revoke",
        &[
            ("Stop a read grant at once", "acpmux mac revoke g-3f9a2c1d"),
            ("Drop a pending ask", "acpmux mac revoke ask-7b21e0c4"),
        ],
    ),
    (
        "machine",
        &[
            ("Check every machine's health before remote work", "acpmux machine status"),
            ("See which machine should take a build", "acpmux machine pick --build"),
            ("List machines and whether they are connected", "acpmux machine ls"),
        ],
    ),
    (
        "machine add",
        &[
            ("Add a machine reached over your ssh config", "acpmux machine add mini-3"),
            (
                "Add a machine at an ssh host under another name",
                "acpmux machine add box ssh://mini-2",
            ),
            (
                "Add a machine at a websocket URL with its token",
                "acpmux machine add lab ws://10.0.0.5:47811 --token 3f9c2a7e",
            ),
        ],
    ),
    (
        "machine ls",
        &[
            ("List machines and their connection state", "acpmux machine ls"),
            ("List machines as JSON for a script", "acpmux machine ls --json"),
        ],
    ),
    (
        "machine status",
        &[
            ("Check every machine's health, this machine first", "acpmux machine status"),
            ("Check one machine after a request to it failed", "acpmux machine status mini-3"),
        ],
    ),
    (
        "machine echo",
        &[
            ("Time 20 round trips to a hub machine", "acpmux machine echo mini-3"),
            ("Time 200 round trips for steadier percentiles", "acpmux machine echo mini-3 -n 200"),
        ],
    ),
    (
        "machine pick",
        &[
            ("See where a new agent session should go, and why", "acpmux machine pick"),
            ("Pick a build machine for a build or test suite", "acpmux machine pick --build"),
        ],
    ),
    (
        "machine cells",
        &[
            ("See which lane hosts run past their lane cap", "acpmux machine cells"),
            ("The same as JSON, for a script or a dashboard row", "acpmux machine cells --json"),
        ],
    ),
    (
        "machine unreachable",
        &[
            (
                "Keep a machine out of the pick after a copy to it failed",
                "acpmux machine unreachable build-1 --why 'scp: Connection closed'",
            ),
            ("Let the pick use it again", "acpmux machine unreachable build-1 --clear"),
        ],
    ),
    (
        "machine dedicated",
        &[
            (
                "Show whether this machine is dedicated (no per-session sandbox)",
                "acpmux machine dedicated",
            ),
            ("Show whether another machine is dedicated", "acpmux machine dedicated mini-3"),
            (
                "Stop another machine running agents unsandboxed",
                "acpmux machine dedicated mini-3 off",
            ),
        ],
    ),
    ("machine load", &[("Print this machine's load now as JSON", "acpmux machine load --json")]),
    (
        "machine verdict",
        &[("Judge the host readings given as JSON on stdin", "acpmux machine verdict --json")],
    ),
    (
        "machine notice",
        &[(
            "Add a muted line to every live chat here",
            "acpmux machine notice --text \"Machine grew to 4 vCPU / 8 GiB\"",
        )],
    ),
    ("machine rm", &[("Remove the machine mini-3", "acpmux machine rm mini-3")]),
    (
        "machine ticket",
        &[
            ("Mint a pairing ticket for a new client machine", "acpmux machine ticket new"),
            ("List tickets and paired machines", "acpmux machine ticket ls"),
        ],
    ),
    (
        "machine ticket new",
        &[
            ("Mint a client ticket that lives 15 minutes", "acpmux machine ticket new"),
            (
                "Mint a ticket that lets this machine drive the new one",
                "acpmux machine ticket new --role daemon --ttl 2h --label mini-2",
            ),
            (
                "Mint a watch-only ticket for a laptop",
                "acpmux machine ticket new --role read-only --label \"review laptop\"",
            ),
        ],
    ),
    (
        "machine ticket ls",
        &[
            ("List tickets and paired machines", "acpmux machine ticket ls"),
            ("List them as JSON", "acpmux machine ticket ls --json"),
        ],
    ),
    (
        "machine ticket revoke",
        &[
            (
                "Unpair a machine by name and close its connections",
                "acpmux machine ticket revoke mini-2",
            ),
            ("Revoke an unused ticket by id", "acpmux machine ticket revoke tk-7f3a2c"),
        ],
    ),
    (
        "machine ticket full-access",
        &[(
            "Stop a paired machine running chats in Full access",
            "acpmux machine ticket full-access mini-2 off",
        )],
    ),
    (
        "machine join",
        &[
            (
                "Pair with the machine that minted a pasted ticket",
                "printf '%s\\n' \"$TICKET\" | acpmux machine join",
            ),
            (
                "Pair a daemon-role ticket, saying where to reach this daemon",
                "printf '%s\\n' \"$TICKET\" | acpmux machine join --advertise wss://mini-2:47811",
            ),
            ("Show this machine's cloud join status", "acpmux machine join --status"),
        ],
    ),
    (
        "machine consent",
        &[(
            "Ask to turn screen consent off; a shell is refused, the cmux app changes it",
            "acpmux machine consent revoke --screen",
        )],
    ),
    (
        "machine consent grant",
        &[
            (
                "Ask to turn control consent on; a shell is refused, the cmux app changes it",
                "acpmux machine consent grant --control",
            ),
            (
                "Turn control consent on as this Mac's admin, with no app or screen",
                "sudo acpmux machine consent grant --control",
            ),
        ],
    ),
    (
        "machine consent revoke",
        &[(
            "Ask to turn screen consent off; a shell is refused, the cmux app changes it",
            "acpmux machine consent revoke --screen",
        )],
    ),
    (
        "machine grantors",
        &[(
            "List the Macs that may switch Control and Screen here",
            "acpmux machine grantors list",
        )],
    ),
    (
        "machine grantors list",
        &[(
            "List the Macs that may switch Control and Screen here",
            "acpmux machine grantors list",
        )],
    ),
    (
        "machine grantors rm",
        &[(
            "Stop a Mac's Control and Screen grants here at once",
            "acpmux machine grantors rm mac-0123456789abcdef",
        )],
    ),
    (
        "machine tunnel",
        &[(
            "Ask to put this Mac in its team's peer map; a shell is refused, the cmux app does it",
            "printf '%s\\n' \"$TOKEN\" | acpmux machine tunnel attach",
        )],
    ),
    (
        "machine tunnel attach",
        &[(
            "Ask to put this Mac in its team's peer map; a shell is refused, the cmux app does it",
            "printf '%s\\n' \"$TOKEN\" | acpmux machine tunnel attach --network team_01",
        )],
    ),
    (
        "machine tunnel detach",
        &[(
            "Ask to take this Mac out of its team's peer map; a shell is refused",
            "printf '%s\\n' \"$TOKEN\" | acpmux machine tunnel detach",
        )],
    ),
    (
        "machine tunnel rekey",
        &[(
            "Ask for a new WireGuard key for this Mac; a shell is refused",
            "printf '%s\\n' \"$TOKEN\" | acpmux machine tunnel rekey",
        )],
    ),
    (
        "machine leave",
        &[
            ("Revoke this joined machine and remove its join state", "acpmux machine leave"),
            (
                "Remove the join state after revoking the machine from your Mac",
                "acpmux machine leave --local-only --json",
            ),
        ],
    ),
    (
        "machine offer-team-host",
        &[
            ("Offer this machine to its team", "acpmux machine offer-team-host"),
            ("End the offer", "acpmux machine offer-team-host --withdraw --json"),
        ],
    ),
    (
        "machine leave-intent",
        &[(
            "Record that this account signs out, before the daemon leaves",
            "acpmux machine leave-intent --user-id \"$CMUX_USER_ID\"",
        )],
    ),
    (
        "machine enroll-self",
        &[(
            "Enroll this machine as the signed-in person, the token on stdin",
            "printf '%s\\n' \"$CMUX_ACCESS_TOKEN\" | acpmux machine enroll-self --access-token-stdin --user-id \"$CMUX_USER_ID\"",
        )],
    ),
    (
        "machine vault",
        &[
            ("Pull this machine's vault now", "acpmux machine vault pull"),
            ("See which vault env vars this machine holds", "acpmux machine vault status"),
            (
                "Keep a key you made, sent only to its host",
                "mint-token | acpmux machine vault keep DEPLOY_TOKEN --host api.example.com",
            ),
        ],
    ),
    (
        "machine vault keep",
        &[
            (
                "Keep a key you made; new agents get cmux-secret://DEPLOY_TOKEN, filled only toward the host",
                "mint-token | acpmux machine vault keep DEPLOY_TOKEN --host api.example.com",
            ),
            (
                "A key that signs requests itself (an S3 SigV4 secret): give agents the value (weaker)",
                "mint-secret | acpmux machine vault keep STORAGE_SECRET_ACCESS_KEY --env",
            ),
        ],
    ),
    (
        "machine vault drop",
        &[("Remove a kept key from this machine", "acpmux machine vault drop DEPLOY_TOKEN")],
    ),
    (
        "machine vault pull",
        &[
            ("Pull the vault with this machine's join credential", "acpmux machine vault pull"),
            (
                "Pull for a script: state and env names, never values",
                "acpmux machine vault pull --json",
            ),
        ],
    ),
    (
        "machine vault status",
        &[(
            "Show vault env names, the last pull and whether Claude and Codex are signed in",
            "acpmux machine vault status --json",
        )],
    ),
    (
        "machine vault forget",
        &[("Remove this machine's vault env values and state", "acpmux machine vault forget")],
    ),
    (
        "machine setup",
        &[
            (
                "Install acpmux on an ssh host and add it as a machine",
                "acpmux machine setup build-mac",
            ),
            (
                "Set up a machine under another name and port",
                "acpmux machine setup admin@10.0.0.7 --name lab --port 47812",
            ),
            (
                "Set up a Linux machine without the update timer",
                "acpmux machine setup mini-2 --no-auto-update",
            ),
        ],
    ),
    (
        "machine update",
        &[
            (
                "Push this build to one machine and restart its daemon",
                "acpmux machine update mini-3",
            ),
            (
                "Update every idle machine, never moving one back",
                "acpmux machine update --all --if-idle --keep-newer",
            ),
            (
                "Push prebuilt binaries for each machine's platform",
                "acpmux machine update --all --binary-dir ~/dist/acpmux",
            ),
        ],
    ),
    (
        "machine drain",
        &[
            (
                "Say what emptying mini-3 would carry, wait for and leave",
                "acpmux machine drain mini-3 --dry-run",
            ),
            ("Empty mini-3 between its chats' turns", "acpmux machine drain mini-3"),
            (
                "Empty it onto one machine within two hours, running turns moved live",
                "acpmux machine drain mini-3 --to mini-4 --deadline 2h",
            ),
            (
                "Keep it empty: move what arrives until the hold ends",
                "acpmux machine drain mini-3 --sweep",
            ),
        ],
    ),
    ("machine undrain", &[("Let work be placed on mini-3 again", "acpmux machine undrain mini-3")]),
    (
        "machine hold",
        &[
            (
                "Keep updates off a machine until tomorrow night",
                "acpmux machine hold mini-3 --reason \"soak run\" --until 2026-10-31T23:59:59Z",
            ),
            ("List the machines held off updates", "acpmux machine hold"),
            ("End the hold on mini-3", "acpmux machine hold mini-3 --release"),
        ],
    ),
    (
        "machine self-update",
        &[
            ("Bring this Linux machine's daemon to the newest build", "acpmux machine self-update"),
            ("Follow another channel's builds", "acpmux machine self-update --channel main"),
        ],
    ),
    (
        "machine enroll",
        &[
            ("Enroll a machine over ssh in one go", "acpmux machine enroll mini-4"),
            (
                "Enroll a machine and copy a harness profile to it",
                "acpmux machine enroll admin@10.0.0.7 --name lab --harness codex",
            ),
            (
                "Enroll a machine and add this one on it too",
                "acpmux machine enroll mini-2 --reverse",
            ),
        ],
    ),
    (
        "machine approvals",
        &[
            ("List the Macs that may allow prompts here", "acpmux machine approvals"),
            (
                "From this Mac, let its app allow a machine's prompts",
                "acpmux machine approvals enroll mini-2",
            ),
        ],
    ),
    (
        "machine approvals add",
        &[(
            "Let a Mac's cmux app allow this machine's prompts",
            "acpmux machine approvals add --id mac-a1b2c3 --name \"Studio Mac\" --key \
             046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296\
             4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5",
        )],
    ),
    (
        "machine approvals rm",
        &[("Stop a Mac's Allows here at once", "acpmux machine approvals rm mac-a1b2c3")],
    ),
    (
        "machine approvals enroll",
        &[
            (
                "From this Mac, let its app allow a machine's prompts",
                "acpmux machine approvals enroll mini-2",
            ),
            ("Do the same for an ssh host", "acpmux machine approvals enroll admin@10.0.0.7"),
        ],
    ),
    (
        "machine approvals unenroll",
        &[(
            "From this Mac, stop its Allows on a machine",
            "acpmux machine approvals unenroll mini-2",
        )],
    ),
    (
        "machine doctor",
        &[
            ("Check a machine step by step, changing nothing", "acpmux machine doctor mini-3"),
            (
                "Check an ssh host and repair what fails",
                "acpmux machine doctor mini-2 --fix --reverse",
            ),
            ("Check this machine's one-line join", "acpmux machine doctor --here"),
        ],
    ),
    (
        "machine candidates",
        &[
            ("List tailnet machines that could be added", "acpmux machine candidates"),
            ("Also try key-only ssh to each online machine", "acpmux machine candidates --probe"),
        ],
    ),
    (
        "machine working-set",
        &[
            (
                "Measure this machine's working set (idle machines only)",
                "acpmux machine working-set",
            ),
            (
                "Measure one cgroup in smaller steps",
                "acpmux machine working-set --cgroup user.slice --step-permille 10",
            ),
        ],
    ),
    (
        "machine pipe",
        &[
            (
                "Carry stdin and stdout to devbox's ssh port, held across restarts",
                "acpmux machine pipe devbox",
            ),
            ("Carry them to another loopback port there", "acpmux machine pipe devbox --port 2222"),
        ],
    ),
    (
        "machine key",
        &[
            ("Print the line a new machine adds to authorized_keys", "acpmux machine key"),
            ("Make an ed25519 key when this machine has none", "acpmux machine key --create"),
        ],
    ),
    (
        "machine broker-forward",
        &[(
            "Reach build-box's lane-gh broker over the carrier for lane-gh here",
            "acpmux machine broker-forward build-box --socket ~/.cache/lane-gh/carrier.sock",
        )],
    ),
    (
        "machine agents",
        &[
            (
                "See whether Claude Code and Codex are ready on mini-3",
                "acpmux machine agents mini-3",
            ),
            ("Install Claude Code there", "acpmux machine agents mini-3 --install claude"),
            (
                "Sign Codex in there from this terminal",
                "acpmux machine agents mini-3 --login codex",
            ),
        ],
    ),
    (
        "machine deps",
        &[
            ("Restore this project's dependencies from the cache", "acpmux machine deps warm"),
            ("See the cache key for each project in a folder", "acpmux machine deps key ~/src/app"),
        ],
    ),
    (
        "machine deps warm",
        &[
            ("Restore, install and upload after a cold install", "acpmux machine deps warm"),
            ("Only restore, without running the install", "acpmux machine deps warm --no-install"),
            (
                "Upload before returning, not in the background",
                "acpmux machine deps warm --upload-now",
            ),
            (
                "Skip projects that already have node_modules or .venv",
                "acpmux machine deps warm ~/src/app --if-missing --json",
            ),
        ],
    ),
    (
        "machine deps wait",
        &[
            ("Wait for the uploads a cold install started", "acpmux machine deps wait"),
            ("Wait, then say how many it waited for", "acpmux machine deps wait --json"),
        ],
    ),
    (
        "machine deps key",
        &[
            ("Print each project's cache key here", "acpmux machine deps key"),
            (
                "Print the keys for another folder as JSON",
                "acpmux machine deps key ~/src/app --json",
            ),
        ],
    ),
    (
        "machine hypervisor",
        &[
            (
                "Run the host agent on this libvirt host",
                "acpmux machine hypervisor serve --base-image /var/lib/cmux/base.qcow2",
            ),
            ("List this host's cmux VMs and their leases", "acpmux machine hypervisor ls"),
        ],
    ),
    (
        "machine hypervisor serve",
        &[
            (
                "Serve VMs backed by a base image",
                "acpmux machine hypervisor serve --base-image /var/lib/cmux/base.qcow2",
            ),
            (
                "One pass against the system libvirt, as JSON",
                "acpmux machine hypervisor serve --connect qemu:///system --once --json",
            ),
        ],
    ),
    (
        "machine hypervisor apply",
        &[
            (
                "Queue a VM that is deleted after a day",
                "cat create.json | acpmux machine hypervisor apply",
            ),
            (
                "Queue a command under your own id",
                "cat pause.json | acpmux machine hypervisor apply --id pause-a1",
            ),
        ],
    ),
    (
        "machine hypervisor ls",
        &[
            ("List this host's cmux VMs", "acpmux machine hypervisor ls"),
            ("List them with their leases as JSON", "acpmux machine hypervisor ls --json"),
        ],
    ),
    (
        "channel",
        &[
            (
                "Ask an agent on another machine and print its answer",
                "acpmux channel open box review --text 'pr 42?' --reply",
            ),
            (
                "Answer every channel to a service by echoing it",
                "acpmux channel listen review --echo",
            ),
        ],
    ),
    (
        "channel listen",
        &[
            ("Print each channel to SERVICE as JSON lines", "acpmux channel listen review"),
            (
                "Echo the first channel back, then exit",
                "acpmux channel listen review --echo --once",
            ),
        ],
    ),
    (
        "channel open",
        &[
            (
                "Send stdin to a service on a peer, print what comes back",
                "acpmux channel open box review",
            ),
            (
                "Send one message with the open and time the answer",
                "acpmux --json channel open box review --text hi --reply",
            ),
            (
                "Open a channel to a service on this machine",
                "acpmux channel open review --text hi --reply",
            ),
        ],
    ),
    ("machine vault audit", &[("Audit this machine's vault state", "acpmux machine vault audit")]),
    (
        "machine approvals grant",
        &[("Record a standing pre-grant on this machine", "acpmux machine approvals grant")],
    ),
];
