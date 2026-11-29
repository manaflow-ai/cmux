//! `acpmux session …` help examples (see `help_examples/mod.rs`).

use super::Example;

pub(super) const EXAMPLES: &[(&str, &[Example])] = &[
    (
        "session",
        &[
            ("Show a session's state, model and pending requests", "acpmux session info coord"),
            ("Cancel the turn coord is running", "acpmux session cancel coord"),
            ("Read the last 20 turns of a review session", "acpmux session history review-27310"),
        ],
    ),
    (
        "session start",
        &[
            (
                "Queue a Codex review session on a mesh machine",
                "acpmux session start review-27310 --machine mini-3 -m codex/gpt-6-astra",
            ),
            (
                "Start a session asking for permissions in a folder there",
                "acpmux session start review --machine worker -m codex --policy ask --cwd /workspace",
            ),
            (
                "Retry an uncertain start without queueing it twice",
                "acpmux session start review --machine worker --idempotency-key 7c1e4b2a",
            ),
        ],
    ),
    (
        "session receipt",
        &[
            (
                "Check whether a queued mesh start was delivered",
                "acpmux session receipt 5d0f3a2c-9e1b-4c7d-8a6f-2b4e9c1d7a30",
            ),
            (
                "Read a receipt as JSON for a script",
                "acpmux session receipt 5d0f3a2c-9e1b-4c7d-8a6f-2b4e9c1d7a30 --json",
            ),
        ],
    ),
    (
        "session info",
        &[
            ("Show coord's state, model, policy and pending requests", "acpmux session info coord"),
            ("Show a session on another machine", "acpmux session info mini-3/review-27"),
            ("Print the details as JSON for a script", "acpmux session info coord --json"),
            ("Print only coord's session id", "acpmux session info coord --fields sessionId"),
            (
                "Print a few fields, nested ones by a dotted path",
                "acpmux session info review-27 --fields status,turn.activity,stuckReason",
            ),
        ],
    ),
    (
        "session route",
        &[
            (
                "Decide the next step for a dead session from its facts",
                "acpmux session route --facts facts.json",
            ),
            ("Read the facts from stdin", "acpmux session route --facts -"),
            (
                "Name it: this machine's hub fills its host's state and its copy of the chat",
                "acpmux session route vm-a/review-27 --facts fleet-facts.json --show-facts",
            ),
            (
                "Ask what to do with a dead session: restart, move or a successor",
                "acpmux session route --facts /tmp/review-27-death.json",
            ),
        ],
    ),
    (
        "session cancel",
        &[
            ("Cancel the turn coord is running", "acpmux session cancel coord"),
            ("Cancel a session on another machine", "acpmux session cancel mini-3/review-27"),
        ],
    ),
    (
        "session stop",
        &[
            (
                "Stop a finished review's agent; it stays resumable",
                "acpmux session stop review-27310",
            ),
            ("Stop a session and delete its log", "acpmux session stop review-27310 --purge"),
            (
                "Stop it only if it is idle and still at the lastSeq you read (exit 6 if not)",
                "acpmux session stop review-27310 --if-idle --expect-revision 418",
            ),
            (
                "Stop a session by id through the mesh hub",
                "acpmux session stop 3f2a9c1e-8b4d-4e2a-9f1c-7d6e5b4a3c21 --mesh --id",
            ),
        ],
    ),
    (
        "session pause",
        &[
            (
                "Pause an idle review's agent; it resumes on its next prompt",
                "acpmux session pause review-27310",
            ),
            ("Pause a session on another machine", "acpmux session pause mini-3/review-27"),
        ],
    ),
    (
        "session wake",
        &[
            (
                "Resume a paused session now, on the same conversation",
                "acpmux session wake review-27310",
            ),
            (
                "The same, and print how long it took as JSON",
                "acpmux session wake review-27310 --json",
            ),
        ],
    ),
    (
        "session restart",
        &[
            ("Restart coord's agent on the installed version", "acpmux session restart coord"),
            ("Restart a session on another machine", "acpmux session restart mini-3/review-27"),
        ],
    ),
    (
        "session rename",
        &[
            (
                "Rename a session after the PR it works on",
                "acpmux session rename review review-27310",
            ),
            (
                "Rename a session on another machine",
                "acpmux session rename mini-3/scratch sidebar-fix",
            ),
        ],
    ),
    (
        "session icon",
        &[
            ("Give the session this shell runs in a mango icon", "acpmux session icon @ 🥭"),
            ("Use an SF Symbol", "acpmux session icon @ sf:leaf.fill"),
            ("Print a session's icon", "acpmux session icon Mango"),
            ("Clear it", "acpmux session icon @ none"),
        ],
    ),
    (
        "session detach",
        &[
            (
                "Stop a session you started from this one from showing its turns here",
                "acpmux session detach mac-studio-ultras",
            ),
            ("The same, and print the result as JSON", "acpmux session detach helper-2 --json"),
        ],
    ),
    (
        "session inbox",
        &[
            (
                "Print the digest of other agents' messages waiting on coord",
                "acpmux session inbox coord",
            ),
            ("Send them to coord now as one prompt", "acpmux session inbox coord --digest"),
        ],
    ),
    (
        "session rebalance",
        &[
            (
                "Say which chats would leave this over-full machine, and where",
                "acpmux session rebalance --dry-run",
            ),
            ("Move them, at most two this pass", "acpmux session rebalance --max-moves 2"),
            ("Move one back", "acpmux session rebalance --undo rb-1790000000000-0"),
        ],
    ),
    (
        "session move",
        &[
            (
                "Say where coord would go, changing nothing",
                "acpmux session move coord --machine mini-3 --dry-run",
            ),
            (
                "Move coord and its history to another machine",
                "acpmux session move coord --machine mini-3",
            ),
            (
                "Move every idle chat to the placement's pick",
                "acpmux session move --all-idle --machine auto",
            ),
            (
                "Move coord from mini-3 to a cloud VM that mini-3 cannot reach",
                "acpmux session move coord --from mini-3 --machine cloud-vm",
            ),
            (
                "Bring coord back to this machine from the cloud VM",
                "acpmux session move coord --from cloud-vm --machine local",
            ),
        ],
    ),
    (
        "session resume",
        &[
            ("Run the prompts a failed turn held", "acpmux session resume coord"),
            ("Resume a session on a mesh machine", "acpmux session resume worker/review --mesh"),
        ],
    ),
    (
        "session fork",
        &[
            ("Fork coord to try another approach", "acpmux session fork coord -n coord-alt"),
            (
                "Fork a session into another worktree",
                "acpmux session fork coord -n coord-ios --cwd ~/Projects/cmux-ios",
            ),
        ],
    ),
    (
        "session set",
        &[
            ("Switch a session to another model", "acpmux session set coord model=opus"),
            ("Lower a session's thinking effort", "acpmux session set review-27310 effort=low"),
            (
                "Claim the team's coordinator address",
                "acpmux session set coord --team-address coordinator",
            ),
        ],
    ),
    (
        "session allow",
        &[(
            "Pick a deny option; only the cmux app may pick an allow",
            "acpmux session allow coord reject_once",
        )],
    ),
    (
        "session deny",
        &[
            ("Reject coord's pending permission request", "acpmux session deny coord"),
            (
                "Reject a request on another machine's session",
                "acpmux session deny mini-3/review-27",
            ),
        ],
    ),
    (
        "session answer",
        &[(
            "Print coord's pending questions and the command that answers them",
            "acpmux session answer coord",
        )],
    ),
    (
        "session export",
        &[
            ("Export a session bundle to the default folder", "acpmux session export coord"),
            (
                "Fetch another machine's session bundle here",
                "acpmux session export mini-3/review-27",
            ),
            (
                "Export a bundle into a chosen folder",
                "acpmux session export coord --dest ~/bundles",
            ),
        ],
    ),
    (
        "session import",
        &[
            (
                "Restore a bundle exported with --dest ~/bundles",
                "acpmux session import ~/bundles/mini-3-review-27",
            ),
            (
                "Import a bundle under a new name",
                "acpmux session import ~/bundles/coord -n coord-restored",
            ),
        ],
    ),
    (
        "session transfer",
        &[
            (
                "Move coord to a sibling build's daemon",
                "acpmux session transfer coord --to ~/.acpmux-dev/acpmux.sock",
            ),
            (
                "Move a chat even while its turn runs",
                "acpmux session transfer coord --to ~/.acpmux-dev/acpmux.sock --interrupt",
            ),
        ],
    ),
    (
        "session undelete",
        &[(
            "Bring back a chat deleted with --purge in the last 7 days",
            "acpmux session undelete api-review",
        )],
    ),
    (
        "session deleted",
        &[
            (
                "List the deleted chats that can still come back, and until when",
                "acpmux session deleted",
            ),
            ("The same list as JSON", "acpmux --json session deleted"),
        ],
    ),
    (
        "session last-message",
        &[
            ("Print coord's last agent reply", "acpmux session last-message coord"),
            ("Print its last three replies, newest last", "acpmux session last-message coord -n 3"),
        ],
    ),
    (
        "session tail",
        &[
            ("Print coord's last 50 raw events", "acpmux session tail coord"),
            ("Follow a session's events as they arrive", "acpmux session tail review-27310 -f"),
            ("Print the events after a cursor", "acpmux session tail coord --since 812 --last 200"),
        ],
    ),
    (
        "session tag",
        &[
            (
                "Label a review session for an hour",
                "acpmux session tag review-27310 task=review pr=27310 --ttl 3600",
            ),
            ("Remove a label", "acpmux session tag review-27310 --remove pr"),
        ],
    ),
    (
        "session settle",
        &[(
            "Settle a finished chat: off the lists, on the Settled shelf",
            "acpmux session settle fix-login",
        )],
    ),
    (
        "session unsettle",
        &[("Bring a settled chat back to the lists", "acpmux session unsettle fix-login")],
    ),
    (
        "session auto-settle",
        &[
            ("Never settle this chat on its own", "acpmux session auto-settle coord never"),
            (
                "Let the agents.autoSettle settings decide again",
                "acpmux session auto-settle coord follow",
            ),
        ],
    ),
    (
        "session rules",
        &[
            ("Show a session's per-tool rules", "acpmux session rules coord"),
            (
                "Deny rm -rf and ask before shell commands",
                "acpmux session rules coord '{\"autoDeny\": [\"rm -rf\"], \"ask\": [\"execute\"]}'",
            ),
            ("Drop the session's rules", "acpmux session rules coord --clear"),
        ],
    ),
    (
        "session limits",
        &[
            ("Show how many sub-sessions coord runs and queues", "acpmux session limits coord"),
            (
                "From a parent session, let its child run 4 sub-sessions at once",
                "acpmux session limits coord-helper --max 4",
            ),
            (
                "From a parent session, give its child the default limit again",
                "acpmux session limits coord-helper --clear",
            ),
        ],
    ),
    (
        "session turn-cap",
        &[
            ("Show coord's turn cap", "acpmux session turn-cap coord"),
            ("Cap coord's turns at 30 minutes", "acpmux session turn-cap coord --minutes 30"),
            ("Turn the cap off for this session", "acpmux session turn-cap coord --off"),
        ],
    ),
    (
        "session history",
        &[
            ("List coord's last 20 turns", "acpmux session history coord"),
            ("List the last 5 turns of a review", "acpmux session history review-27310 -n 5"),
        ],
    ),
    (
        "session search",
        &[
            (
                "Find coord's own replies that named a merge sha",
                "acpmux session search coord merged sha --role assistant",
            ),
            (
                "Search a peer session's last day",
                "acpmux session search mini-3/review-27310 base red --since 24h",
            ),
            ("The newest 5 hits as JSON", "acpmux --json session search coord broker quota -n 5"),
        ],
    ),
    (
        "session queue",
        &[
            ("List the prompts waiting on coord", "acpmux session queue list coord"),
            (
                "Take other agents' messages out of coord's queue",
                "acpmux session queue clear coord --from-agents",
            ),
        ],
    ),
    (
        "session queue list",
        &[
            ("List the prompts waiting on coord", "acpmux session queue list coord"),
            ("Print each queued prompt's whole text", "acpmux session queue list coord --json"),
        ],
    ),
    (
        "session queue remove",
        &[
            ("Take one queued prompt out", "acpmux session queue remove coord p-41"),
            ("Take several queued prompts out", "acpmux session queue remove coord p-41 p-42 p-43"),
        ],
    ),
    (
        "session queue clear",
        &[
            (
                "See which agent messages would be taken out",
                "acpmux session queue clear coord --from-agents --dry-run",
            ),
            (
                "Take every other agent's message out",
                "acpmux session queue clear coord --from-agents",
            ),
        ],
    ),
    (
        "session hold",
        &[
            ("Pause coord's next prompts", "acpmux session hold coord"),
            (
                "Hold every session here but coord for 4 hours",
                "acpmux session hold --fleet --allow coord --for 4h --reason \"migration\"",
            ),
            ("Show the fleet hold", "acpmux session hold --fleet --status"),
        ],
    ),
    (
        "session release",
        &[
            ("Let coord run its next prompt", "acpmux session release coord"),
            ("Release the fleet-wide hold", "acpmux session release --fleet"),
        ],
    ),
    (
        "session place",
        &[
            ("Run coord in the cloud", "acpmux session place coord --on cloud"),
            ("Let acpmux pick", "acpmux session place coord --on auto --reason \"laptop asleep\""),
        ],
    ),
    (
        "session place-set",
        &[
            ("Run an existing chat in the cloud", "acpmux session place-set coord --mode cloud"),
            (
                "Move it to one of your machines",
                "acpmux session place-set coord --mode machine --machine studio --yes",
            ),
            ("Move it back where it was", "acpmux session place-set coord --undo"),
        ],
    ),
    (
        "session undelete",
        &[("Bring back a chat deleted with --purge", "acpmux session undelete my-chat")],
    ),
    (
        "session deleted",
        &[("The deleted chats that may still come back", "acpmux session deleted")],
    ),
    (
        "session undelete",
        &[(
            "Bring back a chat deleted with --purge, with its whole log",
            "acpmux session undelete review-27310",
        )],
    ),
    (
        "session deleted",
        &[("The deleted chats that may still come back, and until when", "acpmux session deleted")],
    ),
    (
        "session last-message",
        &[
            ("A session's newest reply", "acpmux session last-message review-27310"),
            (
                "Its last three replies, newest last",
                "acpmux session last-message review-27310 -n 3",
            ),
        ],
    ),
];
